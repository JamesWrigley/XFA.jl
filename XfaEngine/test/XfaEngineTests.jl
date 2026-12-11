module XfaEngineTests

__revise_mode__ = :eval

# Copy CondaPkg.toml to the test project so that it gets found by CondaPkg
# during the tests (it's a symlink to the XfaContext one, so the two suites
# share the same Python environment).
cp(joinpath(@__DIR__, "CondaPkg.toml"), joinpath(dirname(Base.active_project()), "CondaPkg.toml");
   force=true, follow_symlinks=true)

ENV["JULIA_CONDAPKG_ENV"] = "@xfacontext-tests"
ENV["JULIA_CONDAPKG_VERBOSITY"] = -1

# If you're running the tests locally you could uncomment the two environment
# variables below. This will be a bit faster since it stops CondaPkg from
# re-resolving the environment each time (but you do need to run it at least
# once locally to initialize the environment).
ENV["JULIA_PYTHONCALL_EXE"] = joinpath(Base.DEPOT_PATH[1], "conda_environments", "xfacontext-tests", "bin", "python")
ENV["JULIA_CONDAPKG_BACKEND"] = "Null"

using Logging: Logging
using Sockets: Sockets, @ip_str, send, recv
using Statistics: mean
using Base.ScopedValues: @with
using Test: with_logger, TestLogger
using ReTest: @testset, @test, @test_throws, @test_logs


using ZMQ: ZMQ
using HTTP: HTTP, WebSockets
using JSON: JSON
using OrderedCollections: OrderedDict as OD
using DataStructures: CircularBuffer, capacity
using FHist: bincounts, bincenters, binedges
using DimensionalData: DimensionalData as DD, DimArray

using XfaEngine: XfaEngine, Context, KaraboBridge, Protocol, RoutingRule, match_rule,
    build_client_view!, is_scalar_data, ArrayMetadata, EngineState
using XfaEngine.ZfpWorkspaces: ZfpWorkspace, CompressedArray, compress_array,
    decompress_array, decompress_array!, allocate_array, restore_dims, should_compress
using XfaEngine: XfaEngine as engine, ContextEdit as edit
using XfaContext: @Variable, @karabo_str, VariableData, Dependency, DependencyKind,
    DepKind_Variable, DepKind_Subvariable, DepKind_Karabo, DepKind_Group, DepKind_GroupParameter,
    karabo_dependency, subvariable_dependency, group_dependency, group_parameter_dependency,
    XfaContextException, Parameter, KaraboDevice, CircularChannel, drop_count
using XfaEngine.KaraboBridge: KaraboBridgeClient, KaraboBridgeServer, ThreadsafeSocket


# Splices the engine-side KaraboInput group into a context module's namespace,
# mirroring what the engine passes to load_from_* at runtime.
const KARABO_PRELUDE = [:(using XfaEngine: KaraboInput)]

keyset(dict) = Set(keys(dict))

function test_connect(port=1331)
    client = Client()

    t = Threads.@spawn WebSockets.open(address) do ws
        client.websocket = ws

        id = WebSockets.receive(ws)
        client.client_id = id
        WebSockets.receive(ws) # engine directory

        for msg_bytes in ws
            buffer = IOBuffer(msg_bytes)
            msg::AbstractMessage = deserialize(buffer)
            @show msg
        end

        @info "Connection to $(address) closed"
    end

    return client, errormonitor(t)
end

function server_exists(port)
    try
        sock = Sockets.connect(port)
        close(sock)
        return true
    catch
        return false
    end
end

function mock_webproxy(f::Function, port, bridge_port=-1; slot_calls=nothing,
                       pattern=KaraboBridge.BridgePattern_REP)
    pattern_name = chopprefix(string(pattern), "BridgePattern_")
    server = HTTP.serve!("127.0.0.1", port) do request
        if request.target == "/devices.json"
            return HTTP.Response(read(joinpath(@__DIR__, "mid-devices.json"), String))
        elseif endswith(request.target, "/slot/subscribeSources.json")
            if !isnothing(slot_calls)
                push!(slot_calls, JSON.parse(String(request.body), Dict{String, Any}))
            end
            # Mirrors the webproxy's SlotResponse format: the device reply is
            # nested under "reply" with {value, timestamp, tid}-wrapped leaves.
            return HTTP.Response("""{"success": true, "reason": "",
                                     "reply": {"success": {"value": true, "timestamp": 0, "tid": 0},
                                               "ttl": {"value": 0.5, "timestamp": 0, "tid": 0}}}""")
        elseif endswith(request.target, "/config.json")
            return HTTP.Response("""{"zmqOutputs": [{"address": "tcp://localhost:$(bridge_port)", "pattern": "$(pattern_name)"}]}""")
        else
            return HTTP.Response(404, "Path not supported")
        end
    end

    try
        f()
    finally
        close(server)
    end
end

function temp_engine(f::Function; log=Logging.global_logger())
    mktemp() do info_path, io
        stop_event = Base.Event()
        state = with_logger(log) do
            XfaEngine.main(stop_event; info_path, wait=false)
        end
        port = state.websocket_port
        @test server_exists(port)

        address = "ws://localhost:$(port)"
        try
            f(address, stop_event, info_path)
        finally
            notify(state.stop_event)
            wait(state.stop_task)
        end
    end
end

# Receive messages until one of type `T`, skipping any others (e.g. logs)
function receive_message(ws, ::Type{T}) where {T}
    msg = Protocol.receive(ws).msg
    while !(msg isa T)
        msg = Protocol.receive(ws).msg
    end
    return msg
end

@testset "Engine" begin
    # Smoke test
    event = Base.Event()
    mktemp() do info_path, io
        # Run the engine within a TestLogger so we don't see the logs
        log = TestLogger()
        t = Threads.@spawn with_logger(log) do
            XfaEngine.main(event; info_path)
        end

        @test timedwait(() -> isfile(info_path), 10) == :ok

        notify(event)
        @test timedwait(() -> istaskdone(t), 10) == :ok

        @test occursin("[1]", read(info_path, String))
    end

    log = TestLogger()
    temp_engine(; log) do address, stop_event, info_path
        WebSockets.open(address) do ws
            # Test that we get a valid ID (the only thing sent
            # unsolicited on connect)
            id = WebSockets.receive(ws)
            @test id isa String
            @test length(id) > 5

            # Package directories and trainmatchers are now only sent on request
            Protocol.client_send(ws, Protocol.GetPackageDirs())
            package_dirs = Protocol.receive(ws).msg
            @test package_dirs isa Protocol.PackageDirs
            @test (package_dirs.engine, package_dirs.context) == (pkgdir(XfaEngine), pkgdir(Context))

            Protocol.client_send(ws, Protocol.GetDevices())
            @test Protocol.receive(ws).msg isa Protocol.AvailableDevices

            # Test Ping
            Protocol.client_send(ws, Protocol.Ping())
            @test Protocol.receive(ws).msg isa Protocol.Pong

            # No context is loaded yet
            Protocol.client_send(ws, Protocol.GetContextInfo())
            @test Protocol.receive(ws).msg isa Protocol.Ack

            # Test GetInputSources
            Protocol.client_send(ws, Protocol.GetInputSources())
            @test Protocol.receive(ws).msg isa Protocol.InputSources

            # Without a webproxy (or an offline input) a schema request fails
            # gracefully
            Protocol.client_send(ws, Protocol.GetDeviceSchema("T", "DEV"))
            schema_msg = Protocol.receive(ws).msg
            @test schema_msg isa Protocol.DeviceSchema
            @test schema_msg.schema isa Protocol.ExceptionMessage

            # Test GetVariables: the engine reports its registered @Variable's,
            # @Group's, and @Input's, including the KaraboInput input group.
            Protocol.client_send(ws, Protocol.GetVariables())
            vars_msg = Protocol.receive(ws).msg
            @test vars_msg isa Protocol.AvailableVariables
            by_name = Dict(s.name => s for s in vars_msg.variables)
            @test by_name["KaraboInput"].kind == Context.VariableKind_Input
            @test by_name["Correlation"].kind == Context.VariableKind_Group

            # Test LoadContext
            mktemp() do path, io
                # Test loading an invalid context
                # write(path, "@Variable x -> foo")
                # Protocol.client_send(ws, Protocol.LoadContext(path))
                # msg = Protocol.receive(ws).msg
                # @test msg isa Protocol.ContextInfo
                # @test msg.info isa Exception

                # Online and offline inputs can't be mixed
                write(path, """
                            a = KaraboInput(; trainmatcher=KaraboDevice("T//DEV"))
                            b = KaraboInput(; offline=true)
                            @Variable x -> karabo"T//foo.bar"
                            """)
                Protocol.client_send(ws, Protocol.LoadContext(path))
                msg = Protocol.receive(ws).msg
                @test msg isa Protocol.ContextInfo
                @test msg.info isa Protocol.ExceptionMessage
                @test contains(msg.info.text, "mix online and offline")

                # Test loading a valid context
                write(path, """
                            p = Parameter(0)
                            @Variable x -> karabo"foo.bar"
                            """)
                Protocol.client_send(ws, Protocol.LoadContext(path))
                msg = Protocol.receive(ws).msg
                @test msg isa Protocol.ContextInfo
                @test msg.info isa Dict
                @test haskey(msg.info["dag"], "x")

                Protocol.client_send(ws, Protocol.GetContextInfo())
                msg = Protocol.receive(ws).msg
                @test msg isa Protocol.ContextInfo
                @test msg.info["path"] == path

                # Changes to the loaded file are broadcast. The watcher only picks up
                # a newly loaded path when its 1s watch_file() timeout expires.
                sleep(1.5)
                write(path, "p = Parameter(1)\n")
                msg = Protocol.receive(ws).msg
                @test msg isa Protocol.ContextSource
                @test msg.source == "p = Parameter(1)\n"
            end

            # Test ChangeParameter — engine should ack and then broadcast the
            # new value back so all clients can sync.
            Protocol.client_send(ws, Protocol.ChangeParameter(Parameter("p", 1)))
            ack = Protocol.receive(ws).msg
            @test ack isa Protocol.Ack
            @test isnothing(ack.error)
            changed = Protocol.receive(ws).msg
            @test changed isa Protocol.ParameterChanged
            @test changed.parameter.name == "p"
            @test changed.parameter.value == 1

            # A failing update_handler must surface as Ack(error) and not emit
            # a ParameterChanged broadcast.
            mktemp() do path, io
                write(path, """
                            p = Parameter(0) do v
                                error("boom")
                            end
                            @Variable x -> karabo"foo.bar"
                            """)
                Protocol.client_send(ws, Protocol.LoadContext(path))
                msg = receive_message(ws, Protocol.ContextInfo)
                @test msg.info isa Dict
            end
            Protocol.client_send(ws, Protocol.ChangeParameter(Parameter("p", 2)))
            ack = Protocol.receive(ws).msg
            @test ack isa Protocol.Ack
            @test !isnothing(ack.error)
            @test occursin("boom", ack.error.text)

            # Test SetDamnitVariables against the loaded context
            entries = [Context.DamnitEntry("x", nothing)]
            Protocol.client_send(ws, Protocol.SetDamnitVariables(entries))
            @test isnothing(receive_message(ws, Protocol.Ack).error)
            @test receive_message(ws, Protocol.DamnitVariables).saved_outputs == ["x"]
            Protocol.client_send(ws, Protocol.SetDamnitVariables([Context.DamnitEntry("y", nothing)]))
            @test contains(receive_message(ws, Protocol.Ack).error.text, "matches no variables")

            # Test ReviseCode
            Protocol.client_send(ws, Protocol.ReviseCode())
            @test Protocol.receive(ws).msg isa Protocol.Ack
        end
    end

    change_param_logs = [x.message for x in log.logs if occursin("ChangeParameter of p", x.message)]
    @test length(change_param_logs) == 1

    # launcher_script = joinpath(dirname(dirname(@__FILE__)), "src/launcher.jl")
    # executable = Base.julia_cmd()
    # environment = Base.active_project()

    # mktempdir() do tmpdir
    #     cd(tmpdir) do
    #         run(`$(executable) --project=$(environment) --startup-file=no --color=no $(launcher_script)`)
    #     end
    # end


    @testset "Channel stats" begin
        # End-to-end check that the engine periodically pushes a PipelineStats
        # message summarising drops/size/capacity for each variable channel.
        # A slow downstream variable guarantees drops accumulate.
        log = TestLogger()
        temp_engine(; log) do address, stop_event, info_path
            WebSockets.open(address) do ws
                WebSockets.receive(ws) # client id

                # Load a slow-consumer pipeline
                mktemp() do path, io
                    write(path, """
                    @Input function input(::Context.MockInput, output)
                        for tid in 1:1000
                            put!(output, (tid, nothing, Dict("motor" => Dict("pos" => tid))))
                        end
                    end
                    x = Context.MockInput()

                    @Variable function slow(data -> karabo"motor.pos")
                        sleep(0.01)
                        return data
                    end
                    """)
                    Protocol.client_send(ws, Protocol.LoadContext(path))
                    receive_message(ws, Protocol.ContextInfo)
                end

                Protocol.client_send(ws, Protocol.Start())
                receive_message(ws, Protocol.Ack)

                # Collect messages until we get a PipelineStats with a non-zero
                # drop count on the (motor.pos, slow) channel, or time out.
                key = ("motor.pos", "slow")
                stats = nothing
                deadline = time() + 10.0
                while isnothing(stats) || (time() < deadline && stats.drops == 0)
                    msg = Protocol.receive(ws).msg
                    if msg isa Protocol.PipelineStats && msg.channel_stats[key].drops > 0
                        stats = msg.channel_stats[key]
                    end
                end

                @test stats.drops > 0
                @test stats.capacity == 100
                @test 0 <= stats.size <= 100
            end
        end
    end

    @testset "Rewiring" begin
        # A group deriving a dependency from a monitored property restarts the
        # pipeline, and the rewired context is pushed to the clients.
        # The context file has to outlive the run, the engine re-reads it for
        # every ContextInfo.
        mktemp() do path, io
            write(path, raw"""
            @Group mutable struct Follower
                source::Parameter{Dependency} = Parameter{Dependency}(; optional=true)
            end
            Context.monitored_properties(::Follower) = [karabo_dependency("CTRL", "target")]
            function Context.on_properties_changed(f::Follower, changed)
                new_source = karabo_dependency(changed["target"].value, "pos")
                dep_changed = f.source[] != new_source
                tryset(f.source, new_source; force=true)
                return dep_changed
            end
            @Variable function follow(::Follower, data -> Follower.source)
                return data
            end

            @Input function input(::Context.MockInput, output)
                put!(output, (1, nothing, Dict("CTRL" => Dict("target.value" => "motor", "target.timestamp.tid" => 1))))
                for tid in 2:1_000_000
                    put!(output, (tid, nothing, Dict("motor" => Dict("pos" => tid))))
                    sleep(0.001)
                end
            end
            x = Context.MockInput()
            f = Follower()
            """)

            temp_engine(; log=TestLogger()) do address, stop_event, info_path
                WebSockets.open(address) do ws
                    WebSockets.receive(ws) # client id

                    Protocol.client_send(ws, Protocol.LoadContext(path))
                    msg = receive_message(ws, Protocol.ContextInfo)
                    # Unassigned optional dependencies aren't edges
                    @test !haskey(msg.info["dag"]["f.follow"], "data")

                    Protocol.client_send(ws, Protocol.Start())
                    receive_message(ws, Protocol.Ack)

                    # The restart resends the context with the derived edge
                    msg = receive_message(ws, Protocol.ContextInfo)
                    @test msg.is_running
                    @test msg.info["dag"]["f.follow"]["data"] == karabo_dependency("motor", "pos")
                    @test msg.info["dep_to_input"]["motor.pos"] == "x.input"

                    Protocol.client_send(ws, Protocol.Stop())
                    msg = receive_message(ws, Protocol.Stopped)
                end
            end

            # The engine saved the group's choice in the context file
            @test occursin("f = Follower(; source=karabo\"motor.pos\")", read(path, String))
        end
    end

    @testset "Failed restart after loading" begin
        mktemp() do path, io
            write(path, raw"""
            @Input function input(::Context.MockInput, output)
                for tid in 1:1_000_000
                    put!(output, (tid, nothing, Dict()))
                    sleep(0.01)
                end
            end
            x = Context.MockInput()
            # Without any variables the pipeline finishes immediately
            @Variable foo -> karabo"foo.x"
            """)

            temp_engine(; log=TestLogger()) do address, stop_event, info_path
                WebSockets.open(address) do ws
                    WebSockets.receive(ws) # client id

                    Protocol.client_send(ws, Protocol.LoadContext(path))
                    receive_message(ws, Protocol.ContextInfo)
                    Protocol.client_send(ws, Protocol.Start())
                    receive_message(ws, Protocol.Ack)

                    # Reloading restarts the pipeline, which fails here
                    write(path, raw"""
                    @Group struct Rejecting end
                    Context.update_sources(::Rejecting, _) = error("Sources rejected")
                    @Input function input(::Rejecting, output) end
                    r = Rejecting()
                    """)
                    Protocol.client_send(ws, Protocol.LoadContext(path))
                    msg = receive_message(ws, Protocol.ContextInfo)
                    @test msg.info isa Dict
                    @test !msg.is_running

                    msg = receive_message(ws, Protocol.Ack)
                    @test contains(msg.error.text, "Sources rejected")
                end
            end
        end
    end
end

@testset "Settings" begin
    # Without routing rules the engine would seed them from the webproxies
    rm(engine.engine_settings_path(); force=true)
    engine.write_settings(; routing_rules=RoutingRule[])

    # Test that the DAMNIT setting is persistent
    temp_engine() do address, stop_event, info_path
        WebSockets.open(address) do ws
            WebSockets.receive(ws) # client id
            Protocol.client_send(ws, Protocol.GetDamnitEnabled())
            @test !receive_message(ws, Protocol.DamnitEnabled).enabled
            Protocol.client_send(ws, Protocol.SetDamnitEnabled(true))
            @test receive_message(ws, Protocol.DamnitEnabled).enabled
        end
    end

    temp_engine() do address, stop_event, info_path
        WebSockets.open(address) do ws
            WebSockets.receive(ws) # client id
            Protocol.client_send(ws, Protocol.GetDamnitEnabled())
            @test receive_message(ws, Protocol.DamnitEnabled).enabled
        end
    end
end

@testset "Message tracking" begin
    log = TestLogger()
    temp_engine(; log) do address, stop_event, info_path
        WebSockets.open(address) do ws
            # Consume the client ID
            WebSockets.receive(ws)

            # Test that send always assigns an ID and the server
            # echoes it back as reply_to
            id = Protocol.client_send(ws, Protocol.Ping())
            @test id > 0
            envelope = Protocol.receive(ws)
            @test envelope isa Protocol.Envelope
            @test envelope.id < 0
            @test envelope.reply_to == id
            @test envelope.msg isa Protocol.Pong

            # Test that Ack messages carry reply_to for fire-and-forget
            # messages
            id1 = Protocol.client_send(ws, Protocol.SetRoutingRules(RoutingRule[]))
            id2 = Protocol.client_send(ws, Protocol.SetRoutingRules(RoutingRule[]))
            env1 = Protocol.receive(ws)
            env2 = Protocol.receive(ws)
            @test env1.msg isa Protocol.Ack
            @test env2.msg isa Protocol.Ack
            @test Set([env1.reply_to, env2.reply_to]) == Set([id1, id2])
        end
    end
end

function getavailableport(port_hint; interface=ip"127.0.0.1")
    port_range_end = min(65535, port_hint + 100)
    available_port = -1

    for port in port_hint:port_range_end
        try
            s = Sockets.listen(interface, port)
            close(s)
            return port
        catch ex
            continue
        end
    end

    error("Could not find an available port between $(port_hint) and $(port_range_end)")
end

@testset "ThreadsafeSocket" begin
    s1 = ZMQ.Socket(ZMQ.PUSH)
    s2 = ZMQ.Socket(ZMQ.PULL)

    try
        ZMQ.bind(s1, "tcp://*:5555")
        ZMQ.connect(s2, "tcp://localhost:5555")

        ts1 = ThreadsafeSocket(s1)
        ts2 = ThreadsafeSocket(s2)
        ts1.sndhwm = 100

        # Smoke test
        send(ts1, "foo")
        @test recv(ts2, String) == "foo"

        # Multi-threaded test. Spawn many tasks simultaneously reading and
        # writing to the sockets.
        n_msgs = s1.sndhwm ÷ 2
        msgs = Channel{Int}(n_msgs)
        for i in 1:n_msgs
            Threads.@spawn send(ts1, i)
        end
        @sync for i in 1:n_msgs
            Threads.@spawn put!(msgs, recv(ts2, Int))
        end
        close(msgs)
        msgs = collect(msgs)

        @test sort(msgs) == 1:n_msgs

        @test isopen(ts1)
        close(ts1)
        @test !isopen(ts1)
        @test istaskdone(ts1.handler)
    finally
        close(s1)
        close(s2)
    end
end

function karabo_bridge_test_state(f::Function, endpoint)
    server = KaraboBridgeServer(endpoint)
    client = KaraboBridgeClient(endpoint)

    try
        f(client, server)
    finally
        close(client)
        close(server)
    end
end

@testset "Karabo bridge" begin
    # Create server and client
    port = getavailableport(42000)
    endpoint = "tcp://127.0.0.1:$(port)"

    @testset "Basic tests" begin
        karabo_bridge_test_state(endpoint) do client, server
            # Start the server
            KaraboBridge.startbridge(server)
            @test isopen(server.channel)

            # The server should now be bound to the port
            @test_throws Base.IOError Sockets.listen(ip"127.0.0.1", port)

            # Trying to start it twice should fail
            @test_throws ErrorException KaraboBridge.startbridge(server)

            # Stop the server
            close(server)
            @test timedwait(() -> !server.is_running, 5) == :ok
        end

        karabo_bridge_test_state(endpoint) do client, server
            # Create some test data
            dummy_data = Dict("foo" => Dict(
                "string" => "hello world!",
                "scalar" => 42.314,
                "boolean" => true,
                "list" => ["foo", "bar", 42, 3.14],
                # As Karabo sends VectorString properties (e.g. a scantool's motor list)
                "strings" => ["motor_a", "motor_b"],
            ))
            for type in [Bool,
                         Float16, Float32, Float64,
                         Int8, Int16, Int32, Int64,
                         UInt8, UInt16, UInt32, UInt64]
                # These arrays should use zero-copy transfer
                dummy_data["foo"]["big_$(lowercase(string(type)))_array"] = rand(type, 1000, 1000)
                # These arrays should be serialized, except for Float16 since MsgPack
                # doesn't support Float16.
                dummy_data["foo"]["small_$(lowercase(string(type)))_array"] = rand(type, 10)
            end

            # Send the test data and ensure it's received by the client
            KaraboBridge.startbridge(server)
            put!(server, dummy_data)
            data, metadata = take!(client)
            @test dummy_data == data
            @test data["foo"]["strings"] isa Vector{String}
        end
    end

    @testset "BufferPool" begin
        karabo_bridge_test_state(endpoint) do client, server
            KaraboBridge.startbridge(server)
            pool = KaraboBridge.BufferPool()

            send_payload = Dict("src" => Dict("arr" => UInt16[1, 2, 3, 4, 5]))
            put!(server, send_payload)
            data, _ = take!(client, pool)
            @test data == send_payload

            # Same (source, path) should reuse the same underlying Vector
            # across rotations within VARIABLE_CHANNEL_SIZE trains.
            ring = pool[("src", "arr")]
            buf_first_round = ring.buffers[1]

            for _ in 1:Context.VARIABLE_CHANNEL_SIZE
                put!(server, send_payload)
                take!(client, pool)
            end
            @test ring.buffers[1] === buf_first_round

            # A different (source, path) gets its own ring.
            other = Dict("other" => Dict("v" => Float32[1.0, 2.0]))
            put!(server, other)
            data, _ = take!(client, pool)
            @test data == other
            @test haskey(pool, ("other", "v"))
            @test pool[("other", "v")] isa KaraboBridge.BufferRing{Float32}
        end
    end

    @testset "promote_type2" begin
        # Same signedness and floats fall through to promote_type
        @test KaraboBridge.promote_type2(UInt8, UInt16) === UInt16
        @test KaraboBridge.promote_type2(Int8, Int32) === Int32
        @test KaraboBridge.promote_type2(Float64, Int8) === Float64

        # A signed/unsigned mix widens to a signed type
        @test KaraboBridge.promote_type2(Int8, UInt8) === Int16
        @test KaraboBridge.promote_type2(Int8, UInt16) === Int32
        @test KaraboBridge.promote_type2(UInt16, Int8) === Int32
        @test KaraboBridge.promote_type2(Int64, UInt16) === Int64

        # End-to-end: a property whose values straddle zero used to crash
        # deserialize; it should now round-trip as a signed vector.
        karabo_bridge_test_state(endpoint) do client, server
            KaraboBridge.startbridge(server)
            payload = Dict("src" => Dict("mixed" => Any[UInt16(42), Int8(-42)]))
            put!(server, payload)
            data, _ = take!(client)
            @test data["src"]["mixed"] == [42, -42]
            @test eltype(data["src"]["mixed"]) == Int16
        end
    end

    @testset "PUB pattern" begin
        server = KaraboBridgeServer(endpoint; pattern=KaraboBridge.BridgePattern_PUB)
        clients = [KaraboBridgeClient(endpoint, KaraboBridge.BridgePattern_PUB) for _ in 1:2]
        try
            KaraboBridge.startbridge(server)
            payload = Dict("src" => Dict("x" => 42))

            # Keep publishing until every client has received a train
            results = [Threads.@spawn take!(client) for client in clients]
            @test timedwait(5) do
                put!(server, payload)
                all(istaskdone, results)
            end == :ok
            @test all(fetch(t)[1] == payload for t in results)
        finally
            foreach(close, clients)
            close(server)
        end

        @test KaraboBridge.parse_bridge_pattern("PUSH") == KaraboBridge.BridgePattern_PUSH
        @test_throws ErrorException KaraboBridge.parse_bridge_pattern("DEALER")
    end
end

# Test postprocessors, also in Main for load_from_string access.
@eval Main module PostprocessorLibrary
    using Statistics: mean
    import XfaContext as Context
    using XfaContext: AbstractPostprocessor, Parameter

    struct TestMean <: AbstractPostprocessor end
    Context.default_name(::TestMean) = "mean"
    (::TestMean)(data) = mean(data)

    mutable struct TestWindow <: AbstractPostprocessor
        size::Parameter{Int}
    end
    TestWindow(; size=10) = TestWindow(Parameter(size))
    Context.default_name(::TestWindow) = "window"
    (w::TestWindow)(data) = data[1:min(end, w.size[])]
end

@testset "KaraboInput" begin
    # Instantiating the engine-side KaraboInput plugin registers its input
    # under <instance>.stream, backed by XfaEngine.stream.
    ctx = Context.load_from_string("""
    bridge = KaraboInput(; trainmatcher=KaraboDevice("MATCHER"))
    """; prelude=KARABO_PRELUDE)
    @test haskey(ctx.inputs, "bridge.stream")
    @test ctx.functions["bridge.stream"] === XfaEngine.stream

    @testset "Tracking the DAQ" begin
        ctx = Context.load_from_string("""
        bridge = KaraboInput(; trainmatcher=KaraboDevice("MATCHER"))
        bridge._mock_sources = [SourceInfo("SPB", "SPB/DAQ", "RunManager"), SourceInfo("MID", "MID/DAQ", "RunManager")]
        """; prelude=KARABO_PRELUDE)
        bridge = ctx.groups["bridge"]

        # The first RunManager is tracked by default
        Context.resolve_all_sources!(ctx, Context.get_sources(bridge))
        @test bridge.track_daq[] == KaraboDevice("MID", "MID/DAQ")

        # The RunManager goes through CHANGING between states, and pausing keeps the run
        change(tid; props...) = Context.on_properties_changed(bridge, Dict(string(k) => (; value, tid) for (k, value) in props))
        change(1; state="ACQUIRING", proposalNumber=1234, runNumber=5)
        for (tid, state) in [(2, "CHANGING"), (3, "PAUSED"), (4, "CHANGING"), (5, "ACQUIRING"), (6, "CHANGING")]
            change(tid; state)
        end
        @test Context.current_run(bridge) == Context.DaqRun(1234, 5)

        # A new run straight after, without the stopped state being seen
        change(7; state="ACQUIRING", runNumber=6)
        @test Context.current_run(bridge) == Context.DaqRun(1234, 6)
        change(8; state="MONITORING")
        @test isnothing(Context.current_run(bridge))
        @test bridge.daq_status[] == (1234, 6, "MONITORING")
    end

    @testset "Source leases ($(pattern))" for pattern in (KaraboBridge.BridgePattern_REP,
                                                         KaraboBridge.BridgePattern_PUB)
        # In automatic configuration mode the bridge should lease its
        # dependencies' sources through the subscribeSources slot and keep
        # renewing them while streaming. The bridge pattern is looked up from
        # the trainmatcher's zmqOutputs.
        webproxy_port = XfaEngine.getavailableport(8485)
        bridge_port = XfaEngine.getavailableport(42000)
        bridge_server = KaraboBridgeServer("tcp://localhost:$(bridge_port)"; pattern)
        KaraboBridge.startbridge(bridge_server)

        ctx = Context.load_from_string("""
        bridge = KaraboInput(; trainmatcher=KaraboDevice("localhost//MATCHER"))
        bridge._mock_sources = SourceInfo[]

        @Variable foo -> karabo"foo.x"
        """; prelude=KARABO_PRELUDE)

        webproxies = Dict("localhost" => XfaEngine.WebProxy("localhost:$(webproxy_port)"))
        XfaEngine.current_engine_state = XfaEngine.EngineState(; webproxies)

        slot_calls = []
        mock_webproxy(webproxy_port, bridge_port; slot_calls, pattern) do
            Context.run(ctx) do
                # Keep sending since a PUB socket drops trains published
                # before the subscription is established.
                @test timedwait(5) do
                    put!(bridge_server, Dict("foo" => Dict("x" => 42.0)))
                    isready(ctx.stream_output)
                end == :ok
                result = take!(ctx.stream_output)
                @test (result.name, result.data) == ("foo", 42.0)

                # The initial subscription leased the karabo dependency, and
                # the bridge picked up the mocked TTL from the reply
                @test slot_calls[1]["sources"] == ["foo.x"]
                bridge = ctx.groups["bridge"]
                @test bridge.lease_ttl == 0.5

                # The lease is renewed periodically (every TTL/2 = 0.25s)
                n = length(slot_calls)
                @test timedwait(() -> length(slot_calls) > n, 5) == :ok
            end
        end
        close(bridge_server)
    end
end

@testset "Offline input" begin
    mktempdir() do dir
        # Made in a subprocess since PythonCall is loaded lazily by the input
        # under test.
        path = joinpath(dir, "RAW-R0450-DA01-S00000.h5")
        run(`$(ENV["JULIA_PYTHONCALL_EXE"]) -c "from extra_data.tests.make_examples import make_fxe_da_file; make_fxe_da_file('$(path)')"`)

        ctx = Context.load_from_string("""
        @Group mutable struct Watcher
            changes::Vector{Any} = []
        end
        Context.monitored_properties(::Watcher) = [karabo"SA1_XTD2_XGM/DOOCS/MAIN.pulseEnergy.photonFlux"]
        function Context.on_properties_changed(w::Watcher, changed)
            push!(w.changes, changed)
            return false
        end
        watcher = Watcher()

        bridge = KaraboInput(; offline=true, run_directory="$(dir)", rate=1e6)

        @Variable flux -> karabo"SA1_XTD2_XGM/DOOCS/MAIN.pulseEnergy.photonFlux"
        @Variable function intensity(x -> karabo"SA1_XTD2_XGM/DOOCS/MAIN:output[data.intensityTD]")
            sum(x)
        end
        """; prelude=KARABO_PRELUDE)
        bridge = ctx.groups["bridge"]

        # Sources come from the run with topics derived from the device names
        @test isnothing(Context.input_topic(bridge))
        sources = Context.get_sources(bridge)
        @test Context.SourceInfo("SA1", "SA1_XTD2_XGM/DOOCS/MAIN", "DoocsXGM") in sources
        @test Set(s.topic for s in sources) == Set(["SA1", "SPB", "FXE"])
        @test !any(s -> contains(s.name, ':'), sources)
        @test ctx.dep_to_input == Dict("SA1_XTD2_XGM/DOOCS/MAIN.pulseEnergy.photonFlux" => "bridge.stream",
                                       "SA1_XTD2_XGM/DOOCS/MAIN:output[data.intensityTD]" => "bridge.stream")

        # The schema is synthesized from the run
        schema = XfaEngine.device_schema(ctx, "SA1", "SA1_XTD2_XGM/DOOCS/MAIN")
        @test schema["pulseEnergy"]["photonFlux"] == Dict("nodeType" => "Leaf")
        @test schema["output"]["noInputShared"] == true
        @test schema["output"]["schema"]["data"]["intensityTD"] == Dict("nodeType" => "Leaf")
        @test_throws ErrorException XfaEngine.device_schema(ctx, "SA1", "NOT/A/DEVICE")

        outputs = Dict{String, Vector{Any}}()
        ctx.on_output = vd -> push!(get!(outputs, vd.name, []), vd.data)

        Context.run(ctx; offline=true, timeout=60) do
            @test timedwait(() -> isready(ctx.pipeline_events), 30) == :ok
            @test take!(ctx.pipeline_events) == :finished
        end

        @test length(outputs["flux"]) == 400
        @test all(==(0), outputs["flux"])
        @test all(==(0), outputs["intensity"])
        # Every train was released back to the input
        @test bridge.progress[] == (400, 400)
        @test isnothing(bridge.stream)

        # The monitored property never changes, so it's reported once
        @test ctx.groups["watcher"].changes == [Dict("pulseEnergy.photonFlux" => (; value=0.0f0, tid=10000))]

        # The rate paces the feeder: 400 trains at 1kHz take at least 0.4s
        stream = @invokelatest Context.open_stream(bridge.dc, Context.Dependency[])
        elapsed = @elapsed @invokelatest Context.feed!(stream, Channel(Inf), Ref(1000.0))
        @test 0.4 <= elapsed < 5

        # Unsetting the run drops the sources
        bridge.run_directory[] = ""
        @test isnothing(XfaEngine.data_collection(bridge))
        @test isempty(Context.get_sources(bridge))

        # Stream the run through the engine to a client
        @testset "Streaming to a client" begin
            temp_engine() do address, stop_event, info_path
                WebSockets.open(address) do ws
                    WebSockets.receive(ws) # client id

                    mktemp() do path, io
                        write(path, """
                        bridge = KaraboInput(; offline=true, run_directory="$(dir)", rate=1e6)
                        @Variable flux -> karabo"SA1_XTD2_XGM/DOOCS/MAIN.pulseEnergy.photonFlux"
                        @Variable itd -> karabo"SA1_XTD2_XGM/DOOCS/MAIN:output[data.intensityTD]"
                        @Variable itd_raw -> karabo"SA1_XTD2_XGM/DOOCS/MAIN:output[data.intensityTD]"
                        @Variable function itd_view(x -> karabo"SA1_XTD2_XGM/DOOCS/MAIN:output[data.intensityTD]")
                            @view x[1:10]
                        end
                        """)
                        Protocol.client_send(ws, Protocol.LoadContext(path))
                        receive_message(ws, Protocol.ContextInfo)
                    end

                    Protocol.client_send(ws, Protocol.SetVariableSubscriptions(Dict("itd" => 0.0, "itd_view" => 0.0)))
                    receive_message(ws, Protocol.Ack)
                    Protocol.client_send(ws, Protocol.Start())
                    receive_message(ws, Protocol.Ack)

                    received = Dict{String, Vector{VariableData}}()
                    progress = Tuple{Int, Int}[]
                    msg = Protocol.receive(ws).msg
                    while !(msg isa Protocol.Stopped)
                        if msg isa Protocol.TrainData
                            for vd in msg.variables
                                push!(get!(received, vd.name, []), vd)
                            end
                        elseif msg isa Protocol.DisplayableChanged && msg.displayable.name == "bridge.progress"
                            push!(progress, msg.displayable.value)
                        end
                        msg = Protocol.receive(ws).msg
                    end

                    @test issorted(progress) && progress[end] == (400, 400)
                    @test all(v -> length(v) == 400, values(received))
                    @test [vd.tid for vd in received["itd"]] == 10000:10399
                    @test all(vd -> vd.data == 0.0f0, received["flux"])
                    @test all(vd -> vd.data isa CompressedArray, received["itd"])
                    @test decompress_array(ZfpWorkspace(), received["itd"][end].data) == zeros(Float32, 1000)
                    @test all(vd -> vd.data isa ArrayMetadata && vd.data.size == [1000], received["itd_raw"])
                    @test all(vd -> length(vd.data) == 10 && iszero(vd.data), received["itd_view"])
                end
            end
        end
    end

    @testset "Run boundaries" begin
        mktempdir() do dir
            path = joinpath(dir, "RAW-R0450-DA01-S00000.h5")
            run(`$(ENV["JULIA_PYTHONCALL_EXE"]) -c "from extra_data.tests.make_examples import make_fxe_da_file; make_fxe_da_file('$(path)', format_version='1.0')"`)

            ctx = Context.load_from_string("""
            bridge = KaraboInput(; offline=true, run_directory="$(dir)", rate=1e6)
            @Variable function run_id(x -> karabo"SA1_XTD2_XGM/DOOCS/MAIN.pulseEnergy.photonFlux")
                (Meta.proposal[], Meta.run_number[])
            end
            """; prelude=KARABO_PRELUDE)
            run_ids = []
            ctx.on_output = vd -> push!(run_ids, vd.data)
            ctx.damnit_enabled[] = true

            Context.run(ctx; offline=true, timeout=60) do
                @test timedwait(() -> isready(ctx.pipeline_events), 30) == :ok
                @test take!(ctx.pipeline_events) == :finished
            end

            # Every train is in the run, which is saved once they've cleared the pipeline
            @test length(run_ids) == 400
            @test all(==((700000, 450)), run_ids)
            @test isempty(@lock ctx.run_sessions ctx.run_sessions[])
        end
    end
end

@testset "Scheduler" begin
    @testset "Routing" begin
        @testset "match_rule" begin
            # Empty rules always miss; literal and glob patterns both work;
            # first match wins when multiple rules could apply.
            @test isnothing(match_rule(RoutingRule[], "T", "foo"))

            rules = [RoutingRule("T1", "exact", "DEV_A"),
                     RoutingRule("T1", "foo.*", "DEV_B"),
                     RoutingRule("*", "*", "DEV_FALLBACK")]
            @test match_rule(rules, "T1", "exact") == "DEV_A"
            @test match_rule(rules, "T1", "foo.bar") == "DEV_B"
            @test match_rule(rules, "T2", "anything") == "DEV_FALLBACK"

            # More-specific rule only wins if it's ordered first
            reversed = [RoutingRule("*", "*", "DEV_FALLBACK"),
                        RoutingRule("T1", "exact", "DEV_A")]
            @test match_rule(reversed, "T1", "exact") == "DEV_FALLBACK"

            # Character-class and ?-wildcard globs
            class_rules = [RoutingRule("*", "cam[0-9]", "DEV_CAM"),
                           RoutingRule("*", "mot?r", "DEV_MOTOR")]
            @test match_rule(class_rules, "T", "cam3") == "DEV_CAM"
            @test match_rule(class_rules, "T", "motor") == "DEV_MOTOR"
            @test isnothing(match_rule(class_rules, "T", "camera"))
        end

        @testset "build_dep_routing with rules" begin
            # Two bridges, different trainmatcher devices. Rules are matched
            # against the karabo dependency's source/device name (e.g. for
            # karabo"foo.bar" the source is "foo", not "foo.bar").
            ctx_src = """
            bridge_a = KaraboInput(; trainmatcher=KaraboDevice("T1//DEV_A"))
            bridge_a._mock_sources = SourceInfo[]

            bridge_b = KaraboInput(; trainmatcher=KaraboDevice("T2//DEV_B"))
            bridge_b._mock_sources = SourceInfo[]

            @Variable foo -> karabo"foo.bar"
            @Variable special -> karabo"T1//special.src"
            """

            # No rules: topic-match routes the prefixed dep; unprefixed dep has no
            # topic/source match and two inputs exist, so it errors.
            @test_throws XfaContextException Context.load_from_string(ctx_src; prelude=KARABO_PRELUDE)

            # Rule forces source "foo" to bridge_b (device name DEV_B) regardless
            # of topic. The topicked dep falls through to the topic-match heuristic.
            rules = [RoutingRule("*", "foo", "DEV_B")]
            ctx = Context.load_from_string(ctx_src; dep_router=(t, s) -> match_rule(rules, t, s), prelude=KARABO_PRELUDE)
            @test ctx.dep_to_input["foo.bar"] == "bridge_b.stream"
            @test ctx.dep_to_input["T1//special.src"] == "bridge_a.stream"

            # Rule pointing at a device that isn't among the inputs falls through
            # to the existing heuristics (the trailing rule keeps foo routable).
            rules = [RoutingRule("*", "special", "NONEXISTENT_DEV"),
                     RoutingRule("*", "*", "DEV_A")]
            ctx = Context.load_from_string(ctx_src; dep_router=(t, s) -> match_rule(rules, t, s), prelude=KARABO_PRELUDE)
            @test ctx.dep_to_input["T1//special.src"] == "bridge_a.stream"

            # First-match-wins: a specific rule overrides the catch-all below it.
            rules = [RoutingRule("*", "foo", "DEV_A"),
                     RoutingRule("*", "*", "DEV_B")]
            ctx = Context.load_from_string(ctx_src; dep_router=(t, s) -> match_rule(rules, t, s), prelude=KARABO_PRELUDE)
            @test ctx.dep_to_input["foo.bar"] == "bridge_a.stream"
            @test ctx.dep_to_input["T1//special.src"] == "bridge_b.stream"

            # Topic-qualified input ("T//DEV") disambiguates when multiple
            # topics have devices with the same name.
            same_name_src = raw"""
            bridge_a = KaraboInput(; trainmatcher=KaraboDevice("T1//DEV"))
            bridge_a._mock_sources = SourceInfo[]

            bridge_b = KaraboInput(; trainmatcher=KaraboDevice("T2//DEV"))
            bridge_b._mock_sources = SourceInfo[]

            @Variable foo -> karabo"foo.bar"
            """
            rules = [RoutingRule("*", "foo", "T2//DEV")]
            ctx = Context.load_from_string(same_name_src; dep_router=(t, s) -> match_rule(rules, t, s), prelude=KARABO_PRELUDE)
            @test ctx.dep_to_input["foo.bar"] == "bridge_b.stream"

            rules = [RoutingRule("*", "foo", "T1//DEV")]
            ctx = Context.load_from_string(same_name_src; dep_router=(t, s) -> match_rule(rules, t, s), prelude=KARABO_PRELUDE)
            @test ctx.dep_to_input["foo.bar"] == "bridge_a.stream"
        end
    end
end

@testset "Context editing" begin
    @testset "Change argument source" begin
        # Shorthand variable
        source = """
        @Variable foo -> karabo"A/B.prop"
        """
        @test edit.replace_dep(source, "foo", "data", karabo"C/D.prop") == """
        @Variable foo -> karabo"C/D.prop"
        """

        # Function variable
        source = """
        @Variable function bar(x -> karabo"A/B.prop")
            return x
        end
        """
        @test edit.replace_dep(source, "bar", "x", karabo"C/D.prop") == """
        @Variable function bar(x -> karabo"C/D.prop")
            return x
        end
        """

        # Only affects the targeted variable
        source = """
        @Variable foo -> karabo"A/B.prop"
        @Variable bar -> karabo"A/B.prop"
        """
        @test edit.replace_dep(source, "foo", "data", karabo"C/D.prop") == """
        @Variable foo -> karabo"C/D.prop"
        @Variable bar -> karabo"A/B.prop"
        """

        # Unknown variable returns source unchanged
        source = """
        @Variable foo -> karabo"A/B.prop"
        """
        @test_logs (:warn, r"Could not find @Variable") begin
            @test edit.replace_dep(source, "nonexistent", "data", karabo"C/D.prop") == source
        end

        # Rename fast data sources
        source = """
        @Variable foo -> karabo"A/B:output[x]"
        """
        @test edit.replace_dep(source, "foo", "data", karabo"C/D:daqOutput[y]") == """
        @Variable foo -> karabo"C/D:daqOutput[y]"
        """

        # Only affects the targeted argument
        source = """
        @Variable function energy(energy -> karabo"SA2_XTD1_XGM/XGM/DOOCS:output[data.intensityTD]",
                                  flux -> karabo"SA2_XTD1_XGM/XGM/DOOCS.pulseEnergy.photonFlux")
            1
        end
        """
        @test edit.replace_dep(source, "energy", "energy", karabo"foo.bar") == """
        @Variable function energy(energy -> karabo"foo.bar",
                                  flux -> karabo"SA2_XTD1_XGM/XGM/DOOCS.pulseEnergy.photonFlux")
            1
        end
        """

        # Replace karabo"..." with a topic macro
        source = """
        @Variable foo -> karabo"A/B.prop"
        """
        @test edit.replace_dep(source, "foo", "data", karabo"MID//C/D.prop") == """
        @Variable foo -> karabo"MID//C/D.prop"
        """

        # Replace a topic macro with a different topic macro
        source = """
        @Variable foo -> karabo"MID//A/B.prop"
        """
        @test edit.replace_dep(source, "foo", "data", karabo"SA2//C/D.newprop") == """
        @Variable foo -> karabo"SA2//C/D.newprop"
        """

        # Karabo → Variable, Variable → Karabo, Subvariable → Karabo
        source = """
        @Variable function baz(x -> karabo"A/B.prop", y -> other_var, z -> foo.half)
            1
        end
        """
        @test edit.replace_dep(source, "baz", "x", Dependency("my_var")) == """
        @Variable function baz(x -> my_var, y -> other_var, z -> foo.half)
            1
        end
        """
        @test edit.replace_dep(source, "baz", "y", karabo"C/D.prop") == """
        @Variable function baz(x -> karabo"A/B.prop", y -> karabo"C/D.prop", z -> foo.half)
            1
        end
        """
        @test edit.replace_dep(source, "baz", "z", karabo"E/F.prop") == """
        @Variable function baz(x -> karabo"A/B.prop", y -> other_var, z -> karabo"E/F.prop")
            1
        end
        """

        # Variable-reference shorthand with an inline argument remap: only the
        # inner arg's karabo dep should change, not the entire RHS.
        source = """
        @Variable jf2 -> jf1(data -> karabo"A/B:daqOutput[data.adc]@A/CAL:dataOutput")
        """
        @test edit.replace_dep(source, "jf2", "data", karabo"C/D:daqOutput[data.adc]@C/CAL:dataOutput") == """
        @Variable jf2 -> jf1(data -> karabo"C/D:daqOutput[data.adc]@C/CAL:dataOutput")
        """
    end

    @testset "Change group dependency" begin
        source = """
        my_group = MyGroup(; x=karabo"A/B.prop", y=Dependency("energy"))
        """

        # Karabo → different Karabo
        @test edit.replace_dep(source, "my_group", "x", karabo"E/F.prop") == """
        my_group = MyGroup(; x=karabo"E/F.prop", y=Dependency("energy"))
        """

        # Variable → Karabo
        @test edit.replace_dep(source, "my_group", "y", karabo"C/D.prop") == """
        my_group = MyGroup(; x=karabo"A/B.prop", y=karabo"C/D.prop")
        """

        # Karabo → Variable
        @test edit.replace_dep(source, "my_group", "x", Dependency("my_var")) == """
        my_group = MyGroup(; x=Dependency("my_var"), y=Dependency("energy"))
        """

        # Only affects the targeted group instance
        source = """
        g1 = MyGroup(; x=karabo"A/B.prop")
        g2 = MyGroup(; x=karabo"A/B.prop")
        """
        @test edit.replace_dep(source, "g1", "x", karabo"E/F.prop") == """
        g1 = MyGroup(; x=karabo"E/F.prop")
        g2 = MyGroup(; x=karabo"A/B.prop")
        """

        # Add a new kwarg to a group with no kwargs
        source = """
        my_group = MyGroup()
        """
        @test edit.replace_dep(source, "my_group", "x", karabo"A/B.prop") == """
        my_group = MyGroup(; x=karabo"A/B.prop")
        """

        # Unknown group returns source unchanged
        @test_logs (:warn, r"Could not find") begin
            @test edit.replace_dep(source, "nonexistent", "x", karabo"C/D.prop") == source
        end
    end

    @testset "Rename variable" begin
        # Rename shorthand variable
        source = """
        @Variable foo -> karabo"A/B.prop"
        """
        @test edit.replace_variable_name(source, "foo", "baz") == """
        @Variable baz -> karabo"A/B.prop"
        """

        # Rename function variable
        source = """
        @Variable function foo(x -> karabo"A/B.prop")
            return x
        end
        """
        @test edit.replace_variable_name(source, "foo", "baz") == """
        @Variable function baz(x -> karabo"A/B.prop")
            return x
        end
        """

        # Rename updates references in other variables
        source = """
        @Variable foo -> karabo"A/B.prop"
        @Variable function bar(x -> foo)
            return x
        end
        """
        @test edit.replace_variable_name(source, "foo", "baz") == """
        @Variable baz -> karabo"A/B.prop"
        @Variable function bar(x -> baz)
            return x
        end
        """

        # Rename does not affect unrelated variables
        source = """
        @Variable foo -> karabo"A/B.prop"
        @Variable bar -> karabo"C/D.prop"
        """
        @test edit.replace_variable_name(source, "foo", "baz") == """
        @Variable baz -> karabo"A/B.prop"
        @Variable bar -> karabo"C/D.prop"
        """

        # A group/input is defined by assignment, not a @Variable, and its
        # references inside variables are renamed along with it
        source = """
        my_group = MyGroup(; x=karabo"A/B.prop")
        @Variable function bar(y -> my_group.thing)
            return y
        end
        """
        @test edit.replace_variable_name(source, "my_group", "baz") == """
        baz = MyGroup(; x=karabo"A/B.prop")
        @Variable function bar(y -> baz.thing)
            return y
        end
        """

        # Dependency("...") strings are renamed, including subvariable references
        source = """
        @Variable foo -> karabo"A/B.prop"
        my_group = MyGroup(; x=Dependency("foo"), y=Dependency("foo.mean"), z=Dependency("foobar"))
        """
        @test edit.replace_variable_name(source, "foo", "baz") == """
        @Variable baz -> karabo"A/B.prop"
        my_group = MyGroup(; x=Dependency("baz"), y=Dependency("baz.mean"), z=Dependency("foobar"))
        """

        # Unknown names still warn and change nothing
        @test_logs (:warn, r"No occurrences") begin
            @test edit.replace_variable_name(source, "nonexistent", "baz") == source
        end
    end

    @testset "Set bridge address" begin
        # Add address to a KaraboBridge with no existing address kwarg
        source = """
        bridge = KaraboBridge(; trainmatcher=KaraboDevice("TOPIC", "name"))
        """
        @test edit.replace_constructor_kwarg(source, "bridge", "address", "\"tcp://foo:1234\"") == """
        bridge = KaraboBridge(; trainmatcher=KaraboDevice("TOPIC", "name"), address="tcp://foo:1234")
        """

        # Replace existing address kwarg
        source = """
        bridge = KaraboBridge(; trainmatcher=KaraboDevice("TOPIC", "name"), address="tcp://old:5555")
        """
        @test edit.replace_constructor_kwarg(source, "bridge", "address", "\"tcp://new:1234\"") == """
        bridge = KaraboBridge(; trainmatcher=KaraboDevice("TOPIC", "name"), address="tcp://new:1234")
        """

        # Bridge not found returns source unchanged
        source = """
        bridge = KaraboBridge(; trainmatcher=KaraboDevice("TOPIC", "name"))
        """
        @test_logs (:warn, r"Could not find constructor.*") begin
            @test edit.replace_constructor_kwarg(source, "other", "address", "\"tcp://foo:1234\"") == source
        end
    end

    @testset "Edit RectROI parameter" begin
        roi = Context.RectROI(1.5, 2.5, 10.0, 20.0)
        @test edit.format_param_value(roi) == "RectROI(1.5, 2.5, 10.0, 20.0)"

        # Top-level `roi = Parameter(RectROI())` assignment
        source = """
        roi = Parameter(RectROI())
        """
        @test edit.replace_parameter_value(source, "roi", edit.format_param_value(roi)) == """
        roi = Parameter(RectROI(1.5, 2.5, 10.0, 20.0))
        """

        # Replaces the existing value, preserving the Parameter wrapper
        source = """
        roi = Parameter(RectROI(0.0, 0.0, 1.0, 1.0))
        """
        @test edit.replace_parameter_value(source, "roi", edit.format_param_value(roi)) == """
        roi = Parameter(RectROI(1.5, 2.5, 10.0, 20.0))
        """

        # Inside a group constructor as a kwarg
        source = """
        my_group = MyGroup(; roi=RectROI())
        """
        @test edit.replace_constructor_kwarg(source, "my_group", "roi",
                                            edit.format_param_value(roi)) == """
        my_group = MyGroup(; roi=RectROI(1.5, 2.5, 10.0, 20.0))
        """

        # Missing assignment returns source unchanged with a warning
        source = """
        other = Parameter(RectROI())
        """
        @test_logs (:warn, r"Could not find Parameter assignment.*") begin
            @test edit.replace_parameter_value(source, "roi", "RectROI(1.0, 2.0, 3.0, 4.0)") == source
        end

        @test edit.format_param_value(Context.LinearROI(1.5, 10.0; axis=:y)) == "LinearROI(1.5, 10.0; axis=:y)"
    end

    @testset "Edit Int parameter" begin
        @test edit.format_param_value(42) == "42"

        source = """
        count = Parameter(0)
        """
        @test edit.replace_parameter_value(source, "count", edit.format_param_value(42)) == """
        count = Parameter(42)
        """

        source = """
        my_group = MyGroup(; count=3)
        """
        @test edit.replace_constructor_kwarg(source, "my_group", "count",
                                            edit.format_param_value(42)) == """
        my_group = MyGroup(; count=42)
        """
    end

    @testset "Edit vector parameter" begin
        @test edit.format_param_value([1, 2, 3]) == "[1, 2, 3]"
        @test edit.format_param_value([1.5, 2.0]) == "[1.5, 2.0]"
        # An empty vector keeps its element type, a bare [] would be a Vector{Any}
        @test edit.format_param_value(Int[]) == "Int64[]"

        source = """
        bins = Parameter([0, 1])
        """
        @test edit.replace_parameter_value(source, "bins", edit.format_param_value([1, 2, 3])) == """
        bins = Parameter([1, 2, 3])
        """

        source = """
        my_group = MyGroup(; bins=[0.0])
        """
        @test edit.replace_constructor_kwarg(source, "my_group", "bins",
                                            edit.format_param_value([1.5, 2.0])) == """
        my_group = MyGroup(; bins=[1.5, 2.0])
        """
    end

    @testset "Edit string group parameter" begin
        # Replace an existing string kwarg on a generic group constructor
        source = """
        my_group = MyGroup(; label="old", count=3)
        """
        @test edit.replace_constructor_kwarg(source, "my_group", "label", "\"new\"") == """
        my_group = MyGroup(; label="new", count=3)
        """

        # Append the kwarg when the group has no parameter section yet
        source = """
        my_group = MyGroup()
        """
        @test edit.replace_constructor_kwarg(source, "my_group", "label", "\"hello\"") == """
        my_group = MyGroup(; label="hello")
        """

        # Strings with quotes and backslashes round-trip through escape_string
        new_value = "with \"quotes\" and \\ slash"
        source = """
        my_group = MyGroup(; label="plain")
        """
        @test edit.replace_constructor_kwarg(source, "my_group", "label",
                                            "\"$(escape_string(new_value))\"") == """
        my_group = MyGroup(; label="with \\"quotes\\" and \\\\ slash")
        """
    end

    @testset "Edit postprocessor parameter" begin
        source = """
        @Variable function foo(x -> karabo"A/B.c")
            @postprocess Histogram1D(nbins=5)
            @postprocess "fit" Mean() name="m"
            x
        end
        """
        pp_names = ["foo.histogram", "foo.fit.m"]
        set_kwarg(pp_name, kwarg, value) = edit.replace_postprocess_kwarg(source, "foo", pp_names, pp_name, kwarg, value)

        @test occursin("Histogram1D(nbins=10)", set_kwarg("foo.histogram", "nbins", "10"))
        @test occursin("Mean(; dims=[2]) name=\"m\"", set_kwarg("foo.fit.m", "dims", edit.format_param_value(Context.OptionalDims([2]))))

        # A postprocessor list that doesn't match the source is left alone
        @test_logs (:warn, r"Could not find the @postprocess") begin
            @test edit.replace_postprocess_kwarg(source, "foo", ["foo.mean"], "foo.mean", "dims", "[2]") == source
        end
    end

    @testset "Add variable" begin
        variable_spec(origin) = Context.VariableSpec("scan", Context.VariableKind_Variable, origin,
                                                     Context.OrderedDict{String, Dependency}(),
                                                     String[], String[],
                                                     Context.OrderedDict{Symbol, Context.Parameter}())
        group_spec(origin, params) = Context.VariableSpec("MyGroup", Context.VariableKind_Group,
                                                          origin,
                                                          Context.OrderedDict{String, Dependency}(),
                                                          String[], String[], params)
        # Adds to whatever `source` currently holds
        add(spec, name; deps=Context.OrderedDict{String, Dependency}(),
            params=Context.OrderedDict{Symbol, Context.Parameter}()) =
            edit.add_variable_source(source, spec, name, deps, params)

        source = """
        @Variable foo -> karabo"A/B.prop"
        """

        # A variable's wired deps become overrides on the origin reference; Karabo,
        # variable and subvariable deps each get their own source form.
        deps = Context.OrderedDict("x" => karabo"C/D.prop",
                                   "y" => Dependency("foo"),
                                   "z" => Context.subvariable_dependency("foo", "mean"))
        @test add(variable_spec("XfaContext.scan"), "my_scan"; deps) == """
        @Variable foo -> karabo"A/B.prop"

        @Variable my_scan -> XfaContext.scan(x -> karabo"C/D.prop", y -> foo, z -> foo.mean)
        """

        # Without an origin the variable is defined as a function returning its dependency
        @test add(variable_spec(""), "camera"; deps=Context.OrderedDict("data" => karabo"CAM/DET:output[data.image]")) == """
        @Variable foo -> karabo"A/B.prop"

        @Variable function camera(data -> karabo"CAM/DET:output[data.image]")
            data
        end
        """

        # Sources without a topic get one, the rest are left alone
        @test edit.add_karabo_topics("""
        @Variable foo -> karabo"A/B.prop"
        @Variable bar -> karabo"SA2//C:out[d]"
        g = Group(; s=karabo"D/E.prop")
        """, "SA1") == """
        @Variable foo -> karabo"SA1//A/B.prop"
        @Variable bar -> karabo"SA2//C:out[d]"
        g = Group(; s=karabo"SA1//D/E.prop")
        """

        # Unwired and group deps are left off, so a bare reference is emitted
        deps = Context.OrderedDict("x" => Dependency(""),
                                   "group" => Context.group_dependency(Context.RectROI))
        @test add(variable_spec("XfaContext.scan"), "my_scan"; deps) == """
        @Variable foo -> karabo"A/B.prop"

        @Variable my_scan -> XfaContext.scan
        """

        # An origin from a module that isn't in scope gets an import, inserted
        # after the last existing one. XfaContext is always in scope, so it doesn't.
        source = """
        using XfaContext: Dependency
        import Foo

        @Variable foo -> karabo"A/B.prop"
        """
        @test add(variable_spec("XfaEngine.scan"), "my_scan") == """
        using XfaContext: Dependency
        import Foo
        using XfaEngine: XfaEngine

        @Variable foo -> karabo"A/B.prop"

        @Variable my_scan -> XfaEngine.scan
        """
        @test add(variable_spec("XfaContext.scan"), "my_scan") == """
        using XfaContext: Dependency
        import Foo

        @Variable foo -> karabo"A/B.prop"

        @Variable my_scan -> XfaContext.scan
        """

        # `using X: X`, `import X` and `using X` bind X, `using X: name` doesn't
        for stmt in ("using Foo: Foo", "import Foo", "using Foo")
            @test edit.ensure_import("$(stmt)\n", "Foo.bar") == "$(stmt)\n"
        end
        @test edit.ensure_import("using Foo: bar\n", "Foo.bar") == "using Foo: bar\nusing Foo: Foo\n"
        @test edit.ensure_import("x = 1\n", "Foo.bar") == "using Foo: Foo\n\nx = 1\n"

        # Groups become a constructor call; only wired deps and parameters edited
        # away from the spec's default are passed as kwargs.
        params = Context.OrderedDict(:threshold => Context.Parameter(800.0),
                                     :label => Context.Parameter("old"))
        spec = group_spec("MyLib.MyGroup", params)
        source = """
        @Variable foo -> karabo"A/B.prop"
        """
        @test add(spec, "my_group";
                  deps=Context.OrderedDict("x" => karabo"C/D.prop", "y" => Dependency("foo")),
                  params=Context.OrderedDict(:threshold => Context.Parameter(900.0),
                                             :label => Context.Parameter("old"))) == """
        using MyLib: MyLib

        @Variable foo -> karabo"A/B.prop"

        my_group = MyLib.MyGroup(; x=karabo"C/D.prop", y=Dependency("foo"), threshold=900.0)
        """

        # A group with nothing wired or edited falls back to the constructor defaults
        @test add(spec, "my_group"; params=deepcopy(params)) == """
        using MyLib: MyLib

        @Variable foo -> karabo"A/B.prop"

        my_group = MyLib.MyGroup()
        """

        # An edited parameter whose value has no source representation is an error
        unwritable = Context.OrderedDict(:threshold => Context.Parameter(800.0),
                                         :label => Context.Parameter(Dict("a" => 1)))
        @test_throws "Cannot represent parameter 'label'" add(spec, "my_group"; params=unwritable)
    end

    @testset "Remove variable" begin
        # Every definition form is removed whole, and the surviving neighbours
        # keep a blank line between them
        source = """
        my_group = MyGroup(; x=karabo"A/B.prop")

        @Variable function foo(x -> my_group.thing)
            return x
        end

        @Variable bar -> karabo"C/D.prop"
        """
        @test edit.remove_variable_source(source, "foo") == """
        my_group = MyGroup(; x=karabo"A/B.prop")

        @Variable bar -> karabo"C/D.prop"
        """
        @test edit.remove_variable_source(source, "my_group") == """
        @Variable function foo(x -> my_group.thing)
            return x
        end

        @Variable bar -> karabo"C/D.prop"
        """
        @test edit.remove_variable_source(source, "bar") == """
        my_group = MyGroup(; x=karabo"A/B.prop")

        @Variable function foo(x -> my_group.thing)
            return x
        end
        """

        # Removing the only declaration empties the file
        @test edit.remove_variable_source("@Variable bar -> karabo\"C/D.prop\"\n", "bar") == ""

        @test_throws "Could not find a definition for 'nonexistent'" edit.remove_variable_source(source, "nonexistent")
    end

    @testset "Replace parameter" begin
        source = raw"""
        threshold = Parameter(1.0)
        scale = Parameter(identity, 1.0)
        m = Mover()

        @Variable function foo(x -> karabo"A/B.c")
            @postprocess Histogram1D(nbins=5)
            @parameter k = 1
            @parameter offset = Parameter{Int}(; optional=true)
            x
        end

        @Variable bar -> foo
        """
        pps = Dict("foo" => ["foo.histogram"])
        dag = Dict("foo" => nothing, "bar" => nothing)

        # A reference shares foo's definition, so it isn't written
        @test edit.replace_parameter(source, "bar.k", 2, pps, dag) == source

        source = edit.replace_parameter(source, "threshold", 2.5, pps, dag)
        source = edit.replace_parameter(source, "scale", 2.0, pps, dag)
        source = edit.replace_parameter(source, "m.motor", karabo"MOTOR.pos", pps, dag)
        source = edit.replace_parameter(source, "foo.histogram.nbins", 10, pps, dag)
        source = edit.replace_parameter(source, "foo.k", 2, pps, dag)
        source = edit.replace_parameter(source, "foo.offset", 3, pps, dag)
        @test source == raw"""
        threshold = Parameter(2.5)
        scale = Parameter(identity, 2.0)
        m = Mover(; motor=karabo"MOTOR.pos")

        @Variable function foo(x -> karabo"A/B.c")
            @postprocess Histogram1D(nbins=10)
            @parameter k = 2
            @parameter offset = Parameter{Int}(; optional=true, value=3)
            x
        end

        @Variable bar -> foo
        """

        # Values with no source representation are left out
        @test_logs (:warn, r"Cannot write") @test edit.replace_parameter(source, "threshold", Dict("a" => 1), pps, dag) == source
    end

    @testset "Set DAMNIT entries" begin
        entries = [Context.DamnitEntry("foo", nothing), Context.DamnitEntry("bar.*", Context.SaveMode_Last)]

        # Defined at the end if it isn't already, sorted by pattern
        @test edit.set_damnit_entries("@Variable foo -> karabo\"A/B.c\"\n", entries) == """
        @Variable foo -> karabo"A/B.c"

        const DAMNIT_VARIABLES = ["bar.*" => :last, "foo"]
        """

        # Replaced in place otherwise, even if it isn't a list literal, and
        # written one entry per line if it doesn't fit on one
        @test edit.set_damnit_entries("DAMNIT_VARIABLES = names() # comment\n", Context.DamnitEntry[]) ==
            "DAMNIT_VARIABLES = [] # comment\n"
        long_entries = [Context.DamnitEntry("a_long_variable_name_$(i)", nothing) for i in 1:4]
        @test edit.set_damnit_entries("const DAMNIT_VARIABLES = []\n", long_entries) == """
        const DAMNIT_VARIABLES = [
            "a_long_variable_name_1",
            "a_long_variable_name_2",
            "a_long_variable_name_3",
            "a_long_variable_name_4",
        ]
        """
    end
end

@testset "Context builtins" begin
    @testset "KaraboBridge" begin
        port = getavailableport(42000)
        address = "tcp://localhost:$(port)"
        bridge_server = KaraboBridgeServer(address)
        KaraboBridge.startbridge(bridge_server)

        ctx = Context.load_from_string("""
        bridge = KaraboInput(; trainmatcher=KaraboDevice("MATCHER"), sources=["foo.x"])
        bridge._mock_sources = SourceInfo[]
        bridge.manual_configuration[] = true
        bridge.address[] = "$(address)"

        @Variable foo -> karabo"foo.x"
        """; prelude=KARABO_PRELUDE)

        # Make a mock engine so we can use the mock webproxy
        webproxies = Dict("localhost" => XfaEngine.WebProxy("localhost:8484"))
        XfaEngine.current_engine_state = XfaEngine.EngineState(; webproxies)

        # Simple example with two trains of data, whose timestamps are passed on
        metadata(tid) = Dict("foo" => Dict("source" => "foo", "timestamp" => 100.0 + tid, "timestamp.tid" => tid))
        put!(bridge_server, Dict("foo" => Dict("x" => 42.0)), metadata(0))
        put!(bridge_server, Dict("foo" => Dict("x" => 40.0)), metadata(1))
        mock_webproxy(8484, port) do
            Context.run(ctx) do
                @test timedwait(() -> isready(ctx.stream_output), 5) == :ok
                @test take!(ctx.stream_output) == VariableData(; tid=0, name="foo", data=42.0, timestamp=100.0)

                @test timedwait(() -> isready(ctx.stream_output), 5) == :ok
                @test take!(ctx.stream_output) == VariableData(; tid=1, name="foo", data=40.0, timestamp=101.0)
            end
        end
        close(bridge_server)

        # Stopping the pipeline again shouldn't do anything
        Context.stop_pipeline(ctx)

        # We should be able to start the same context again
        bridge_server = KaraboBridgeServer("tcp://localhost:$(port)")
        KaraboBridge.startbridge(bridge_server)
        put!(bridge_server, Dict("foo" => Dict("x" => 38.0)), metadata(0))
        mock_webproxy(8484, port) do
            Context.run(ctx) do
                @test timedwait(() -> isready(ctx.stream_output), 5) == :ok
                @test take!(ctx.stream_output) == VariableData(; tid=0, name="foo", data=38.0, timestamp=100.0)
            end
        end

        close(bridge_server)
    end
end

@testset "Subscription filtering" begin
    @test is_scalar_data(1.0)
    @test is_scalar_data("foo")
    @test is_scalar_data(fill(1.0))
    @test !is_scalar_data([1, 2, 3])

    state = EngineState()
    cache() = Dict{String, Tuple{Float64, VariableData}}()
    sub(pairs::Pair{String, <:Real}...) = Dict{String, Float64}(pairs...)

    # Scalars always pass through. Non-compressible arrays (Int, length below
    # the compression threshold) round-trip raw when subscribed, and become
    # ArrayMetadata when not.
    scalar = VariableData(0, "s", 42)
    array = VariableData(0, "a", [1, 2, 3])
    @test build_client_view!(state, scalar, sub(), cache()) === scalar
    f = build_client_view!(state, array, sub(), cache())
    @test f.data isa ArrayMetadata
    @test f.data.eltype === Int
    @test f.data.size == [3]
    @test build_client_view!(state, array, sub("a" => -1), cache()) === array

    # Subvariables follow the same rule under their qualified name. The
    # subvariables dict is keyed by the qualified name (as produced by
    # @add_subvariable), and subscriptions must look it up under that same key.
    bar = VariableData(; tid=0, name="p", data=[1, 2],
                          subvariables=Dict{String, Any}(
                              "p.scalar" => VariableData(0, "p.scalar", 1.5),
                              "p.arr" => VariableData(0, "p.arr", [4, 5])))
    f = build_client_view!(state, bar, sub(), cache())
    @test f.data isa ArrayMetadata
    @test keyset(f.subvariables) == Set(["p.scalar", "p.arr"])
    @test f.subvariables["p.scalar"].data == 1.5
    @test f.subvariables["p.arr"].data isa ArrayMetadata

    # Subscribing to the qualified subvariable name delivers the real array.
    f = build_client_view!(state, bar, sub("p.arr" => -1), cache())
    @test f.data isa ArrayMetadata
    @test f.subvariables["p.arr"].data == [4, 5]

    # Subscribing to the bar does not implicitly subscribe its subvariables.
    f = build_client_view!(state, bar, sub("p" => -1), cache())
    @test f.data == [1, 2]
    @test f.subvariables["p.arr"].data isa ArrayMetadata

    # Re-prepending the bar name (the historical bug) would look up
    # "p.p.arr" and miss the subscription — make sure that doesn't happen.
    f = build_client_view!(state, bar, sub("p.p.arr" => -1), cache())
    @test f.subvariables["p.arr"].data isa ArrayMetadata

    # Compressible payload: a long enough Float array triggers ZFP. With two
    # clients sharing the same k the cache reuses the compressed view.
    big = VariableData(; tid=0, name="big", data=randn(Float64, 600))
    c = cache()
    a = build_client_view!(state, big, sub("big" => -1), c)
    b = build_client_view!(state, big, sub("big" => -1), c)
    @test a.data isa CompressedArray
    @test a === b

    # A different k recompresses and overwrites the cache slot.
    d = build_client_view!(state, big, sub("big" => 0.5), c)
    @test d.data isa CompressedArray
    @test d !== a
    @test c["big"][1] == 0.5

    # A variable that opted out of lossy compression is compressed losslessly
    # regardless of the client's requested k.
    traces = rand(300, 2)
    exact = VariableData(; tid=0, name="traces", data=traces, compress=false)
    v = build_client_view!(state, exact, sub("traces" => 0.5), c)
    @test v.data isa CompressedArray
    @test c["traces"][1] == 0  # lossless, not the requested lossy k
    @test decompress_array(ZfpWorkspace(), v.data) == traces
end

@testset "Serialization" begin
    ctx = Context.load_from_string(raw"""
        using Main.PostprocessorLibrary: TestMean, TestWindow

        bridge = KaraboInput(; trainmatcher=KaraboDevice(""))
        bridge._mock_sources = SourceInfo[]

        period = Parameter(2π)
        roi = Parameter(Context.RectROI())

        @Group struct Resettable
            reset::Callback = Callback("Reset", Returns(nothing))
        end
        resettable = Resettable()

        @Variable xgm -> karabo"xgm.intensity"

        @Variable function foo() 42 end

        @Variable function bar(data -> xgm)
            @add_subvariable("max_data", max(data))
            @postprocess(TestWindow(; size=5))
            @postprocess "max_data" TestMean() name="avg"
            @display roi
            mean(data)
        end

        const DAMNIT_VARIABLES = ["bar.max*", "foo" => :last]
        """; prelude=KARABO_PRELUDE)

    @test Context.to_dict(ctx) == Dict("inputs" => Dict("bridge.stream" => ["bridge"]),
                                       "input_topics" => Dict("bridge.stream" => nothing),
                                       "groups" => ["bridge", "resettable"],
                                       "dag" =>          Dict("xgm" => OD("data" => karabo"xgm.intensity"),
                                                              "foo" => OD(),
                                                              "bar" => OD("data" => Dependency("xgm"))),
                                       "subvariables" => Dict("xgm" => [],
                                                              "foo" => [],
                                                              "bar" => ["bar.max_data", "bar.max_data.avg", "bar.window"]),
                                       "postprocessors" => Dict("bar" => ["bar.window", "bar.max_data.avg"]),
                                       "postprocessor_origins" => Dict("bar.window" => "Main.PostprocessorLibrary.TestWindow",
                                                                       "bar.max_data.avg" => "Main.PostprocessorLibrary.TestMean"),
                                       "displays" => Dict("bar" => ["roi"]),
                                       "origins" => Dict("xgm" => "xgm",
                                                         "foo" => "foo",
                                                         "bar" => "bar",
                                                         "bridge" => "XfaEngine.KaraboInput",
                                                         "bridge.stream" => "XfaEngine.stream",
                                                         "resettable" => "Resettable"),
                                       "parameters" => Dict("period" => Parameter("period", 2π),
                                                            "roi" => Parameter("roi", Context.RectROI()),
                                                            "bar.window.size" => Parameter("bar.window.size", 5),
                                                            "bridge.address" => Parameter("bridge.address", ""),
                                                            "bridge.trainmatcher" => Parameter("bridge.trainmatcher", KaraboDevice("", "")),
                                                            "bridge.track_daq" => Parameter{KaraboDevice}(; name="bridge.track_daq"),
                                                            "bridge.manual_configuration" => Parameter("bridge.manual_configuration", false),
                                                            "bridge.offline" => Parameter("bridge.offline", false),
                                                            "bridge.proposal" => Parameter("bridge.proposal", 0),
                                                            "bridge.run" => Parameter("bridge.run", 0),
                                                            "bridge.run_directory" => Parameter("bridge.run_directory", ""),
                                                            "bridge.rate" => Parameter("bridge.rate", 10.0)),
                                       "displayables" => Dict("bridge.progress" => Context.Displayable(; name="bridge.progress", value=(0, 0)),
                                                              "bridge.daq_status" => Context.Displayable(; name="bridge.daq_status", value=(0, 0, ""))),
                                       "callbacks" => OD("resettable.reset" => "Reset"),
                                       "dep_to_input" => Dict("xgm.intensity" => "bridge.stream"),
                                       "group_parameter_args" => Dict(),
                                       "damnit_entries" => [Context.DamnitEntry("bar.max*", nothing),
                                                            Context.DamnitEntry("foo", Context.SaveMode_Last)],
                                       "saved_outputs" => ["bar.max_data", "bar.max_data.avg", "foo"],
                                       "path" => "")

    # Group variables that reference a group Parameter field record the
    # arg_name -> field mapping so the client can rewrite the right kwarg.
    ctx = Context.load_from_string(raw"""
        @Group mutable struct Foo
            source::Parameter{Dependency}
        end

        @Variable function foo(::Foo, data -> Foo.source)
            data
        end

        foo_group = Foo(; source=karabo"motor1.pos")
        """)
    @test Context.to_dict(ctx)["group_parameter_args"] ==
        Dict("foo_group.foo" => Dict("data" => "source"))

    # A reference to another variable of the same group has no kwarg to rewrite.
    ctx = Context.load_from_string(raw"""
        @Group struct Foo end

        @Variable function producer(::Foo)
            @add_subvariable("sub", 1)
            42
        end

        @Variable function consumer(::Foo, whole -> Foo.producer, part -> Foo.producer.sub)
            (whole, part)
        end

        foo_group = Foo()
        """)
    @test Context.to_dict(ctx)["group_parameter_args"] == Dict()

    # Subvariables of a grouped variable must be reported under the
    # group-qualified DAG name, not the bare function name. The client uses
    # these strings to build output-pin IDs; if they're not remapped the
    # downstream link's start_id won't match any pin.
    ctx = Context.load_from_string(raw"""
        @Group struct G end

        @Variable function gv(::G)
            @add_subvariable("sub", 1)
            0
        end

        g = G()
        """)
    @test Context.to_dict(ctx)["subvariables"]["g.gv"] == ["g.gv.sub"]
end

@testset "ZfpWorkspace" begin
    ws = ZfpWorkspace()

    @testset "should_compress" begin
        @test should_compress(zeros(600))
        @test should_compress(rand(UInt8, 500))
        @test !should_compress(zeros(100))
        @test !should_compress("string")
        @test !should_compress(zeros(Bool, 600))
    end

    # k=0 requests lossless compression; zfp's reversible mode reconstructs
    # floats bit-for-bit.
    @testset "Float round-trip (all finite)" begin
        for T in (Float32, Float64), shape in ((1000,), (40, 40))
            arr = randn(T, shape)
            ca = compress_array(ws, arr; k=0)
            @test isnothing(ca.nonfinite_mask)
            @test ca.original_eltype === T && Tuple(ca.shape) == shape
            out = decompress_array(ws, ca)
            @test eltype(out) === T && size(out) == shape
            @test out == arr
        end
    end

    @testset "Float round-trip with non-finites" begin
        a = rand(Float32, 2000)
        a[10] = NaN32
        a[100] = Inf32
        a[200] = -Inf32
        a[1500] = NaN32

        ca = compress_array(ws, a; k=0)
        @test !isnothing(ca.nonfinite_mask)
        out = decompress_array(ws, ca)
        @test isnan(out[10]) && out[100] == Inf32 && out[200] == -Inf32 && isnan(out[1500])
        fin = isfinite.(a)
        @test a[fin] == out[fin]
    end

    # Integers are staged through a float intermediate and rounded back; k=0
    # round-trips them exactly.
    @testset "Low-bit int round-trip" begin
        for T in (Int8, UInt8, Int16, UInt16)
            arr = T.(rand(0:50, 800))
            ca = compress_array(ws, arr; k=0)
            @test ca.original_eltype === T
            out = decompress_array(ws, ca)
            @test eltype(out) === T && out == arr
        end
    end

    # The Float64 intermediate covers the whole Int32 range exactly, so even
    # the type extremes survive a lossless round-trip (no clamping).
    @testset "Native int round-trip" begin
        arr = Int32[0, 1, -2, typemax(Int32), typemin(Int32), 100, rand(-100:100, 1000)...]
        ca = compress_array(ws, arr; k=0)
        @test ca.original_eltype === Int32
        @test decompress_array(ws, ca) == arr
    end

    @testset "decompress_array! into provided buffer" begin
        arr = randn(Float64, 800)
        ca = compress_array(ws, arr; k=0)
        out = allocate_array(ca)
        @test eltype(out) === Float64 && size(out) == size(arr)
        decompress_array!(ws, out, ca)
        @test maximum(abs, arr - out) < 1e-2

        @test_throws ArgumentError decompress_array!(ws, zeros(Float32, 800), ca)
        @test_throws DimensionMismatch decompress_array!(ws, zeros(801), ca)
    end

    # DimArrays compress their parent array and ship the dimension info so the
    # client can rebuild the DimArray after decompression.
    @testset "DimArray round-trip" begin
        parent_data = randn(Float64, 30, 40)
        da = DimArray(parent_data, (DD.Y(1:30), DD.X(101:140));
                      name="image", metadata=Dict(:units => "eV"))

        @test should_compress(da)
        ca = compress_array(ws, da; k=0)
        @test !isnothing(ca.dims)
        @test ca.dims.dim_names == [:Y, :X]
        @test ca.dims.name == "image" && ca.dims.metadata[:units] == "eV"

        out = decompress_array(ws, ca)
        @test out isa DD.DimArray
        @test DD.name(out) == "image" && DD.metadata(out)[:units] == "eV"
        @test DD.dims(out) == DD.dims(da)
        @test maximum(abs, parent(da) - parent(out)) < 1e-2

        # No-dims CompressedArrays pass through restore_dims unchanged.
        plain = compress_array(ws, randn(600))
        @test restore_dims(allocate_array(plain), plain) isa Vector{Float64}
    end
end

@testset "GuiLogger" begin
    # Only info and above are kept, and only consecutive repeats with the
    # same variable, message, values and exception are merged.
    logger = engine.GuiLogger()
    thrower1() = error("same")
    thrower2() = error("same")
    log_failed(value) = @error "Failed" value
    with_logger(logger) do
        @debug "Ignored"
        for (name, tid, msg) in [("x", 1, "a"), ("x", 2, "a"), ("y", 3, "a"), ("x", 4, "a"), ("x", 5, "b")]
            @with Context.Meta.name => name Context.Meta.tid => tid @warn "Warning" exception=ErrorException(msg)
        end
        # The same exception thrown from a different place isn't merged
        for f in (thrower1, thrower1, thrower2)
            try
                f()
            catch ex
                @error "Failed" exception=(ex, catch_backtrace())
            end
        end
        log_failed(2)
        log_failed(1)
        @with engine.in_log_broadcast => true @error "Suppressed"
    end

    records = engine.take_pending!(logger)
    @test [(r.variable, r.tid, r.count) for r in records] ==
        [("x", 2, 2), ("y", 3, 1), ("x", 4, 1), ("x", 5, 1), ("", -1, 2), ("", -1, 1), ("", -1, 1), ("", -1, 1)]
    @test records[4].details == "b"
    @test contains(records[6].details, "thrower2")
    @test [r.details for r in records[7:8]] == ["value = 2", "value = 1"]
    @test isempty(engine.take_pending!(logger))
    @test engine.log_history(logger) == records

    # Repeats spanning two takes are merged in the history
    with_logger(() -> log_failed(1), logger)
    @test only(engine.take_pending!(logger)).count == 1
    history = engine.log_history(logger)
    @test length(history) == length(records)
    @test history[end].count == 2

    # Errors from a variable's task are attributed to the variable
    ctx = Context.load_from_string("""
    @Input function input(::Context.MockInput, output)
        for tid in 1:3
            put!(output, (tid, nothing, Dict("foo" => Dict("bar" => tid))))
        end
    end
    i = Context.MockInput()

    @Variable function failing(data -> karabo"foo.bar")
        error("boom")
    end
    """)
    logger = engine.GuiLogger()
    with_logger(logger) do
        Context.run(ctx) do
            @test timedwait(() -> !isopen(ctx.stream_output), 5) == :ok
        end
    end

    failures = filter(r -> r.variable == "failing", engine.take_pending!(logger))
    @test sum(r.count for r in failures) == 3
    @test all(r -> contains(r.details, "boom"), failures)
end

end
