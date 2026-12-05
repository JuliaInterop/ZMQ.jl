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
    failure::Union{Nothing, Exception} = nothing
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

    try
        while true
            try
                # Wait until wait(::Poller) arms us (or we're closed)
                @lock cond begin
                    while !w.armed && isopen(poller)
                        wait(cond)
                    end

                    if !isopen(poller)
                        return
                    end
                end

                # Wait on the socket's FDWatcher
                try
                    wait(w.item.socket)
                catch ex
                    if ex isa EOFError
                        # The socket and its FDWatcher were closed
                        return
                    else
                        rethrow()
                    end
                end

                # Wake wait(::Poller) and disarm ourselves
                @lock cond begin
                    if !isopen(poller)
                        return
                    end

                    w.armed = false
                    notify(cond)
                end
            catch ex
                if ex isa InterruptException && !isnothing(poller.interrupt_handler)
                    # Some environments (e.g. IJulia) may throw an
                    # InterruptException to any task. If there's a handler we
                    # pass the exception to it and keep running, and if the
                    # handler itself throws we only log the error.
                    try
                        poller.interrupt_handler(ex)
                    catch handler_ex
                        @error "Poller interrupt_handler failed" exception=(handler_ex, catch_backtrace())
                    end
                else
                    # Save the exception for wait(::Poller) to throw. We don't
                    # let the task fail because close(::Poller) waits on it and
                    # shouldn't throw.
                    @lock cond w.failure = ex
                    return
                end
            end
        end
    finally
        @lock cond notify(cond)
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
is given then the next call to [`wait(::Poller)`](@ref) will close the poller
and throw the `InterruptException`.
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
function _readiness(w::_Watcher)
    events = w.item.socket.events
    readable = w.item.readable && (events & lib.ZMQ_POLLIN) != 0
    writable = w.item.writable && (events & lib.ZMQ_POLLOUT) != 0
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
- `ArgumentError`: if `poller` is closed.
- [`TimeoutError`](@ref): if a non-negative `timeout` is given and no sockets are ready in
  time.
- `ErrorException`: if the poller was closed while waiting.
- `StateError`: if a monitored socket was closed or errored.
- Any exception that caused one of the poller's internal watcher tasks to fail.
  This also closes the poller.
"""
function Base.wait(poller::Poller; timeout::Real=-1)
    cond = poller.cond

    # The timer is created lazily
    timer = nothing

    @lock cond begin
        if !isopen(poller)
            throw(ArgumentError("Poller is closed, cannot wait on it."))
        end

        try
            while true
                if !isopen(poller)
                    error("Poller was closed")
                end

                # If a watcher failed then mark the poller as closed and throw
                # its exception. The caller still needs to call close() to
                # clean up the other watchers.
                for w in poller.watchers
                    if !isnothing(w.failure)
                        @atomic poller.closed = true
                        notify(cond)
                        throw(w.failure)
                    end
                end

                # Check the socket statuses, starting the scan just after the
                # last socket we returned so that no socket is starved.
                n = length(poller.watchers)
                for offset in 0:n - 1
                    idx = mod1(poller.next_start + offset, n)
                    w = poller.watchers[idx]
                    if !isopen(w.item.socket)
                        throw(StateError("A monitored socket was closed: $(w.item.socket)"))
                    end

                    readable, writable = _readiness(w)

                    if readable || writable
                        poller.next_start = mod1(idx + 1, n)
                        return PollResult(w.item.socket, readable, writable)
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
is threadsafe and can be called at any time.
"""
function Base.close(poller::Poller)
    # We don't return early if the poller is already closed because
    # wait(::Poller) marks it as closed when a watcher fails, and we still need
    # to clean up the other watchers. It's safe to run this more than once.
    @lock poller.cond begin
        @atomic poller.closed = true
        # Wake wait(::Poller) and any watchers waiting to be armed
        notify(poller.cond)
    end

    # Wake any watchers blocked in wait(socket) so they exit. A single notify
    # can be missed if another task waiting on the same FDWatcher (e.g. one in
    # recv()) clears the event before the watcher gets to wait(socket), so we
    # retry a few times. Normally the watchers exit almost immediately, so
    # before each sleep we yield for a short while to give them a chance to
    # run, which avoids paying for the (~1ms minimum) sleep in the common case.
    all_done() = all(istaskdone, poller.tasks)
    for _ in 1:10
        for (w, t) in zip(poller.watchers, poller.tasks)
            if istaskdone(t)
                continue
            end

            try
                notify(w.item.socket)
            catch ex
                if !(ex isa ArgumentError)
                    rethrow()
                end

                # The socket was closed concurrently, its FDWatcher closing
                # will wake the watcher instead.
            end
        end

        spin_start = time_ns()
        while !all_done() && time_ns() - spin_start < 100_000
            yield()
        end

        if all_done()
            break
        end

        sleep(0.001)
    end

    timed_out_sockets = Socket[w.item.socket for (w, t) in zip(poller.watchers, poller.tasks)
                               if !istaskdone(t)]
    if !isempty(timed_out_sockets)
        @warn "Timed out waiting for the watchers of these sockets to exit" timed_out_sockets
    end

    # Wait for the watcher tasks to exit, except for any that timed out since
    # waiting on those could hang. They'll exit by themselves on their next
    # FDWatcher event (or when their socket is closed) since the poller is
    # marked as closed.
    for (w, t) in zip(poller.watchers, poller.tasks)
        if w.item.socket in timed_out_sockets
            continue
        end

        wait(t)
    end
end
