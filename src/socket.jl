# F_DUPFD_CLOEXEC is the fcntl() command from <fcntl.h> that dup()'s a fd with the
# close-on-exec flag set, so that child processes don't inherit the fd.
@static if Sys.islinux()
    # https://sources.debian.org/src/glibc/2.43-8/sysdeps/unix/sysv/linux/bits/fcntl-linux.h?hl=214#L214
    const F_DUPFD_CLOEXEC = Cint(1030)
elseif Sys.isapple()
    # https://github.com/apple-oss-distributions/xnu/blob/f6217f891ac0bb64f3d375211650a4c1ff8ca1ea/bsd/sys/fcntl.h#L397
    const F_DUPFD_CLOEXEC = Cint(67)
elseif Sys.isfreebsd()
    # https://github.com/freebsd/freebsd-src/blob/694f3ac6112c4d8f67cbfe59621360b77046e336/sys/sys/fcntl.h#L297
    const F_DUPFD_CLOEXEC = Cint(17)
end

mutable struct PollFD{T}
    const fd::T
    # The FDWatcher only watches for UV_READABLE, even for a socket that is polled for
    # writable. libzmq signals every change in the socket's events (ZMQ_POLLIN or ZMQ_POLLOUT)
    # by making the ZMQ_FD readable (i.e. ZMQ_EVENTS can be read to see if the socket is readable or writable).
    const fdwatcher::FDWatcher
end

# method used on Windows where `fd::WindowsRawSocket`
PollFD(fd) = PollFD(fd, FDWatcher(fd, FDEvent(UV_READABLE)))

# On unix (`fd(socket)::RawFD`) FileWatching shares one libuv poll handle between all
# FDWatcher's of the same fd number, because libuv allows only one poll handle per fd. On
# Windows (`fd(socket)::WindowsRawSocket`) each FDWatcher has its own poll handle.
#
# Closing an FDWatcher wakes the tasks that are blocked on it with an EOFError. But if
# another FDWatcher shares its poll handle, a task that is about to block can miss this and
# block until the next event. So for unix each PollFD watches a private dup() of the ZMQ_FD
# so that the FDWatcher isn't sharing a libuv poll handle, which guarantees that blocked
# tasks are woken when the FDWatcher is closed.
function PollFD(fd::RawFD)
    newfd = @ccall fcntl(fd::RawFD, F_DUPFD_CLOEXEC::Cint; 0::Cint)::RawFD
    systemerror("fcntl", newfd == RawFD(-1))

    try
        return PollFD(newfd, FDWatcher(newfd, FDEvent(UV_READABLE)))
    catch
        @ccall close(newfd::RawFD)::Cint
        rethrow()
    end
end

Base.close(pollfd::PollFD) = close(pollfd.fdwatcher)

function Base.close(pollfd::PollFD{RawFD})
    # The FDWatcher must be closed before the fd, see the FDWatcher docstring
    close(pollfd.fdwatcher)
    systemerror("close", @ccall(close(pollfd.fd::RawFD)::Cint) == -1)
end

"""
A ZMQ socket.
"""
mutable struct Socket
    data::Ptr{Cvoid}
    context::Context
    # This may be swapped out by interrupt_waiters(), and it's set to nothing
    # when the socket is closed.
    @atomic pollfd::Union{PollFD, Nothing}
    @atomic nwaiting::Int

    @doc """
        Socket(ctx::Context, typ::Integer)

    Create a socket in a given context.
    """
    function Socket(ctx::Context, typ::Integer)
        p = lib.zmq_socket(ctx, typ)
        if p == C_NULL
            throw(StateError(jl_zmq_error_str()))
        end
        socket = new(p, ctx, nothing, 0)
        try
            setfield!(socket, :pollfd, PollFD(fd(socket)), :release)
        catch
            # The context isn't tracking the socket yet, and closing the
            # context would block until it's closed
            close(socket)
            rethrow()
        end
        finalizer(close, socket)
        push!(getfield(ctx, :sockets), WeakRef(socket))
        return socket
    end

    @doc """
        Socket(typ::Integer)

    Create a socket of a certain type.
    """
    Socket(typ::Integer) = Socket(context(), typ)
end

"""
    Socket(f::Function, args...)

Do-block constructor.
"""
function Socket(f::Function, args...)
    socket = Socket(args...)
    try
        f(socket)
    finally
        close(socket)
    end
end

const _socket_type_names = Dict(
    lib.ZMQ_PAIR => "PAIR",
    lib.ZMQ_PUB => "PUB",
    lib.ZMQ_SUB => "SUB",
    lib.ZMQ_REQ => "REQ",
    lib.ZMQ_REP => "REP",
    lib.ZMQ_DEALER => "DEALER",
    lib.ZMQ_ROUTER => "ROUTER",
    lib.ZMQ_PULL => "PULL",
    lib.ZMQ_PUSH => "PUSH",
    lib.ZMQ_XPUB => "XPUB",
    lib.ZMQ_XSUB => "XSUB"
)

function Base.show(io::IO, socket::Socket)
    if isopen(socket)
        type_name, last_endpoint = try
            _socket_type_names[socket.type], socket.last_endpoint
        catch ex
            if !(ex isa StateError)
                rethrow()
            end

            print(io, Socket, "() (unknown state)")
            return
        end

        last_endpoint = last_endpoint == "\0" ? "" : ", $(last_endpoint[1:end-1])"
        print(io, Socket, "($(type_name)$(last_endpoint))")
    else
        print(io, Socket, "() (closed)")
    end
end

Base.unsafe_convert(::Type{Ptr{Cvoid}}, s::Socket) = getfield(s, :data)

"""
    Base.isopen(socket::Socket)
"""
Base.isopen(socket::Socket) = getfield(socket, :data) != C_NULL

"""
    Base.close(socket::Socket)
"""
function Base.close(socket::Socket)
    if isopen(socket)
        pollfd = swapfield!(socket, :pollfd, nothing, :acquire_release)
        local rc
        try
            if !isnothing(pollfd)
                close(pollfd)
            end
        finally
            rc = lib.zmq_close(socket)
            setfield!(socket, :data, C_NULL)
        end
        if rc != 0
            throw(StateError(jl_zmq_error_str()))
        end
    end
end

# Raw FD access
@static if Sys.iswindows()
    Base.fd(socket::Socket) = Libc.WindowsRawSocket(convert(Ptr{Cvoid}, socket.fd))
else
    Base.fd(socket::Socket) = RawFD(socket.fd)
end

function Base.wait(socket::Socket)
    modifyfield!(socket, :nwaiting, +, 1, :sequentially_consistent)
    try
        while true
            pollfd = getfield(socket, :pollfd, :acquire)
            if isnothing(pollfd)
                throw(EOFError())
            end

            try
                return wait(pollfd.fdwatcher)
            catch ex
                # If the watcher was swapped out by interrupt_waiters() then
                # wait on the new one. If the socket was closed then the next
                # iteration will throw.
                if ex isa EOFError && getfield(socket, :pollfd, :acquire) !== pollfd
                    continue
                end

                rethrow()
            end
        end
    finally
        modifyfield!(socket, :nwaiting, -, 1, :sequentially_consistent)
    end
end

# If `socket.pollfd == expected`, swap in a new PollFD and `close(expected)` to wake up
# every task waiting on the `expected` PollFD.
function interrupt_waiters(socket::Socket, expected::PollFD)
    new_pollfd = try
        PollFD(expected.fd)
    catch
        # If expected.fd is invalid then the socket was closed concurrently,
        # which will have woken up the waiters already.
        if getfield(socket, :pollfd, :acquire) !== expected
            return
        end

        rethrow()
    end

    # If this fails then the socket was closed concurrently or someone else
    # swapped out `expected` first, and they're responsible for closing it.
    if replacefield!(socket, :pollfd, expected, new_pollfd, :acquire_release, :acquire).success
        # This is what wakes/interrupts the waiters
        close(expected)
    else
        close(new_pollfd)
    end

    return nothing
end

# Check whether any tasks are blocked waiting on the socket. The answer may be
# out of date by the time it's used, so only use it as a hint.
has_waiters(socket::Socket) = getfield(socket, :nwaiting, :sequentially_consistent) > 0

function Base.notify(socket::Socket, val::Integer=UV_READABLE)
    pollfd = getfield(socket, :pollfd, :acquire)
    while !isnothing(pollfd)
        # uv_pollcb() may call into libuv (uv_poll_stop()), which isn't
        # threadsafe, so we need to hold the iolock like libuv's own callbacks do.
        Base.iolock_begin()
        try
            # Closing the FDWatcher sets its handle to C_NULL while holding the
            # iolock, so the handle must be checked under the lock too, because
            # passing a null handle to uv_pollcb() segfaults.
            handle = pollfd.fdwatcher.watcher.handle
            if handle != C_NULL
                @preserve pollfd uv_pollcb(handle, Int32(0), Int32(val))
                return
            end
        finally
            Base.iolock_end()
        end

        # The PollFD was closed after we loaded it, by close(socket) or by
        # interrupt_waiters(). In the second case its waiters are moving to the
        # socket's new PollFD, so notify that one instead.
        pollfd = getfield(socket, :pollfd, :acquire)
    end

    throw(ArgumentError("Socket is closed, cannot notify it"))
end

"""
    Sockets.bind(socket::Socket, endpoint::AbstractString)

Bind the socket to an endpoint. Note that the endpoint must be formatted as
described
[here](http://api.zeromq.org/4-3:zmq-bind). e.g. `tcp://127.0.0.1:42000`.
"""
function Sockets.bind(socket::Socket, endpoint::AbstractString)
    rc = lib.zmq_bind(socket, endpoint)
    if rc != 0
        throw(StateError(jl_zmq_error_str()))
    end
end

"""
    Sockets.connect(socket::Socket, endpoint::AbstractString)

Connect the socket to an endpoint.
"""
function Sockets.connect(socket::Socket, endpoint::AbstractString)
    rc = lib.zmq_connect(socket, endpoint)
    if rc != 0
        throw(StateError(jl_zmq_error_str()))
    end
end
