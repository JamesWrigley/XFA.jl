module XfaContext

export @karabo_str, @Variable, @Input, @Group, @add_subvariable, @display, @get_scratch, Parameter, Callback, tryset, KaraboDevice, SourceInfo,
    Dependency, DependencyKind, DepKind_Variable, DepKind_Subvariable, DepKind_Karabo, DepKind_Group, DepKind_GroupParameter,
    karabo_dependency, subvariable_dependency, group_dependency, group_parameter_dependency,
    RectROI, LinearROI, IndexSelection, ImageAsLines, Context,
    Histogram1D, Mean, Sum, MovingAvg, MovingHistory, Scan, Correlation

# Macro-generated code and context files refer to this module as `Context`. It's
# exported so `using XfaContext` binds it the way `using XfaEngine.Context` used
# to, and it doubles as a back-compat alias for the engine.
const Context = @__MODULE__

const Maybe{T} = Union{T, Nothing}

# Capacity of the per-train variable channels (see variable_channel). Also used
# as the depth of the engine's Karabo recv buffer pool, so a recycled buffer has
# had a full window of trains to drain through every consumer.
const VARIABLE_CHANNEL_SIZE = 100

import Base.ScopedValues: @with

using DistributedNext: DistributedNext, RemoteChannel, remote_do, remoteref_id, remotecall_fetch, myid

import MacroTools
import MacroTools: @capture, postwalk, prettify
import OrderedCollections: OrderedDict
using Accessors: @set
using ConstructionBase: ConstructionBase
using DimensionalData: DimensionalData, DimensionalData as DD

using DataStructures: DataStructures, CircularBuffer, isfull
include("circular_channel.jl")

# Factory for channels carrying per-train variable data. Online (`offline=false`)
# returns a RemoteChannel over a CircularChannel: oldest items are overwritten
# when a consumer falls behind, and drops are counted per channel. Offline
# returns a plain bounded Channel, whose `put!` blocks instead of dropping so a
# finite run is replayed losslessly.
function variable_channel(offline::Bool=false)
    if offline
        Channel{VariableData}(VARIABLE_CHANNEL_SIZE)
    else
        RemoteChannel(() -> CircularChannel{VariableData}(VARIABLE_CHANNEL_SIZE))
    end
end

struct ChannelStat
    drops::Int
    size::Int
    capacity::Int
end

# Snapshot of (drops, current size, capacity) for a RemoteChannel-wrapped
# CircularChannel. Runs on the worker that owns the channel.
function channel_stat(rc::RemoteChannel)::ChannelStat
    remotecall_fetch(rc.where, rc) do rc
        ch = DistributedNext.channel_from_id(remoteref_id(rc))
        ChannelStat(drop_count(ch), length(ch), DataStructures.capacity(ch))
    end
end

# A blocking channel (offline pipelines) never drops.
channel_stat(ch::Channel)::ChannelStat = ChannelStat(0, Base.n_avail(ch), ch.sz_max)

# Trait functions for dispatch-based metadata registration.
# Overloaded by @Variable, @Input, and @Group macros for each
# function/type they define, enabling Revise compatibility.
function variable_dependencies end
function input_dependencies end
function group_fields end
# The Parameter-typed fields of a @Group type, with their declared defaults.
# Registered per group by @Group; used to build a VariableSpec for the GUI.
function group_default_parameters end
variable_subvariables(_) = String[]
variable_postprocessors(_) = VariablePostprocessor[]
variable_displays(_) = Pair{String, String}[]
variable_parameters(_) = Pair{String, Any}[]

# Returns the topic served by an input group, or nothing for generic inputs
input_topic(::Any) = nothing

# Returns the identifying device for an input group (used to match routing
# rules against the input), or nothing if the input isn't device-backed.
input_device(::Any) = nothing

# Returns the sources available from an input group, as SourceInfo's
get_sources(::Any) = SourceInfo[]

# Called with an input group (or the offline feeder) once every variable has
# emitted for a train, after which the input may free the train's data.
release!(::Any, tid) = nothing

# Karabo slow properties a group wants change notifications for, as full
# Dependency's. They're routed and subscribed like the DAG's Karabo deps.
monitored_properties(::Any) = Dependency[]

# Called under the pipeline pause with the monitored properties that changed in
# a train, a `Dict` of `property => (; value, tid)` where `tid` is the train the
# property was last updated in upstream. Return `true` if a Dependency parameter
# of the group was changed (see `tryset`), the pipeline is then restarted with
# the new wiring (see `wait_pipeline`). Only report actual changes: inputs
# replay their properties after a restart, so always returning `true` would
# restart forever.
on_properties_changed(::Any, changed) = false

# The parameters of a group or postprocessor that are filled in from the
# inputs' devices when left unset, as a Dict from field name to either:
# - a class, for a `Parameter{KaraboDevice}`: the unique device of that class;
# - a `FirstDevice(class)`, for a `Parameter{KaraboDevice}`: the first device of
#   that class sorted by topic and name, or left unset if there's none;
# - `(class, property)`, for a `Parameter{Dependency}`: that property of the
#   unique device of that class;
# - `(field, property)`, for a `Parameter{Dependency}`: that property of the
#   device held by the `Parameter{KaraboDevice}` `field`.
device_classes(::Any) = Dict{Symbol, Any}()

# Karabo dependencies a postprocessor needs besides its source's output, from
# its current parameters. Their data is passed to it after the output, in
# order: `pp(output, extras...)`.
postprocessor_dependencies(::Any) = Dependency[]

# The value to display for the record `key` of a group or postprocessor, whose
# outputs list the keys in `VariableData.records`.
get_record(owner, key) = throw(XfaContextException("$(typeof(owner)) doesn't hold records"))

# The DAG key of the `i`th dependency of postprocessor `pp`, which lives in its
# variable's DAG entry alongside the argument names.
struct PostprocessorDep
    pp::String
    i::Int
end

# For variable references (@Variable name -> MyLib.func), returns the
# original function. Used to exclude origin functions from the context
# when they are already represented by a reference wrapper.
variable_origin(f) = f

# These trait functions will be added to at runtime so they should have
# concrete_only set, otherwise the first few new methods would invalidate
# callers.
for f in (variable_subvariables, variable_postprocessors, variable_displays, variable_parameters, input_topic, input_device,
          get_sources, monitored_properties, on_properties_changed, device_classes,
          postprocessor_dependencies, get_record, variable_origin)
    typeof(f).name.concrete_only = true
end

struct Neighbour
    name::String
    channel::Union{RemoteChannel, Channel}
end

# Container module for train/variable-specific information. This conflicts with
# Base.Meta but we accept that for the convenience of the name. In this module
# and the context file, usage of Base.Meta should always explicitly refer to
# `Base.Meta` to avoid confusion.
module Meta

import Base.ScopedValues: ScopedValue

const tid = ScopedValue{Int}()
const run_number = ScopedValue(-1)
const proposal = ScopedValue(-1)
const name = ScopedValue{String}()
const group_name = ScopedValue("")

const scratch = ScopedValue(Dict{String, Any}())
const subvariables = ScopedValue(Dict{String, Any}())

end

include("context_types.jl")
include("trainmatching.jl")
include("detector_assembly.jl")
include("binning.jl")

using DataStructures: CircularBuffer
using CurveFit: CurveFitProblem, LinearCurveFitAlgorithm, solve, rss
using SciMLBase: successful_retcode
using FHist: FHist, Hist1D, Hist2D, bincounts, bincenters, binedges
using NaNStatistics: NaNStatistics, nanmean, nansum, nanmean!, nansum!, allocate_nanmean, allocate_nansum
include("context_builtins.jl")
include("damnit.jl")

@kwdef mutable struct WorkerState
    task_locks = Dict{String, ReentrantLock}()
    dag_functions = Dict{String, Function}()
    parameters = Dict{String, Parameter}()
    current_ctx_module::Module = Module()
end

@kwdef mutable struct ContextState
    functions::Dict{String, Any} = Dict{String, Any}()
    group_types::Dict{DataType, Group} = Dict{DataType, Group}()
    groups::Dict{String, Any} = Dict{String, Any}()
    dag::Dict{String, OrderedDict} = Dict{String, OrderedDict}()
    subvariables::Dict{String, Vector{String}} = Dict{String, Vector{String}}()
    variable_postprocessors::Dict{String, Vector{String}} = Dict{String, Vector{String}}()
    # Variable name -> list of fully-qualified parameter names to overlay
    # on the variable's plot. Populated from @display declarations.
    displays::Dict{String, Vector{String}} = Dict{String, Vector{String}}()
    postprocessors::Dict{String, AbstractPostprocessor} = Dict{String, AbstractPostprocessor}()
    parameters::Dict{String, Parameter} = Dict{String, Parameter}()
    displayables::Dict{String, Displayable} = Dict{String, Displayable}()
    callbacks::OrderedDict{String, Callback} = OrderedDict{String, Callback}()
    exprs::Vector{Expr} = Expr[]

    inputs::Dict{String, Any} = Dict{String, Any}()
    prelude::Vector{Expr} = Expr[]
    input_channels::Dict{String, Channel} = Dict{String, Channel}()
    input_tasks::Dict{String, Task} = Dict{String, Task}()
    available_sources::Base.Lockable{Dict{String, Vector{SourceInfo}}, ReentrantLock} = Base.Lockable(Dict{String, Vector{SourceInfo}}())

    dep_to_input::Dict{String, String} = Dict{String, String}()
    # Maps (topic, source) to the input device serving it, see build_dep_routing.
    # Kept so `rewire!` can re-route with the same rules as the initial load.
    dep_router::Function = Returns(nothing)

    input_variable_channels::Dict{String, Dict{String, Union{RemoteChannel, Channel}}} = Dict{String, Dict{String, Union{RemoteChannel, Channel}}}()
    input_variables_tasks::Dict{String, Task} = Dict{String, Task}()

    external_dependency_channels::Dict{String, Dict{String, Union{RemoteChannel, Channel}}} = Dict{String, Dict{String, Union{RemoteChannel, Channel}}}()
    external_dependency_tasks::Dict{String, Task} = Dict{String, Task}()

    variable_tasks::Dict{String, Task} = Dict{String, Task}()
    variable_channels::Dict{String, Dict{String, Union{RemoteChannel, Channel}}} = Dict{String, Dict{String, Union{RemoteChannel, Channel}}}()

    # Smoothed Hz at which inputs and external dependencies are pushing data,
    # keyed by input/dep name. Variable rates are sent piggy-backed on
    # `VariableData.update_rate` instead.
    input_rates::Dict{String, Float64} = Dict{String, Float64}()

    stream_output::Union{RemoteChannel, Channel, Nothing} = nothing
    on_output::Union{Function, Nothing} = nothing
    output_forwarder_task::Union{Task, Nothing} = nothing

    # Invoked on proc 1 when a parameter changes value via `tryset`, as
    # (name, value). The engine installs a closure that broadcasts the change
    # to connected clients; offline runners leave it as the no-op default.
    on_parameter_changed::Function = Returns(nothing)
    # Likewise for a Displayable set by the pipeline, passed the Displayable.
    on_displayable_changed::Function = Returns(nothing)

    # Why the running pipeline should stop, consumed by `wait_pipeline`:
    # `:finished` (all variables done), `:stop` (`request_stop`) or `:rewire`
    # (a group changed a dependency, see `on_properties_changed`).
    pipeline_events::Channel{Symbol} = Channel{Symbol}(Inf)

    path::String = ""
    code::String = ""

    damnit_entries::Vector{DamnitEntry} = DamnitEntry[]
    # Outputs to save to DAMNIT, expanded from `damnit_entries`, with their
    # save mode override (if any).
    saved_outputs::Dict{String, Maybe{SaveMode}} = Dict{String, Maybe{SaveMode}}()
    # Whether outputs are recorded at all
    damnit_enabled::Threads.Atomic{Bool} = Threads.Atomic{Bool}(false)
    # The run being recorded, see `begin_run`
    run_session::Base.Lockable{Base.RefValue{Maybe{RunSession}}, ReentrantLock} =
        Base.Lockable(Ref{Maybe{RunSession}}(nothing))
    # The session's bounds, updated with it. Maybe keeps the value boxed so
    # reads are a single atomic pointer load rather than a lock.
    run_bounds::Threads.Atomic{Maybe{RunBounds}} = Threads.Atomic{Maybe{RunBounds}}(nothing)
    # The session's progress, readable without its lock
    run_ntrains::Threads.Atomic{Int} = Threads.Atomic{Int}(0)
    run_nbytes::Threads.Atomic{Int} = Threads.Atomic{Int}(0)
    # The run being submitted to DAMNIT, if any
    saving_run::Threads.Atomic{Maybe{RunStatus}} = Threads.Atomic{Maybe{RunStatus}}(nothing)
    # Trains past a run's end to wait for before finalising it, since slow
    # devices deliver late trains
    run_grace::Int = 20
    # Overrides the proposal's DAMNIT directory, for tests
    damnit_dir::Maybe{String} = nothing
    # Whether the running pipeline is replaying recorded data
    offline::Bool = false

    # Offline-replay plan, populated on a copy of a loaded context by `run`. The
    # feeder replaces all of the context's inputs: it's called with the input
    # channel like an @Input, and `release!`d like an input group.
    # `variable_overrides` maps a variable name to a value emitted per train in
    # place of computing it; an overridden variable has its dependencies cut (so
    # its upstream is pruned unless separately requested) and is driven as a
    # root by `matched_tids`, the run's train list.
    input_feeder::Any = nothing
    variable_overrides::Dict{String, Any} = Dict{String, Any}()
    matched_tids::Vector{Int} = Int[]

    is_running::Threads.Atomic{Bool} = Threads.Atomic{Bool}(false)
    events_channel::Union{RemoteChannel, Nothing} = nothing
    watcher_task::Task = Task(Returns(nothing))
end

worker_state::WorkerState = WorkerState()
# The loaded context, running or not
current_ctx::Union{ContextState, Nothing} = nothing

function Base.show(io::IO, ctx::ContextState)
    n_variables = length(ctx.functions)
    n_params = length(ctx.parameters)
    print(io, "ContextState($(n_variables) variables, $(n_params) parameters)")
end

"""
Finds all external dependencies (i.e. from Karabo) required by the context.
Groups' `monitored_properties()` are included unless `monitored=false`; they
need routing and subscribing like DAG deps but no channels of their own.
"""
function external_dependencies(ctx::ContextState; per_variable=false, monitored=true)
    deps_per_variable = Dict{String, Vector{Dependency}}()
    all_deps = Dependency[]

    for (name, deps) in ctx.dag
        for (_, dep) in deps
            if dep isa Dependency && dep.kind == DepKind_Karabo
                deps_vec = get!(deps_per_variable, name, Dependency[])
                push!(deps_vec, dep)
                push!(all_deps, dep)
            end
        end
    end

    if per_variable
        return deps_per_variable
    end

    if monitored
        append!(all_deps, monitored_dependencies(ctx))
    end

    return unique(all_deps)
end

# The groups' monitored properties.
function monitored_dependencies(ctx::ContextState)
    deps = Dependency[]
    for group in values(ctx.groups)
        append!(deps, @invokelatest monitored_properties(group))
    end
    return unique(deps)
end

# Returns the group object for an input, or nothing if it has no group.
function get_input_group(ctx::ContextState, input_name)
    for (_, dep) in ctx.inputs[input_name]
        if dep isa Dependency && dep.kind == DepKind_Group
            return ctx.groups[dep.name]
        end
    end
    return nothing
end

# Build a mapping from external dependency name -> input name.
# Routing priority:
# 1. Routing rule: match (topic, source) against engine-level rules; the
#    resolved trainmatcher device name is looked up against the inputs.
# 2. Topic match: dep has a topic, input group's input_topic() matches
# 3. Source match: dep's source is in the input group's get_sources() result
# 4. Single input fallback: only one input exists
function build_dep_routing(ctx::ContextState, @nospecialize(dep_router=Returns(nothing)))
    dep_to_input = Dict{String, String}()
    deps = external_dependencies(ctx)::Vector{Dependency}

    if isempty(ctx.inputs) || isempty(deps)
        return dep_to_input
    end

    # Build topic -> input, sources -> input, and trainmatcher-device -> input maps
    topic_map = Dict{String, String}()
    source_map = Dict{String, String}()
    device_map = Dict{KaraboDevice, String}()
    for (input_name, _) in ctx.inputs
        group = get_input_group(ctx, input_name)
        if isnothing(group)
            continue
        end

        topic = input_topic(group)::Union{String, Nothing}
        if !isnothing(topic)
            topic_map[topic] = input_name
        end

        device = input_device(group)::Union{KaraboDevice, Nothing}
        if !isnothing(device)
            device_map[device] = input_name
        end

        for source in get_sources(group)::Vector{SourceInfo}
            source_map[source.name] = input_name
        end
    end

    for dep in deps
        dep_name = string(dep)

        # 1. Routing. `dep_router` (supplied by the engine) maps (topic, source)
        # to an input device string, which we parse as a KaraboDevice —
        # topic-qualified ("T//DEV") matches exactly, bare ("DEV") matches by
        # name only (first-hit wins if multiple topics share a device name).
        dep_topic = isnothing(dep.topic) ? "" : dep.topic
        matched = dep_router(dep_topic, dep.source)::Union{String, Nothing}
        if !isnothing(matched)
            target = KaraboDevice(matched)
            input_name = if !isempty(target.topic)
                get(device_map, target, nothing)
            else
                name_hits = [v for (dev, v) in device_map if dev.name == target.name]
                isempty(name_hits) ? nothing : first(name_hits)
            end
            if !isnothing(input_name)
                dep_to_input[dep_name] = input_name
                continue
            end
        end

        # 2. Topic match
        if !isnothing(dep.topic) && haskey(topic_map, dep.topic)
            dep_to_input[dep_name] = topic_map[dep.topic]
            continue
        end

        # 3. Source match
        if haskey(source_map, dep.source)
            dep_to_input[dep_name] = source_map[dep.source]
            continue
        end

        # 4. Single input fallback
        if length(ctx.inputs) == 1
            dep_to_input[dep_name] = first(keys(ctx.inputs))
            continue
        end

        throw(XfaContextException("Cannot determine which input serves dependency '$(dep_name)'. " *
                                  "Use a topic prefix (e.g. karabo\"TOPIC//$(dep_name)\") or ensure " *
                                  "the source is available from one of the inputs."))
    end

    return dep_to_input
end

# Returns the name used to match a dependency against a variable name.
# For most dependencies this is the full string, but for subvariable
# dependencies it's the parent name since subvariables share their parent's
# channel.
dep_variable_name(dep::Dependency) = dep.kind == DepKind_Subvariable ? dep.parent : dep.name

# A dotted reference is parsed as a subvariable before the variables are known,
# so it may name a group variable (`group.var`) or have the wrong parent
# (`var.sub.pp`, `group.var.sub`). Resolve it against the DAG, taking the
# longest dotted prefix that's a variable as the parent.
function resolve_subvariable(dep::Dependency, dag, var_name)
    if haskey(dag, dep.name)
        return Dependency(dep.name)
    end

    dot_idx = findlast('.', dep.name)
    while !isnothing(dot_idx)
        parent = dep.name[1:dot_idx-1]
        if haskey(dag, parent)
            return subvariable_dependency(parent, dep.name[dot_idx+1:end])
        end
        dot_idx = findprev('.', dep.name, dot_idx - 1)
    end

    throw(XfaContextException("Variable '$(var_name)' depends on '$(dep.name)', which doesn't belong to any known variable"))
end

function find_downstream_neighbours(ctx::ContextState, dep_name, kind::DependencyKind)
    neighbours = Set{String}()
    for (var_name, deps) in ctx.dag
        for (_, dep) in deps
            if dep isa Dependency && dep.kind == kind && dep_variable_name(dep) == dep_name
                push!(neighbours, var_name)
            end
        end
    end

    return neighbours
end

# Return the origin path for a variable function or group type, stripping the
# anonymous context module prefix so that context-local definitions are just
# their name (e.g. "foo") and imported ones keep their module path
# (e.g. "MyLib.bar").
function origin_path(x)
    origin = x isa Function ? variable_origin(x) : x
    mod = parentmodule(origin)
    parts = String[]
    while !startswith(string(nameof(mod)), "UserContext")
        pushfirst!(parts, string(nameof(mod)))
        if mod === parentmodule(mod)
            break
        end
        mod = parentmodule(mod)
    end
    push!(parts, string(nameof(origin)))
    return join(parts, ".")
end

function to_dict(ctx::ContextState)
    inputs = Dict{String, Vector{String}}()
    for (name, deps) in ctx.inputs
        # Anonymous args (e.g. `::MockInput`) have `nothing` keys; skip those
        # since they carry no user-visible name.
        inputs[name] = [k for k in keys(deps) if !isnothing(k)]
    end

    groups = sort(collect(keys(ctx.groups)))

    origins = Dict{String, String}()
    for (name, func) in ctx.functions
        origins[name] = origin_path(func)
    end
    for (group_type, _) in ctx.group_types
        for (name, obj) in ctx.groups
            if obj isa group_type
                origins[name] = origin_path(group_type)
            end
        end
    end

    parameters = Dict{String, Parameter}()
    for (name, param) in ctx.parameters
        # Preserve the concrete type so an unassigned (nothing-valued) parameter
        # keeps its element type instead of failing to infer it.
        parameters[name] = typeof(param)(; name=param.name, value=param.value,
                                         set_by_user=param.set_by_user, optional=param.optional,
                                         param.filter_topics, param.filter_device_classes)
    end

    # group_type holds a DataType that may live in the context's anonymous
    # module, which doesn't exist on the client and would break deserialization.
    dag = Dict{String, OrderedDict}()
    for (name, deps) in ctx.dag
        # Unassigned optional dependencies aren't real edges, so they're left out
        # of the DAG. The client still learns about the parameter itself via the
        # `parameters` entry below, so it can be drawn in the GUI. Postprocessor
        # dependencies aren't drawn either.
        dag[name] = OrderedDict{Any, Any}(k => v isa Dependency && !isnothing(v.group_type) ?
                                          (@set v.group_type = nothing) : v
                                          for (k, v) in deps
                                          if !(v isa Parameter && !isassigned(v)) && !(k isa PostprocessorDep))
    end

    # For group variables, recover the original arg_name => group field mapping
    # from variable_dependencies. The DAG stores the resolved Dependency value,
    # losing the field name needed for source rewriting on the client.
    group_parameter_args = Dict{String, Dict{String, String}}()
    for (var_name, func) in ctx.functions
        # Only group-instance variables (e.g. "foo_group.foo") need the mapping;
        # the unbound function entry (e.g. "foo") shares the same dep methods
        # but isn't tied to a constructor the client could rewrite.
        if !occursin('.', var_name) || !@invokelatest(applicable(variable_dependencies, func))
            continue
        end

        group_name = var_name[1:findfirst('.', var_name) - 1]
        mapping = Dict{String, String}()
        for (arg_name, dep) in @invokelatest variable_dependencies(func)
            # A GroupType reference may name another of the group's variables,
            # which has no constructor kwarg to rewrite.
            if dep isa Dependency && dep.kind == DepKind_GroupParameter &&
               haskey(ctx.parameters, "$(group_name).$(dep.parameter)")
                mapping[arg_name] = dep.parameter
            end
        end
        if !isempty(mapping)
            group_parameter_args[var_name] = mapping
        end
    end

    postprocessor_origins = Dict{String, String}()
    for (pp_name, pp) in ctx.postprocessors
        postprocessor_origins[pp_name] = origin_path(typeof(pp))
    end

    displayables = Dict{String, Displayable}(name => typeof(d)(; name, value=d.value)
                                            for (name, d) in ctx.displayables)
    # Only the titles, the functions live in the context module
    callbacks = OrderedDict{String, String}(name => cb.title for (name, cb) in ctx.callbacks)

    input_topics = Dict{String, Union{String, Nothing}}(name => input_topic(get_input_group(ctx, name))
                                                        for name in keys(ctx.inputs))

    return Dict("dag" => dag,
                "subvariables" => ctx.subvariables,
                "postprocessors" => ctx.variable_postprocessors,
                "postprocessor_origins" => postprocessor_origins,
                "displays" => ctx.displays,
                "parameters" => parameters,
                "displayables" => displayables,
                "callbacks" => callbacks,
                "inputs" => inputs,
                "input_topics" => input_topics,
                "groups" => groups,
                "origins" => origins,
                "dep_to_input" => ctx.dep_to_input,
                "group_parameter_args" => group_parameter_args,
                "damnit_entries" => ctx.damnit_entries,
                "saved_outputs" => sort(keys(ctx.saved_outputs)),
                "path" => ctx.path)
end

# Enumerate the @Variable's, @Group's, and @Input's currently registered
# (builtins plus any loaded package) as wire-safe VariableSpec's for the GUI's
# add-variable dialog. Group-member variables are folded into their group rather
# than listed on their own, and context-file definitions are excluded.
function available_variables()
    specs = VariableSpec[]

    for m in methods(variable_dependencies)
        if _is_context_method(m)
            continue
        end
        F = m.sig.parameters[2]
        if !isdefined(F, :instance)
            continue
        end
        func = F.instance
        deps = variable_dependencies(func)
        # Group members arrive with their group.
        if !isempty(deps) && deps[1][2] isa Dependency && deps[1][2].kind == DepKind_Group
            continue
        end
        push!(specs, VariableSpec(func))
    end

    for m in methods(group_fields)
        if _is_context_method(m)
            continue
        end
        push!(specs, VariableSpec(m.sig.parameters[2].parameters[1]))
    end

    return specs
end

"""
Return a sorted order of functions in the context to execute.

Subvariables are taken into account, but excluded from the output since only
their parents are functions that can be executed.
"""
function topological_sort(dag)
    # First we create a copy of the DAG with some changes:
    # - Remove all Parameter dependencies (TODO: don't do this when parameter
    #   functions are implemented)
    # - All external dependencies (i.e from Karabo) removed
    # - All subvariables represented by their parent function
    # - All dependencies converted to strings for simplicity
    # - All group object arguments are removed
    internal_dag = Dict{String, Vector{String}}()
    for (name, deps) in dag
        internal_dag[name] = [x isa Dependency && x.kind == DepKind_Subvariable ? x.parent : string(x)
                              for x in values(deps)
                              if !(x isa Dependency && x.kind ∈ (DepKind_Karabo, DepKind_Group)) && !(x isa Parameter)]
    end

    for (name, deps) in internal_dag
        for dep in deps
            if !haskey(internal_dag, dep)
                throw(XfaContextException("Variable '$(name)' depends on unknown variable '$(dep)'"))
            end
        end
    end

    sorted_graph = String[]
    working_set = Set([name for (name, deps) in internal_dag if isempty(deps)])

    while !isempty(working_set)
        variable = pop!(working_set)
        push!(sorted_graph, variable)

        for (name, deps) in internal_dag
            idxs = findall(x -> x == variable, deps)

            if !isempty(idxs)
                deleteat!(deps, idxs)

                if isempty(deps)
                    push!(working_set, name)
                end
            end
        end
    end

    if !all(isempty.(values(internal_dag)))
        throw(XfaContextException("Context graph has a cycle, cannot construct a DAG"))
    end

    return sorted_graph
end

topological_sort(ctx::ContextState) = topological_sort(ctx.dag)

function execute_variables(ctx::ContextState, inputs::Dict)
    execution_order = topological_sort(ctx)
    results = Dict{String, Any}()

    for name in execution_order
        # Build up the argument list
        args = []
        for dep in values(ctx.dag[name])
            if dep isa Parameter
                push!(args, ctx.parameters[string(dep)].value)
            elseif dep.kind == DepKind_Karabo
                dep_key = dep.name
                if haskey(inputs, dep_key)
                    push!(args, inputs[dep_key])
                end
            elseif dep.kind == DepKind_Variable
                dep_key = dep.name
                if haskey(results, dep_key)
                    push!(args, results[dep_key])
                end
            elseif dep.kind == DepKind_Group
                push!(args, ctx.groups[dep.name])
            else
                throw(XfaContextException("Unrecognized dependency kind: $(dep.kind)"))
            end
        end

        # Call the function
        if length(args) == length(ctx.dag[name])
            try
                results[name] = @invokelatest ctx.functions[name](args...)
            catch ex
                @error "Error executing $(name)!" exception=ex
            end
        end
    end

    return results
end

function change_parameter(ctx::ContextState, new_param::Parameter)
    pause_pipeline() do
        ctx_param = worker_state.parameters[new_param.name]
        ctx_param.value = new_param.value
        ctx_param.set_by_user = true

        # Runs after the assignment so a handler sees the owner's new state
        if !isnothing(ctx_param.update_handler)
            owner = find_parameter_owner(ctx, new_param.name)
            if !isnothing(owner)
                ctx_param.update_handler(owner, new_param.value)
            else
                ctx_param.update_handler(new_param.value)
            end
        end
    end

    # The run being recorded no longer has consistent data. The change takes
    # effect from about the newest train recorded.
    @lock ctx.run_session begin
        session = ctx.run_session[][]
        if !isnothing(session)
            message = "Parameter '$(new_param.name)' changed during the run"
            tid = latest_tid(session)
            @warn message tid
            push!(session.events, RunEvent(tid, String[], message))
        end
    end
end

function invoke_callback(ctx::ContextState, name::String)
    callback = ctx.callbacks[name]
    group = ctx.groups[group_prefix(name)]
    pause_pipeline() do
        @invokelatest callback.f(group)
    end
end

# Call `f` with the record `key` of `output` (see `get_record`) under the
# pipeline pause, so `f` can read it before its owner changes it again. The
# owner is the postprocessor making `output`, or the group of a group variable.
function with_record(f, ctx::ContextState, output::String, key::String)
    owner = if haskey(ctx.postprocessors, output)
        ctx.postprocessors[output]
    elseif haskey(ctx.groups, group_prefix(output))
        ctx.groups[group_prefix(output)]
    else
        throw(XfaContextException("Output '$(output)' has no group or postprocessor to hold records"))
    end

    pause_pipeline() do
        f(@invokelatest get_record(owner, key))
    end
end

# Returns the owning group or postprocessor for a parameter, or nothing for
# top-level parameters. Owners are passed to update handlers so they can
# mutate additional state alongside the new value.
function find_parameter_owner(ctx::ContextState, param_name::String)
    dot_idx = findlast('.', param_name)
    isnothing(dot_idx) && return nothing
    prefix = param_name[1:dot_idx-1]

    haskey(ctx.postprocessors, prefix) && return ctx.postprocessors[prefix]
    haskey(ctx.groups, prefix) && return ctx.groups[prefix]

    return nothing
end

# Name `param` and add it to `parameters`.
function register_parameter!(parameters, param::Parameter, name::String, has_owner::Bool)
    if !isempty(param.name) && param.name != name
        throw(XfaContextException("Parameter '$(name)' is already registered as '$(param.name)'"))
    end

    # Handlers are called with (owner, value) if there's an owner, otherwise (value)
    nargs = has_owner ? 3 : 2
    for handler in (param.update_handler, param.initializer)
        if !isnothing(handler) && !any(m -> m.nargs == nargs, methods(handler))
            arguments = has_owner ? "(owner, value)" : "(value)"
            throw(XfaContextException("The handlers of parameter '$(name)' must take $(arguments)"))
        end
    end

    param.name = name
    parameters[name] = param
end

# Group members are named "$group_name.$func_name", top-level names have no dot.
function group_prefix(name)
    dot_idx = findfirst('.', name)
    if isnothing(dot_idx)
        return ""
    else
        return name[1:dot_idx-1]
    end
end

function input_wrapper(name, group, channel)
    f = worker_state.dag_functions[name]

    try
        if isnothing(group)
            @with Meta.name => name @invokelatest f(channel)
        else
            @with Meta.name => name Meta.group_name => group_prefix(name) @invokelatest f(group, channel)
        end
    catch ex
        if !(ex isa InvalidStateException)
            @error "Caught exception while executing input '$(name)'" exception=(ex, catch_backtrace())
        end
    finally
        close(channel)
    end
end

# Convert Python values returned by a variable into Julia ones, implemented by
# the PythonCall extension.
convert_python(x) = x
convert_python(v::VariableData) = @set v.data = convert_python(v.data)

function wrap_result(result, tid, name; subvariables=Dict{String, Any}(), update_rate=0.0, timestamp=NaN)
    if result isa VariableData
        v = @set result.tid = tid
        v = @set v.name = name
        v = @set v.subvariables = subvariables
        v = @set v.timestamp = timestamp
        if !isempty(v.plot_specs)
            v = @set v.plot_specs = [bind_variable(spec, name) for spec in v.plot_specs]
        end
        @set v.update_rate = update_rate
    elseif result isa Histogram1D
        VariableData(result; tid, name, subvariables, update_rate, timestamp)
    else
        VariableData(; tid, name, data=result, subvariables, update_rate, timestamp)
    end
end

# The earliest timestamp among a train's upstream data, NaN if none has one
function train_timestamp(matched_data)
    foldl((t, vd) -> isnan(t) || vd.timestamp < t ? vd.timestamp : t, values(matched_data); init=NaN)
end

function putall!(channels, value)
    for channel in channels
        put!(channel, value)
    end
end

# Inputs push `(tid, timestamp, data)` per train, where `timestamp` is the
# train's time in Unix seconds (UTC) or `nothing` if the input doesn't know it.
#
# `monitors` holds (group name, group, deps) triples for the monitored
# properties routed to this input. A property has changed when its
# `<property>.timestamp.tid` stamp (the tid of its last upstream update)
# differs from the last one seen. Groups are notified before the fan-out so
# the DAG sees a train only after they've reacted to it, and a group reporting
# a changed dependency asks `wait_pipeline` for a restart with the new wiring.
function stream_input(ctx, name, channel, downstream_neighbours, rates, monitors=[])
    rate = RunningRate()
    last_update_tids = Dict{String, Int}()
    try
        while isopen(channel) || isready(channel)
            tid, timestamp, sources = take!(channel)

            tick!(rate)
            rates[name] = isnan(rate.value) ? 0.0 : rate.value

            updates = []
            for (group_name, group, deps) in monitors
                changed = Dict{String, Any}()
                for dep in deps
                    source_data = get(sources, dep.source, nothing)
                    tid_key = "$(dep.property).timestamp.tid"
                    if isnothing(source_data) || !haskey(source_data, tid_key)
                        continue
                    end

                    # The trainmatcher serves a `nothing` placeholder for a
                    # property it has no value for yet, don't record its tid so
                    # the real value is delivered when it arrives.
                    value = source_data["$(dep.property).value"]
                    if isnothing(value)
                        continue
                    end

                    dep_name = string(dep)
                    update_tid = Int(source_data[tid_key])
                    if !haskey(last_update_tids, dep_name) || last_update_tids[dep_name] != update_tid
                        last_update_tids[dep_name] = update_tid
                        changed[dep.property] = (; value, tid=update_tid)
                    end
                end

                if !isempty(changed)
                    push!(updates, (group_name, group, changed))
                end
            end

            if !isempty(updates)
                rewire = false
                pause_pipeline() do
                    for (group_name, group, changed) in updates
                        try
                            deps_changed = @with Meta.name => group_name Meta.group_name => group_name @invokelatest on_properties_changed(group, changed)
                            if deps_changed == true
                                rewire = true
                            end
                        catch ex
                            @error "Error notifying '$(group_name)' of changed properties" exception=(ex, catch_backtrace())
                        end
                    end
                end

                if rewire
                    request_rewire(ctx)
                end
            end

            putall!(values(downstream_neighbours),
                    VariableData(; tid=Int(tid), data=sources, timestamp=@something(timestamp, NaN)))
            @debug "Pushed input data from '$(name)' to: $(keys(downstream_neighbours))"
        end
    catch ex
        if !(ex isa InvalidStateException)
            # If it's not an error about the channel being closed, show the exception
            @error "Couldn't get input data from '$(name)'" exception=(ex, catch_backtrace())
        end
    finally
        @debug "Finishing input '$(name)'"
        for neighbour_channel in values(downstream_neighbours)
            close(neighbour_channel)
        end
    end
end

function stream_external_dependency(name, input_neighbour, downstream_neighbours, offline::Bool)
    channel = input_neighbour.channel

    dep = karabo_dependency(name)
    property_value = dep.property * ".value"

    try
        while isopen(channel) || isready(channel)
            input = take!(channel)
            # Online inputs may split a train over several messages, so an
            # absent source may still arrive in another one.
            data = offline ? nothing : missing

            if haskey(input.data, dep.source)
                data = nothing
                source_data = input.data[dep.source]
                if haskey(source_data, dep.property)
                    data = input.data[dep.source][dep.property]
                elseif haskey(source_data, property_value)
                    data = input.data[dep.source][property_value]
                end
            end

            result = VariableData(; tid=input.tid, name, data, timestamp=input.timestamp)
            putall!(values(downstream_neighbours), result)
            @debug "Pushed data for '$(name)' to: $(keys(downstream_neighbours))"
        end
    catch ex
        if !(ex isa InvalidStateException)
            @error "Executing external dependency '$(name)' failed" exception=(ex, catch_backtrace())
        end
    finally
        @debug "Finishing external dependency '$(name)'"
        close(channel)
        for channel in values(downstream_neighbours)
            close(channel)
        end
    end
end

function stream_variable(name, stream_output, upstream, downstream, deps, postprocessors, run_bounds;
                         max_train_latency::Integer=20)
    # Initialize the scratch space
    scratch = Dict{String, Any}()
    group_name = group_prefix(name)

    matcher = Trainmatcher((k for (k, v) in upstream if v isa Union{RemoteChannel, Channel}), max_train_latency)
    matched_trains = Dict{Int, Any}()
    dropped_trains = Int[]

    # Postprocessor dependencies aren't arguments of the variable, they're
    # passed on to their postprocessor.
    pp_deps = Dict(pp_name => Dependency[dep for (key, dep) in deps if key isa PostprocessorDep && key.pp == pp_name]
                   for pp_name in keys(postprocessors))
    deps = [(key, dep) for (key, dep) in deps if !(key isa PostprocessorDep)]
    args = Vector{Any}(undef, length(deps))

    function emit(vd)
        put!(stream_output, vd)
        putall!(values(downstream), vd)
    end

    # Parameter deps are constant config (e.g. an unassigned optional group
    # dependency), not per-train data, so they never gate execution.
    optional_args = Bool[dep isa Parameter for (_, dep) in deps]

    # We read inputs asynchronously into a single Channel so as not to lose
    # trains from a quickly updating source while waiting for train data from a
    # slowly updating source.
    input_data = Channel{VariableData}(max(4, length(upstream) * 4))
    input_task = Threads.@spawn :interactive try
        @sync for arg in values(upstream)
            if arg isa Union{RemoteChannel, Channel}
                Threads.@spawn :interactive try
                    while isopen(arg) || isready(arg)
                        put!(input_data, take!(arg))
                    end
                catch ex
                    if !(ex isa InvalidStateException)
                        @error "Upstream pump for '$(name)' failed" exception=(ex, catch_backtrace())
                    end
                end
            end
        end
    finally
        close(input_data)
    end

    # Smoothed processing rate (Hz), reported to the client on each output.
    rate = RunningRate()
    try
        while true
            while isempty(matched_trains)
                match_train!(matched_trains, dropped_trains, matcher, take!(input_data))
                for tid in dropped_trains
                    emit(VariableData(tid, name, nothing))
                end
                empty!(dropped_trains)
            end

            tid, matched_data = only(matched_trains)
            empty!(matched_trains)

            # stop_pipeline() closes the output, don't start another train
            if !isopen(stream_output)
                break
            end

            f = worker_state.dag_functions[name]
            subvar_values = Dict{String, Any}()
            bounds = run_bounds[]
            proposal, run_number = if !isnothing(bounds) && in_run(bounds, tid)
                bounds.proposal, bounds.run
            else
                -1, -1
            end
            timestamp = train_timestamp(matched_data)
            empty_result = VariableData(; tid, name, data=nothing, timestamp)
            @debug "Executing variable '$(name)'..."
            @lock worker_state.task_locks[name] begin
                # Build args from deps, extracting subvariable values as
                # needed. Parameter reads happen under the lock so
                # pause_pipeline() (e.g. from change_parameter) can't mutate a
                # parameter between here and the execution below.
                for (i, (arg_name, dep)) in enumerate(deps)
                    if dep isa Parameter
                        args[i] = dep.value
                    elseif dep.kind == DepKind_Group
                        args[i] = upstream[dep.name]
                    elseif dep.kind == DepKind_Subvariable
                        parent_data = matched_data[dep.parent]
                        subvar = get(parent_data.subvariables, dep.name, nothing)
                        args[i] = isnothing(subvar) ? nothing : subvar.data
                    else
                        args[i] = matched_data[dep.name].data
                    end
                end

                # Don't execute the variable if any required input is `nothing`
                if any(i -> !optional_args[i] && isnothing(args[i]), eachindex(args))
                    emit(empty_result)
                    continue
                end

                # Execute the variable
                try
                    out = @with(Meta.tid => tid,
                                Meta.name => name,
                                Meta.group_name => group_name,
                                Meta.proposal => proposal,
                                Meta.run_number => run_number,
                                Meta.scratch => scratch,
                                Meta.subvariables => subvar_values,
                                @invokelatest f(args...))

                    # Python objects are never sent on, so postprocessors and
                    # downstream variables only see Julia values.
                    out = @invokelatest convert_python(out)
                    for (subvar_name, subvar_value) in subvar_values
                        subvar_values[subvar_name] = @invokelatest convert_python(subvar_value)
                    end
                catch ex
                    @error "Execution of variable '$(name)' failed" exception=(ex, catch_backtrace())
                    emit(empty_result)
                    continue
                end

                # Run postprocessors on the variable output. Reuse the variable's
                # train-scoped metadata so `tryset` (and anything else reading
                # Meta.*) works the same as inside the variable body. They run
                # under the same lock acquisition as the variable so that
                # pause_pipeline() (e.g. from change_parameter) can't mutate
                # postprocessor state between or during the two.
                if !isempty(postprocessors)
                    for (pp_name, pp) in postprocessors
                        # The source is the output name's parent: the variable or one of its subvariables
                        source = pp_name[1:findlast('.', pp_name) - 1]
                        if source == name
                            pp_input = out
                        elseif haskey(subvar_values, source)
                            pp_input = subvar_values[source]
                        else
                            continue
                        end
                        raw_input, save_mode = if pp_input isa VariableData
                            pp_input.data, pp_input.save_mode
                        else
                            pp_input, SaveMode_PerTrain
                        end
                        extras = [matched_data[dep.name].data for dep in pp_deps[pp_name]]

                        try
                            pp_out = @with(Meta.tid => tid,
                                           Meta.name => pp_name,
                                           Meta.group_name => group_name,
                                           Meta.proposal => proposal,
                                           Meta.run_number => run_number,
                                           Meta.scratch => scratch,
                                           Meta.subvariables => subvar_values,
                                           pp(raw_input, extras...))
                            # Raw outputs keep the input's save mode
                            if !(pp_out isa VariableData)
                                pp_out = VariableData(; data=pp_out, save_mode)
                            end
                            subvar_values[pp_name] = pp_out
                        catch ex
                            @error "Postprocessor '$(pp_name)' for variable '$(name)' failed" exception=(ex, catch_backtrace())
                        end
                    end
                end
            end

            if !isnothing(out)
                tick!(rate)
            end

            # Wrap subvariable values in VariableData
            for (subvar_name, subvar_value) in subvar_values
                subvar_values[subvar_name] = wrap_result(subvar_value, tid, subvar_name; timestamp)
            end

            # Send output (NaN rate before the second tick → report 0)
            update_rate = isnan(rate.value) ? 0.0 : rate.value
            out = wrap_result(out, tid, name; subvariables=subvar_values, update_rate, timestamp)
            emit(out)
            @debug "Pushed output from '$(name)' to: $(keys(downstream))"
        end
    catch ex
        if !(ex isa InvalidStateException)
            @error "Streaming '$(name)' failed" exception=(ex, catch_backtrace())
        end
    finally
        @debug "Finishing variable '$(name)'"

        # Close upstream and downstream channels
        for arg in values(upstream)
            if arg isa Union{RemoteChannel, Channel}
                close(arg)
            end
        end

        for channel in values(downstream)
            close(channel)
        end

        # Unblock pumps stuck in put! on a full input_data
        close(input_data)
        wait(input_task)

        # Drop the unprocessed backlog so its train data can be freed
        for arg in values(upstream)
            if arg isa AbstractChannel
                while isready(arg)
                    take!(arg)
                end
            end
        end

        while isready(input_data)
            take!(input_data)
        end
    end
end

# Post-pipeline stage: records the saved outputs of the run being recorded,
# passes each output to `ctx.on_output` and releases a train from the inputs
# once all `n_variables` variables have emitted for it. A run that has ended is
# finalised once the stream closes.
function run_post_pipeline(ctx::ContextState, n_variables::Int)
    stream = ctx.stream_output
    pending = Dict{Int, Int}()
    inputs = Any[get_input_group(ctx, name) for name in keys(ctx.inputs)]
    push!(inputs, ctx.input_feeder)
    filter!(!isnothing, inputs)
    release(tid) = foreach(input -> @invokelatest(release!(input, tid)), inputs)
    try
        while isopen(stream) || isready(stream)
            vd = take!(stream)
            remaining = get(pending, vd.tid, n_variables) - 1
            if ctx.damnit_enabled[]
                @lock ctx.run_session begin
                    session = ctx.run_session[][]
                    if !isnothing(session)
                        record_output!(session, ctx.saved_outputs, vd)
                        if remaining == 0 && in_run(session, vd.tid)
                            Threads.atomic_add!(ctx.run_ntrains, 1)
                            ctx.run_nbytes[] = sum(buffer -> sizeof(buffer.data), values(session.buffers); init=0)
                        end
                    end
                end
            end

            if !isnothing(ctx.on_output)
                ctx.on_output(vd)
            end

            if remaining == 0
                delete!(pending, vd.tid)
                release(vd.tid)

                # An ended run is finalised once a train `run_grace` trains
                # past its end has cleared.
                bounds = ctx.run_bounds[]
                if !isnothing(bounds) && !isnothing(bounds.last_tid) && vd.tid > bounds.last_tid + ctx.run_grace
                    finish_run!(ctx)
                end
            else
                pending[vd.tid] = remaining
            end
        end
    catch ex
        if !(ex isa InvalidStateException)
            @error "Post-pipeline stage failed" exception=(ex, catch_backtrace())
        end
    end

    if !isempty(pending)
        @warn "$(length(pending)) train(s) did not clear the pipeline"
        foreach(release, keys(pending))
    end

    finish_run!(ctx)
end

# Simple function that will asynchronously watch the DAG and close the
# `stream_output` if all variables are finished.
function watch_context(ctx::ContextState)
    while true
        if all(istaskdone.(values(ctx.variable_tasks)))
            close(ctx.stream_output)
            put!(ctx.pipeline_events, :finished)
            return
        end

        sleep(0.1)
    end
end

"""
    declare_sources(input_name, new_sources)

Notify the system of a new list of sources that can be read from `input`.
An Input should call this function whenever its sources changes.
"""
function declare_sources(input_name, new_sources)
    @lock current_ctx.available_sources current_ctx.available_sources[][input_name] = new_sources

    pause_pipeline() do
        update_input_sources(current_ctx)
    end
end

function update_input_sources(ctx::ContextState)
    deps = external_dependencies(ctx)
    for (input_name, _) in ctx.inputs
        group = get_input_group(ctx, input_name)
        isnothing(group) && continue

        input_deps = [dep for dep in deps
                      if get(ctx.dep_to_input, string(dep), nothing) == input_name]
        update_sources(group, input_deps)
    end
end

function pause_pipeline(f::Function)
    foreach(lock, values(worker_state.task_locks))

    try
        f()
    finally
        foreach(unlock, values(worker_state.task_locks))
    end
end

include("offline.jl")

function start_pipeline(ctx::ContextState; offline::Bool=false, input_buffer_size::Int=50)
    # The DAG may have been rewired since the last run, so drop the stale
    # channels and tasks rather than overwriting them key by key.
    for dict in (ctx.input_channels, ctx.input_tasks, ctx.input_variable_channels,
                 ctx.input_variables_tasks, ctx.external_dependency_channels,
                 ctx.external_dependency_tasks, ctx.variable_tasks, ctx.variable_channels)
        empty!(dict)
    end
    # Events from the previous run (e.g. a stop requested after it finished)
    # don't apply to this one.
    while isready(ctx.pipeline_events)
        take!(ctx.pipeline_events)
    end

    # Groups and postprocessors may pick their devices from those the inputs
    # offer, which can change their dependencies.
    devices = SourceInfo[]
    for name in keys(ctx.inputs)
        group = get_input_group(ctx, name)
        if !isnothing(group)
            append!(devices, @invokelatest get_sources(group))
        end
    end
    resolve_all_sources!(ctx, devices)

    # Group Dependency parameters may have changed since the last run, either
    # edited while stopped or by a group asking for a rewire.
    rewire!(ctx)

    ctx.offline = offline
    ctx.stream_output = variable_channel(offline)
    ctx.events_channel = RemoteChannel(() -> Channel(100))

    global current_ctx = ctx

    # Offline replay registers a single feeder (set up by `run`) as the function
    # backing the "offline" input that replaces all of the context's inputs.
    if !isnothing(ctx.input_feeder)
        worker_state.dag_functions["offline"] = ctx.input_feeder
    end

    # Run one-shot parameter initializers the first time the pipeline starts
    # after loading. Cleared after running so repeat starts don't re-trigger.
    for (name, param) in ctx.parameters
        if !isnothing(param.initializer)
            owner = find_parameter_owner(ctx, name)
            if isnothing(owner)
                param.initializer(param.value)
            else
                param.initializer(owner, param.value)
            end
            param.initializer = nothing
        end
    end

    # Verify all external deps are routed to an input
    unrouted = [string(dep) for dep in external_dependencies(ctx)
                if !haskey(ctx.dep_to_input, string(dep))]
    if !isempty(unrouted)
        throw(XfaContextException("Cannot start pipeline: the following external dependencies have " *
                                  "no input: $(join(unrouted, ", "))"))
    end

    update_input_sources(ctx)

    # Start the input functions to feed the DAG
    for (name, deps) in ctx.inputs
        group = nothing
        if !isempty(deps)
            first_arg = first(keys(deps))
            first_dep = deps[first_arg]
            if first_dep isa Dependency && first_dep.kind == DepKind_Group
                group = ctx.groups[first_dep.name]
            else
                error("Couldn't schedule input '$(name)', it has a non-group dependency: $(first_dep)")
            end
        end

        ctx.input_channels[name] = Channel(1)
        ctx.input_tasks[name] = Threads.@spawn @with Meta.name => name input_wrapper(name, group, ctx.input_channels[name])
        errormonitor(ctx.input_tasks[name])
    end

    for name in keys(ctx.inputs)
        ctx.input_rates[name] = 0.0
    end

    # Monitored properties are checked by the input serving them, so gather
    # each group's deps per input.
    monitors = Dict{String, Vector{Tuple{String, Any, Vector{Dependency}}}}()
    for (group_name, group) in ctx.groups
        deps_per_input = Dict{String, Vector{Dependency}}()
        for dep in @invokelatest monitored_properties(group)
            push!(get!(deps_per_input, ctx.dep_to_input[string(dep)], Dependency[]), dep)
        end
        for (input_name, deps) in deps_per_input
            push!(get!(monitors, input_name, Tuple{String, Any, Vector{Dependency}}[]), (group_name, group, deps))
        end
    end

    # Start the input variables, each with downstream channels only for
    # the external deps routed to that input.
    for name in keys(ctx.inputs)
        downstream_neighbours = Dict{String, Union{RemoteChannel, Channel}}()
        for dep in external_dependencies(ctx; monitored=false)
            dep_name = string(dep)
            if get(ctx.dep_to_input, dep_name, nothing) == name
                downstream_neighbours[dep_name] = variable_channel(offline)
            end
        end
        ctx.input_variable_channels[name] = downstream_neighbours

        ctx.input_variables_tasks[name] = Threads.@spawn :samepool @with Meta.name => name stream_input(ctx, name, ctx.input_channels[name], downstream_neighbours, ctx.input_rates, get(monitors, name, []))
        errormonitor(ctx.input_variables_tasks[name])
    end

    # Start the external dependency variables
    unique_external_deps = external_dependencies(ctx; monitored=false)
    for dep in unique_external_deps
        dep_name = string(dep)
        input_name = ctx.dep_to_input[dep_name]
        input_channel = ctx.input_variable_channels[input_name][dep_name]
        input_neighbour = Neighbour(input_name, input_channel)

        downstream_neighbours = Dict{String, Union{RemoteChannel, Channel}}()
        for neighbour in find_downstream_neighbours(ctx, dep_name, DepKind_Karabo)
            downstream_neighbours[neighbour] = variable_channel(offline)
        end
        ctx.external_dependency_channels[dep_name] = downstream_neighbours

        ctx.external_dependency_tasks[dep_name] = Threads.@spawn :samepool @with Meta.name => dep_name stream_external_dependency(dep_name, input_neighbour, downstream_neighbours, offline)
        errormonitor(ctx.external_dependency_tasks[dep_name])
    end

    # Offline drops nothing: keep partial trains indefinitely (see Trainmatcher).
    max_train_latency = offline ? -1 : 20

    # Start the variables themselves
    execution_order = topological_sort(ctx)
    for name in execution_order
        # Build up the upstream channel list, deduplicating channels for
        # SubvariableDependency's that share their parent's channel.
        args = OrderedDict{String, Any}()
        for dep in values(ctx.dag[name])
            dep_name = string(dep)

            if dep isa Parameter
                continue
            elseif dep.kind == DepKind_Karabo
                args[dep_name] = ctx.external_dependency_channels[dep_name][name]
            elseif dep.kind == DepKind_Subvariable
                if !haskey(args, dep.parent)
                    args[dep.parent] = ctx.variable_channels[dep.parent][name]
                end
            elseif dep.kind == DepKind_Variable
                args[dep_name] = ctx.variable_channels[dep_name][name]
            elseif dep.kind == DepKind_Group
                args[dep.name] = ctx.groups[dep.name]
            else
                throw(XfaContextException("Unrecognized dependency kind: $(dep.kind)"))
            end
        end

        # Find downstream variables, including those that depend on our
        # subvariables.
        downstream = Dict{String, Union{RemoteChannel, Channel}}()
        for neighbour in find_downstream_neighbours(ctx, name, DepKind_Variable)
            downstream[neighbour] = variable_channel(offline)
        end
        for neighbour in find_downstream_neighbours(ctx, name, DepKind_Subvariable)
            if !haskey(downstream, neighbour)
                downstream[neighbour] = variable_channel(offline)
            end
        end
        ctx.variable_channels[name] = downstream

        # An overridden variable isn't computed: an emitter pushes its override
        # value once per matched train instead of running stream_variable.
        if haskey(ctx.variable_overrides, name)
            ctx.variable_tasks[name] = Threads.@spawn offline_emitter(name, ctx.stream_output, downstream,
                                                                      ctx.variable_overrides[name], ctx.matched_tids)
            errormonitor(ctx.variable_tasks[name])
            continue
        end

        # Kept in declaration order so a postprocessor can consume an earlier one's output
        var_pps = OrderedDict{String, AbstractPostprocessor}(
            pp_name => ctx.postprocessors[pp_name]
            for pp_name in get(ctx.variable_postprocessors, name, String[])
        )
        ctx.variable_tasks[name] = Threads.@spawn @with Meta.name => name stream_variable(name, ctx.stream_output, args, downstream, ctx.dag[name], var_pps, ctx.run_bounds; max_train_latency)
        errormonitor(ctx.variable_tasks[name])
    end

    # Without a consumer the outputs stay in `stream_output` for the owner to read.
    if !isnothing(ctx.on_output) || !isempty(ctx.saved_outputs)
        ctx.output_forwarder_task = Threads.@spawn :samepool run_post_pipeline(ctx, length(ctx.variable_tasks))
        errormonitor(ctx.output_forwarder_task)
    end

    # Start the watcher task
    ctx.watcher_task = Threads.@spawn :samepool watch_context(ctx)
    errormonitor(ctx.watcher_task)

    ctx.is_running[] = true

    return nothing
end

function stop_pipeline(ctx::ContextState; timeout=5)
    ctx.is_running[] = false

    # Close every channel up front, before waiting on any task. Each stage loops
    # `while isopen(ch) || isready(ch)`, so leaving channels open would make the
    # stages process their whole buffered backlog before exiting. Closing
    # `stream_output` stops variables without downstream consumers too since
    # they check it before each train and their next emit throws.
    close(ctx.stream_output)
    for ch in values(ctx.input_channels)
        close(ch)
    end
    for outputs in values(ctx.input_variable_channels)
        for channel in values(outputs)
            close(channel)
        end
    end
    for outputs in values(ctx.external_dependency_channels)
        for channel in values(outputs)
            close(channel)
        end
    end
    for outputs in values(ctx.variable_channels)
        for channel in values(outputs)
            close(channel)
        end
    end

    # Wait for the tasks to finish, in topological order.
    for task in values(ctx.input_tasks)
        wait(task)
    end
    for task in values(ctx.input_variables_tasks)
        wait(task)
    end
    for task in values(ctx.external_dependency_tasks)
        wait(task)
    end
    for task in values(ctx.variable_tasks)
        wait(task)
    end

    wait(ctx.watcher_task)
    if !isnothing(ctx.output_forwarder_task)
        wait(ctx.output_forwarder_task)
    end

    @debug "Pipeline fully stopped"

    return nothing
end

# Ask `wait_pipeline` to stop the running pipeline, or to restart it with
# `rewire!`d group dependencies.
request_stop(ctx::ContextState) = put!(ctx.pipeline_events, :stop)
request_rewire(ctx::ContextState) = put!(ctx.pipeline_events, :rewire)

# Block until the running pipeline finishes, `request_stop` is called or a
# group requests a rewire, then stop it. Returns whether the pipeline should be
# started again, which is only the case after a rewire (`start_pipeline` then
# picks up the new dependencies), so callers loop `while run_pipeline(ctx) end`.
function wait_pipeline(ctx::ContextState)
    reasons = Set([take!(ctx.pipeline_events)])
    stop_pipeline(ctx)
    # Stopping makes the watcher report `:finished`, and more requests may have
    # arrived meanwhile.
    while isready(ctx.pipeline_events)
        push!(reasons, take!(ctx.pipeline_events))
    end

    return :rewire in reasons && :stop ∉ reasons
end

function run_pipeline(ctx::ContextState; kwargs...)
    start_pipeline(ctx; kwargs...)
    return wait_pipeline(ctx)
end

# Fill in the unset parameters that groups and postprocessors declare in
# `device_classes` from `devices`. Fields following a device field go last, so
# they see it resolved. The values set are reported through
# `on_parameter_changed`, like any other change made by the pipeline.
function resolve_all_sources!(ctx::ContextState, devices::Vector{SourceInfo})
    for owner in Iterators.flatten((values(ctx.groups), values(ctx.postprocessors)))
        specs = sort!(collect(@invokelatest device_classes(owner)); by=kv -> kv.second isa Tuple{Symbol, String})
        for (field, spec) in specs
            param = getproperty(owner, field)::Parameter
            device, property = if isassigned(param)
                nothing, nothing
            elseif spec isa AbstractString
                unique_device(devices, spec, param.name), nothing
            elseif spec isa FirstDevice
                first_device(devices, spec.class), nothing
            elseif first(spec) isa Symbol
                device_param = getproperty(owner, first(spec))
                (isassigned(device_param) ? device_param[] : nothing), last(spec)
            else
                unique_device(devices, first(spec), param.name), last(spec)
            end

            # Set parameters are left alone, and a field following an unset
            # device stays unset.
            if !isnothing(device)
                value = if isnothing(property)
                    device
                else
                    karabo_dependency(isempty(device.topic) ? nothing : device.topic, device.name, property)
                end
                tryset(param, value)
                @info "Resolved parameter '$(param.name)' to $(value)"
                ctx.on_parameter_changed(param.name, value)
            end
        end
    end
end

# Re-resolve the GroupParameter dependencies of every group variable from the
# groups' current Parameter values and re-route the result. Called on a
# stopped pipeline by `start_pipeline`: everything else (parameters, groups,
# postprocessors, the worker state) is untouched, so no runtime state is lost
# across a restart.
function rewire!(ctx::ContextState)
    rewire_dag!(ctx)
    ctx.dep_to_input = build_dep_routing(ctx, ctx.dep_router)
    return nothing
end

# The DAG half of `rewire!`, without the routing. Offline runs use it directly
# since they route everything to their own input.
function rewire_dag!(ctx::ContextState)
    for (name, deps) in ctx.dag
        dot_idx = findfirst('.', name)
        # Offline overrides have their dependencies cut on purpose
        if isnothing(dot_idx) || haskey(ctx.variable_overrides, name)
            continue
        end

        group_name = name[1:dot_idx-1]
        object = ctx.groups[group_name]
        group_type = typeof(object)
        group_vars = ctx.group_types[group_type].variables
        for (arg_name, dep) in @invokelatest variable_dependencies(ctx.functions[name])
            if dep isa Dependency && dep.kind == DepKind_GroupParameter
                resolved = resolve_group_parameter(dep, group_name, object, group_type, group_vars)
                if resolved isa Parameter && !resolved.optional
                    throw(XfaContextException("Parameter '$(dep.parameter)' of group '$(group_name)' is required but wasn't set"))
                end
                # A `Dependency("other.var")` value resolves to a subvariable
                # reference, which load_from_module resolves once all groups
                # are known; here they already are.
                if resolved isa Dependency && resolved.kind == DepKind_Subvariable
                    resolved = resolve_subvariable(resolved, ctx.dag, name)
                end
                deps[arg_name] = resolved
            end
        end
    end

    # Postprocessor dependencies follow their postprocessor's current parameters.
    # Overridden variables have no postprocessors left.
    for (name, pp_names) in ctx.variable_postprocessors
        deps = filter(kv -> !(kv.first isa PostprocessorDep), ctx.dag[name])
        for pp_name in pp_names
            pp_deps = @invokelatest postprocessor_dependencies(ctx.postprocessors[pp_name])
            for (i, dep) in enumerate(pp_deps)
                if !(dep isa Dependency && dep.kind == DepKind_Karabo)
                    throw(XfaContextException("Postprocessor '$(pp_name)' can only depend on Karabo properties, got: $(dep)"))
                end
                deps[PostprocessorDep(pp_name, i)] = dep
            end
        end
        ctx.dag[name] = deps
    end
end

function run(f::Function, ctx::ContextState; timeout=10, kwargs...)
    start_pipeline(ctx; kwargs...)

    task = nothing
    timer = Timer(timeout) do _
        @warn "Function timed out, killing it"
        Threads.@spawn :samepool Base.throwto(task, InterruptException())
    end

    parent_testset = get(task_local_storage(), :__BASETESTNEXT__, [])
    try
        task = Threads.@spawn :samepool begin
            # Set the parent testset so that all @test's get recorded properly
            task_local_storage(:__BASETESTNEXT__, parent_testset)
            f()
        end

        wait(task)
    finally
        close(timer)
        stop_pipeline(ctx)
    end
end

function _is_context_method(m::Method)
    # Check if the method's type parameter belongs to a user context module.
    # For variable/input traits: signature is Tuple{typeof(f), typeof(func)}
    #   where parentmodule(func) is the context module
    # For group traits: signature is Tuple{typeof(f), Type{T}}
    #   where parentmodule(T) is the context module
    length(m.sig.parameters) >= 2 || return false
    T = m.sig.parameters[2]

    owner = if T <: Type
        T.parameters[1]  # extract T from Type{T}
    elseif isdefined(T, :instance)
        T.instance        # extract func from typeof(func)
    else
        return false      # not a concrete singleton (e.g. the default method)
    end

    # The precompile workload's context is loaded into _InternalPrecompileModule,
    # and its methods survive into the package image.
    mod = parentmodule(owner)
    mod_names = string.(fullname(mod))
    return mod === _InternalPrecompileModule || any(startswith.(mod_names, "UserContext"))
end

function _cleanup_context_methods()
    for f in (variable_dependencies, variable_subvariables, variable_postprocessors, variable_parameters, input_dependencies, group_fields)
        for m in methods(f)
            if _is_context_method(m)
                Base.delete_method(m)
            end
        end
    end
end

# Evaluate a context file's source into `ctx_module`, returning its parsed expressions.
function eval_context(ctx_module::Module, ctx_str::AbstractString, prelude::Vector{Expr})
    init_expr = quote
        using XfaContext.NaNStatistics
        using XfaContext.DimensionalData

        using XfaContext
        using XfaContext: VariableData, PlotSpec, LayerSpec, VRule, HRule, ModelOverlay, Meta
    end
    @eval ctx_module $init_expr

    # Splice in any input namespaces supplied by input-providing packages
    # (e.g. the engine's KaraboInput), so context files can name inputs the
    # pipeline core doesn't itself define.
    for expr in prelude
        @eval ctx_module $expr
    end

    exprs = Expr[]

    # Parse everything
    expr, pos = Base.Meta.parse(ctx_str, 1)
    while expr != nothing
        push!(exprs, expr)
        expr, pos = Base.Meta.parse(ctx_str, pos)
    end

    # Evaluate all exprs
    guard_pythoncall_import() do
        for expr in exprs
            @eval ctx_module $expr
        end
    end

    return exprs
end

function load_from_string(ctx_str::AbstractString; @nospecialize(dep_router=Returns(nothing)), prelude=Expr[])
    _cleanup_context_methods()

    ctx_module = Module(Symbol(:UserContext, gensym()))
    exprs = eval_context(ctx_module, ctx_str, prelude)
    ctx = @invokelatest load_from_module(ctx_module, exprs; dep_router, prelude)
    ctx.code = ctx_str
    return ctx
end

function load_from_module(ctx_module::Module, exprs::Vector{Expr}; @nospecialize(dep_router=Returns(nothing)), prelude=Expr[])
    parameters = Dict{String, Parameter}()
    displayables = Dict{String, Displayable}()
    callbacks = OrderedDict{String, Callback}()

    # Discover all variables, inputs, group types, and parameters defined
    # in ctx_module by scanning its names and checking for trait methods.
    ctx_variables = Dict{Function, Vector{Any}}()
    ctx_inputs = Dict{Function, Vector{Any}}()
    group_types = Dict{DataType, Group}()

    # Scan ctx_module for variables and parameters
    for name in names(ctx_module; all=true)
        isdefined(ctx_module, name) || continue
        obj = getfield(ctx_module, name)

        # Names with a `#` are generated, e.g. @parameter defaults
        if obj isa Parameter && !occursin('#', string(name))
            register_parameter!(parameters, obj, string(name), false)
        elseif obj isa Function && parentmodule(obj) === ctx_module &&
               hasmethod(variable_dependencies, Tuple{typeof(obj)})
            ctx_variables[obj] = variable_dependencies(obj)
        end
    end

    # Collect origin functions that are already represented by context
    # variable references, so we don't add them again as separate variables.
    ctx_origins = Set(variable_origin(f) for f in keys(ctx_variables) if variable_origin(f) !== f)

    # Discover all registered variables, inputs, and group types from trait
    # methods. This includes builtins and variables from included modules.
    all_variables = copy(ctx_variables)
    for m in methods(variable_dependencies)
        F = m.sig.parameters[2]
        isdefined(F, :instance) || continue
        func = F.instance
        if !haskey(all_variables, func) && func ∉ ctx_origins
            all_variables[func] = variable_dependencies(func)
        end
    end

    for m in methods(group_fields)
        T = m.sig.parameters[2].parameters[1]
        group_types[T] = Group(T, Function[])
    end

    for m in methods(input_dependencies)
        F = m.sig.parameters[2]
        func = F.instance
        # Opaque to inference, so new @Input's don't invalidate this function
        ctx_inputs[func] = @invokelatest input_dependencies(func)
    end

    # Associate variables with their group types
    for (group_struct, group) in group_types
        for (func, deps) in merge(all_variables, ctx_inputs)
            if !isempty(deps) && deps[1][2] isa Dependency && deps[1][2].kind == DepKind_Group && deps[1][2].group_type == group_struct
                push!(group.variables, func)
            end
        end
    end

    # Check if there are any parameters with the same name as a variable
    ctx_variable_names = String[string(nameof(func)::Symbol) for func in keys(ctx_variables)]
    common_var_param_names = intersect(ctx_variable_names,
                                       keys(parameters))
    if !isempty(common_var_param_names)
        names_str = join(common_var_param_names, ", ")
        throw(XfaContextException("@Variable's and @Parameter's exist with the same name: $(names_str)"))
    end

    # Look up all the functions that will be called
    functions = Dict{String, Any}()
    for func in keys(ctx_variables)
        functions[string(nameof(func)::Symbol)] = func
    end

    # Check for duplicate variable/input names
    ctx_variable_names = Set{Symbol}(nameof(func)::Symbol for func in keys(ctx_variables))
    ctx_input_names = Set{Symbol}(nameof(func)::Symbol for func in keys(ctx_inputs))
    if !isdisjoint(ctx_variable_names, ctx_input_names)
        throw(XfaContextException("Found Variable's and Input's with duplicate names"))
    end

    # Create the DAG (it's just an adjaceny list)
    dag = Dict{String, OrderedDict}()
    for (func, deps) in merge(ctx_variables, ctx_inputs)
        name = nameof(func)::Symbol

        # If it's a group dependency, we don't schedule it yet. That's done at
        # the end only for the instantiated group structs.
        if length(deps) > 0 && deps[1][2] isa Dependency && deps[1][2].kind == DepKind_Group
            continue
        end

        # Don't add inputs to the DAG, only variables
        if name in ctx_variable_names
            dag[string(name)] = _get_deps(func, parameters)
        end
    end

    # At this point we've added all the non-grouped variables to the DAG and we
    # know which variables belong to which group, so we can schedule all the
    # instantiated groups.
    groups = Dict{String, Any}()
    inputs = Dict{String, Any}()

    # Look at all the top-level names and check if they're groups
    for (group_name, group_type, object) in _get_group_objects(ctx_module, group_types)
        groups[group_name] = object

        # If so, then add all their variables to the DAG
        for variable_func in group_types[group_type].variables
            # If it's an input, handle it later
            if haskey(ctx_inputs, variable_func)
                continue
            end

            # A field and a variable of the same name would both claim
            # "$group_name.$field", and GroupType.<name> would silently mean the
            # field.
            field = nameof(variable_func)::Symbol
            if hasfield(group_type, field) && fieldtype(group_type, field) <: Union{Parameter, Displayable, Callback}
                throw(XfaContextException("'$(field)' is both a field and a @Variable of $(nameof(group_type))"))
            end

            dag_deps = _get_deps(variable_func, parameters)

            # Replace the group dependency that originally contained the group
            # type name, with one that names the instantiated group.
            argument_names = collect(keys(dag_deps))
            arg_idx = findfirst(key -> dag_deps[key] == group_dependency(group_type),
                                argument_names)
            dag_deps[argument_names[arg_idx]] = group_dependency(group_name, group_type)

            for (arg_name, dep) in dag_deps
                if dep isa Dependency && dep.kind == DepKind_GroupParameter
                    dag_deps[arg_name] = resolve_group_parameter(dep, group_name, object, group_type,
                                                                 group_types[group_type].variables)
                end
            end

            func_name = string(nameof(variable_func)::Symbol)
            group_var_name = "$group_name.$func_name"
            dag[group_var_name] = dag_deps
            functions[group_var_name] = variable_func
        end

        # And add all the parameters too
        # for (param_sym, param_type) in group_types[group_type].parameters
        #     param_name = "$group_name.$param_sym"
        #     parameters[param_name] = Parameter(param_name, getproperty(object, param_sym))
        # end
        for field in fieldnames(group_type)
            if fieldtype(group_type, field) <: Parameter
                register_parameter!(parameters, getproperty(object, field)::Parameter, "$(group_name).$(field)", true)
            elseif fieldtype(group_type, field) <: Displayable
                displayable = getproperty(object, field)::Displayable
                displayable.name = "$(group_name).$(field)"
                displayables[displayable.name] = displayable
            elseif fieldtype(group_type, field) <: Callback
                callbacks["$(group_name).$(field)"] = getproperty(object, field)::Callback
            end
        end

        # And all the inputs
        for (input_func, deps) in ctx_inputs
            input_name = string(nameof(input_func)::Symbol)

            if length(deps) == 1
                input_group_type = deps[1][2].group_type
                if input_group_type === group_type
                    group_input_name = "$group_name.$input_name"
                    new_deps = OrderedDict(deps)
                    # Similarly to variables, we replace the group dependency
                    # that contained the group type name with one that contains
                    # the instantiated name.
                    new_deps[first(keys(new_deps))] = group_dependency(group_name, group_type)
                    inputs[group_input_name] = new_deps
                    functions[group_input_name] = input_func
                end
            end
        end
    end

    for (func, deps) in ctx_inputs
        if isempty(deps) || !(deps[1][2] isa Dependency && deps[1][2].kind == DepKind_Group)
            name = string(nameof(func)::Symbol)
            throw(XfaContextException("'$(name)' must belong to a Group to be a valid Input"))
        end
    end

    # All the groups are registered by now
    for (var_name, var_deps) in dag
        for (arg_name, dep) in var_deps
            if dep isa Dependency && dep.kind == DepKind_Subvariable
                var_deps[arg_name] = resolve_subvariable(dep, dag, var_name)
            end
        end
    end

    # Check that it has no cycles by attempting to sort it
    topological_sort(dag)

    ctx_subvariables = Dict{String, Vector{String}}()
    ctx_postprocessors = Dict{String, AbstractPostprocessor}()
    ctx_variable_postprocessors = Dict{String, Vector{String}}()
    for name in keys(dag)
        # For grouped variables the DAG name (e.g. "my_corr.correlate")
        # differs from the bare function name used in the trait methods
        # (e.g. subvariable "correlate.avg"), so we remap.
        func_base = string(nameof(functions[name])::Symbol)
        ctx_subvariables[name] = String[replace(s::String, func_base => name; count=1)
                                         for s in variable_subvariables(functions[name])]

        pps = variable_postprocessors(functions[name])
        if !isempty(pps)
            ctx_variable_postprocessors[name] = String[]

            for (pp_name, processor) in pps
                pp_name = replace(pp_name::String, func_base => name; count=1)
                source = pp_name[1:findlast('.', pp_name) - 1]
                if source != name && source ∉ ctx_subvariables[name]
                    throw(XfaContextException("Postprocessor '$(pp_name)' has unknown source subvariable '$(source)'"))
                end
                ctx_postprocessors[pp_name] = processor
                push!(ctx_variable_postprocessors[name], pp_name)

                # Add subvariable names that weren't known at macro time
                # (postprocessors named by default_name)
                if pp_name ∉ ctx_subvariables[name]
                    push!(ctx_subvariables[name], pp_name)
                end

                # Register Parameter fields from postprocessor instances
                for field in fieldnames(typeof(processor))
                    if fieldtype(typeof(processor), field) <: Parameter
                        register_parameter!(parameters, getproperty(processor, field)::Parameter, "$(pp_name).$(field)", true)
                    end
                end
            end
        end

        # Each instance (references and group members included) gets its own
        # copy of the @parameter defaults.
        for (field, default) in variable_parameters(functions[name])
            param_name = "$(name).$(field)"
            if param_name in ctx_subvariables[name]
                throw(XfaContextException("@parameter '$(param_name)' has the same name as a subvariable"))
            end

            param = if default isa Parameter
                @set default.value = deepcopy(default.value)
            else
                Parameter(deepcopy(default))
            end
            register_parameter!(parameters, param, param_name, false)
        end
    end

    global worker_state = WorkerState(; dag_functions=functions, current_ctx_module=ctx_module, parameters)
    for name in keys(worker_state.dag_functions)
        worker_state.task_locks[name] = ReentrantLock()
    end

    # Resolve @display references to fully-qualified parameter names. A
    # reference with a dot ("GroupType.field") names a group field and is
    # mapped to the instantiated group: variables in a group are named
    # "$group_name.$func_name", so we use the variable's group_name prefix.
    # A reference without a dot is a top-level Parameter binding name. The
    # result is keyed by plot target: the variable or one of its subvariables.
    ctx_displays = Dict{String, Vector{String}}()
    for var_name in keys(dag)
        func_base = string(nameof(functions[var_name])::Symbol)
        for (target, ref) in variable_displays(functions[var_name])
            target = replace(target::String, func_base => var_name; count=1)
            if target != var_name && target ∉ ctx_subvariables[var_name]
                throw(XfaContextException("@display targets unknown subvariable '$(target)' (on variable '$(var_name)')"))
            end

            param_name = if startswith(ref, '.')
                # A @parameter of the variable itself
                "$(var_name)$(ref)"
            elseif occursin('.', ref)
                _, field = split(ref, '.'; limit=2)
                group_name, _ = split(var_name, '.'; limit=2)
                "$(group_name).$(field)"
            else
                ref::String
            end
            if !haskey(parameters, param_name)
                throw(XfaContextException("@display references unknown parameter '$(param_name)' (from '$(ref)' on variable '$(var_name)')"))
            end
            push!(get!(ctx_displays, target, String[]), param_name)
        end
    end

    ctx = ContextState(; functions, group_types, groups, dag,
                     subvariables=ctx_subvariables,
                     variable_postprocessors=ctx_variable_postprocessors,
                     postprocessors=ctx_postprocessors,
                     displays=ctx_displays,
                     parameters, displayables, callbacks, exprs, inputs, prelude, dep_router)
    ctx.dep_to_input = build_dep_routing(ctx, dep_router)
    if isdefined(ctx_module, :DAMNIT_VARIABLES)
        ctx.damnit_entries = DamnitEntry[parse_damnit_entry(entry) for entry in ctx_module.DAMNIT_VARIABLES]
        ctx.saved_outputs = expand_saved_outputs(ctx, ctx.damnit_entries)
    end
    global current_ctx = ctx
    return ctx
end

function load_from_file(ctx_path::AbstractString; @nospecialize(dep_router=Returns(nothing)), prelude=Expr[])
    if !isfile(ctx_path)
        throw(ArgumentError("$(ctx_path) is not a file!"))
    end

    ctx = load_from_string(read(ctx_path, String); dep_router, prelude)
    ctx.path = ctx_path
    return ctx
end

# Resolve a GroupParameter dependency of a variable of the instantiated group
# `object`. It may reference a Parameter field of the group (whose current
# Dependency value is returned), another @Variable in the group, or a
# subvariable of one.
function resolve_group_parameter(dep::Dependency, group_name, object, group_type, group_vars)
    dot_idx = findfirst('.', dep.parameter)
    head = isnothing(dot_idx) ? dep.parameter : dep.parameter[1:dot_idx-1]
    tail = isnothing(dot_idx) ? "" : dep.parameter[dot_idx+1:end]
    head_sym = Symbol(head)

    if hasfield(group_type, head_sym) && fieldtype(group_type, head_sym) <: Parameter
        if !isempty(tail)
            throw(XfaContextException("Parameter '$head' of group '$(group_name)' cannot be subscripted with '.$tail'"))
        end
        param = getproperty(object, head_sym)
        if !isassigned(param)
            # Unset dependency: kept in the DAG so the variable's positional
            # args still line up, but the scheduler ignores it (no channel, no
            # trainmatching) and stream_variable passes `nothing` for this arg.
            # A required one may still be filled in from `device_classes`, so
            # `rewire_dag!` checks it at pipeline start.
            return param
        elseif !(param.value isa Dependency)
            throw(XfaContextException("Parameter '$head' of group '$(group_name)' must hold a Dependency value"))
        else
            # A dotted name in a DepKind_Variable means a subvariable reference
            # (the user-facing `Dependency("foo.bar")` form can't disambiguate).
            # Promote it so topological_sort and the group-variable rewrite in
            # load_from_module see the right kind.
            resolved = param.value
            if resolved.kind == DepKind_Variable
                d = findfirst('.', resolved.name)
                if !isnothing(d)
                    resolved = subvariable_dependency(resolved.name[1:d-1], resolved.name[d+1:end])
                end
            end
            return resolved
        end
    elseif any(nameof(f) == head_sym for f in group_vars)
        var_name = "$group_name.$head"
        return isempty(tail) ? Dependency(var_name) : subvariable_dependency(var_name, tail)
    else
        throw(XfaContextException("'$head' is not a Parameter field or @Variable of $(nameof(group_type))"))
    end
end

function _get_group_objects(ctx_module, group_types)
    group_objects = Tuple{String, DataType, Any}[]

    for name in names(ctx_module; all=true)
        object = getproperty(ctx_module, name)
        # A closure capturing `object` would be compiled for each object's type
        for group_type in keys(group_types)
            if object isa group_type
                push!(group_objects, (string(name), group_type, object))
                break
            end
        end
    end

    return group_objects
end

function _get_deps(func, parameters)
    final_deps = OrderedDict()

    for (arg_name, dep) in variable_dependencies(func)
        if !(dep isa Dependency)
            throw(ArgumentError("Dependency of type '$(typeof(dep))' is not allowed"))
        end

        if dep.kind == DepKind_Variable && haskey(parameters, dep.name)
            dep = parameters[dep.name]
        end

        final_deps[arg_name] = dep
    end

    return final_deps
end

# Some methods to allow push!'ing to a DimArray
function Base.push!(data::DD.AbstractDimVector, x, lookup_values=nothing)
    push!(DD.parent(data), x)
    for (name, value) in pairs(lookup_values)
        push!(parent(DD.lookup(data, name)), value)
    end

    return DD.rebuild(data)
end

function Base.empty!(data::DD.DimVector)
    empty!(parent(data))
    empty!(parent(DD.lookup(data, DD.dims(data)[1])))

    return DD.rebuild(data)
end

using PrecompileTools: @setup_workload, @compile_workload

# Precompilation can only eval into submodules of the package, so the workload
# context is loaded into this instead of an anonymous module.
module _InternalPrecompileModule end

@setup_workload begin
    ctx_str = raw"""
    @Input function input(::Context.MockInput, output) end
    mock = Context.MockInput()

    foo_scale = Parameter(1.0)

    @Variable function foo(data -> karabo"FOO/BAR/BAZ:output[data.image]")
        @postprocess Mean()
        data .* foo_scale[]
    end

    @Variable function bar(x -> foo, y -> foo.mean)
        x .+ y
    end

    @Group struct Filter
        source::Parameter{Dependency}
        threshold::Parameter{Float64} = Parameter(1.0)
        roi::Parameter{RectROI} = Parameter(RectROI())
    end

    @Variable function filtered(group::Filter, data -> Filter.source)
        @display group.roi
        data
    end

    filt = Filter(; source=karabo"FOO/BAR/BAZ:output[data.image]")
    """

    @compile_workload begin
        exprs = eval_context(_InternalPrecompileModule, ctx_str, Expr[])
        @invokelatest load_from_module(_InternalPrecompileModule, exprs; dep_router=(topic, source) -> nothing)

        # For Correlation.fit
        sol = solve(CurveFitProblem([1.0, 2.0, 3.0], [2.0, 4.0, 6.0]), LinearCurveFitAlgorithm())
        successful_retcode(sol.retcode)
        rss(sol)
    end

    global current_ctx = nothing
    global worker_state = WorkerState()
end

end # module XfaContext
