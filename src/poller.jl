struct PollItem
    socket::Socket
    readable::Bool
    writable::Bool

    function PollItem(socket::Socket, readable::Bool, writable::Bool)
        isopen(socket) || throw(ArgumentError("Cannot poll a closed socket: $(socket)"))

        if !readable && !writable
            throw(ArgumentError("A PollItem must poll for at least one of readable or writable"))
        end

        new(socket, readable, writable)
    end
end

"""
    PollItem(socket::Socket; readable=true, writable=false)

This object can be passed to a [`Poller`](@ref) to indicate whether the poller
should wait for `socket` to become readable (`ZMQ_POLLIN`) or writable
(`ZMQ_POLLOUT`).
"""
PollItem(socket::Socket; readable=true, writable=false) = PollItem(socket, readable, writable)

"""
This object represents an event on a socket. It's returned by
[`wait(::Poller)`](@ref).

The fields are:
- `socket::Socket`
- `readable::Bool`
- `writable::Bool`
"""
struct PollResult
    socket::Socket
    readable::Bool
    writable::Bool
end

# Internal per-socket watcher. Each watcher task waits on the socket's FDWatcher
# and notifies wait(::Poller) when the ZMQ_FD becomes readable. Watchers never
# touch the zmq socket itself because zmq sockets aren't threadsafe, only
# wait(::Poller) reads ZMQ_EVENTS.
Base.@kwdef mutable struct _Watcher
    const item::PollItem
    # Protected by the Poller's cond lock
    armed::Bool = false
    # The socket's PollFD that the watcher is waiting on, if any. Protected by
    # the Poller's cond lock.
    waiting_on::Union{PollFD, Nothing} = nothing
end

"""
A `Poller` can wait on multiple sockets simultaneously for them to be ready for
reading or writing.

# Examples
```julia
poller = Poller([sock1, sock2])
while true
    try
        result::PollResult = wait(poller; timeout=0.1)
        if ZMQ.recv(result.socket, String) == "exit"
            break
        end
    catch ex
        if !isa(ex, ZMQ.TimeoutError)
            rethrow()
        end
    end
end

close(poller)
```
"""
Base.@kwdef mutable struct Poller
    const watchers::Vector{_Watcher}
    const tasks::Vector{Task} = Task[]
    const cond::Threads.Condition = Threads.Condition()
    const interrupt_handler::Union{Nothing, Base.Callable} = nothing
    @atomic closed::Bool
    # What wait(::Poller) throws once the poller is closed, set by shutdown!().
    # Protected by cond.
    exception::Union{Exception, Nothing} = nothing
    # Index of the watcher to start checking from, so that one busy socket
    # can't starve the others. Protected by cond.
    next_start::Int = 1
end

function Base.show(io::IO, poller::Poller)
    sockets = join([repr(w.item.socket) for w in poller.watchers], ", ")
    close_str = @atomic(poller.closed) ? " (closed)" : ""
    print(io, Poller, "([$sockets])", close_str)
end

Base.isopen(poller::Poller) = !@atomic(poller.closed)

function _watcher_loop(poller::Poller, w::_Watcher)
    cond = poller.cond
    socket = w.item.socket

    while true
        try
            pollfd = @lock cond begin
                # Wait until wait(::Poller) arms us (or we're closed)
                while !w.armed && isopen(poller)
                    wait(cond)
                end

                if !isopen(poller)
                    return
                end

                # This must be done under the lock so that either shutdown!()
                # sees what we're waiting on and interrupts it, or we see that
                # the poller was closed.
                w.waiting_on = getfield(socket, :pollfd, :acquire)
            end

                if !isnothing(pollfd)
                    modifyfield!(socket, :nwaiting, +, 1, :sequentially_consistent)
                    try
                        wait(pollfd.fdwatcher)
                    catch ex
                        # The FDWatcher was closed, either by close(socket) or
                        # by interrupt_waiters(). Either way wait(::Poller)
                        # should check the socket.
                        if !(ex isa EOFError)
                            rethrow()
                        end
                    finally
                        modifyfield!(socket, :nwaiting, -, 1, :sequentially_consistent)
                    end
                end

                # Wake wait(::Poller) and disarm ourselves. Three paths lead/end here:
                #   - pollfd === nothing (socket was closed)
                #   - fdwatcher notified (socket is ready)
                #   - fdwatcher errored (socket or poller was closed)
                @lock cond begin
                    w.waiting_on = nothing
                    if !isopen(poller)
                        return
                    end

                w.armed = false
                notify(cond)
            end
        catch ex
            if ex isa InterruptException && !isnothing(poller.interrupt_handler)
                # Some environments (e.g. IJulia) may throw an
                # InterruptException to any task. If there's a handler we pass
                # the exception to it and keep running, and if the handler
                # itself throws we only log the error.
                try
                    poller.interrupt_handler(ex)
                catch handler_ex
                    @error "Poller interrupt_handler failed" exception=(handler_ex, catch_backtrace())
                end
            else
                # Close the poller so that wait(::Poller) throws. The message
                # doesn't show the socket because that would read its options
                # from this task. We don't let the task fail because
                # close(::Poller) waits on it and shouldn't throw.
                shutdown!(poller, StateError("Poller failed: $(sprint(showerror, ex))"))
                return
            end
        end
    end
end

# Close the poller and wake up all the watchers and the consumer. Every
# wait(::Poller) from now on throws `ex`, unless the poller was already closed.
# This doesn't wait for the watchers to exit so it's safe to call from a watcher.
function shutdown!(poller::Poller, ex::Exception)
    blocked = Tuple{Socket, PollFD}[]

    @lock poller.cond begin
        if !isopen(poller)
            return
        end

        @atomic poller.closed = true
        poller.exception = ex

        for w in poller.watchers
            if !isnothing(w.waiting_on)
                push!(blocked, (w.item.socket, w.waiting_on))
            end
        end

        # Wake the consumer and any parked watchers
        notify(poller.cond)
    end

    # Wake the watchers that are blocked on their sockets
    for (socket, pollfd) in blocked
        interrupt_waiters(socket, pollfd)
    end
end

"""
    Poller(items::Vector{PollItem}; interrupt_handler=nothing)

Create a [`Poller`](@ref) from [`PollItem`](@ref)'s. This offers the most
flexibility since you can specify which events to monitor for each socket. It
must be closed with `close(poller)` when finished with.

`interrupt_handler`, if given, is a function that will be called with the
`InterruptException` when one is thrown to one of the poller's internal tasks.
This is useful in environments like IJulia where an `InterruptException` may be
thrown to any task, and the poller will keep working afterwards. If no handler
is given then the poller is closed, like when an internal task fails.
"""
function Poller(items::Vector{PollItem}; interrupt_handler=nothing)
    if isempty(items)
        throw(ArgumentError("Cannot create a Poller with no items"))
    end

    watchers = [_Watcher(; item) for item in items]
    poller = Poller(; watchers, interrupt_handler, closed=false)

    for w in watchers
        push!(poller.tasks, Threads.@spawn _watcher_loop(poller, w))
    end

    return poller
end

"""
    Poller(sockets::Vector{Socket})

Create a [`Poller`](@ref) that monitors read events (`ZMQ_POLLIN`) for the given
sockets.
"""
Poller(sockets::Vector{Socket}; interrupt_handler=nothing) =
    Poller(map(PollItem, sockets); interrupt_handler)

"""
    Poller(f::Function, args)

Do-constructor that will call `f(poller)` and clean up the [`Poller`](@ref)
afterwards.
"""
function Poller(f::Function, args; interrupt_handler=nothing)
    p = Poller(args; interrupt_handler)
    try
        f(p)
    finally
        close(p)
    end
end

# Read ZMQ_EVENTS for a watcher's socket and return the (readable, writable)
# readiness masked to what the PollItem actually requested. Reading ZMQ_EVENTS
# also resets the edge-triggered ZMQ_FD, which is what lets the watchers block
# without spinning.
function _readiness(item::PollItem)
    events = Ref{Cint}()
    while lib.zmq_getsockopt(item.socket, lib.ZMQ_EVENTS, events, Ref(Csize_t(sizeof(Cint)))) != 0
        # EINTR means a signal interrupted the read, so we can try again
        if lib.zmq_errno() != Libc.EINTR
            throw(StateError("Failed to check a monitored socket: $(jl_zmq_error_str())"))
        end
    end

    readable = item.readable && (events[] & lib.ZMQ_POLLIN) != 0
    writable = item.writable && (events[] & lib.ZMQ_POLLOUT) != 0
    return readable, writable
end

"""
    wait(poller::Poller; timeout::Real=-1) -> PollResult

Wait for any socket monitored by `poller` to be ready (readable or writable, depending on the [`PollItem`](@ref)) and return a [`PollResult`](@ref).

Multiple ready sockets are returned in turn, to prevent busy sockets from starving
less-active sockets.

If `timeout > 0` then the call will throw a `TimeoutError` if no socket is ready within
`timeout` seconds . A `timeout == 0` immediately throws a `TimeoutError` if no sockets are
currently ready, and a negative `timeout` blocks until a socket is ready.

!!! danger
    It is not threadsafe to use any of the sockets being monitored while the
    function is executing. That includes waiting on another poller that
    monitors one of the same sockets.

# Throws
- [`TimeoutError`](@ref): if a non-negative `timeout` is given and no sockets are ready in
  time. The poller is still open.
- `StateError`: if the poller is closed or failed (an internal socket watcher failed, or a
  polled socket was closed). Every later call will rethrow the original exception. Because
  sockets are checked in turn, a closed socket will be noticed in <N calls, where N is the
  number of polled sockets.
"""
function Base.wait(poller::Poller; timeout::Real=-1)
    cond = poller.cond

    # The timer is created lazily
    timer = nothing

    @lock cond begin
        try
            while true
                if !isopen(poller)
                    throw(poller.exception)
                end

                # Check the socket statuses, starting the scan just after the
                # last socket we returned so that no socket is starved.
                n = length(poller.watchers)
                for offset in 0:n - 1
                    idx = mod1(poller.next_start + offset, n)
                    item = poller.watchers[idx].item
                    if !isopen(item.socket)
                        shutdown!(poller, StateError("A monitored socket was closed: $(item.socket)"))
                        throw(poller.exception)
                    end

                    readable, writable = try
                        _readiness(item)
                    catch ex
                        # The socket can't be polled anymore. Only a
                        # StateError closes the poller, an InterruptException
                        # thrown to this task just aborts this call.
                        if ex isa StateError
                            shutdown!(poller, ex)
                        end
                        rethrow()
                    end

                    if readable || writable
                        poller.next_start = mod1(idx + 1, n)
                        return PollResult(item.socket, readable, writable)
                    end
                end

                if timeout == 0
                    # No PollResults, so throw directly without using a timer
                    throw(TimeoutError("Poll operation timed out.", timeout))
                elseif timeout > 0
                    if isnothing(timer)
                        timer = Timer(timeout) do _
                            @lock cond notify(cond)
                        end
                    elseif !isopen(timer)
                        # A one-shot Timer closes itself when it fires, before
                        # running the callback, so if it's closed here then
                        # we've timed out. The callback notifies under the
                        # cond lock, which orders that close before this read.
                        throw(TimeoutError("Poll operation timed out.", timeout))
                    end
                end

                # If none are ready, arm the watchers and block until one of them
                # fires, or the timeout elapses, or the poller is closed.
                for w in poller.watchers
                    w.armed = true
                end
                notify(cond)
                wait(cond)
            end
        finally
            if !isnothing(timer)
                close(timer)
            end
        end
    end
end

"""
    close(poller::Poller)

Close a [`Poller`](@ref). It does not close the pollers sockets. This function
is threadsafe and can be called at any time. Waiting on closed poller's will result in a `StateError`.
"""
function Base.close(poller::Poller)
    shutdown!(poller, StateError("Poller is closed"))

    # Wait for the watcher tasks to exit. They're all either parked on the
    # condition or blocked on an FDWatcher that shutdown!() closed, so this
    # won't block for long. They also catch all exceptions so this won't throw.
    for t in poller.tasks
         # close(poller) could be called from a watcher task within the interrupt_handler
        if t !== current_task()
            wait(t)
        end
    end
end
