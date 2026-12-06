import Aqua
using ZMQ, Test

@info("Testing with ZMQ version $(ZMQ.lib_version())")

@testset "ZMQ contexts" begin
    ctx=Context()
    @test ctx isa Context
    @test propertynames(ctx) isa Tuple

    @test_logs (:warn, r"set(.+) is deprecated") ZMQ.set(ctx, ZMQ.IO_THREADS, 3)
    @test (@test_logs (:warn, r"get(.+) is deprecated") get(ctx, ZMQ.IO_THREADS)) == 3

    @test (ctx.io_threads = 2) == 2
    @test ctx.io_threads == 2
    ZMQ.close(ctx)

    @test_throws StateError ctx.io_threads = 1
    @test_throws StateError ctx.io_threads

    #try to create socket with expired context
    @test_throws StateError Socket(ctx, PUB)

    # Smoke tests for Base.show()
    ctx = Context()
    @test repr(ctx) == "Context(WeakRef[])"
    close(ctx)
    @test repr(ctx) == "Context() (closed)"
end

# This test is in its own function to keep it simple and try to trick Julia into
# thinking it can safely GC the Context.
function context_gc_test()
    ctx = Context()
    s = Socket(ctx, PUB)

    # Force garbage collection to attempt to delete ctx
    GC.gc()

    # But it shouldn't be garbage collected since the socket should have a
    # reference to it, so the socket should still be open.
    @test isopen(s)
end

@testset "ZMQ sockets" begin
    context_gc_test()

    s=Socket(PUB)
    @test s isa Socket
    ZMQ.close(s)

    # Notifying a closed socket will cause a segfault
    @test_throws ArgumentError notify(s)

    s1=Socket(REP)
    s1.sndhwm = 1000
    s1.linger = 1
    s1.routing_id = "abcd"

    @test s1.routing_id == "abcd"
    @test s1.sndhwm === 1000
    @test s1.linger === 1
    @test s1.rcvmore === false

    s2=Socket(REQ)
    @test s1.type == REP
    @test s2.type == REQ

    ZMQ.bind(s1, "tcp://*:5555")
    ZMQ.connect(s2, "tcp://localhost:5555")

    msg = Message("test request")

    # Smoke tests
    @test Base.elsize(msg) == 1
    @test Base.strides(msg) == (1,)

    # Test similar() and copy() fixes in https://github.com/JuliaInterop/ZMQ.jl/pull/165
    @test similar(msg, UInt8, 12) isa Vector{UInt8}
    @test copy(msg) == codeunits("test request")

    ZMQ.send(s2, Message("test request"))
    @test unsafe_string(ZMQ.recv(s1)) == "test request"
    ZMQ.send(s1, Message("test response"))
    @test unsafe_string(ZMQ.recv(s2)) == "test response"

    ZMQ.send(s2, "test request 2")
    @test ZMQ.recv(s1, String) == "test request 2"
    ZMQ.send(s1, Vector(codeunits("test response 2")))
    @test String(ZMQ.recv(s2, Vector{UInt8})) == "test response 2"
    ZMQ.send(s2, 3.14159)
    @test ZMQ.recv(s1, Float64) === 3.14159
    ZMQ.send(s1, [314159, 12345])
    @test ZMQ.recv(s2, Vector{Int}) == [314159, 12345]

    # Test task-blocking behavior
    global msg_sent = false
    t = @async begin
        global msg_sent
        sleep(0.5)
        msg_sent = true
        ZMQ.send(s2, Message("test request"))
        @test (unsafe_string(ZMQ.recv(s2)) == "test response")
    end

    # This will hang forver if ZMQ blocks the entire process since
    # we'll never switch to the other task
    @test unsafe_string(ZMQ.recv(s1)) == "test request"
    @test msg_sent == true
    ZMQ.send(s1, Message("test response"))
    wait(t)

    # Test _Message task-blocking behavior, similar to above
    c = Base.Condition()
    msg_sent = false
    @async begin
        global msg_sent
        sleep(0.5)
        msg_sent = true
        ZMQ.send(s2, "another test request")
        @test ZMQ.recv(s2, String) == "another test response"
        notify(c)
    end
    @test ZMQ.recv(s1, String) == "another test request"
    @test msg_sent == true
    ZMQ.send(s1, "another test response")
    wait(c)

    @testset "Receive timeouts" begin
        # Set s1's receive timeout to 0.5s, and check that it throws when there are
        # no incoming messages.
        s1.rcvtimeo = 500
        recv_timeout_elapsed = @elapsed @test_throws ZMQ.TimeoutError ZMQ.recv(s1)
        @test recv_timeout_elapsed >= s1.rcvtimeo / 1000

        # Test that the receive timeout functionality yields and doesn't block
        msg_sent = false
        # Set the receive timeout to something large
        s1.rcvtimeo = 10_000
        t = @async begin
            global msg_sent
            sleep(0.5)
            msg_sent = true
            ZMQ.send(s2, "foo request")
            @test ZMQ.recv(s2, String) == "bar response"
        end

        @test ZMQ.recv(s1, String) == "foo request"
        @test msg_sent == true
        ZMQ.send(s1, "bar response")
        wait(t)
        # Reset the timeout for the rest of the tests
        s1.rcvtimeo = -1
    end

    ZMQ.send(s2, Message("another test request"))
    msg = ZMQ.recv(s1)
    o = IOBuffer(msg)
    @test String(take!(o)) == "another test request"
    ZMQ.send(s1) do io
        print(io, "buffer ")
        print(io, "this")
    end
    @test String(take!(ZMQ.recv(s2, IOBuffer))) == "buffer this"

    @testset "Message AbstractVector interface" begin
        m = Message("1")
        @test m[1]==0x31
        @test (m[1]=0x32) === 0x32
        @test unsafe_string(m)=="2"
        finalize(m)
    end

    # Test multipart messages
    data = ["foo", "bar", "baz"]
    ZMQ.send_multipart(s2, data)

    # Test receiving Message's
    msgs = ZMQ.recv_multipart(s1)
    @test msgs isa Vector{Message}
    @test String.(msgs) == data

    # Test receiving a specific type
    data = Int[1, 2, 3]
    ZMQ.send_multipart(s1, data)
    msgs = ZMQ.recv_multipart(s2, Int)
    @test msgs isa Vector{Int}
    @test msgs == data

    # ZMQ.close(s1); ZMQ.close(s2) # should happen when context is closed
    ZMQ.close(ZMQ._context) # immediately close global context rather than waiting for exit
    @test !isopen(s1)
    @test !isopen(s2)

    # Smoke tests for Base.show() in different Socket situations
    s1 = Socket(REP)
    @test repr(s1) == "Socket(REP)"
    ZMQ.bind(s1, "tcp://127.0.0.1:5555")
    @test repr(s1) == "Socket(REP, tcp://127.0.0.1:5555)"
    close(s1)
    @test repr(s1) == "Socket() (closed)"
end

@testset "Message" begin
    # Test all the send constructors
    s1 = Socket(PUB)
    s2 = Socket(SUB)
    ZMQ.subscribe(s2, "")
    ZMQ.bind(s1, "tcp://*:5555")
    ZMQ.connect(s2, "tcp://localhost:5555")

    # Sleep for a bit to prevent the 'slow joiner' problem
    sleep(0.5)

    # Message(::Int) - construct from buffer size
    data = rand(UInt8, 10)
    m1 = Message(length(data))
    # Note that we don't use copy!() for compatibility with Julia 1.3
    for i in eachindex(data)
        m1[i] = data[i]
    end
    ZMQ.send(s1, m1)
    @test ZMQ.recv(s2) == data

    # Message(::Any, ::Ptr, ::Int) - construct from pointer to existing data
    buffer = rand(UInt8, 10)
    m2 = Message(buffer, pointer(buffer), length(buffer))
    ZMQ.send(s1, m2)
    @test ZMQ.recv(s2) == buffer

    # Message(::String)
    str_msg = "foobar"
    m3 = Message(str_msg)
    ZMQ.send(s1, m3)
    @test String(ZMQ.recv(s2)) == str_msg

    # Message(::SubString)
    m4 = Message(SubString(str_msg, 1:3))
    ZMQ.send(s1, m4)
    @test String(ZMQ.recv(s2)) == str_msg[1:3]

    # Message(::DenseVector) - construct from array
    buffer2 = rand(UInt8, 10)
    m5 = Message(buffer2)
    ZMQ.send(s1, m5)
    @test ZMQ.recv(s2) == buffer2

    # Message(::IOBuffer)
    buffer3 = rand(UInt8, 10)
    iobuf = IOBuffer(buffer3)
    m6 = Message(iobuf)
    ZMQ.send(s1, m6)
    @test ZMQ.recv(s2) == buffer3

    close(iobuf)
    @test_throws ErrorException Message(iobuf)

    close(s1)
    close(s2)

    # Test indexing
    m = Message(10)
    @test_throws BoundsError m[0]
    @test_throws BoundsError m[11]
    @test_throws BoundsError m[0] = 1
    @test_throws BoundsError m[11] = 1

    @test propertynames(m) isa Tuple
    @test_logs (:warn, r"set(.+) is deprecated") (@test_throws StateError ZMQ.set(m, ZMQ.MORE, 1))
    @test (@test_logs (:warn, r"get(.+) is deprecated") get(m, ZMQ.MORE)) == 0
    @test_throws ErrorException m.foo
    @test_throws ErrorException m.more = 1

    # Smoke tests
    @test !Bool(m.more)
    @test_throws ErrorException m.more = true
    @test ZMQ.isfreed(m)
    @test_logs (:warn, r"convert(.+) is deprecated") convert(IOStream, m)
end

@testset "Freeing zero-copy messages" begin
    s1 = Socket(REP)
    s2 = Socket(REQ)
    ZMQ.bind(s1, "tcp://127.0.0.1:*")
    ZMQ.connect(s2, s1.last_endpoint[1:end - 1])

    m = Message("foobar")
    @test !ZMQ.isfreed(m)
    ZMQ.send(s2, m)
    @test ZMQ.recv(s1, String) == "foobar"
    @test timedwait(() -> ZMQ.isfreed(m), 10) === :ok

    close(s1)
    close(s2)
end

@testset "ZMQ resource management" begin
    local leaked_req_socket, leaked_rep_socket
    ZMQ.Socket(ZMQ.REQ) do req_socket
        leaked_req_socket = req_socket

        ZMQ.Socket(ZMQ.REP) do rep_socket
            leaked_rep_socket = rep_socket

            ZMQ.bind(rep_socket, "inproc://tester")
            ZMQ.connect(req_socket, "inproc://tester")

            ZMQ.send(req_socket, "Mr. Watson, come here, I want to see you.")
            @test unsafe_string(ZMQ.recv(rep_socket)) == "Mr. Watson, come here, I want to see you."
            ZMQ.send(rep_socket, "Coming, Mr. Bell.")
            @test unsafe_string(ZMQ.recv(req_socket)) == "Coming, Mr. Bell."
        end

        @test !ZMQ.isopen(leaked_rep_socket)
    end
    @test !ZMQ.isopen(leaked_req_socket)

    local leaked_ctx
    ZMQ.Context() do ctx
        leaked_ctx = ctx

        @test isopen(ctx)
    end
    @test !isopen(leaked_ctx)
end

@testset "Poller" begin
    pub1 = ZMQ.Socket(ZMQ.PUB)
    pub2 = ZMQ.Socket(ZMQ.PUB)
    ZMQ.bind(pub1, "inproc://pub1")
    ZMQ.bind(pub2, "inproc://pub2")

    sub1 = ZMQ.Socket(ZMQ.SUB)
    sub2 = ZMQ.Socket(ZMQ.SUB)
    ZMQ.subscribe(sub1, "")
    ZMQ.subscribe(sub2, "")
    ZMQ.connect(sub1, "inproc://pub1")
    ZMQ.connect(sub2, "inproc://pub2")

    # Sleep for a bit to prevent the 'slow joiner' problem
    sleep(0.5)

    # Test that opening and closing a poller works
    poller = ZMQ.Poller([sub1, sub2])
    close(poller)
    @test length(poller.tasks) == 2
    # close() doesn't wait for the watchers, but they should exit on their own
    @test timedwait(() -> all(istaskdone, poller.tasks), 5) == :ok

    # Test that closing is idempotent
    poller = ZMQ.Poller([sub1, sub2])
    close(poller)
    close(poller)

    # Waiting on a closed poller should throw
    @test_throws StateError wait(poller)

    # Smoke test
    ZMQ.Poller([sub1, sub2]) do poller
        ZMQ.send(pub1, "foo")
        @test wait(poller) == ZMQ.PollResult(sub1, true, false)
        @test ZMQ.recv(sub1, String) == "foo"

        ZMQ.send(pub2, "bar")
        @test wait(poller) == ZMQ.PollResult(sub2, true, false)
        @test ZMQ.recv(sub2, String) == "bar"
    end

    # If a watcher fails then wait() should throw a StateError and close the
    # poller, but close() should not throw.
    ZMQ.Poller([sub1, sub2]) do poller
        # Let the watchers park in their wait(), then make one of them fail
        sleep(0.1)
        schedule(poller.tasks[1], ErrorException("injected watcher failure"); error=true)
        @test_throws StateError wait(poller)
        @test !isopen(poller)
    end

    # Without an interrupt_handler, an InterruptException thrown to a watcher
    # while no wait() is running should be dropped, and the poller should keep
    # working.
    ZMQ.Poller([sub1, sub2]) do poller
        # Let the watchers park in their wait(), then interrupt one of them
        sleep(0.1)
        schedule(poller.tasks[1], InterruptException(); error=true)
        @test timedwait(() -> @atomic(poller.interrupted), 5) == :ok

        @test_throws ZMQ.TimeoutError wait(poller; timeout=0)
        @test isopen(poller)
        @test !istaskdone(poller.tasks[1])

        ZMQ.send(pub1, "foo")
        @test wait(poller) == ZMQ.PollResult(sub1, true, false)
        @test ZMQ.recv(sub1, String) == "foo"
    end

    # An InterruptException thrown to a watcher that's blocked on its socket
    # should interrupt the running wait(), and the poller should keep working.
    ZMQ.Poller([sub1, sub2]) do poller
        t = Threads.@spawn try wait(poller) catch ex; ex end
        watcher = getfield(sub1, :pollfd).fdwatcher.watcher
        @test timedwait(() -> !isempty(watcher.notify.waitq), 5) == :ok
        @lock watcher.notify notify(watcher.notify, InterruptException(); error=true)

        @test fetch(t) isa InterruptException
        @test isopen(poller)
        @test !istaskdone(poller.tasks[1])

        ZMQ.send(pub1, "foo")
        @test wait(poller; timeout=5) == ZMQ.PollResult(sub1, true, false)
        @test ZMQ.recv(sub1, String) == "foo"
    end
    # close() doesn't wait for the watcher to stop waiting on the socket
    @test timedwait(() -> getfield(sub1, :nwaiting) == 0, 5) == :ok

    # If a watcher is interrupted while it can't take the lock, wait() should
    # still throw the interrupt, even if it then finds a ready socket. Here the
    # test holds the lock, in place of a wait() that's checking the sockets.
    ZMQ.Poller([sub1, sub2]) do poller
        t = Threads.@spawn try wait(poller) catch ex; ex end
        watcher1 = getfield(sub1, :pollfd).fdwatcher.watcher
        watcher2 = getfield(sub2, :pollfd).fdwatcher.watcher
        # Both watchers only block on their sockets after wait() has armed
        # them and blocked in wait(cond), and nothing else wakes it until the
        # lock is released below.
        @test timedwait(() -> !isempty(watcher1.notify.waitq) && !isempty(watcher2.notify.waitq), 5) == :ok

        lock(poller.cond)
        try
            @lock watcher2.notify notify(watcher2.notify, InterruptException(); error=true)
            @test timedwait(() -> @atomic(poller.interrupted), 5) == :ok

            # Make sub1 ready. Its watcher wakes up, then blocks on the lock.
            ZMQ.send(pub1, "foo")
            @test timedwait(() -> isempty(watcher1.notify.waitq), 5) == :ok
        finally
            unlock(poller.cond)
        end

        @test fetch(t) isa InterruptException
        @test isopen(poller)

        # sub1 is still ready
        @test wait(poller; timeout=5) == ZMQ.PollResult(sub1, true, false)
        @test ZMQ.recv(sub1, String) == "foo"
    end

    # An InterruptException thrown to a watcher task shouldn't kill it, the
    # registered handler should be called and the poller should keep working.
    let interrupts = Channel{InterruptException}(1)
        poller = ZMQ.Poller([sub1, sub2]; interrupt_handler=ex -> put!(interrupts, ex))
        try
            # Let the watchers park in their wait(), then interrupt one of them
            sleep(0.1)
            schedule(poller.tasks[1], InterruptException(); error=true)

            # The handler should be called and the watcher should survive
            @test take!(interrupts) isa InterruptException
            @test !istaskdone(poller.tasks[1])

            # The poller should still deliver events
            ZMQ.send(pub1, "foo")
            @test wait(poller) == ZMQ.PollResult(sub1, true, false)
            @test ZMQ.recv(sub1, String) == "foo"
        finally
            close(poller)
        end
    end

    # A failing interrupt_handler shouldn't kill the watcher either
    let called = Channel{Bool}(1)
        handler = ex -> (put!(called, true); error("handler failure"))
        # Construct the Poller inside @test_logs so the watcher tasks inherit
        # the test logger and their @error is captured.
        @test_logs (:error, "Poller interrupt_handler failed") match_mode=:any begin
            poller = ZMQ.Poller([sub1, sub2]; interrupt_handler=handler)
            try
                sleep(0.1)
                schedule(poller.tasks[1], InterruptException(); error=true)

                @test take!(called)
                @test !istaskdone(poller.tasks[1])

                ZMQ.send(pub1, "foo")
                @test wait(poller) == ZMQ.PollResult(sub1, true, false)
                @test ZMQ.recv(sub1, String) == "foo"
            finally
                close(poller)
            end
            # The watcher logs after the handler fails, and close() doesn't
            # wait for it, so wait for it to exit before checking the logs.
            @test timedwait(() -> all(istaskdone, poller.tasks), 5) == :ok
        end
    end

    # Closing a monitored socket should close the poller when wait() reaches it
    # in the scan, so a ready socket before it is still returned first. Then
    # wait() should throw a StateError, and every later call the same one.
    ZMQ.Poller([sub2, sub1]) do poller
        ZMQ.send(pub2, "foo")
        close(sub1)
        @test wait(poller) == ZMQ.PollResult(sub2, true, false)
        ex = (@test_throws StateError wait(poller)).value
        @test !isopen(poller)
        @test (@test_throws StateError wait(poller)).value === ex
    end
    @test ZMQ.recv(sub2, String) == "foo"

    # Closing a socket should wake a blocked wait(), which then throws
    let sub3 = ZMQ.Socket(ZMQ.SUB)
        ZMQ.Poller([sub2, sub3]) do poller
            t = Threads.@spawn try wait(poller) catch ex; ex end
            # Wait until wait() has armed sub3's watcher and it's blocked
            watcher = getfield(sub3, :pollfd).fdwatcher.watcher
            @test timedwait(() -> !isempty(watcher.notify.waitq), 5) == :ok
            close(sub3)
            ex = fetch(t)
            @test ex isa StateError
            @test !isopen(poller)
            @test (@test_throws StateError wait(poller)).value === ex
        end
    end

    # It shouldn't be possible to create a poller with closed sockets
    @test_throws ArgumentError ZMQ.Poller([sub1])

    # It shouldn't be possible to create a poller with no items
    @test_throws ArgumentError ZMQ.Poller(ZMQ.PollItem[])

    # Test timeouts
    ZMQ.Poller([sub2]) do poller
        # Sanity test
        ZMQ.send(pub2, "foo")
        @test wait(poller; timeout=0.1) == ZMQ.PollResult(sub2, true, false)
        @test ZMQ.recv(sub2, String) == "foo"

        # Test timeouts work
        e = @elapsed @test_throws ZMQ.TimeoutError wait(poller; timeout=0.1)
        @test e >= 0.1
    end

    # Test closing the poller from different tasks. Repeat 10 times to try to
    # trigger any race conditions.
    for _ in 1:10
        ZMQ.Poller([sub2]) do poller
            t = Threads.@spawn try wait(poller) catch ex; ex end

            if rand() > 0.5
                sleep(0.001)
            end
            close(poller)

            # Whether close() runs before or during the wait(), it should
            # throw a StateError.
            @test fetch(t) isa StateError
        end
    end

    poller = ZMQ.Poller([sub2])
    @test repr(poller) == "ZMQ.Poller([Socket(SUB, inproc://pub2)])"
    close(poller)
    @test repr(poller) == "ZMQ.Poller([Socket(SUB, inproc://pub2)]) (closed)"

    # PollItem's must poll for something
    @test_throws ArgumentError ZMQ.PollItem(sub2; readable=false)

    close(sub1)
    close(sub2)
    close(pub1)
    close(pub2)

    # PUSH/PULL pairs don't suffer from the slow joiner problem
    pushes = [ZMQ.Socket(ZMQ.PUSH) for _ in 1:2]
    pulls = [ZMQ.Socket(ZMQ.PULL) for _ in 1:2]
    for (i, (push, pull)) in enumerate(zip(pushes, pulls))
        ZMQ.bind(pull, "inproc://poller-pull$(i)")
        ZMQ.connect(push, "inproc://poller-pull$(i)")
    end
    push1, push2 = pushes
    pull1, pull2 = pulls

    # A timeout of 0 should check the sockets without blocking
    ZMQ.Poller([pull1]) do poller
        @test_throws ZMQ.TimeoutError wait(poller; timeout=0)
        # It shouldn't have armed the watcher
        @test !(@lock poller.cond poller.watchers[1].armed)

        ZMQ.send(push1, "foo")
        @test wait(poller; timeout=0) == ZMQ.PollResult(pull1, true, false)
        @test ZMQ.recv(pull1, String) == "foo"
    end

    # Sockets that are ready should be returned in turn. Nothing is received
    # between the waits, so without round-robin every call would return pull1.
    ZMQ.Poller([pull1, pull2]) do poller
        for _ in 1:2
            ZMQ.send(push1, "foo")
            ZMQ.send(push2, "bar")
        end

        results = [wait(poller).socket for _ in 1:4]
        @test results == [pull1, pull2, pull1, pull2]

        for _ in 1:2
            @test ZMQ.recv(pull1, String) == "foo"
            @test ZMQ.recv(pull2, String) == "bar"
        end
    end

    # A blocked wait() should wake when a socket polled for writable becomes
    # writable, even though the watcher only waits for the ZMQ_FD to be
    # readable. A PUSH socket can't send until a peer connects.
    let push = ZMQ.Socket(ZMQ.PUSH), pull = ZMQ.Socket(ZMQ.PULL)
        ZMQ.bind(push, "inproc://poller-writable")
        ZMQ.Poller([ZMQ.PollItem(push; readable=false, writable=true)]) do poller
            @test_throws ZMQ.TimeoutError wait(poller; timeout=0)

            t = Threads.@spawn try wait(poller; timeout=5) catch ex; ex end
            # Wait until wait() has armed the watcher and it's blocked
            watcher = getfield(push, :pollfd).fdwatcher.watcher
            @test timedwait(() -> !isempty(watcher.notify.waitq), 5) == :ok
            ZMQ.connect(pull, "inproc://poller-writable")
            @test fetch(t) == ZMQ.PollResult(push, false, true)
        end
        close(push)
        close(pull)
    end

    # Closing a poller should wake its watcher even if another task is waiting
    # on the same socket, and that task should keep waiting.
    poller = ZMQ.Poller([pull1])
    # Arm the watcher so that it blocks on the socket
    @test_throws ZMQ.TimeoutError wait(poller; timeout=0.05)
    recv_task = Threads.@spawn ZMQ.recv(pull1, String)
    @test timedwait(() -> length(getfield(pull1, :pollfd).fdwatcher.watcher.notify.waitq) == 2, 5) == :ok
    old_pollfd = getfield(pull1, :pollfd)

    close(poller)
    @test timedwait(() -> all(istaskdone, poller.tasks), 5) == :ok
    @test getfield(pull1, :pollfd) !== old_pollfd
    @test !isopen(old_pollfd.fdwatcher)
    @test !istaskdone(recv_task)

    ZMQ.send(push1, "foo")
    @test fetch(recv_task) == "foo"

    # Closing one poller shouldn't affect another poller on the same socket
    poller1 = ZMQ.Poller([pull1])
    poller2 = ZMQ.Poller([pull1])
    @test_throws ZMQ.TimeoutError wait(poller1; timeout=0.05)
    @test_throws ZMQ.TimeoutError wait(poller2; timeout=0.05)
    close(poller1)
    ZMQ.send(push1, "foo")
    @test wait(poller2; timeout=5) == ZMQ.PollResult(pull1, true, false)
    @test ZMQ.recv(pull1, String) == "foo"
    close(poller2)

    # If a watcher's wait on the socket fails then wait() should throw a
    # StateError, but close() should not.
    poller = ZMQ.Poller([pull1])
    @test_throws ZMQ.TimeoutError wait(poller; timeout=0.05)
    watcher = getfield(pull1, :pollfd).fdwatcher.watcher
    @test timedwait(() -> !isempty(watcher.notify.waitq), 5) == :ok
    @lock watcher.notify notify(watcher.notify, ErrorException("boom"); error=true)
    ex = (@test_throws StateError wait(poller)).value
    # Every later call should throw it too
    @test (@test_throws StateError wait(poller)).value === ex
    close(poller)
    @test timedwait(() -> all(istaskdone, poller.tasks), 5) == :ok

    # If ZMQ can't read a socket's events then wait() should close the poller
    # and throw a StateError. Shutting down the context makes it fail with
    # ETERM.
    ZMQ.Context() do ctx
        pull = ZMQ.Socket(ctx, ZMQ.PULL)
        ZMQ.Poller([pull]) do poller
            @test ZMQ.lib.zmq_ctx_shutdown(ctx) == 0
            ex = (@test_throws StateError wait(poller; timeout=5)).value
            @test !isopen(poller)
            @test (@test_throws StateError wait(poller)).value === ex
        end
        close(pull)
    end

    # interrupt_waiters() should swap in a new PollFD and close the old one
    let old_pollfd = getfield(pull1, :pollfd)
        ZMQ.interrupt_waiters(pull1, old_pollfd)
        @test getfield(pull1, :pollfd) !== old_pollfd
        @test !isopen(old_pollfd.fdwatcher)
        if Sys.isunix()
            # Its dup() of the ZMQ_FD should be closed too. F_GETFD is 1 on
            # Linux, macOS and the BSDs.
            @test @ccall(fcntl(old_pollfd.fd::RawFD, 1::Cint)::Cint) == -1
        end
    end

    # If the socket's PollFD was already swapped out then it should keep the
    # current one and close the new one it made. There's no reference to that
    # one, so on unix compare this process's fd count (/dev/fd only lists the
    # fds of the process reading it).
    let stale_pollfd = ZMQ.PollFD(fd(pull1)), current_pollfd = getfield(pull1, :pollfd)
        n_fds() = Sys.isunix() ? length(readdir("/dev/fd")) : 0
        nfds = n_fds()
        ZMQ.interrupt_waiters(pull1, stale_pollfd)
        @test getfield(pull1, :pollfd) === current_pollfd
        @test isopen(stale_pollfd.fdwatcher)
        @test n_fds() == nfds
        close(stale_pollfd)
    end

    close.(pushes)
    close.(pulls)
end

@testset "Utilities" begin
    @test ZMQ.lib_version() isa VersionNumber
    @test repr(ZMQ.StateError("foo")) == "ZMQ: foo"
    @test repr(ZMQ.TimeoutError("Foo", 1.2)) == "ZMQ.TimeoutError: Foo"
end

@testset "Aqua.jl" begin
    Aqua.test_all(ZMQ)
end
