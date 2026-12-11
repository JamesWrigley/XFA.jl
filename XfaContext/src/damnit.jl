# Something during a run that makes its saved data inconsistent
struct RunEvent
    tid::Int
    outputs::Vector{String}
    message::String
end

# The recorded trains of a saved output, with each train's sample flattened
# into `data` one after another. With SaveMode_Last only the latest sample is
# kept. The metadata is the latest sample's.
@kwdef mutable struct SaveBuffer{T}
    const mode::SaveMode
    const is_array::Bool
    const sample_size::Tuple{Vararg{Int}}
    const tids::Vector{Int} = Int[]
    const data::Vector{T}

    # The output's axes and labels
    meta::VariableData{Nothing} = VariableData(; data=nothing)
    # A DimArray's dims, refdims, name and metadata
    dims::Maybe{Tuple} = nothing
    refdims::Tuple = ()
    name::Any = DD.NoName()
    metadata::Any = DD.NoMetadata()
end

function SaveBuffer(mode::SaveMode, sample)
    is_array = sample isa AbstractArray
    T = is_array ? eltype(sample) : typeof(sample)
    sample_size = is_array ? size(sample) : ()
    # Reserve room for a few hundred trains up front so the vector doesn't
    # have to grow (reallocate and copy) often. It still grows by itself past
    # that.
    capacity = mode == SaveMode_PerTrain ? 300 : 1
    data = sizehint!(T[], capacity * prod(sample_size))
    SaveBuffer{T}(; mode, is_array, sample_size, data)
end

# Whether a sample can be stored with the buffer's earlier ones
function fits(buffer::SaveBuffer{T}, sample) where {T}
    if sample isa AbstractArray
        buffer.is_array && eltype(sample) == T && size(sample) == buffer.sample_size
    else
        !buffer.is_array && sample isa T
    end
end

# Store a train's sample. It has to be copied, since an output is only valid
# until its train has cleared the pipeline (e.g. MovingAvg returns its own
# buffer, and inputs may be views into re-used buffers).
function store!(buffer::SaveBuffer, out::VariableData)
    sample = out.data
    if buffer.mode == SaveMode_Last
        # Drop the previous sample, keeping the vector's memory for the next
        empty!(buffer.tids)
        empty!(buffer.data)
    end

    push!(buffer.tids, out.tid)
    if sample isa AbstractArray
        # This is the copy: append! grows `data` (reallocating when its
        # capacity runs out) and copies the sample's elements onto its end.
        append!(buffer.data, sample)
    else
        push!(buffer.data, sample)
    end

    buffer.meta = VariableData(; data=nothing, x_axis=out.x_axis, y_axis=out.y_axis,
                               xlabel=out.xlabel, ylabel=out.ylabel, unit=out.unit)
    if sample isa DD.AbstractDimArray
        buffer.dims = DD.dims(sample)
        buffer.refdims = DD.refdims(sample)
        buffer.name = DD.name(sample)
        buffer.metadata = DD.metadata(sample)
    else
        buffer.dims = nothing
    end
end

# The recorded outputs of a run
@kwdef mutable struct RunSession
    const run::DaqRun
    ntrains::Int = 0
    latest_tid::Int = 0
    const buffers::Dict{String, SaveBuffer} = Dict{String, SaveBuffer}()
    const events::Vector{RunEvent} = RunEvent[]
end

# The run being recorded, for showing its progress
struct RunStatus
    proposal::Int
    run::Int
    ntrains::Int
    nbytes::Int
    saving::Bool
end

function RunStatus(session::RunSession, saving)
    nbytes = sum(buffer -> sizeof(buffer.data), values(session.buffers); init=0)
    RunStatus(session.run.proposal, session.run.run, session.ntrains, nbytes, saving)
end

# Read from the context's atomics, so it doesn't take the session lock. A run
# being saved is shown over one being recorded.
function run_status(ctx)
    saving = ctx.saving_run[]
    isnothing(saving) ? ctx.recording_run[] : saving
end

function parse_save_mode(mode::Symbol)
    if mode == :per_train
        SaveMode_PerTrain
    elseif mode == :last
        SaveMode_Last
    else
        throw(XfaContextException("Unknown save mode :$(mode) in DAMNIT_VARIABLES, expected :per_train or :last"))
    end
end

# A DAMNIT_VARIABLES entry: a pattern, optionally with a save mode override
struct DamnitEntry
    pattern::String
    override::Maybe{SaveMode}
end

parse_damnit_entry(pattern::AbstractString) = DamnitEntry(pattern, nothing)
parse_damnit_entry(entry::Pair{<:AbstractString, Symbol}) = DamnitEntry(entry.first, parse_save_mode(entry.second))
function parse_damnit_entry(entry)
    throw(XfaContextException("Invalid DAMNIT_VARIABLES entry $(repr(entry)), expected \"pattern\" or \"pattern\" => :mode"))
end

# The name an output is saved under in DAMNIT, which must be an identifier
damnit_name(name) = replace(name, '.' => '_')
damnit_title(name) = replace(name, '.' => '/')

# The names of every variable and subvariable of a context
output_names(ctx) = [collect(keys(ctx.dag)); reduce(vcat, values(ctx.subvariables); init=String[])]

# Expand DAMNIT_VARIABLES entries against the context's variables and
# subvariables into the saved outputs and their save mode overrides. Every
# pattern must match something, and a name can't get two different overrides.
function expand_saved_outputs(ctx, entries::Vector{DamnitEntry})
    outputs = output_names(ctx)
    saved = Dict{String, Maybe{SaveMode}}()
    for (; pattern, override) in entries
        re = pattern_regex(pattern)
        matches = filter(name -> occursin(re, name), outputs)
        if isempty(matches)
            throw(XfaContextException("DAMNIT_VARIABLES pattern '$(pattern)' matches no variables"))
        end

        for name in matches
            existing = get(saved, name, nothing)
            if isnothing(override)
                saved[name] = existing
            elseif isnothing(existing) || existing == override
                saved[name] = override
            else
                throw(XfaContextException("'$(name)' has conflicting save modes in DAMNIT_VARIABLES"))
            end
        end
    end

    damnit_names = Dict{String, String}()
    for name in keys(saved)
        dname = damnit_name(name)
        if haskey(damnit_names, dname)
            throw(XfaContextException("'$(name)' and '$(damnit_names[dname])' would both be saved to DAMNIT as '$(dname)'"))
        end
        damnit_names[dname] = name
    end

    saved
end

# Replace the DAMNIT_VARIABLES entries of a loaded context. Newly saved outputs
# and changed overrides take effect from the next train, which is kept as a run
# event since their data will be partial. Outputs no longer saved have their
# buffers dropped.
function set_damnit_entries!(ctx, entries::Vector{DamnitEntry})
    saved = expand_saved_outputs(ctx, entries)
    @lock ctx.run_sessions begin
        old = ctx.saved_outputs
        ctx.damnit_entries = entries
        ctx.saved_outputs = saved

        changed = sort!([name for (name, override) in saved
                         if !haskey(old, name) || old[name] != override])
        for session in values(ctx.run_sessions[])
            filter!(kv -> haskey(saved, kv.first), session.buffers)
            if !isempty(changed)
                message = "$(length(changed)) saved output(s) changed partway through the run"
                @warn message tid=session.latest_tid
                push!(session.events, RunEvent(session.latest_tid, changed, message))
            end
        end
    end
end

# Record the saved outputs among a variable's output and its subvariables.
# Called with the lock held.
function record_output!(sessions, saved, vd::VariableData)
    if !haskey(sessions, vd.run)
        @info "Recording run $(vd.run.run) of proposal $(vd.run.proposal) from train $(vd.tid)"
        sessions[vd.run] = RunSession(; run=vd.run)
    end
    session = sessions[vd.run]
    session.latest_tid = max(session.latest_tid, vd.tid)

    if haskey(saved, vd.name)
        record_sample!(session, vd.name, saved[vd.name], vd)
    end
    for (name, out) in vd.subvariables
        if haskey(saved, name)
            record_sample!(session, name, saved[name], out)
        end
    end
end

# Called once every variable has emitted for train `tid` of `run`, which means
# every other run with only older trains has ended and can be saved. Trains
# don't clear in order, so an older train of another run doesn't end one.
function train_cleared!(ctx, tid, run, saved_runs)
    ended = @lock ctx.run_sessions begin
        sessions = ctx.run_sessions[]
        status = nothing
        if haskey(sessions, run)
            session = sessions[run]
            session.ntrains += 1
            status = RunStatus(session, false)
        end
        Threads.atomic_xchg!(ctx.recording_run, status)
        [pop!(sessions, r) for (r, session) in collect(sessions) if r != run && tid > session.latest_tid]
    end

    for session in ended
        push!(saved_runs, session.run)
        save_run(ctx, session)
    end
end

# Remove and return every run being recorded
function take_runs!(ctx)
    @lock ctx.run_sessions begin
        Threads.atomic_xchg!(ctx.recording_run, nothing)
        sessions = collect(values(ctx.run_sessions[]))
        empty!(ctx.run_sessions[])
        sessions
    end
end

# Skipped and failed trains (no data) aren't recorded. A buffer restarts when
# the mode or the sample's shape or type changes, since per-train samples have
# to be stacked.
function record_sample!(session::RunSession, name, override, out::VariableData)
    if !isnothing(out.data)
        mode = isnothing(override) ? out.save_mode : override
        buffer = get(session.buffers, name, nothing)
        if isnothing(buffer) || buffer.mode != mode || !fits(buffer, out.data)
            if !isnothing(buffer) && buffer.mode == mode == SaveMode_PerTrain
                message = "'$(name)' changed shape or type, dropping its earlier trains"
                @warn message tid=out.tid
                push!(session.events, RunEvent(out.tid, [name], message))
            end
            buffer = SaveBuffer(mode, out.data)
            session.buffers[name] = buffer
        end
        store!(buffer, out)
    end
end

# Write a run whose trains have all been recorded to DAMNIT
function save_run(ctx, session::RunSession)
    (; proposal, run) = session.run
    # Saving may have been turned off during the run
    if ctx.damnit_enabled[] && isempty(session.buffers)
        @warn "Run $(run) of proposal $(proposal) ended with no outputs recorded, not saving it to DAMNIT"
    elseif ctx.damnit_enabled[]
        status = RunStatus(session, true)
        Threads.atomic_xchg!(ctx.saving_run, status)
        # A failed submission (e.g. damnit not installed) mustn't take down the pipeline
        try
            saved = Dict{String, Any}(damnit_name(name) => (damnit_title(name), saved_value(name, buffer))
                                      for (name, buffer) in session.buffers)
            provenance = ctx.offline ? "xfa-offline" : "xfa-online"
            load_pythoncall()
            @invokelatest submit_damnit(proposal, run, saved, Dict{String, Exception}();
                                        provenance, damnit_dir=ctx.damnit_dir,
                                        attrs=Dict("xfa_context_path" => ctx.path, "xfa_context" => ctx.code))
            @info "Saved run $(run) of proposal $(proposal) to DAMNIT" n=length(saved) size=Base.format_bytes(status.nbytes; binary=false)
        catch ex
            @error "Saving run $(run) of proposal $(proposal) to DAMNIT failed" exception=(ex, catch_backtrace())
        finally
            Threads.atomic_xchg!(ctx.saving_run, nothing)
        end
    end
end

# The dimensions of a sample: a DimArray's own, otherwise the output's labelled
# axes where they fit (x along a vector, y and x along an image's rows and
# columns), otherwise anonymous `dim_N` dims numbered from 0 like extra_data's.
function sample_dims(buffer::SaveBuffer)
    if !isnothing(buffer.dims)
        buffer.dims
    else
        meta = buffer.meta
        axes = if length(buffer.sample_size) == 1
            [(meta.x_axis, meta.xlabel)]
        elseif length(buffer.sample_size) == 2
            [(meta.y_axis, meta.ylabel), (meta.x_axis, meta.xlabel)]
        else
            []
        end

        ntuple(length(buffer.sample_size)) do i
            default = Symbol(:dim_, i - 1)
            if i <= length(axes) && !isnothing(axes[i][1]) && length(axes[i][1]) == buffer.sample_size[i]
                axis, label = axes[i]
                DD.Dim{isnothing(label) ? default : Symbol(label)}(collect(axis))
            else
                DD.Dim{default}()
            end
        end
    end
end

# The value saved for a buffer, sharing its memory unless its trains have to be
# sorted. Per-train samples become a
# DimArray with a trailing `trainId` dimension, named after the output unless
# the samples are named DimArrays. A SaveMode_Last sample is saved as it was,
# a plain array or value staying plain.
function saved_value(name, buffer::SaveBuffer)
    name = buffer.name isa DD.NoName ? Symbol(name) : buffer.name
    if buffer.mode == SaveMode_Last
        if !buffer.is_array
            only(buffer.data)
        elseif isnothing(buffer.dims)
            reshape(buffer.data, buffer.sample_size)
        else
            DD.DimArray(reshape(buffer.data, buffer.sample_size), buffer.dims;
                        refdims=buffer.refdims, name, metadata=buffer.metadata)
        end
    else
        data = reshape(buffer.data, buffer.sample_size..., length(buffer.tids))
        tids = buffer.tids
        # Trains can be fed out of order, sort them (copying) if they were
        if !issorted(tids)
            perm = sortperm(tids)
            data = data[ntuple(Returns(:), length(buffer.sample_size))..., perm]
            tids = tids[perm]
        end
        dims = (sample_dims(buffer)..., DD.Dim{:trainId}(tids))
        DD.DimArray(data, dims; refdims=buffer.refdims, name, metadata=buffer.metadata)
    end
end

# Write a run's saved values to DAMNIT, implemented by the PythonCall extension
function submit_damnit end
