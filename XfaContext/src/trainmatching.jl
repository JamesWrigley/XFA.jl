# Stand-in payload sent in place of an unsubscribed array. Carries just enough
# shape info for the client to display plot buttons / type labels without
# needing the full data.
struct ArrayMetadata
    eltype::DataType
    size::Vector{Int}
end

# Exponentially-weighted running estimate of an event rate (Hz). Call
# `tick!(rr)` on each event; `value` is NaN until the second tick (a single
# event has no inter-arrival interval). The first interval seeds the EMA
# directly so it doesn't have to ramp up from zero.
mutable struct RunningRate
    α::Float64
    last_ts::Float64
    value::Float64
end
RunningRate(α::Real=0.2) = RunningRate(α, NaN, NaN)

function tick!(rr::RunningRate)
    now_ts = time()
    if !isnan(rr.last_ts) && now_ts > rr.last_ts
        instantaneous = 1 / (now_ts - rr.last_ts)
        rr.value = isnan(rr.value) ? instantaneous :
            rr.α * instantaneous + (1 - rr.α) * rr.value
    end
    rr.last_ts = now_ts
    return rr.value
end

# Plot specs are the typed form of a Vega-Lite spec, restricted to the subset
# the client draws: a PlotSpec is a layered spec and a LayerSpec one of its unit
# specs, with the same vocabulary (mark, encoding channels, lookup transform,
# params).

@enum Mark Mark_Line Mark_Point Mark_Bar Mark_Rect Mark_Rule
@enum FieldType FieldType_Quantitative FieldType_Nominal FieldType_Ordinal
@enum LookupKey LookupKey_TrainId LookupKey_Index
@enum ModelFunction ModelFunction_Gaussian ModelFunction_Linear

# An encoding channel. `field` is a field of the layer's variable: a dim by name
# or position (`index`, or `row`/`col`), `value`, or `trainId` for a scalar
# history. On a matrix grouped into series by a color channel, `index` runs
# along each series. `title` is "" when hidden, and nothing when left to the
# data's own labels.
struct ChannelDef
    field::String
    type::FieldType
    title::Union{String, Nothing}
    log::Bool
    scheme::Union{String, Nothing}
    binned::Bool
end

# Pulls `field` of `dataset` into the layer as `as`, matched on `key`.
struct LookupTransform
    key::LookupKey
    dataset::String
    field::String
    as::String
end

# A rule only has the channel of the axis its values are on (`x` for a vertical
# line, `y` for a horizontal one). Every other mark has both.
struct LayerSpec
    data::String
    mark::Mark
    opacity::Float64
    x::Union{ChannelDef, Nothing}
    y::Union{ChannelDef, Nothing}
    color::Union{ChannelDef, Nothing}
    lookups::Tuple{Vararg{LookupTransform}}
end

# An interval selection named after the parameter it edits. `initial` is
# unassigned when the spec gives no value.
struct RoiParam
    name::String
    initial::AbstractROI
end

# A model curve drawn over the spec's layers, its parameters read from dataset
# `params`. It's drawn across the x extent of the layers, which
# `to_x_intercept` widens to reach where a linear model crosses y = 0.
struct ModelOverlay
    func::ModelFunction
    params::String
    title::Union{String, Nothing}
    to_x_intercept::Bool

    function ModelOverlay(func, params, title, to_x_intercept)
        if to_x_intercept && func != ModelFunction_Linear
            throw(ArgumentError("to_x_intercept is only supported for linear models"))
        end
        new(func, params, title, to_x_intercept)
    end
end

# Sugar: the model function by name (:gaussian or :linear).
function ModelOverlay(func::Symbol; params::AbstractString,
                      title::Union{AbstractString, Nothing}=nothing, to_x_intercept::Bool=false)
    functions = (gaussian=ModelFunction_Gaussian, linear=ModelFunction_Linear)
    if !haskey(functions, func)
        throw(ArgumentError("unsupported model function :$(func), expected one of: $(join(keys(functions), ", "))"))
    end
    ModelOverlay(functions[func], String(params), isnothing(title) ? nothing : String(title), to_x_intercept)
end

# A named plot a variable advertises on `VariableData.plot_specs`, besides its
# default one. The user opens it by `name`; the rest may change from train to
# train and an open plot follows it.
struct PlotSpec
    name::String
    title::String
    xlabel::Union{String, Nothing}
    ylabel::Union{String, Nothing}
    layers::Vector{LayerSpec}
    rois::Vector{RoiParam}
    models::Vector{ModelOverlay}
    fixed_aspect::Bool
end

function Base.:(==)(a::PlotSpec, b::PlotSpec)
    all(f -> getfield(a, f) == getfield(b, f), fieldnames(PlotSpec))
end

function Base.hash(spec::PlotSpec, h::UInt)
    for f in fieldnames(PlotSpec)
        h = hash(getfield(spec, f), h)
    end
    return h
end

# Layers share their axes: unless given, each label is the first layer's
# channel title that isn't hidden.
function PlotSpec(name::AbstractString, layers::AbstractVector{LayerSpec}=[LayerSpec()];
                  title::AbstractString=name,
                  xlabel::Union{AbstractString, Nothing}=nothing,
                  ylabel::Union{AbstractString, Nothing}=nothing,
                  rois::Vector{RoiParam}=RoiParam[], models::Vector{ModelOverlay}=ModelOverlay[],
                  fixed_aspect::Bool=true)
    x_title = y_title = ""
    for layer in layers
        if x_title == "" && !isnothing(layer.x)
            x_title = layer.x.title
        end
        if y_title == "" && !isnothing(layer.y)
            y_title = layer.y.title
        end
    end
    PlotSpec(String(name), String(title), isnothing(xlabel) ? x_title : xlabel, isnothing(ylabel) ? y_title : ylabel,
             collect(layers), rois, models, fixed_aspect)
end

# `spec` with the layers relative to `variable`, the one advertising it, pointed
# at it: "" is the variable itself and ".<name>" one of its subvariables.
function bind_variable(spec::PlotSpec, variable)
    @set spec.layers = map(spec.layers) do layer
        if isempty(layer.data) || startswith(layer.data, ".")
            @set layer.data = variable * layer.data
        else
            layer
        end
    end
end

# Lets `VariableData(; plot_specs = spec)` take a lone spec.
Base.convert(::Type{Vector{PlotSpec}}, spec::PlotSpec) = [spec]

# Sugar: a variable name among the layers becomes a default line layer of it.
PlotSpec(name::AbstractString, layers::AbstractVector; kwargs...) =
    PlotSpec(name, LayerSpec[layer isa AbstractString ? LayerSpec(; data=layer) : layer for layer in layers]; kwargs...)

# Sugar for a layer drawing variable `data` (by default the one advertising the
# spec, see bind_variable) with `mark` (:line, :scatter, :bars or :image). `x`
# is a dim of `data` (a Symbol), or for 1D data another variable
# to plot against elementwise (a String); by default the index. `y` is only for
# images, which take the dim along each axis. `color` is a dim to group a matrix
# by, into one series per coordinate (with `x` along the other dim by default),
# shaded along a continuous scheme unless `gradient` is false, which gives them
# distinct colours.
function LayerSpec(; data::AbstractString="", mark::Symbol=:line,
                   x::Union{AbstractString, Symbol, Nothing}=nothing, y::Union{Symbol, Nothing}=nothing,
                   color::Union{Symbol, Nothing}=nothing, gradient::Bool=true)
    marks = (line=Mark_Line, scatter=Mark_Point, bars=Mark_Bar, image=Mark_Rect)
    if !haskey(marks, mark)
        throw(ArgumentError("unsupported mark :$(mark), expected one of: $(join(keys(marks), ", "))"))
    end
    # The axes are labelled by the data
    axis(field) = ChannelDef(String(field), FieldType_Quantitative, nothing, false, nothing, false)
    colored(field, type, scheme) = ChannelDef(String(field), type, String(field), false, scheme, false)

    if mark == :image
        if x isa AbstractString || !isnothing(color)
            throw(ArgumentError("an image takes a dim for x and y, and no color"))
        end
        LayerSpec(String(data), Mark_Rect, 1.0, axis(something(x, "col")), axis(something(y, "row")),
                  colored("value", FieldType_Quantitative, "viridis"), ())
    else
        if !isnothing(y)
            throw(ArgumentError("y is only supported for images"))
        elseif !isnothing(color) && x isa AbstractString
            throw(ArgumentError("color groups a matrix by a dim, so x must be its other dim, not a variable"))
        end
        color_channel = if isnothing(color)
            nothing
        elseif gradient
            colored(color, FieldType_Quantitative, "viridis")
        else
            colored(color, FieldType_Nominal, nothing)
        end
        lookups = x isa AbstractString ? (LookupTransform(LookupKey_Index, String(x), "value", String(x)),) : ()
        LayerSpec(String(data), marks[mark], 1.0, axis(something(x, "index")), axis("value"),
                  color_channel, lookups)
    end
end

"""
    ImageAsLines(name; x, gradient=true, variable="", subvariable=nothing, kwargs...)

A [`PlotSpec`](@ref) drawing an image as lines: one line along `x` for each
coordinate of the other dim.

`x` is the dim the lines run along, either by name (e.g. `x=:energy` for a
`DimArray`) or by position (`x=1` or `x=2`). The lines are shaded along a
continuous colour scheme, or given distinct colours if `gradient` is false.

The image is that of the variable advertising the spec, or of the variable
named by `variable`. `subvariable` picks one of that variable's subvariables
instead. Any other keyword arguments are passed to `PlotSpec`.

# Examples
```julia
@Variable function spectra(...)
    @add_subvariable "background" background
    VariableData(; data, plot_specs=[ImageAsLines("Spectra"; x=:energy),
                                     ImageAsLines("Background"; x=:energy, subvariable="background"),
                                     ImageAsLines("Reference"; x=:energy, variable="reference")])
end
```
"""
function ImageAsLines(name::AbstractString; x::Union{Symbol, Integer}, gradient::Bool=true,
                      variable::AbstractString="", subvariable::Union{AbstractString, Nothing}=nothing, kwargs...)
    # A named x leaves the color empty, for the client to set to the image's other dim
    x, color = if x isa Integer
        if !(x in (1, 2))
            throw(ArgumentError("x must be dim 1 or 2 of the image, got $(x)"))
        end
        positions = (:row, :col)
        positions[x], positions[3 - x]
    else
        x, Symbol("")
    end
    # A leading "." marks a subvariable of the advertising variable, see bind_variable
    data = isnothing(subvariable) ? variable : "$(variable).$(subvariable)"
    PlotSpec(name, [LayerSpec(; data, x, color, gradient)]; kwargs...)
end

# A rule layer on `axis`. Its title is hidden so the axis label comes from the other layers.
function rule_layer(axis, variable, subvariable)
    data = isnothing(subvariable) ? variable : "$(variable).$(subvariable)"
    channel = ChannelDef("value", FieldType_Quantitative, "", false, nothing, false)
    LayerSpec(String(data), Mark_Rule, 1.0, axis == :x ? channel : nothing, axis == :y ? channel : nothing,
              nothing, ())
end

"""
    VRule(; variable="", subvariable=nothing)

A [`LayerSpec`](@ref) that draws a vertical (`VRule`) or horizontal (`HRule`)
line at each value of a variable, such as a peak position or a threshold. A
scalar variable gives one line at its latest value, and a vector gives one line
per element.

The values are those of the variable advertising the spec, or of the variable
named by `variable`. `subvariable` picks one of that variable's subvariables
instead.

# Examples
```julia
@Variable function spectrum(...)
    @add_subvariable "peak_position" mu
    VariableData(; data, plot_specs=PlotSpec("Peak", [LayerSpec(), VRule(; subvariable="peak_position"),
                                                      HRule(; variable="threshold")]))
end
```
"""
VRule(; variable::AbstractString="", subvariable::Union{AbstractString, Nothing}=nothing) =
    rule_layer(:x, variable, subvariable)

"""
    HRule(; variable="", subvariable=nothing)

See [`VRule`](@ref).
"""
HRule(; variable::AbstractString="", subvariable::Union{AbstractString, Nothing}=nothing) =
    rule_layer(:y, variable, subvariable)

# How an output is saved over a run: every train, or only the last one for
# outputs that already accumulate (e.g. a moving average or histogram).
@enum SaveMode SaveMode_PerTrain SaveMode_Last

struct DaqRun
    proposal::Int
    run::Int
end

@kwdef struct VariableData{T}
    tid::Int = 0
    name::Union{String, Nothing} = nothing
    data::T
    subvariables::Dict{String, Any} = Dict{String, Any}()
    title::Union{String, Nothing} = nothing
    x_axis::Union{AbstractVector, Nothing} = nothing
    y_axis::Union{AbstractVector, Nothing} = nothing
    xlabel::Union{String, Nothing} = nothing
    ylabel::Union{String, Nothing} = nothing
    unit::Union{String, Nothing} = nothing
    bin_resolution::Float64 = 0.0
    fixed_aspect::Bool = true
    plot_type::Symbol = :series
    plot_specs::Vector{PlotSpec} = PlotSpec[]
    update_rate::Float64 = 0.0
    compress::Bool = true
    # Keys of the records the output's owner holds, see `get_record`
    records::Vector{String} = String[]
    save_mode::SaveMode = SaveMode_PerTrain
    timestamp::Float64 = NaN
    run::Maybe{DaqRun} = nothing
end

VariableData(data; kwargs...) = VariableData(; data, kwargs...)
VariableData(tid, name, data) = VariableData(; tid=Int(tid), name, data)
VariableData(tid, name, data, subvariables) = VariableData(; tid=Int(tid), name, data, subvariables)

# The default constructor of a parametric struct doesn't convert its arguments,
# this one does (e.g. a lone PlotSpec for `plot_specs`).
VariableData(tid, name, data::T, fields...) where {T} = VariableData{T}(tid, name, data, fields...)

# `update_rate` is a runtime metric, not part of value identity, so it's
# excluded from equality and hashing. Fields compare with `isequal` so that
# NaN timestamps are equal.
function Base.:(==)(x::VariableData{T}, y::VariableData{T}) where {T}
    for f in fieldnames(VariableData)
        if f === :update_rate
            continue
        end
        if !isequal(getfield(x, f), getfield(y, f))
            return false
        end
    end
    return true
end

function Base.hash(x::VariableData, h::UInt)
    for f in fieldnames(VariableData)
        if f === :update_rate
            continue
        end
        v = getfield(x, f)
        if f === :subvariables && isempty(v)
            h = hash(0, h)
        else
            h = hash(v, h)
        end
    end
    return h
end

@kwdef mutable struct Trainmatcher
    sources::Set{String}
    max_train_latency::Int = 20
    train_data::Dict{Int, Any} = Dict{Int, Any}()
    matched::Set{Int} = Set{Int}()
    latest_trainid::Int = -1
    source_lags::Dict{String, Int} = Dict{String, Int}()
end

"""
    Trainmatcher(sources, max_train_latency::Int)

Create a Trainmatcher object, which tries to match `sources` coming from a
Karabo bridge. `sources` is some iterable of `String`'s. The matching is
'greedy', which means that if not all sources have been received for a certain
train after `max_train_latency` trains, then the incomplete train data will be
dropped. Sources whose train IDs lag behind the others extend that by their
lag, so slow devices sending old train IDs can still be matched. A negative
`max_train_latency` disables this: incomplete trains are kept indefinitely
(used for lossless offline replay).
"""
Trainmatcher(sources, max_train_latency::Integer=20) = Trainmatcher(; sources=Set{String}(sources), max_train_latency)

function is_stale(tm::Trainmatcher, tid)
    if tm.max_train_latency < 0
        return false
    else
        max_lag = maximum(values(tm.source_lags); init=0)
        return tm.latest_trainid - tid > tm.max_train_latency + max_lag
    end
end

"""
    match_train!(matched_trains, dropped_trains, tm::Trainmatcher, variable::VariableData)

Match `variable` with the trains already in `tm` and write the matched trains to
`matched_trains`. Trains given up on because they stayed incomplete for longer
than `max_train_latency` are appended to `dropped_trains`. Data for a dropped
train arriving later is matched afresh (slow devices legitimately send old
train IDs), so such a train can be dropped more than once.

`missing` data means the source may still arrive in a later message for the
train, which then waits for it.
"""
function match_train!(matched_trains::Dict{Int, Any}, dropped_trains::Vector{Int},
                      tm::Trainmatcher, variable::VariableData)
    if variable.name ∉ tm.sources
        throw(ArgumentError("Variable '$(variable.name)' is not in the list of sources to match"))
    end

    # Update cached data
    tm.latest_trainid = max(tm.latest_trainid, variable.tid)
    filter!(tid -> !is_stale(tm, tid), tm.matched)
    if ismissing(variable.data)
        # Don't reopen a train that was already matched from another message
        if variable.tid ∉ tm.matched && !is_stale(tm, variable.tid) && !haskey(tm.train_data, variable.tid)
            tm.train_data[variable.tid] = Dict{String, Any}()
        end
    else
        tm.source_lags[variable.name] = tm.latest_trainid - variable.tid
        if !haskey(tm.train_data, variable.tid)
            tm.train_data[variable.tid] = Dict{String, Any}()
        end
        tm.train_data[variable.tid][variable.name] = variable
    end

    # Pop trains that are too old, or fully matched
    for tid in collect(keys(tm.train_data))
        if issetequal(tm.sources, keys(tm.train_data[tid]))
            matched_trains[tid] = pop!(tm.train_data, tid)
            if tm.max_train_latency >= 0
                push!(tm.matched, tid)
            end
        elseif is_stale(tm, tid)
            pop!(tm.train_data, tid)
            push!(dropped_trains, tid)
        end
    end

    return matched_trains
end

"""
    match_train(tm::Trainmatcher, variable::VariableData)

Non-modifying version of `match_train!()`, returning only the matched trains.
"""
function match_train(tm::Trainmatcher, variable::VariableData)
    matched_trains = Dict{Int, Any}()
    match_train!(matched_trains, Int[], tm, variable)
end
