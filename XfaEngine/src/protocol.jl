module Protocol

export AbstractMessage, Ping, Shutdown,
    GetDevices, GetInputSources, LoadContext, ReviseCode,
    GetDeviceSchema, DeviceSchema,
    GetDeviceProperty, DeviceProperty,
    GetPackageDirs, PackageDirs,
    GetAssistantInfo, AssistantInfo,
    GetVariables, AvailableVariables,
    GetRoutingRules, SetRoutingRules, RoutingRules,
    GetRemapRules, RemapRules, GetContextInfo,
    SetVariableSubscriptions,
    ChangeParameter, InvokeCallback, Start, Stop,
    SetDebugMode, GetDamnitEnabled, SetDamnitEnabled, DamnitEnabled,
    SetDamnitVariables, DamnitVariables,
    Pong, AvailableDevices,
    Started, Stopped, InputSources,
    ContextInfo, ParameterChanged, DisplayableChanged, TrainData,
    PipelineStats, Ack, Envelope, MessageId, ExceptionMessage, client_send, server_send

import Serialization: serialize, deserialize

import HTTP: WebSockets

import XfaContext
using XfaContext: ContextState, VariableData, Parameter, Displayable, SourceInfo, VariableSpec, KaraboDevice
using ..XfaEngine: RoutingRule, RemapRule
using ..ZfpWorkspaces: receive_buffer
using Base.ScopedValues: @with


# Max websocket frame size for client-engine traffic. The HTTP.jl default of
# 16 MiB is too small so we effectively disable the limit.
const MAX_FRAME_SIZE = 1 << 40

abstract type AbstractMessage end

# Wraps a printed exception + stacktrace as a plain string so the client
# never has to deserialize Exception subtypes whose modules it may not have
# loaded.
struct ExceptionMessage
    text::String
end
ExceptionMessage(ex, bt) = ExceptionMessage(sprint(showerror, ex, bt))
ExceptionMessage(ex::Exception) = ExceptionMessage(sprint(showerror, ex))

# Messages that a client can send
struct Ping <: AbstractMessage end
struct Shutdown <: AbstractMessage end

struct GetDeviceSchema <: AbstractMessage
    topic::String
    name::String
end

struct GetDeviceProperty <: AbstractMessage
    topic::String
    device::String
    property::String
end

struct LoadContext <: AbstractMessage
    path::String
end

struct ReviseCode <: AbstractMessage end

struct ChangeParameter <: AbstractMessage
    parameter::Parameter
end

struct InvokeCallback <: AbstractMessage
    name::String
end

# Fetch the record `key` of `output`, listed in its `VariableData.records`
struct GetRecord <: AbstractMessage
    output::String
    key::String
end

struct GetRoutingRules <: AbstractMessage end

struct GetRemapRules <: AbstractMessage end

# Replied to with a ContextInfo, or an Ack if no context is loaded
struct GetContextInfo <: AbstractMessage end

struct SetRoutingRules <: AbstractMessage
    rules::Vector{RoutingRule}
end

# Tells the engine which array-valued variables this client wants forwarded.
# Scalar variables are always sent; everything else is suppressed unless its
# fully-qualified name (e.g. "var", "var.subvar") is a key in this dict.
# The value is the noise multiplier k for fixed-accuracy compression
# (tol = k * per-frame noise sigma); 0 means lossless and -1 means "use the
# engine default".
struct SetVariableSubscriptions <: AbstractMessage
    variables::Dict{String, Float64}
end

struct Start <: AbstractMessage end
struct Stop <: AbstractMessage end

struct SetDebugMode <: AbstractMessage
    enable::Bool
end

struct GetDevices <: AbstractMessage end

struct GetInputSources <: AbstractMessage end

struct GetPackageDirs <: AbstractMessage end

struct GetAssistantInfo <: AbstractMessage end

struct GetVariables <: AbstractMessage end

# Messages that the server can send
struct Pong <: AbstractMessage end

struct AvailableDevices <: AbstractMessage
    devices::Vector{SourceInfo}
    whitelisted::Set{KaraboDevice}
end

struct RoutingRules <: AbstractMessage
    rules::Vector{RoutingRule}
end

struct RemapRules <: AbstractMessage
    rules::Vector{RemapRule}
end

struct PackageDirs <: AbstractMessage
    engine::String
    context::String
end

# What the GUI needs to run the assistant on the engine host. `pi` is nothing
# if XfaMCP isn't installed in the engine's project. `paths` are what pi's
# sandbox must show read-only besides the depots, since they may be under $HOME:
# the Julia install, the project and the packages it may have dev'd.
# `http_proxy` is the proxy pi needs to reach its provider, if any.
struct AssistantInfo <: AbstractMessage
    julia::String
    project::String
    pi::Union{String, Nothing}
    depots::Vector{String}
    paths::Vector{String}
    webproxies::Dict{String, String}
    http_proxy::Union{String, Nothing}
end

struct AvailableVariables <: AbstractMessage
    variables::Union{Vector{VariableSpec}, ExceptionMessage}
end

struct Started <: AbstractMessage end
struct Stopped <: AbstractMessage end

# The sources reported by each input of the loaded context, keyed by input name.
struct InputSources <: AbstractMessage
    input_sources::Union{Dict{String, Vector{SourceInfo}}, ExceptionMessage}
end

struct DeviceSchema <: AbstractMessage
    topic::String
    name::String
    schema::Union{Dict{String, Dict}, ExceptionMessage}
end

struct DeviceProperty <: AbstractMessage
    topic::String
    device::String
    property::String
    value::Any
end

struct ContextInfo <: AbstractMessage
    info::Union{Dict, ExceptionMessage}
    is_running::Bool
    source::String
end

ContextInfo(ctx::ContextState, source::String) = ContextInfo(XfaContext.to_dict(ctx), ctx.is_running[], source)

# The new contents of the loaded context file, broadcast whenever it changes
struct ContextSource <: AbstractMessage
    source::String
end

struct ParameterChanged <: AbstractMessage
    parameter::Parameter
end

struct DisplayableChanged <: AbstractMessage
    displayable::Displayable
end

struct TrainData <: AbstractMessage
    variables::Vector{VariableData}
end

struct GetDamnitEnabled <: AbstractMessage end

# Turn saving runs to DAMNIT on or off, broadcast as DamnitEnabled
struct SetDamnitEnabled <: AbstractMessage
    enabled::Bool
end

struct DamnitEnabled <: AbstractMessage
    enabled::Bool
end

# Replace the loaded context's DAMNIT_VARIABLES, broadcast as DamnitVariables
struct SetDamnitVariables <: AbstractMessage
    entries::Vector{XfaContext.DamnitEntry}
end

# The entries and the names of the outputs they save
struct DamnitVariables <: AbstractMessage
    entries::Vector{XfaContext.DamnitEntry}
    saved_outputs::Vector{String}
end

struct Record <: AbstractMessage
    output::String
    key::String
    data::Any
end

# Periodic pipeline metrics broadcast
struct PipelineStats <: AbstractMessage
    # Per-channel snapshots keyed by (producer, consumer). The producer is
    # either an external dependency name (e.g. "motor.pos") or a variable name,
    # the consumer is always the downstream variable name.
    channel_stats::Dict{Tuple{String, String}, XfaContext.ChannelStat}
    # The smoothed Hz at which each input is pushing data, keyed by input name
    input_rates::Dict{String, Float64}
    # The run being recorded or saved, if any
    run_status::Union{XfaContext.RunStatus, Nothing}
end

struct Ack <: AbstractMessage
    error::Union{ExceptionMessage, Nothing}
end
Ack() = Ack(nothing)

# A log record from the engine, pre-formatted to strings. `variable` is the
# `Meta.name` it was logged under ("" if none). Consecutive records with the
# same `key` are repeats, merged by adding up their `count`.
@kwdef struct LogRecord
    timestamp::Float64 = time()
    level::Base.CoreLogging.LogLevel
    message::String
    details::String = ""
    variable::String = ""
    tid::Int = -1
    key::UInt64 = 0
    file::String = ""
    line::Int = -1
    count::Int = 1
end

struct LogMessages <: AbstractMessage
    records::Vector{LogRecord}
    # Set for the history sent to a newly connected client
    replay::Bool
end

const MessageId = Int

struct Envelope
    id::MessageId
    reply_to::Union{MessageId, Nothing}
    msg::AbstractMessage
end

const _client_counter = Threads.Atomic{Int}(1)
const _server_counter = Threads.Atomic{Int}(-1)
next_client_id() = Threads.atomic_add!(_client_counter, 1)
next_server_id() = Threads.atomic_add!(_server_counter, -1)

function encode(id::MessageId, msg::AbstractMessage; reply_to::Union{MessageId, Nothing}=nothing)
    buffer = IOBuffer()
    serialize(buffer, Envelope(id, reply_to, msg))
    return take!(buffer)
end

# Serialize a message from the server, to send it later with `WebSockets.send`
server_encode(msg::AbstractMessage; reply_to::Union{MessageId, Nothing}=nothing) =
    encode(next_server_id(), msg; reply_to)

function _send(ws::WebSockets.WebSocket, id::MessageId, msg::AbstractMessage;
               reply_to::Union{MessageId, Nothing}=nothing)
    WebSockets.send(ws, encode(id, msg; reply_to))
    return id
end

function client_send(ws::WebSockets.WebSocket, msg::AbstractMessage;
                     reply_to::Union{MessageId, Nothing}=nothing)
    _send(ws, next_client_id(), msg; reply_to)
end

function server_send(ws::WebSockets.WebSocket, msg::AbstractMessage;
                     reply_to::Union{MessageId, Nothing}=nothing)
    _send(ws, next_server_id(), msg; reply_to)
end

# Deserialize a received message. Compressed arrays in it are views into
# `bytes`, so it must not be modified afterwards.
function decode(bytes::Vector{UInt8})::Envelope
    # deserialize() only sees the IOBuffer, so pass `bytes` along for
    # CompressedArray to take views of
    return @with receive_buffer => bytes deserialize(IOBuffer(bytes))
end

function receive(ws::WebSockets.WebSocket)::Envelope
    return decode(WebSockets.receive(ws))
end

end
