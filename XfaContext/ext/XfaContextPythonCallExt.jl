# Offline replay against an extra-data DataCollection: the stream API declared
# in XfaContext/src/offline.jl and the `run(ctx, dc; select, override)` method
# built on it.
module XfaContextPythonCallExt

using XfaContext: XfaContext as Ctx, ContextState, Dependency, external_dependencies,
    monitored_dependencies, prepare_offline!, run_offline_plan
using DimensionalData: DimArray
import DimensionalData as DD
using FileWatching: FDWatcher
using PythonCall

# Build the KeyData for a dependency. Control (slow) data is keyed with a
# `.value` suffix, so fall back to that when the bare property isn't a key of
# the source.
function dep_key_data(selection, dep)
    keys = Set(pyconvert(Vector{String}, selection.keys_for_source(dep.source)))
    key = dep.property in keys ? dep.property : dep.property * ".value"
    return selection[pytuple((dep.source, key))]
end

function has_key_data(dc, dep)
    if dep.source in dc.all_sources
        keys = pyconvert(Vector{String}, dc.keys_for_source(dep.source))
        return dep.property in keys || dep.property * ".value" in keys
    else
        return false
    end
end

# Label each distinct (source, property) for the streamer, which hands a train's
# data back as fields of a dataclass, so the labels have to be identifiers
# rather than dependency names. Returns the sources to stream and the label each
# dependency reads its data from; two dependencies naming the same data (one of
# them through a proxy, say) share a label so it's only read once.
function label_sources(selection, deps)
    sources = pydict()
    labels = Dict{String, Symbol}()
    by_data = Dict{Tuple{String, String}, Symbol}()

    for dep in deps
        data = (dep.source, dep.property)
        if !haskey(by_data, data)
            label = Symbol("source_", length(by_data) + 1)
            by_data[data] = label
            sources[string(label)] = dep_key_data(selection, dep)
        end

        labels[dep.name] = by_data[data]
    end

    return sources, labels
end

function Ctx.open_data_collection(proposal::Integer, run::Integer, directory::AbstractString)
    extra_data = pyimport("extra_data")
    if isempty(directory)
        return extra_data.open_run(proposal, run)
    else
        return extra_data.RunDirectory(directory)
    end
end

# `(device, class_id)` pairs like a webproxy lists devices: instrument sources
# `DEV:pipe` collapse to their device.
function Ctx.data_collection_devices(dc::Py)
    devices = Dict{String, String}()
    for src in dc.control_sources
        class_id = dc[src].device_class
        devices[pyconvert(String, src)] = pyis(class_id, pybuiltins.None) ? "" : pyconvert(String, class_id)
    end
    for src in dc.instrument_sources
        get!(devices, first(split(pyconvert(String, src), ':')), "")
    end
    return sort!([(name, class_id) for (name, class_id) in devices])
end

# The proposal and run number from the run's metadata, if it has them
function Ctx.data_collection_run(dc::Py)
    meta = dc.run_metadata()
    if pyconvert(Bool, pycontains(meta, "proposalNumber"))
        return pyconvert(Int, meta["proposalNumber"]), pyconvert(Int, meta["runNumber"])
    else
        return nothing
    end
end

function insert_leaf!(node, key)
    parts = split(key, '.')
    for part in parts[1:end - 1]
        node = get!(node, String(part), Dict{String, Any}())
    end
    node[String(parts[end])] = Dict{String, Any}("nodeType" => "Leaf")
end

# A Karabo-style schema for a device in the run, in the shape the client's
# `schema_property_names` parses.
function Ctx.data_collection_schema(dc::Py, device::AbstractString)
    schema = Dict{String, Any}()
    if pyconvert(Bool, device in dc.control_sources)
        for key in dc[device].keys(; inc_timestamps=false)
            insert_leaf!(schema, pyconvert(String, key))
        end
    end

    for src in dc.instrument_sources
        dev, pipe = split(pyconvert(String, src), ':'; limit=2)
        if dev == device
            pipe_schema = Dict{String, Any}()
            for key in dc[src].keys()
                insert_leaf!(pipe_schema, pyconvert(String, key))
            end
            schema[String(pipe)] = Dict{String, Any}("noInputShared" => true, "schema" => pipe_schema)
        end
    end
    return schema
end

# Build an assembler from an extra-geom geometry object, the same way as
# generate_assembly_lut.py: each assembled pixel holds the 0-based C-flat index
# of the input pixel that landed there (NaN in gaps).
function Ctx.AssemblerLUT(geom::Py)
    np = pyimport("numpy")
    data_shape = pyconvert(Tuple{Int, Int, Int}, geom.expected_data_shape)
    idx = np.arange(prod(data_shape); dtype=np.float64).reshape(data_shape...)
    assembled = pyconvert(Array{Float64}, geom.position_modules_fast(idx)[0])

    # The transpose's column-major order is the numpy array's C-flat order
    ny, nx = size(assembled)
    lut = Vector{UInt64}(undef, prod(data_shape))
    for (out_idx, in_idx) in enumerate(permutedims(assembled))
        if !isnan(in_idx)
            lut[Int(in_idx) + 1] = out_idx
        end
    end

    return Ctx.AssemblerLUT(lut, (nx, ny))
end

# Only arrays whose raw element type is `T` itself (not e.g. Python objects)
# can be wrapped as a plain Array.
function Ctx.unwrap_python(array::PyArray{T}) where {T}
    if PythonCall.Wrap.pyarray_get_R(T) != T
        throw(ArgumentError("Cannot unwrap a PyArray of $T"))
    elseif strides(array) != Base.size_to_strides(1, size(array)...)
        throw(ArgumentError("Cannot unwrap a non-contiguous PyArray"))
    end
    return unsafe_wrap(Array, Ptr{T}(array.ptr), size(array))
end
python_backed(array::PyArray) = true
python_backed(array::AbstractArray) = parent(array) !== array && python_backed(parent(array))

function Ctx.unwrap_python(array::AbstractArray)
    if python_backed(array)
        throw(ArgumentError("Cannot unwrap a Python-backed $(nameof(typeof(array)))"))
    end
    return array
end

function Ctx.unwrap_python(array::SubArray)
    if python_backed(array)
        return view(Ctx.unwrap_python(parent(array)), parentindices(array)...)
    else
        return array
    end
end

function Ctx.unwrap_python(value::DimArray)
    if python_backed(value) || any(dim -> python_backed(parent(DD.lookup(dim))), DD.dims(value))
        dims = map(DD.dims(value)) do dim
            lookup = DD.lookup(dim)
            DD.rebuild(dim, DD.rebuild(lookup; data=Ctx.unwrap_python(parent(lookup))))
        end
        return DD.rebuild(value; data=Ctx.unwrap_python(parent(value)), dims)
    else
        return value
    end
end

class_fqn(cls::Py) = join(string.([cls.__module__, cls.__qualname__]), ".")
python_fqn(obj::Py) = class_fqn(obj.__class__)

# numpy arrays are wrapped with their dimensions reversed so the fast axis stays
# the same, xarray DataArrays become DimArrays, and scalars are converted.
# Anything else is an error rather than a Python object sent to the GUI.
function Ctx.convert_python(x::Py)
    fqn = python_fqn(x)
    if fqn == "numpy.ndarray"
        return PyArray(x.T)
    elseif fqn == "xarray.core.dataarray.DataArray"
        return pyconvert(DimArray, x; copy=false)
    else
        value = pyconvert(Union{Nothing, Number, String}, x, x)
        if value isa Py
            throw(ArgumentError("Cannot convert a Python $(fqn) to Julia, return a numpy array, xarray DataArray or scalar instead"))
        end
        return value
    end
end

# A view into the streamer's buffers, valid until the train is returned. A
# scalar (slow) property arrives as a 0-dimensional array, unwrapped here.
function train_value(array)
    value = pyconvert(DimArray, array; copy=false)
    # Object arrays (e.g. strings) are converted to Julia values as they are online
    if eltype(value) == Py
        value = map(x -> pyconvert(Any, x), value)
    end
    return ndims(value) == 0 ? value[] : value
end

# A run replayed train by train. `monitored` is the subset of `deps` that
# groups watch for changes. Train objects stay in `pending` until `release!`
# hands their slots back. Without deps the stream only supplies the train clock.
struct TrainStream
    streamer::Union{Py, Nothing}
    iterator::Union{Py, Nothing}
    deps::Vector{Dependency}
    monitored::Vector{Dependency}
    labels::Dict{String, Symbol}
    train_ids::Vector{Int}
    timestamps::Dict{Int, Float64}
    pending::Base.Lockable{Dict{Int, Py}, ReentrantLock}
    last_values::Dict{String, Any}
    last_update_tids::Dict{String, Int}
end

# Only trains where every (source, property) is present are streamed. Deps
# missing from the run entirely are dropped, so their variables never run. The
# streamer reads up to `buffer_slots` chunks of `trains_per_chunk` trains ahead.
function Ctx.open_stream(dc::Py, deps::Vector{Dependency}, monitored::Vector{Dependency}=Dependency[];
                         trains_per_chunk=16, buffer_slots=16)
    absent = filter(dep -> !has_key_data(dc, dep), deps)
    if !isempty(absent)
        @warn "Some dependencies aren't in the run, skipping them" deps=[dep.name for dep in absent]
        deps = setdiff(deps, absent)
        monitored = setdiff(monitored, absent)
    end

    if isempty(deps)
        train_ids = pyconvert(Vector{Int}, dc.train_ids)
        return TrainStream(nothing, nothing, deps, monitored, Dict{String, Symbol}(), train_ids,
                           train_timestamps(dc, train_ids), Base.Lockable(Dict{Int, Py}()),
                           Dict{String, Any}(), Dict{String, Int}())
    end

    selection = dc.select(unique([(dep.source, dep.property) for dep in deps]); require_all=true)
    train_ids = pyconvert(Vector{Int}, selection.train_ids)
    sources, labels = label_sources(selection, deps)
    streamer = pyimport("extra_data.export").MemoryStreamer()
    iterator = streamer.event_iterator(sources; trains_per_part=1,
                                       reader_trains_per_chunk=trains_per_chunk,
                                       n_buffer_slots=buffer_slots)
    return TrainStream(streamer, iterator, deps, monitored, labels, train_ids,
                       train_timestamps(selection, train_ids), Base.Lockable(Dict{Int, Py}()),
                       Dict{String, Any}(), Dict{String, Int}())
end

# Each train's timestamp in Unix seconds. Files before format 1.0 have NaT
# (negative as an int64) instead, which is left out.
function train_timestamps(dc::Py, train_ids)
    ns = pyconvert(Vector{Int}, dc.train_timestamps().astype("int64"))
    return Dict(tid => t / 1e9 for (tid, t) in zip(train_ids, ns) if t >= 0)
end

# Convert a train object to the `(tid, timestamp, data)` the input emits. Files have no
# update tid for control properties, so the `<property>.timestamp.tid` stamp
# `stream_input` checks is synthesized: bumped whenever the value changes.
function train_data(stream::TrainStream, td)
    tid = pyconvert(Int, td.trainId)
    data = Dict{String, Dict{String, Any}}()
    for dep in stream.deps
        value = train_value(getproperty(td, stream.labels[dep.name]))
        get!(data, dep.source, Dict{String, Any}())[dep.property] = value
    end

    for dep in stream.monitored
        value = data[dep.source][dep.property]
        if !haskey(stream.last_values, dep.name) || !isequal(stream.last_values[dep.name], value)
            stream.last_values[dep.name] = value isa AbstractArray ? copy(value) : value
            stream.last_update_tids[dep.name] = tid
        end
        data[dep.source][dep.property * ".value"] = value
        data[dep.source][dep.property * ".timestamp.tid"] = stream.last_update_tids[dep.name]
    end

    return tid, get(stream.timestamps, tid, nothing), data
end

# Push one `(tid, timestamp, data)` per train into `channel` until the stream ends or the
# channel is closed, at most `rate[]` trains per second (read per train, so it
# can change live). The iterator's fd is only a (possibly spurious) wake-up
# call, so after each one every ready train is drained.
function Ctx.feed!(stream::TrainStream, channel, rate=Ref(Inf))
    next = time()
    if isnothing(stream.iterator)
        for tid in stream.train_ids
            wait_time = next - time()
            if wait_time > 0
                sleep(wait_time)
            end
            next = time() + 1 / rate[]
            put!(channel, (tid, get(stream.timestamps, tid, nothing), Dict{String, Dict{String, Any}}()))
        end
        return
    end

    iterator = stream.iterator
    watcher = FDWatcher(RawFD(pyconvert(Int, iterator.fd)), true, false)

    try
        while true
            wait(watcher)

            while true
                td = iterator.get()
                if pyis(td, pybuiltins.None)
                    break
                end

                tid, timestamp, data = train_data(stream, td)
                @lock stream.pending stream.pending[][tid] = td
                wait_time = next - time()
                if wait_time > 0
                    sleep(wait_time)
                end
                next = time() + 1 / rate[]
                put!(channel, (tid, timestamp, data))
            end

            if pyconvert(Bool, iterator.ended)
                break
            end
        end
    catch ex
        if !(ex isa InvalidStateException)
            rethrow()
        end
    finally
        close(watcher)
    end
end

# Called as the offline runner's input feeder
(stream::TrainStream)(channel) = Ctx.feed!(stream, channel)

function Ctx.release!(stream::TrainStream, tid::Integer)
    if !isnothing(stream.iterator)
        td = @lock stream.pending pop!(stream.pending[], tid)
        stream.iterator.done(td)
    end
end

function Base.close(stream::TrainStream)
    if !isnothing(stream.iterator)
        try
            stream.iterator.close()
        finally
            stream.streamer.close()
        end
    end
end

# Check whether `dc` is an extra_data DataCollection without importing
# extra_data: if the module isn't already loaded, the object can't be one. This
# mirrors EXtra's `_isinstance_no_import` trick.
function is_data_collection(dc)
    extra_data = pyimport("sys").modules.get("extra_data")
    if pyis(extra_data, pybuiltins.None)
        return false
    end
    return pyisinstance(dc, extra_data.DataCollection)
end

# Without `damnit` every output is returned per train. With it only the
# DAMNIT_VARIABLES are recorded and then submitted to the proposal's DAMNIT, or
# to the DAMNIT directory `damnit` names. A failed submission throws.
function Ctx.run(ctx::ContextState, dc::Py;
                 damnit::Union{Bool, AbstractString}=false, provenance="xfa-offline",
                 select=damnit == false ? String[] : collect(keys(ctx.saved_outputs)),
                 override=Dict{String, Any}(), trains_per_chunk=16, buffer_slots=16)
    if !is_data_collection(dc)
        throw(ArgumentError("Expected an extra_data DataCollection, got a $(pytype(dc))"))
    end

    damnit_dir = damnit isa AbstractString ? damnit : nothing
    damnit = damnit != false
    run_id = Ctx.data_collection_run(dc)
    if damnit
        if isnothing(run_id)
            throw(ArgumentError("Cannot save to DAMNIT, the run's metadata has no proposal and run number"))
        elseif isempty(ctx.saved_outputs)
            throw(ArgumentError("Cannot save to DAMNIT, the context doesn't define DAMNIT_VARIABLES"))
        end
    end

    plan = copy(ctx)
    prepare_offline!(plan, select, override)
    saved_outputs = damnit ? ctx.saved_outputs : nothing

    # Devices are resolved from the run before picking what to stream, since
    # that can change the dependencies.
    devices = [Ctx.SourceInfo("", name, class_id) for (name, class_id) in Ctx.data_collection_devices(dc)]
    Ctx.resolve_all_sources!(plan, devices)
    Ctx.rewire_dag!(plan)

    deps = external_dependencies(plan)
    monitored = intersect(deps, monitored_dependencies(plan))
    stream = Ctx.open_stream(dc, deps, monitored; trains_per_chunk, buffer_slots)

    results = try
        run_offline_plan(plan, stream.train_ids, stream; saved_outputs, run_id)
    finally
        close(stream)
    end

    if damnit
        proposal, run = run_id
        values = Dict{String, Any}(Ctx.damnit_name(name) => (Ctx.damnit_title(name), value)
                                   for (name, value) in results)
        attrs = Dict("xfa_context_path" => ctx.path, "xfa_context" => ctx.code)
        Ctx.submit_damnit(proposal, run, values, Dict{String, Exception}(); provenance, damnit_dir, attrs)
        @info "Saved run $(run) of proposal $(proposal) to DAMNIT" n=length(values)
    end

    return results
end

# Plain arrays are transposed like DimArrays to keep the fast axis the same
function damnit_value(x::DD.AbstractDimArray, attrs)
    da = Py(x; xarray=true)
    da.attrs.update(pydict(attrs))
    da
end
damnit_value(x::AbstractArray, attrs) = pyimport("numpy").asarray(Py(x)).T
damnit_value(x, attrs) = Py(x)
# A (title, value) tuple sets the variable's title
damnit_value((title, x)::Tuple{AbstractString, Any}, attrs) = pytuple((title, damnit_value(x, attrs)))

function Ctx.submit_damnit(proposal, run, values, errors; provenance, damnit_dir=nothing,
                           attrs=Dict{String, String}())
    # damnit is optional, so it's only imported when needed
    damnit = pyimport("damnit")
    py_values = pydict(name => damnit_value(value, attrs) for (name, value) in values)
    py_errors = pydict(name => pybuiltins.Exception(sprint(showerror, ex)) for (name, ex) in errors)
    damnit.submit(proposal, run, py_values; provenance, errors=py_errors, damnit_dir)
end

end # module XfaContextPythonCallExt
