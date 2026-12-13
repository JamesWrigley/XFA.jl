module XfaEngine

# The pipeline core. `Context` is kept as a back-compat alias for the module so
# existing `Context.foo` references (here and in macro-generated code) resolve.
using XfaContext
using XfaContext: ContextState, VariableData, ArrayMetadata, KaraboDevice, @Group, @Input, Parameter, Displayable, Maybe
const Context = XfaContext

include("zfp_workspace.jl")
include("karabo_bridge.jl")

import TOML
import Glob
include("settings.jl")
include("protocol.jl")

using .KaraboBridge: KaraboBridgeClient, BufferPool, BridgePattern_REP, parse_bridge_pattern
include("webproxy.jl")
include("context_edit.jl")

import TOML
import Sockets
import Sockets: listen, close, @ip_str
import DistributedNext: @everywhere, @fetchfrom, workers, procs
using Serialization

import HTTP
import HTTP: WebSockets
import Revise
using DimensionalData: DimArray

using .Protocol
using .ZfpWorkspaces: ZfpWorkspace, CompressedArray, compress_array, should_compress
using Accessors: @set, setproperties

# The KaraboInput @Group/@Input lives here (not in Context) because it depends
# on the engine's webproxy/device discovery and the ZMQ KaraboBridge transport.
include("karabo_input.jl")

using Base.CoreLogging: AbstractLogger, LogLevel, Debug, Info, Warn, @logmsg, global_logger
using Base.ScopedValues: ScopedValue, @with
using DataStructures: CircularBuffer
using FileWatching: watch_file
using Artifacts: Artifacts
using LoggingExtras: TeeLogger
include("gui_logger.jl")


"""Find the closest available port to `port_hint`."""
function getavailableport(port_hint; interface=ip"0.0.0.0")
    port_range_end = min(65535, port_hint + 5000)
    available_port = -1

    for port in port_hint:port_range_end
        try
            s = listen(interface, port)
            close(s)
            return port
        catch
            continue
        end
    end

    error("Could not find an available port between $(port_hint) and $(port_range_end)")
end

# function heartbeat(state::ClientState)
#     while !WebSockets.isclosed(state.websocket)
#         WebSockets.send(state.websocket, "ping")
#         sleep(5)
#     end
# end

@kwdef mutable struct ClientState
    websocket::WebSockets.WebSocket
    last_heartbeat::Float64
    handler_task::Union{Task, Nothing} = nothing
    # heartbeat_task::Task

    # Fully-qualified names of array-valued variables this client wants
    # forwarded, mapped to the noise multiplier k (0 lossless, -1 for default).
    # Updated via `SetVariableSubscriptions`.
    subscriptions::Dict{String, Float64} = Dict{String, Float64}()

    # Set once broadcast_logs() has sent the log history
    logs_seeded::Bool = false
end

@kwdef mutable struct EngineState
    websocket_port::Int = -1
    karabo_bridge_port::Int = -1
    websocket_listener_task::Union{Task, Nothing} = nothing
    clients::Dict{String, ClientState} = Dict()

    webproxies::Dict{String, WebProxy} = Dict()
    routing_rules::Vector{RoutingRule} = RoutingRule[]
    remap_rules::Vector{RemapRule} = copy(BUILTIN_REMAP_RULES)

    ctx::ContextState = ContextState()
    # Keeps the pipeline running across rewires, see start_pipeline(::EngineState).
    pipeline_task::Union{Task, Nothing} = nothing
    stop_requested::Bool = false

    # One zfp workspace per qualified variable name. Sized to the variable's
    # data on first use and reused across trains; switching k on the
    # same variable just runs zfp again over the same buffers.
    zfp_workspaces::Dict{String, ZfpWorkspace} = Dict{String, ZfpWorkspace}()

    channel_stats_task::Union{Task, Nothing} = nothing
    context_watch_task::Union{Task, Nothing} = nothing

    gui_logger::GuiLogger = GuiLogger()
    previous_logger::Union{AbstractLogger, Nothing} = nothing
    log_broadcast_task::Union{Task, Nothing} = nothing

    stop_event::Base.Event = Base.Event()
    stop_task::Union{Task, Nothing} = nothing
end

current_engine_state::Union{EngineState, Nothing} = nothing

# 0-D values (numbers, strings, scalar arrays) are cheap to ship and always
# forwarded; multi-element arrays must be opted into via subscription.
is_scalar_data(x) = !(x isa AbstractArray) || ndims(x) == 0

# Sentinel k used to cache the metadata-only view of a non-subscribed array
# payload. Real k values are finite (>= -1), so -Inf never collides with a real
# client request while still comparing equal for cache hits.
const METADATA_K = -Inf

# Build (or fetch from `cache`) the per-client view of a single (sub)variable:
# scalars pass through, non-subscribed arrays become ArrayMetadata, subscribed
# compressible arrays become a CompressedArray at the requested k, and
# subscribed non-compressible arrays pass through raw. The cache stores at most
# one (k, VariableData) per qualified name; if a client asks for a different k
# than the cached one we just recompress and overwrite.
function client_view_for(state::EngineState, variable::VariableData, qualified::String,
                         subscriptions::Dict{String, Float64},
                         cache::Dict{String, Tuple{Float64, VariableData}})
    data = @invokelatest Context.unwrap_python(variable.data)
    requested = get(subscriptions, qualified, nothing)

    k = if is_scalar_data(data)
        nothing
    elseif isnothing(requested)
        METADATA_K
    elseif should_compress(data)
        # Compress losslessly (k=0) when the variable opted out of lossy
        # compression. A client that needs exact data (e.g. to plot a matrix
        # as lines) requests k=0 itself.
        variable.compress ? requested : 0.0
    else
        nothing
    end

    if !isnothing(k)
        hit = get(cache, qualified, nothing)
        if !isnothing(hit) && hit[1] == k
            return hit[2]
        end
    end

    new_data = if k == METADATA_K
        ArrayMetadata(eltype(data), collect(size(data)))
    elseif !isnothing(k)
        ws = get!(() -> ZfpWorkspace(), state.zfp_workspaces, qualified)
        compress_array(ws, data; k)
    else
        data
    end

    view = if new_data === variable.data
        variable
    else
        @set variable.data = new_data
    end

    if !isnothing(k)
        cache[qualified] = (k, view)
    end
    return view
end

# Build a TrainData payload for one client by composing per-(sub)variable views
# from the shared cache. Falls through to the parent's existing subvariables
# dict when nothing actually changed for any subvar (avoids an allocation).
function build_client_view!(state::EngineState, variable::VariableData,
                            subscriptions::Dict{String, Float64},
                            cache::Dict{String, Tuple{Float64, VariableData}})
    parent_view = client_view_for(state, variable, variable.name, subscriptions, cache)

    if isempty(variable.subvariables)
        return parent_view
    end

    new_subvars = Dict{String, Any}()
    any_changed = false
    for (qualified, subvar) in variable.subvariables
        sub_view = client_view_for(state, subvar, qualified, subscriptions, cache)
        any_changed |= sub_view !== subvar
        new_subvars[qualified] = sub_view
    end

    if !any_changed && parent_view === variable
        return variable
    end

    return @set parent_view.subvariables = new_subvars
end

function forward_output(state::EngineState, data::VariableData, cache)
    if isnothing(data.data)
        return
    end

    empty!(cache)
    # The views may alias Python-backed arrays in `data`
    GC.@preserve data for (id, client) in state.clients
        try
            view = build_client_view!(state, data, client.subscriptions, cache)
            Protocol.server_send(client.websocket, TrainData([view]))
        catch ex
            @warn "Couldn't forward data to client '$(id)'" exception=ex
        end
    end
end

# Send `msg` to every connected client, serializing it only once. Failures are
# logged at `level`.
function broadcast_message(state::EngineState, msg::Protocol.AbstractMessage, level::LogLevel=Warn)
    bytes = Protocol.server_encode(msg)
    for (id, client) in state.clients
        try
            WebSockets.send(client.websocket, bytes)
        catch ex
            @logmsg level "Failed to broadcast $(nameof(typeof(msg))) to client '$(id)'" exception=ex
        end
    end
end

# Installed as the context's on_parameter_changed hook: broadcast an
# engine-initiated parameter change to every connected client so their GUIs
# stay in sync. Runs on proc 1 (where set_parameter calls the hook).
function broadcast_parameter_changed(state::EngineState, name, value)
    param = state.ctx.parameters[name]
    broadcast_message(state, Protocol.ParameterChanged(typeof(param)(; name, value)))
end

function save_parameter(ctx::ContextState, name, value)
    source = read(ctx.path, String)
    new_source = ContextEdit.replace_parameter(source, name, value, ctx.variable_postprocessors, ctx.dag)
    if new_source != source
        write(ctx.path, new_source)
    end
end

broadcast_displayable_changed(state::EngineState, displayable::Displayable) =
    broadcast_message(state, Protocol.DisplayableChanged(displayable))

# Resend the context to every client, e.g. after a rewire changed its edges.
broadcast_context_info(state::EngineState) =
    broadcast_message(state, ContextInfo(state.ctx, read(state.ctx.path, String)))

# Broadcast the loaded context file whenever it changes, e.g. when a client
# writes a parameter change to it. The timeout lets us notice a newly loaded
# context or a shutdown.
function watch_context_file(state::EngineState)
    last_source = ""
    while !state.stop_event.set
        path = state.ctx.path
        try
            if isempty(path) || !isfile(path)
                sleep(1)
            elseif !watch_file(path, 1).timedout && isfile(path)
                source = read(path, String)
                # A single write can fire several events
                if source != last_source
                    last_source = source
                    broadcast_message(state, Protocol.ContextSource(source))
                end
            end
        catch ex
            @error "Failed to watch context file $(path)" exception=(ex, catch_backtrace())
            sleep(1)
        end
    end
end

# Start the pipeline, and the task that restarts it whenever a group rewires
# its dependencies (see Context.wait_pipeline). Starting synchronously lets
# callers report a failed start; the task only ever restarts.
function start_pipeline(state::EngineState)
    @invokelatest Context.start_pipeline(state.ctx; offline=has_offline_input(state.ctx))
    state.stop_requested = false

    state.pipeline_task = Threads.@spawn :samepool begin
        while Context.wait_pipeline(state.ctx)
            try
                @invokelatest Context.start_pipeline(state.ctx; offline=has_offline_input(state.ctx))
            catch ex
                @error "Failed to restart the pipeline after rewiring" exception=(ex, catch_backtrace())
                break
            end
            broadcast_context_info(state)
        end

        # A requested stop is acknowledged by its own handler; only a pipeline
        # that ended on its own (e.g. an offline run finishing) is unannounced.
        if !state.stop_requested
            broadcast_message(state, Stopped())
        end
    end
    errormonitor(state.pipeline_task)
end

function device_schema(ctx::ContextState, topic, name)
    if has_offline_input(ctx)
        for input_name in keys(ctx.inputs)
            group = Context.get_input_group(ctx, input_name)
            if group isa KaraboInput && any(s -> s.topic == topic && s.name == name, Context.get_sources(group))
                return @invokelatest Context.data_collection_schema(data_collection(group), name)
            end
        end
        error("No offline input serves $(topic)//$(name)")
    else
        return get_schema(KaraboDevice(topic, name))
    end
end

function has_offline_input(ctx::ContextState)
    return any(keys(ctx.inputs)) do input_name
        group = Context.get_input_group(ctx, input_name)
        group isa KaraboInput && group.offline[]
    end
end

# Stop the pipeline through its task, so the restart loop ends with it.
function stop_pipeline(state::EngineState)
    if !isnothing(state.pipeline_task)
        state.stop_requested = true
        Context.request_stop(state.ctx)
        wait(state.pipeline_task)
        state.pipeline_task = nothing
    end
end

# Periodically broadcast a snapshot of every variable channel's drop count,
# fill level, and capacity to all connected clients. Used by the GUI to color
# pipeline edges by load.
function broadcast_channel_stats(state::EngineState; period=1.0)
    stats = Dict{Tuple{String, String}, Context.ChannelStat}()

    while !state.stop_event.set
        sleep(period)
        # Re-read state.ctx each iteration — LoadContext swaps it for a fresh
        # ContextState, so capturing it outside the loop would leave us pinned
        # to the never-running default context.
        ctx = state.ctx
        # An offline run is saved after the pipeline has stopped, so keep
        # reporting while it is
        if (!ctx.is_running[] && isnothing(ctx.saving_run[])) || isempty(state.clients)
            continue
        end

        empty!(stats)
        try
            # Karabo edges are served by a two-stage channel chain
            # (input -> extractor -> consumer). Drops may land on either
            # stage, so sum both into a single edge entry keyed by
            # (dep_name, consumer); size reflects the downstream stage
            # since that's what the consumer actually sees queued.
            for (dep_name, downstream) in ctx.external_dependency_channels
                input_name = ctx.dep_to_input[dep_name]
                up = Context.channel_stat(ctx.input_variable_channels[input_name][dep_name])
                for (consumer, channel) in downstream
                    ds = Context.channel_stat(channel)
                    stats[(dep_name, consumer)] = Context.ChannelStat(up.drops + ds.drops, ds.size, ds.capacity)
                end
            end
            for (producer, downstream) in ctx.variable_channels
                for (consumer, channel) in downstream
                    stats[(producer, consumer)] = Context.channel_stat(channel)
                end
            end
        catch ex
            @warn "Failed to gather channel stats" exception=(ex, catch_backtrace())
            continue
        end

        broadcast_message(state, Protocol.PipelineStats(stats, copy(ctx.input_rates), Context.run_status(ctx)), Debug)
    end
end

# Periodically send the logs collected by the GuiLogger to all clients
function broadcast_logs(state::EngineState; period=0.3)
    @with in_log_broadcast => true while !state.stop_event.set
        sleep(period)
        records = take_pending!(state.gui_logger)
        clients = collect(values(state.clients))

        # New clients get the whole history instead, which already includes the
        # pending records, so nothing is sent twice or out of order.
        history = if any(client -> !client.logs_seeded, clients)
            log_history(state.gui_logger)
        else
            Protocol.LogRecord[]
        end

        for client in clients
            replay = !client.logs_seeded
            to_send = replay ? history : records
            client.logs_seeded = true
            if isempty(to_send)
                continue
            end

            try
                Protocol.server_send(client.websocket, Protocol.LogMessages(to_send, replay))
            catch ex
                @debug "Failed to send LogMessages to client" exception=(ex, catch_backtrace())
            end
        end
    end
end

"""Close connections to all clients and optionally the websocket listener."""
function shutdown(state::EngineState, ws_server=nothing)
    if ws_server != nothing
        close(ws_server)
    end

    stop_pipeline(state)

    for client in values(state.clients)
        close(client.websocket)
    end

    if !isnothing(state.previous_logger)
        global_logger(state.previous_logger)
    end
end

function handle_message(msg::AbstractMessage, state::EngineState, id, request_id::Union{MessageId, Nothing})
    client_state = state.clients[id]
    ws = client_state.websocket
    reply_to = request_id

    if msg isa Ping
        client_state.last_heartbeat = time()
        Protocol.server_send(ws, Pong(); reply_to)
    elseif msg isa Shutdown
        @info "Received shutdown request from client $(id)"
        shutdown(state)
        notify(state.stop_event)

    elseif msg isa GetRoutingRules
        Protocol.server_send(ws, RoutingRules(state.routing_rules); reply_to)

    elseif msg isa GetRemapRules
        Protocol.server_send(ws, RemapRules(state.remap_rules); reply_to)

    elseif msg isa GetContextInfo
        if isempty(state.ctx.path)
            Protocol.server_send(ws, Ack(); reply_to)
        else
            Protocol.server_send(ws, ContextInfo(state.ctx, read(state.ctx.path, String)); reply_to)
        end

    elseif msg isa SetRoutingRules
        state.routing_rules = msg.rules
        write_settings(; routing_rules=msg.rules)
        @info "Updated routing rules" n=length(msg.rules) path=engine_settings_path()
        Protocol.server_send(ws, Ack(); reply_to)

        # Broadcast to all clients so concurrent editors stay in sync.
        broadcast = RoutingRules(state.routing_rules)
        for (other_id, other) in state.clients
            if other_id == id
                continue
            end
            try
                Protocol.server_send(other.websocket, broadcast)
            catch ex
                @warn "Failed to broadcast routing rules to client '$(other_id)'" exception=ex
            end
        end

    elseif msg isa GetInputSources
        try
            input_sources = Dict{String, Vector{SourceInfo}}()
            for input_name in keys(state.ctx.inputs)
                group = Context.get_input_group(state.ctx, input_name)
                if !isnothing(group)
                    input_sources[input_name] = Context.get_sources(group)
                end
            end
            Protocol.server_send(ws, InputSources(input_sources); reply_to)
            @info "Responded to 'GetInputSources' from $(id)"
        catch ex
            @error "Error in 'GetInputSources', requested by $(id)" exception=(ex, catch_backtrace())
            Protocol.server_send(ws, InputSources(Protocol.ExceptionMessage(ex, catch_backtrace())); reply_to)
        end

    elseif msg isa GetDeviceSchema
        try
            schema = Dict{String, Dict}(device_schema(state.ctx, msg.topic, msg.name))
            Protocol.server_send(ws, DeviceSchema(msg.topic, msg.name, schema); reply_to)
            @info "Responded to 'GetDeviceSchema' ($(msg.topic)//$(msg.name)) from $(id)"
        catch ex
            @error "Error in 'GetDeviceSchema', requested by $(id)" exception=(ex, catch_backtrace())
            Protocol.server_send(ws, DeviceSchema(msg.topic, msg.name, Protocol.ExceptionMessage(ex, catch_backtrace())); reply_to)
        end

    elseif msg isa GetDeviceProperty
        try
            wp = get_webproxy(KaraboDevice(msg.topic, msg.device))
            value = get_property(wp, msg.device, msg.property)
            Protocol.server_send(ws, DeviceProperty(msg.topic, msg.device, msg.property, value); reply_to)
            @info "Responded to 'GetDeviceProperty' ($(msg.device).$(msg.property)) from $(id)"
        catch ex
            @error "Error in 'GetDeviceProperty', requested by $(id)" exception=(ex, catch_backtrace())
            Protocol.server_send(ws, DeviceProperty(msg.topic, msg.device, msg.property, Protocol.ExceptionMessage(ex, catch_backtrace())); reply_to)
        end
    elseif msg isa GetPackageDirs
        Protocol.server_send(ws, PackageDirs(pkgdir(XfaEngine), pkgdir(Context)); reply_to)

    elseif msg isa GetAssistantInfo
        # XfaMCP isn't a dependency of the engine but it's installed in the same
        # project. Find its pi artifact like XfaMCP.pi_path(), without loading it.
        project = dirname(Base.active_project())
        paths = [dirname(Sys.BINDIR), project, pkgdir(XfaEngine), pkgdir(Context)]
        pkg = Base.identify_package("XfaMCP")
        pi = if isnothing(pkg)
            nothing
        else
            mcp_dir = dirname(dirname(Base.locate_package(pkg)))
            push!(paths, mcp_dir)
            artifacts_toml = joinpath(mcp_dir, "Artifacts.toml")
            path = joinpath(Artifacts.artifact_path(Artifacts.artifact_hash("pi", artifacts_toml)), "pi", "pi")
            if isfile(path)
                path
            else
                nothing
            end
        end
        # The other dev'd packages, which XfaMCP's worker loads too
        manifest = Base.project_file_manifest_path(Base.active_project())
        if !isnothing(manifest)
            for (_, entries) in TOML.parsefile(manifest)["deps"]
                for entry in entries
                    if haskey(entry, "path")
                        push!(paths, normpath(joinpath(project, entry["path"])))
                    end
                end
            end
        end
        webproxies = Dict(topic => wp.address for (topic, wp) in state.webproxies)
        # The online cluster only reaches the internet through a proxy
        http_proxy = startswith(gethostname(), "exflonc") ? "http://exflproxy01:3128" : nothing
        info = AssistantInfo(joinpath(Sys.BINDIR, "julia"), project, pi, Base.DEPOT_PATH, unique(paths), webproxies,
                             http_proxy)
        Protocol.server_send(ws, info; reply_to)

    elseif msg isa GetVariables
        try
            variables = Context.available_variables()
            Protocol.server_send(ws, AvailableVariables(variables); reply_to)
            @info "Responded to 'GetVariables' from $(id)" n=length(variables)
        catch ex
            @error "Error in 'GetVariables', requested by $(id)" exception=(ex, catch_backtrace())
            Protocol.server_send(ws, AvailableVariables(Protocol.ExceptionMessage(ex, catch_backtrace())); reply_to)
        end

    elseif msg isa GetDevices
        devices = get_all_devices(state.webproxies)
        whitelisted = get_device_whitelist(state.webproxies)
        Protocol.server_send(ws, AvailableDevices(devices, whitelisted); reply_to)

    elseif msg isa LoadContext
        path = abspath(expanduser(msg.path))

        was_running = state.ctx.is_running[]
        if was_running
            stop_pipeline(state)
        end

        new_ctx_or_ex = try
            dep_router = (topic, source) -> match_rule(state.routing_rules, topic, source)
            prelude = [:(using XfaEngine: KaraboInput)]
            ctx = Context.load_from_file(path; dep_router, prelude)
            cache = Dict{String, Tuple{Float64, VariableData}}()
            ctx.on_output = data -> forward_output(state, data, cache)
            inputs = [Context.get_input_group(ctx, name) for name in keys(ctx.inputs)]

            karabo_inputs = KaraboInput[group for group in inputs if group isa KaraboInput]
            if length(unique(group.offline[] for group in karabo_inputs)) > 1
                throw(Context.XfaContextException("A context cannot mix online and offline KaraboInputs"))
            end

            ctx.on_parameter_changed = function (name, value)
                broadcast_parameter_changed(state, name, value)
                save_parameter(ctx, name, value)
            end
            ctx.on_displayable_changed = d -> broadcast_displayable_changed(state, d)
            ctx.damnit_enabled[] = state.ctx.damnit_enabled[]
            ctx
        catch ex
            @error "Loading context file at $(path) failed" exception=(ex, catch_backtrace())
            Protocol.ExceptionMessage(ex, catch_backtrace())
        end

        if new_ctx_or_ex isa ContextState
            state.ctx = new_ctx_or_ex
            start_error = nothing
            if was_running
                try
                    start_pipeline(state)
                catch ex
                    @error "Failed to restart the pipeline after loading $(path)" exception=(ex, catch_backtrace())
                    start_error = Protocol.ExceptionMessage(ex, catch_backtrace())
                end
            end

            @info "Loaded context file $(path): $(state.ctx)"
            Protocol.server_send(ws, ContextInfo(state.ctx, state.ctx.code); reply_to)

            # The context itself loaded, so the start failure is reported separately
            if !isnothing(start_error)
                Protocol.server_send(ws, Ack(start_error))
            end
        else
            Protocol.server_send(ws, ContextInfo(new_ctx_or_ex, state.ctx.is_running[], ""); reply_to)
        end
    elseif msg isa ReviseCode
        @everywhere Revise.revise()
        @info "Revised source code"
        Protocol.server_send(ws, Ack(); reply_to)
    elseif msg isa ChangeParameter
        param = msg.parameter
        try
            Context.change_parameter(state.ctx, param)
            @info "ChangeParameter of $(param.name) to $(param.value)"
            Protocol.server_send(ws, Ack(); reply_to)

            # Broadcast the new value to all clients so they stay in sync and
            # the originating client can confirm the engine accepted the value.
            broadcast_message(state, ParameterChanged(param))
        catch ex
            @error "Failed to change parameter '$(param.name)'" exception=(ex, catch_backtrace())
            Protocol.server_send(ws, Ack(Protocol.ExceptionMessage(ex, catch_backtrace())); reply_to)
        end
    elseif msg isa InvokeCallback
        try
            Context.invoke_callback(state.ctx, msg.name)
            @info "Invoked callback $(msg.name)"
            Protocol.server_send(ws, Ack(); reply_to)
        catch ex
            @error "Callback '$(msg.name)' failed" exception=(ex, catch_backtrace())
            Protocol.server_send(ws, Ack(Protocol.ExceptionMessage(ex, catch_backtrace())); reply_to)
        end
    elseif msg isa Protocol.GetRecord
        try
            # Serialized under the pause, the owner may change the record afterwards
            reply = Context.with_record(state.ctx, msg.output, msg.key) do data
                Protocol.server_encode(Protocol.Record(msg.output, msg.key, data); reply_to)
            end
            WebSockets.send(ws, reply)
        catch ex
            @error "Fetching record '$(msg.key)' of '$(msg.output)' failed" exception=(ex, catch_backtrace())
            Protocol.server_send(ws, Protocol.Record(msg.output, msg.key, Protocol.ExceptionMessage(ex, catch_backtrace()));
                                 reply_to)
        end
    elseif msg isa Start
        @info "Starting pipeline..."
        try
            start_pipeline(state)
            Protocol.server_send(ws, Ack(); reply_to)
        catch ex
                @error "Failed to start pipeline" exception=(ex, catch_backtrace())
            Protocol.server_send(ws, Ack(Protocol.ExceptionMessage(ex, catch_backtrace())); reply_to)
        end
        @info "Started"
    elseif msg isa Stop
        @info "Stopping pipeline..."
        stop_pipeline(state)
        Protocol.server_send(ws, Stopped(); reply_to)
        @info "Stopped"
    elseif msg isa SetVariableSubscriptions
        client_state.subscriptions = msg.variables
        Protocol.server_send(ws, Ack(); reply_to)
    elseif msg isa GetDamnitEnabled
        Protocol.server_send(ws, DamnitEnabled(state.ctx.damnit_enabled[]); reply_to)
    elseif msg isa SetDamnitEnabled
        state.ctx.damnit_enabled[] = msg.enabled
        write_settings(; damnit_enabled=msg.enabled)
        @info "$(msg.enabled ? "Enabled" : "Disabled") saving runs to DAMNIT"
        Protocol.server_send(ws, Ack(); reply_to)
        broadcast_message(state, DamnitEnabled(msg.enabled))
    elseif msg isa SetDamnitVariables
        try
            Context.set_damnit_entries!(state.ctx, msg.entries)
            @info "Updated DAMNIT_VARIABLES" n=length(msg.entries)
            Protocol.server_send(ws, Ack(); reply_to)
            broadcast_message(state, DamnitVariables(msg.entries, sort(keys(state.ctx.saved_outputs))))
        catch ex
            @error "Failed to update DAMNIT_VARIABLES" exception=(ex, catch_backtrace())
            Protocol.server_send(ws, Ack(Protocol.ExceptionMessage(ex, catch_backtrace())); reply_to)
        end
    elseif msg isa SetDebugMode
        @info "Setting debug mode: $(msg.enable)"
        if msg.enable
            ENV["JULIA_DEBUG"] = "XfaEngine"
        else
            delete!(ENV, "JULIA_DEBUG")
        end

        Protocol.server_send(ws, Ack(); reply_to)
    else
        @error "Received unsupported message: $(typeof(msg))"
    end
end

"""Handle a single client."""
function handle_client(state::EngineState, id)
    client_state = state.clients[id]
    ws = client_state.websocket

    # Start by sending their identifier
    WebSockets.send(ws, id)
    @info "Connected to new client: $(id) 🙋"

    try
        for msg_bytes in ws
            buffer = IOBuffer(msg_bytes)
            envelope = deserialize(buffer)::Envelope

            try
                @invokelatest handle_message(envelope.msg, state, id, envelope.id)
            catch ex
                @error "Caught exception when handling message from $(id)" exception=(ex, catch_backtrace())
            end
        end
    finally
        delete!(state.clients, id)
        @info "Disconnected from client $(id)"
    end
end

# Helper variables/functions to create amusing client IDs
const ID_PREFIXES = ["bothersome", "droopy", "deleterious", "morbid", "snobbish", "mirthful", "joyous", "blithe", "euphoric", "frolicsome"]
const ID_SUFFIXES = ["elf", "balrog", "wizard", "hobbit", "dwarf", "ent", "troll", "goblin", "tom", "dragon"]
create_id() = "$(rand(ID_PREFIXES))-$(rand(ID_SUFFIXES))"

function main(stop_event=Base.Event(); info_path=nothing, wait=true)
    websocket_port = getavailableport(1331)
    state = EngineState(; websocket_port, stop_event)
    global current_engine_state = state
    state.previous_logger = global_logger(TeeLogger(global_logger(), state.gui_logger))

    if haskey(ENV, "SASE")
        merge!(state.webproxies, Dict(instrument => WebProxy(address)
                                      for (instrument, address) in DEFAULT_WEBPROXY_ADDRESSES))
    elseif !endswith(gethostname(), ".desy.de")
        state.webproxies["localhost"] = WebProxy("localhost:8484")
    end

    loaded = load_routing_rules()
    if isnothing(loaded)
        # First run: seed one {topic, "*", first_matcher} rule per discovered
        # topic and persist, so subsequent runs read the file verbatim.
        rules = RoutingRule[]
        trainmatchers = get_all_devices(state.webproxies; classId="TrainMatcher")
        for topic in keys(state.webproxies)
            names = sort!([d.name for d in trainmatchers if d.topic == topic])
            if !isempty(names)
                push!(rules, RoutingRule(topic, "*", first(names)))
            end
        end
        write_settings(; routing_rules=rules)
        state.routing_rules = rules
        @info "Seeded routing rules" n=length(rules) path=engine_settings_path()
    else
        state.routing_rules = loaded
        @info "Loaded routing rules" n=length(loaded) path=engine_settings_path()
    end

    state.remap_rules = load_remap_rules()
    @info "Loaded remap rules" n=length(state.remap_rules) path=engine_settings_path()
    state.ctx.damnit_enabled[] = load_damnit_enabled()

    ws_server = WebSockets.listen!("0.0.0.0", state.websocket_port; maxframesize=Protocol.MAX_FRAME_SIZE) do ws
        id = create_id()
        try
            # Select their identifier
            while id in keys(state.clients)
                id = create_id()
            end

            # Create a client
            client = ClientState(; websocket=ws, last_heartbeat=time())
            state.clients[id] = client
            handle_client(state, id)
        catch ex
            if ex isa EOFError
                @info "Client $(id) disconnected"
            else
                @error "Error while handling client connecton" exception=(ex, catch_backtrace())
            end
        end
    end

    @info "Started listening on ws://$(gethostname()):$(websocket_port)"

    state.karabo_bridge_port = getavailableport(1332)

    # Write configuration
    worker_info = [(string(p), @fetchfrom p Dict("pid"      => getpid(),
                                                 "hostname" => gethostname()))
                   for p in procs()]
    worker_info = Dict(worker_info)
    worker_info["1"]["websocket-port"] = websocket_port
    worker_info["1"]["karabo-bridge-port"] = state.karabo_bridge_port

    if isnothing(info_path)
        info_path = abspath("worker-info.toml")
    else
        info_path = abspath(expanduser(info_path))
    end

    open(info_path, "w") do io
        TOML.print(io, worker_info)
    end

    @info "Wrote worker information to $(info_path)"

    state.channel_stats_task = Threads.@spawn :interactive broadcast_channel_stats(state)
    errormonitor(state.channel_stats_task)

    state.log_broadcast_task = Threads.@spawn :interactive broadcast_logs(state)
    errormonitor(state.log_broadcast_task)

    state.context_watch_task = Threads.@spawn :interactive watch_context_file(state)
    errormonitor(state.context_watch_task)

    state.stop_task = Threads.@spawn :interactive try
        Base.wait(state.stop_event)
    catch ex
        if ex isa InterruptException
            @info "Shutdown requested, shutting down..."
        else
            @error "Exception thrown in main loop: $(ex)"
        end
    finally
        shutdown(state, ws_server)
    end

    if wait
        Base.wait(state.stop_task)
        Base.wait(state.channel_stats_task)
        Base.wait(state.log_broadcast_task)
        Base.wait(state.context_watch_task)
    end

    return state
end

using PrecompileTools: @compile_workload
using Base.CoreLogging: with_logger, NullLogger

# Source discovery pulls in the webproxy/HTTP stack, which is slow to infer on
# the first context load.
precompile(Context.get_sources, (KaraboInput,))

# Note that the routing rules file is pre-written and the webproxies cleared so
# that nothing touches the network during precompilation.
@compile_workload begin
    mktempdir() do dir
        cd(dir) do
            write_settings(; routing_rules=RoutingRule[])
            with_logger(NullLogger()) do
                state = withenv("SASE" => nothing) do
                    main(Base.Event(); info_path=joinpath(dir, "worker-info.toml"), wait=false)
                end
                empty!(state.webproxies)

                # Bypass any HTTP_PROXY from the environment, it can't reach localhost
                WebSockets.open("ws://localhost:$(state.websocket_port)"; proxy=nothing,
                                maxframesize=Protocol.MAX_FRAME_SIZE) do ws
                    WebSockets.receive(ws)
                    for msg in (GetPackageDirs(), GetAssistantInfo(), GetInputSources(), GetVariables(), GetDevices(),
                                GetRoutingRules(), GetRemapRules(), GetDamnitEnabled(), GetContextInfo())
                        Protocol.client_send(ws, msg)
                        Protocol.receive(ws)
                    end
                end

                notify(state.stop_event)
                wait(state.stop_task)
                wait(state.channel_stats_task)
                wait(state.log_broadcast_task)
                wait(state.context_watch_task)
            end
        end
    end

    global current_engine_state = nothing
end

end # module XfelAnalyserEngine
