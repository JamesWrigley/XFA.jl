@enum RemoteStatus begin
    RemoteStatus_Unconnected
    RemoteStatus_Initializing
    RemoteStatus_Connecting
    RemoteStatus_Connected
    RemoteStatus_Disconnecting
    RemoteStatus_Error
end

@enum RequestStatus begin
    RequestStatus_Idle
    RequestStatus_Waiting
    RequestStatus_Error
end

@enum SshStatus begin
    SshStatus_Unconnected
    SshStatus_Connecting
    SshStatus_NeedsAuth
    SshStatus_Error
end

@enum PipelineStatus begin
    PipelineStatus_Starting
    PipelineStatus_Started
    PipelineStatus_LoadingContext
    PipelineStatus_Stopping
    PipelineStatus_Stopped
end

@enum MainTab begin
    MainTab_Setup
    MainTab_Pipeline
    MainTab_EngineLogs
end

# This enum tracks the original type of the variables. We need to distinguish
# this from how they're stored because both scalars and vectors are stored as
# vectors.
@enum VariableType begin
    VariableType_Scalar
    VariableType_Vector
    VariableType_Array
    VariableType_Unknown
end

# What the x axis of a scalar history shows
@enum TimeAxis begin
    TimeAxis_TrainId
    TimeAxis_LocalTime
    TimeAxis_UTC
    TimeAxis_TimeAgo
end


### Plotting types


# Per-plot GPU resources for heatmap rendering:
# - `data_tex`:   single-channel 2D texture holding the raw matrix data
# - `output_tex`: RGBA8 2D texture holding the colormapped result (fed to PlotImage)
# - `fbo`:        framebuffer targeting output_tex for off-screen rendering
mutable struct GPUHeatmap
    data_tex::GLuint
    output_tex::GLuint
    fbo::GLuint
    width::Int
    height::Int
    is_integer::Bool
    # Reusable buffer for data that needs conversion (e.g. Float64 → Float32).
    # Avoids allocating a new array every frame.
    convert_buf::Vector{UInt8}
    # Reused histogram bin counts for approximate 1st/99th percentile
    # estimation, avoiding a full copy + sort of the input.
    hist_buf::Vector{Int32}
    # Whether the texture was last rendered in log mode — toggling this in the
    # UI forces a re-render with fresh percentiles.
    log_scale::Bool
    # The colormap it was last rendered with.
    colormap::Cint
end

function GPUHeatmap()
    tex_refs = Ref{GLuint}(0)

    glGenTextures(1, tex_refs)
    data_tex = tex_refs[]

    glGenTextures(1, tex_refs)
    output_tex = tex_refs[]

    fbo_ref = Ref{GLuint}(0)
    glGenFramebuffers(1, fbo_ref)
    fbo = fbo_ref[]

    return GPUHeatmap(data_tex, output_tex, fbo, 0, 0, false, UInt8[], Int32[], false, -1)
end

# Per-parameter UI state: `fixed` selects whether the slot is held in the next
# fit; `value` is the committed value used by the fit; `edit_buf` is the
# InputDouble binding, copied into `value` only on Enter so live keystrokes
# don't drive the fit.
@kwdef mutable struct FitParameter
    fixed::Bool = false
    value::Float64 = 0.0
    const edit_buf::Ref{Cdouble} = Ref(0.0)
end

# Per-view fit configuration, kept in one struct so the side-panel fitting UI
# can be driven from it. The fit follows the view's first layer.
@kwdef mutable struct FitSettings
    fit_type::Ref{Cint} = Ref(Cint(0))
    live::Bool = true
    requested::Bool = false
    restrict_x::Bool = false
    x_roi::LinearROI = LinearROI()
    amplitude_sign::Int = 1
    popt::Maybe{Vector{Float64}} = nothing
    retcode::Maybe{Symbol} = nothing
    # Wall time of the most recent fit, in seconds.
    elapsed::Float64 = 0.0
    # Sampled model curve, refreshed by compute_fit! on each successful fit so
    # the GUI can overlay it without re-evaluating per frame.
    const model_x::Vector{Float64} = Float64[]
    const model_y::Vector{Float64} = Float64[]
    # Per-parameter fix flags + values for the current fit type. Rebuilt when
    # fit_type changes; iteration order matches the positional popt layout.
    const params::OrderedDict{String, FitParameter} = OrderedDict{String, FitParameter}()
end

# A `PlotType` is what a SpecView's `prepare!` hands back each frame, drawn by
# `plot_frame!`.
abstract type PlotType end

# 1D series. `style` selects the ImPlot primitive:
#   :line    → PlotLine
#   :scatter → PlotScatter
struct Line <: PlotType
    xs
    ys
    label::String
    style::Symbol
    # Explicit per-series color, used when a color channel groups a layer into
    # series. nothing lets ImPlot cycle its palette as usual.
    color::Maybe{ig.ImVec4}
    opacity::Float64
end

# Bar series, for histograms and any vector drawn as bars.
struct Bars <: PlotType
    xs
    ys
    label::String
    bar_size::Float64
end

# Shaded band + central line, sharing one legend entry. Used for binned
# correlations where `lower`/`upper` bound the spread around `line_ys`.
struct Band <: PlotType
    xs
    lower
    upper
    line_ys
    label::String
end

# Scatter points, each with its own colour.
struct ColoredPoints <: PlotType
    xs::Vector{Float64}
    ys::Vector{Float64}
    colors::Vector{UInt32}
    label::String
end

# Lines spanning the plot at each of `values`, vertical unless `horizontal`.
struct Rules <: PlotType
    values
    label::String
    horizontal::Bool
end

# Colormapped 2D data, already rendered into `gpu`'s texture. `x_axis`/`y_axis`
# may be nothing (defaults to pixel coords).
struct Image <: PlotType
    data
    x_axis::Maybe{AbstractVector}
    y_axis::Maybe{AbstractVector}
    gpu::GPUHeatmap
end

# Nothing to draw this frame. `message`, when non-empty, is shown in place of
# the plot.
struct Empty <: PlotType
    message::String
end

# Colorbar interaction state. `clip_min`/`clip_max` are the values fed to
# the colormap shader; `display_min`/`display_max` are the visible range
# shown on the colorbar axis (>= clip range, controlled by mouse wheel).
@kwdef mutable struct ColorbarState
    const autoscale::Ref{Bool} = Ref(true)
    const clip_min::Ref{Cdouble} = Ref(0.0)
    const clip_max::Ref{Cdouble} = Ref(1.0)
    const display_min::Ref{Cdouble} = Ref(0.0)
    const display_max::Ref{Cdouble} = Ref(1.0)
    display_zoomed::Bool = false
    tick_label_width::Float32 = 40f0
end

# Matrix-rendering state: GPU heatmap resources, colormap log toggle, colorbar
# state, ROI overlay bookkeeping. Lives on Plot whenever the plotted data is a
# matrix.
@kwdef mutable struct ImageState
    const fixed_aspect::Ref{Bool} = Ref(true)
    const log_scale::Ref{Bool} = Ref(false)
    colormap::Cint = Cint(ImPlot.ImPlotColormap_Viridis)
    const colorbar::ColorbarState = ColorbarState()
    gpu_heatmap::Union{Nothing, GPUHeatmap} = nothing
end

# Matches samples from several VariableData stores on train IDs, one history
# buffer per store in lookup_names order. The last is the value, binned over the
# others as positions once there's a resolution. Pure data plumbing — no ImGui
# state.
@kwdef mutable struct VariableTrainmatcher
    const data::Vector{Vector{Float64}}
    accu::Union{Nothing, Scalar1dScan, Scalar2dScan} = nothing
    # Last vector-mode tid consumed, so we only copy once per matched train.
    last_vector_tid::Int = -1
end

# Where a SpecView's spec comes from, see refresh_spec!.
abstract type SpecSource end

# The default plot of a variable, with model curves drawn over it if any.
struct DefaultSpec <: SpecSource
    variable::String
    models::Vector{ModelOverlay}
end

# A correlation of variables picked in the plot window, authored as a lookup
# spec (see correlation_spec).
@kwdef struct CorrelationSpec <: SpecSource
    # The X, Y and optional Z variables, "" until there's one to pick (or for no Z).
    selected::Vector{String} = ["", "", ""]
    # Refreshed each frame from client.variable_data; used by the X/Y combos.
    variable_names::Vector{String} = String[]
end

# A plot that `variable` advertises under `name`, besides its default one.
struct AdvertisedSpec <: SpecSource
    variable::String
    name::String
end

# One layer of a SpecView. `image` is the state of a rect layer or of points
# coloured by value, `matcher` matches the variables of a lookup layer, and
# `series` holds the series a color channel groups the data into. `colors` are
# the points' colours, and `fitted_log` the log mode their colorbar was last
# fitted in.
@kwdef mutable struct ViewLayer
    const spec::LayerSpec
    image::Maybe{ImageState} = nothing
    const matcher::Maybe{VariableTrainmatcher} = nothing
    const series::Vector{PlotType} = PlotType[]
    const colors::Vector{UInt32} = UInt32[]
    fitted_log::Maybe{Bool} = nothing
    const hist_buf::Vector{Int32} = Int32[]
end

# The curves of one of a spec's models, resampled when its parameters update.
@kwdef struct ViewModel
    overlay::ModelOverlay
    curves::Vector{PlotType} = PlotType[]
end

@kwdef mutable struct VariableStore
    const updates::Channel = Channel(100)
    data::Union{AbstractArray, CircularBuffer, ArrayMetadata}
    type::VariableType = VariableType_Unknown

    # This field is only used for non-scalar data. Scalar data is stored as a
    # CircularBuffer with a parallel `scalar_history`.
    trainId::Int = -1

    # The (train ID, timestamp) of each value of scalar data, parallel to `data`
    # when it's a CircularBuffer
    scalar_history::Maybe{CircularBuffer{Tuple{Int, Float64}}} = nothing

    # Background array decompression. `decode_task` is this variable's in-flight
    # decode (or nothing); while it's running draw_plots drops newer frames
    # instead of spawning another. `decode_variable` is that frame's message.
    # `spare_buffer` is the off-screen buffer the task decodes into, swapped with
    # `data` on pickup so decoding never mutates the array being rendered.
    decode_task::Maybe{Task} = nothing
    decode_variable::Maybe{VariableData} = nothing
    spare_buffer::Maybe{Array} = nothing

    # Contiguous caches for plotting scalar data. The time-ago cache is refilled
    # every frame it's drawn.
    const scalar_data_cache::Vector{Float64} = Float64[]
    const scalar_tids_cache::Vector{Float64} = Float64[]
    const scalar_timestamps_cache::Vector{Float64} = Float64[]
    const scalar_time_ago_cache::Vector{Float64} = Float64[]

    # Processing rate (Hz) reported by the engine.
    update_rate::Float64 = 0.0

    # Compression ratio (uncompressed / compressed bytes) of the most recent
    # payload. NaN when the variable arrived uncompressed.
    compression_ratio::Float64 = NaN

    # Size in bytes of the most recent array payload on the wire — the
    # compressed size for compressed payloads, otherwise sizeof(data).
    received_bytes::Int = 0

    # Metadata from VariableData
    title::String = ""
    x_axis::Maybe{AbstractVector} = nothing
    y_axis::Maybe{AbstractVector} = nothing
    xlabel::String = ""
    ylabel::String = ""
    unit::Maybe{String} = nothing
    bin_resolution::Float64 = 0.0
    fixed_aspect::Bool = true
    plot_type::Symbol = :series
    compress::Bool = true
    plot_specs::Vector{PlotSpec} = PlotSpec[]
    # Keys of the records the output's owner holds, see request_record
    records::Vector{String} = String[]
end

# A record of `output`, fetched once from the engine by request_record. The
# reply's callback fills in `store`, or `error` if fetching it failed.
@kwdef mutable struct RecordSpec <: SpecSource
    const output::String
    const key::String
    const name::String = "$(output) [$(key)]"
    store::Maybe{VariableStore} = nothing
    error::Maybe{String} = nothing
end

# Renders a PlotSpec from its source. Synthesised specs are rebuilt whenever
# the source's `spec_key` changes.
@kwdef mutable struct SpecView
    const source::SpecSource
    const id::String
    const fit::FitSettings = FitSettings()
    spec_key::Any = nothing
    spec::Maybe{PlotSpec} = nothing
    const layers::Vector{ViewLayer} = ViewLayer[]
    const models::Vector{ViewModel} = ViewModel[]
    const subscribed::Set{String} = Set{String}()
    # Bin width per position axis of the trainId lookup layers, 0 for no
    # binning. Each follows its variable's hint until the user touches it.
    const binning_resolution::Vector{Cfloat} = Cfloat[0, 0]
    const resolution_touched::Vector{Bool} = [false, false]
    binning::Bool = true
    # ROI parameter values updated locally during a drag, keyed by parameter
    # name. Flushed to the engine when the user releases the mouse so we don't
    # flood it with per-frame updates.
    const pending_roi_updates::Dict{String, AbstractROI} = Dict{String, AbstractROI}()
    # Array variables drawn from copies instead of the live stores, see sync_arrays!
    const snapshots::Dict{String, Maybe{VariableStore}} = Dict{String, Maybe{VariableStore}}()
    # Slider positions along the dims past the second of arrays with more than
    # two, see slice_store. `shown_slice` is the slice last drawn.
    const slice::Vector{Cint} = Cint[]
    const shown_slice::Vector{Cint} = Cint[]
    shown_tid::Int = -1
    # Only every `update_every`'th matched train is shown
    const update_every::Ref{Cint} = Ref(Cint(1))
    update_age::Int = 0
    matched_tid::Int = -1
    # The time axis this view shows, see update_time_axis!
    time_axis::TimeAxis = TimeAxis_TrainId
    time_ago_unit::Tuple{Float64, String} = (1.0, "s")
end

# A plot window: the view, and the state of the plot's axes. `id` is also the
# `##` suffix of the view's widgets, and ends with `counter`.
@kwdef mutable struct Plot
    const id::String
    const counter::Int = 0
    const view::SpecView
    const open::Ref{Bool} = Ref(true)
    const autoscale_x::Ref{Bool} = Ref(true)
    const autoscale_y::Ref{Bool} = Ref(true)
    const log_x::Ref{Bool} = Ref(false)
    const log_y::Ref{Bool} = Ref(false)
    const show_side_panel::Ref{Bool} = Ref(false)
    error::Maybe{String} = nothing
end

### GUI state types

struct PropertyList
    names::Vector{String}
    displayed_names::Vector{String}
    descriptions::Vector{String}
    value_types::Vector{String}
end
PropertyList() = PropertyList(String[], String[], String[], String[])

struct DeviceProperties
    slow::PropertyList
    fast::Dict{String, PropertyList}
end
DeviceProperties() = DeviceProperties(PropertyList(), Dict{String, PropertyList}())

@kwdef mutable struct KaraboDepTextState
    # Working copies of the source/property/proxy fields while the editor window
    # is open. Seeded from the current value when the window opens and composed
    # back into a source string on OK.
    source::String = ""
    property::String = ""
    proxy::String = ""
    proxy_expanded::Bool = false

    # Set by the editor window's OK button (the raw composed source string) and
    # picked up by KaraboDepText on the next frame, which runs the remap and
    # returns the result to the caller.
    committed::Maybe{String} = nothing

    # Per-call context captured when the editor window opens, so the deferred
    # top-level draw has everything it needs. `source_list` is the (possibly
    # topic-filtered) source list to complete against.
    label::String = ""
    source_list::Vector{SourceInfo} = SourceInfo[]
    device_classes::Vector{String} = String[]
    qualify_topics::Bool = false
    initial_source::String = ""
    device_only::Bool = false
    allow_slow::Bool = true
    # One-shot flag to open/focus the window on its first drawn frame.
    trigger::Bool = false
    # Frames the window has been drawn, so the focus-loss close check is skipped
    # on the opening frame.
    frames::Int = 0
    # Set each frame when an autocomplete popup is hovered, so losing window
    # focus to that popup doesn't close the editor.
    ac_hovered::Bool = false
    # Set each frame when an autocomplete popup is open, so an Enter that selects
    # a completion isn't also treated as confirming the whole editor.
    ac_active::Bool = false

    # Set when a new source is picked: the property is re-checked against the new
    # source once its schema arrives, and dropped (with focus moved to the
    # property field) if it no longer belongs.
    revalidate_property::Bool = false
    # One-shot request to focus the property field on the next frame.
    property_focus::Bool = false

    # Set when a remap requires an async device-property lookup. The widget
    # stays disabled until the request resolves, then re-runs the remap.
    # `proxy_property` is filled in by the lookup's callback.
    pending_remap_id::Maybe{Int} = nothing
    pending_remap_source::Maybe{String} = nothing
    proxy_property::Ref{Any} = Ref{Any}(nothing)
end

@kwdef mutable struct DepTextState
    is_karabo::Bool = false
    karabo_state::KaraboDepTextState = KaraboDepTextState()
    # Set when the kind is switched via the (deferred) selector popup so the new
    # text field grabs focus on the next frame.
    wants_focus::Bool = false
end

@kwdef mutable struct CopyableComboPopup
    # The active dropdown request; label is nothing when no popup is open.
    label::Maybe{String} = nothing
    items::Vector{String} = String[]
    anchor::ImVec2 = ImVec2(0, 0)
    width::Cfloat = 0
    # One-shot flag to open the popup on the next deferred draw.
    trigger::Bool = false
    # The chosen selection, held until the widget picks it up next frame.
    result_label::Maybe{String} = nothing
    result_index::Cint = 0
end

@enum ElidedEditState begin
    ElidedEditState_NoEdit
    ElidedEditState_WantEdit
    ElidedEditState_Edit
end

struct CompletionResult
    items::Any
    renderer::Function
    query::String
    source::String
end

@kwdef mutable struct ElidedTextState
    edit::ElidedEditState = ElidedEditState_NoEdit
    edit_text::String = ""
    selected_idx::Int = 1
    cached_query::String = ""
    cached_source::String = ""
    cached_scored::Vector{Tuple{Int, Any}} = Tuple{Int, Any}[]
    # Source autocomplete only: the row in the channel column of the currently
    # selected device, or 0 when the device row itself is the current row.
    channel_idx::Int = 0
    # Debounce for lazy channel discovery in the source autocomplete: device
    # schemas are only fetched once the query has been stable for a short while.
    last_query::String = ""
    last_change_time::Float64 = 0.0
end

# An autocomplete popup deferred out of the node canvas, like CopyableComboPopup.
# While the canvas is drawing it rewrites the ImGui viewport into canvas-local
# coordinates, and Begin() clips every window against that viewport, so a popup
# positioned in screen space is clipped away to nothing (it is still begun, just
# invisible). Widgets inside the canvas record the request here instead, and
# draw_dag draws it after EndNode under Suspend/Resume.
@kwdef mutable struct CompletionPopup
    # The active request; label is nothing when no widget is completing. It is
    # re-recorded every frame the widget is being edited, and consumed by the
    # deferred draw.
    label::Maybe{String} = nothing
    state::Maybe{ElidedTextState} = nothing
    completions::Maybe{CompletionResult} = nothing
    # Screen-space rect of the input, to hang the popup under.
    input_min::ImVec2 = ImVec2(0, 0)
    input_max::ImVec2 = ImVec2(0, 0)
    # The deferred draw's outcome, keyed by the label it was drawn for and held
    # until that widget picks it up next frame.
    drawn_label::Maybe{String} = nothing
    result::Maybe{String} = nothing
    hovered::Bool = false
end

abstract type AbstractParameterState end

mutable struct OptionalDimsState <: AbstractParameterState
    all_dims::Bool
    pending_text::String
end
OptionalDimsState(param::Parameter{OptionalDims}) = OptionalDimsState(isempty(param.value.dims), "")

mutable struct KbdintPromptState
    msg::String
    display::Bool
    answer::String
end

mutable struct PasswordStore
    const buf::Base.SecretBuffer

    function PasswordStore(password=nothing)
        buf = Base.SecretBuffer()
        if !isnothing(password)
            write(buf, password)
        end

        finalizer(new(buf)) do x
            Base.shred!(x.buf)
        end
    end
end

function Base.getindex(x::PasswordStore)
    str = read(x.buf, String)
    seekstart(x.buf)
    str
end

function Base.setindex!(x::PasswordStore, value::String)
    Base.shred!(x.buf)
    write(x.buf, value)
    seekstart(x.buf)
end

@kwdef mutable struct SshState
    address::String
    port::Int = 22
    user::Maybe{String} = nothing

    auth_state::Any = nothing
    auth_method::Maybe{ssh.AuthMethod} = nothing
    session::Maybe{ssh.Session} = nothing
    forwarder::Maybe{ssh.Forwarder} = nothing

    password::PasswordStore = PasswordStore()
    kbdint_prompts::Vector{KbdintPromptState} = KbdintPromptState[]

    lock::ReentrantLock = ReentrantLock()
end

Base.lock(state::SshState) = lock(state.lock)
Base.unlock(state::SshState) = unlock(state.lock)

function Base.close(state::SshState)
    if !isnothing(state.forwarder)
        close(state.forwarder)
    end
    if !isnothing(state.session)
        close(state.session)
    end

    state.password = PasswordStore()
    empty!(state.kbdint_prompts)
end

const SCALAR_BUFFER_CAPACITY = 10_000

struct LinkInfo
    id::UInt
    start_id::UInt
    end_id::UInt
    channel_key::Tuple{String, String}
end

struct OutputPin
    id::UInt
    label::String
    is_subvariable::Bool
end
OutputPin(id, label) = OutputPin(id, label, false)

@kwdef struct PostprocessorInfo
    id::UInt
    name::String
    var_name::String
    var_postprocessors::Vector{String}
    display_name::String
    tree_id_suffix::String
    plot_id::String
    params::Dict{String, Any}
    origin::String
end

# An input pin of a node: a variable argument or, for groups, a
# Parameter{Dependency} field (`field` is then the constructor kwarg rewritten
# in source). Readonly pins are engine-managed and drawn disabled.
@kwdef mutable struct DependencyPin
    id::UInt
    arg_name::String
    dep::Any
    field::Union{String, Nothing} = nothing
    optional::Bool = false
    readonly::Bool = false
end

# A dependency pin, as needed to rewrite the dependency when a link is dragged
# onto it.
struct DepPinInfo
    node::String
    arg::String
    variable::String
    dep::Dependency
end

# An output pin a dependency can point at
struct OutputPinInfo
    variable::String
    name::String
end

@kwdef mutable struct ContextState
    context_state::Dict{String, Any} = Dict()
    # The path the engine has loaded, unlike ClientState.context_path which
    # also follows edits to the path field.
    context_path::String = ""
    source::String = ""
    input_topics::Dict{String, Union{String, Nothing}} = Dict()
    variable_postprocessors::Dict{String, Vector{String}} = Dict()
    node_positions::Dict{String, Point2d} = Dict()
    pipeline_status::PipelineStatus = PipelineStatus_Stopped

    # The engine's variable-level DAG (variable -> arg -> dependency), used to
    # reject links that would introduce a cycle.
    dag::Dict{String, OrderedDict} = Dict()

    # All parameters in the loaded context, keyed by fully-qualified name.
    # Used by plot overlays to look up @display references without walking
    # context_state. ParameterChanged messages mutate the shared values.
    parameters::Dict{String, Parameter} = Dict()
    # Variable name -> list of parameter names to overlay on its plot.
    displays::Dict{String, Vector{String}} = Dict()

    # Latest per-channel (drops, size, capacity) snapshot from the engine,
    # keyed by (producer, consumer). Updated roughly once per second.
    channel_stats::Dict{Tuple{String, String}, XfaEngine.Context.ChannelStat} = Dict()

    # Latest smoothed Hz at which each input is pushing data, keyed by input
    # name. Updated roughly once per second alongside `channel_stats`.
    input_rates::Dict{String, Float64} = Dict()
    run_status::Maybe{RunStatus} = nothing

    damnit_entries::Vector{DamnitEntry} = DamnitEntry[]
    # Saved outputs and the DAMNIT_VARIABLES patterns that save them
    saved_outputs::Dict{String, Vector{String}} = Dict()
    # The variables and subvariables, which are the outputs that can be saved
    saveable_outputs::Set{String} = Set{String}()

    lock::ReentrantLock = ReentrantLock()
end


Base.lock(ctx::ContextState) = lock(ctx.lock)
Base.unlock(ctx::ContextState) = unlock(ctx.lock)

function Base.setproperty!(ctx::ContextState, sym::Symbol, x)
    @lock ctx setfield!(ctx, sym, x)
end

struct PendingRequest
    msg_type::Type
    sent_at::Float64
end

@kwdef mutable struct VariableLogs
    records::CircularBuffer{Protocol.LogRecord} = CircularBuffer{Protocol.LogRecord}(100)
    # Errors received while the log window was closed
    unseen_errors::Int = 0
    window_open::Bool = false
end

# pi running on the engine host in a terminal panel, see assistant.jl
@kwdef mutable struct Assistant
    window_open::Bool = false
    starting::Bool = false
    error::String = ""
    view::Maybe{TerminalWidget.TermView} = nothing
end

mutable struct ContextEditor
    editor::TextEditor
    window_open::Bool
    # Text read by a background task, picked up by the render thread on the next
    # frame since the editor isn't thread-safe.
    pending_text::Maybe{String}
    # The context source the editor last followed, for detecting local changes
    synced_source::String
    disk_changed::Bool
    busy::Bool
end

function ContextEditor()
    editor = TextEditor()
    cte.SetLanguage(editor, cte.LookupLanguage("Julia"))
    cte.SetPalette(editor, cte.GetDarkPalette())
    cte.SetShowWhitespacesEnabled(editor, false)
    cte.SetInsertSpacesOnTabs(editor, true)
    cte.SetTabSize(editor, 4)
    cte.SetAutoCompleteConfig(editor, cte.Completions(REPLCompleter(; symbols_only=true), cte.DocumentCompleter()))

    ContextEditor(editor, false, nothing, "", false, false)
end

# Per-variable subscription state. `count` tracks open plots referencing the
# variable; when it drops to zero we flip `active` off (so the engine stops
# streaming) but keep the entry around to remember the user's chosen zfp
# accuracy `k` for the next time a plot of this variable is opened. `k = 0`
# means lossless, `k < 0` lets the engine pick its default, `k > 0` sets the
# fixed-accuracy tolerance.
@kwdef mutable struct SubscriptionState
    count::Int = 0
    k::Float64 = -1
    active::Bool = true
end

# A not-yet-committed node being assembled in the add-variable flow. It's drawn
# as a real node in the main dag-editor (via the shared draw_variable machinery)
# but held here rather than in the context's ctx_state, so its edits stay local
# until the user commits and the source is written. `id` is a synthetic node id
# (unique per pending node, unrelated to any real variable) that all its derived
# pin/attr ids key off. `dep_values` maps each of the spec's dependency args to
# the dependency the user has wired it to.
@kwdef mutable struct PendingNode
    id::UInt
    spec::VariableSpec
    name::String
    dep_values::OrderedDict{String, Dependency} = OrderedDict{String, Dependency}()
    param_values::OrderedDict{Symbol, Parameter} = OrderedDict{Symbol, Parameter}()
    centered::Bool = false
    # The var_data dict built for this node this frame (see spec_to_var_data),
    # rebuilt each frame from the fields above.
    var_data::Dict{String, Any} = Dict{String, Any}()
end

@kwdef mutable struct ClientState
    client_id::String = ""
    worker_info::Dict = Dict()

    debug_mode::Ref{Bool} = Ref(false)
    debug_mode_request::Maybe{Int} = nothing
    # Whether the engine saves finished runs to DAMNIT
    damnit_enabled::Ref{Bool} = Ref(false)
    damnit_enabled_request::Maybe{Int} = nothing
    damnit_variables_request::Maybe{Int} = nothing
    syncing::Bool = false
    status::RemoteStatus = RemoteStatus_Unconnected
    websocket::Maybe{WebSockets.WebSocket} = nothing
    ssh_hops::Vector{SshState} = SshState[]
    sftp::Maybe{ssh.SftpSession} = nothing
    ws_forwarder::Maybe{ssh.Forwarder} = nothing
    remote_engine_dir::String = ""
    remote_context_dir::String = ""
    remote_working_dir::String = ""
    assistant_info::Maybe{Protocol.AssistantInfo} = nothing
    assistant::Assistant = Assistant()

    cmd_output::String = ""
    last_error::String = ""

    embedded_engine::Bool = false
    engine::Maybe{EngineState} = nothing

    # Context file and pipeline
    context_path::String = ""
    context_path_valid::Bool = true
    context::ContextState = ContextState()
    context_editor::ContextEditor = ContextEditor()

    available_variables::Vector{VariableSpec} = VariableSpec[]
    # Nodes being assembled in the add-variable flow, not yet written to source.
    pending_nodes::Vector{PendingNode} = PendingNode[]
    # Monotonic counter for minting unique pending-node ids.
    pending_node_counter::UInt = 0

    # The context whose node editor, plots and window layout are shown, see
    # switch_layout!
    layout_path::String = ""
    # Window layout for the NewFramePre hook to load, see load_pending_layout
    pending_layout::Maybe{String} = nothing

    # User-set node widths keyed by variable name, and the right edge of the node
    # being drawn so parameter widgets can fill up to it.
    ne_node_widths::Dict{String, Float32} = Dict{String, Float32}()
    ne_node_right::Float32 = 0f0
    ne_resize_min::Float32 = 0f0
    ne_settings::String = ""

    # Pin registries for link dragging, keyed by pin id. Pins that can't take part
    # in a link (the output pins of input nodes, whose Karabo property can't be
    # recovered from the pin) are absent from both.
    ne_dep_pins::Dict{UInt, DepPinInfo} = Dict{UInt, DepPinInfo}()
    ne_output_pins::Dict{UInt, OutputPinInfo} = Dict{UInt, OutputPinInfo}()
    # Dep pins belonging to pending nodes, keyed by pin id -> (node id, arg name).
    # A link accepted onto one of these updates the pending node's dep locally
    # instead of rewriting source. Rebuilt each frame from the pending nodes.
    pending_dep_pins::Dict{UInt, Tuple{UInt, String}} = Dict{UInt, Tuple{UInt, String}}()
    # Scratch slots that QueryNewLink() writes the dragged pin ids into.
    ne_new_link_start::Base.RefValue{ne.PinId} = Ref(ne.PinId(0))
    ne_new_link_end::Base.RefValue{ne.PinId} = Ref(ne.PinId(0))
    # Scratch slot that QueryDeletedLink() writes the deleted link id into.
    ne_deleted_link::Base.RefValue{ne.LinkId} = Ref(ne.LinkId(0))

    # Karabo status
    trainmatchers::Dict{String, Vector{String}} = Dict()
    device_list::Vector{SourceInfo} = SourceInfo[]
    whitelisted_devices::Set{KaraboDevice} = Set{KaraboDevice}()
    devices_request_status::RequestStatus = RequestStatus_Idle
    routing_rules::Vector{RoutingRule} = RoutingRule[]
    routing_rules_request_status::RequestStatus = RequestStatus_Idle
    routing_rules_set_request::Maybe{Int} = nothing
    # Effective remap rules supplied by the engine (user rules followed by
    # builtins). Applied to source strings the user enters, in order; every
    # matching rule fires, not just the first.
    remap_rules::Vector{RemapRule} = RemapRule[]
    # Per-row source-autocomplete state for the rules table, keyed by row index.
    routing_rule_source_states::Dict{Int, KaraboDepTextState} = Dict{Int, KaraboDepTextState}()
    # The sources reported by the inputs of the loaded context, sorted by name
    # and flattened across the inputs. This is the only source list the GUI
    # completes Karabo dependencies against.
    source_list::Vector{SourceInfo} = SourceInfo[]
    # source_list grouped by topic. Rebuilt alongside source_list so the routing
    # rules table can look up its per-topic source list without rescanning.
    sources_by_topic::Dict{String, Vector{SourceInfo}} = Dict{String, Vector{SourceInfo}}()
    sources_by_input::Dict{String, Vector{SourceInfo}} = Dict{String, Vector{SourceInfo}}()

    # Parameter widget states, keyed by parameter name
    parameter_states::Dict{String, AbstractParameterState} = Dict{String, AbstractParameterState}()
    # KaraboDepText widget state, keyed by dependency ID (used for Parameter{KaraboDevice})
    karabo_dep_states::Dict{UInt, KaraboDepTextState} = Dict{UInt, KaraboDepTextState}()
    # DepText widget state, keyed by dependency ID
    dep_text_states::Dict{UInt, DepTextState} = Dict{UInt, DepTextState}()
    dep_kind_popup::Maybe{Tuple{String, DepTextState}} = nothing
    dep_kind_popup_trigger::Bool = false
    # The output whose records popup is open, deferred out of the node canvas like dep_kind_popup
    records_popup::Maybe{String} = nothing
    records_popup_trigger::Bool = false
    # The KaraboDepText editor window currently open, or nothing. Drawn once at
    # the top level of the frame; the inline widgets set this to request it.
    karabo_editor::Maybe{KaraboDepTextState} = nothing
    # CopyableCombo dropdown deferred out of the node canvas. Only one is open at a time.
    combo_popup::CopyableComboPopup = CopyableComboPopup()
    completion_popup::CompletionPopup = CompletionPopup()
    # Variable names available for autocompletion (including subvariable outputs)
    variable_names::Vector{String} = String[]
    source_properties::Dict{Tuple{String, String}, DeviceProperties} = Dict{Tuple{String, String}, DeviceProperties}()
    device_schema_requests::Dict{Tuple{String, String}, Int} = Dict{Tuple{String, String}, Int}()

    # Variables and plots
    variable_data::Dict{String, VariableStore} = Dict()
    variable_gui_states::Dict{String, Any} = Dict()
    plot_counter::Int = 0
    plots::Vector{Plot} = Plot[]

    # Variable subscriptions, keyed by fully-qualified name. Entries are
    # removed when the open-plot count drops to zero. The keys (and each
    # entry's zfp accuracy k) get sent to the engine via SetVariableSubscriptions.
    subscriptions::Dict{String, SubscriptionState} = Dict{String, SubscriptionState}()

    # One zfp workspace per qualified variable name, reused across trains so
    # the decompression scratch buffers don't get resized on every payload.
    zfp_workspaces::Dict{String, ZfpWorkspace} = Dict{String, ZfpWorkspace}()

    # Engine log messages, with consecutive repeats merged
    engine_logs::CircularBuffer{Protocol.LogRecord} = CircularBuffer{Protocol.LogRecord}(500)
    variable_logs::Dict{String, VariableLogs} = Dict{String, VariableLogs}()

    # Message tracking
    pending_requests::Dict{Int, PendingRequest} = Dict()
    engine_request_callbacks::Dict{Int, Function} = Dict()

    # Name of the parameter currently being changed; the node graph is disabled
    # while this is set so the user can't queue further changes mid-update.
    # Cleared when the engine echoes a ParameterChanged or replies with an error.
    pending_parameter_change::Maybe{String} = nothing

    # Fully-qualified name of a parameter whose new value should be written
    # back to the context file once the engine confirms the change. Set by the
    # widget that initiated the edit, applied (write file, no reload) on the
    # matching ParameterChanged echo, dropped on error.
    pending_source_edit::Maybe{String} = nothing

    callback_requests::Dict{String, Int} = Dict()

    lock::ReentrantLock = ReentrantLock()
end

function ClientState(settings::Dict; kwargs...)
    client_settings = get(settings, "ClientState", Dict{String, Any}())
    context_path = get(client_settings, "context_path", "")

    ClientState(; context_path, kwargs...)
end

function Base.lock(state::ClientState)
    lock(state.lock)
    lock(state.context)
end

function Base.unlock(state::ClientState)
    unlock(state.context)
    unlock(state.lock)
end

function Base.setproperty!(state::ClientState, sym::Symbol, x)
    @lock state setfield!(state, sym, x)
    save_settings(state, sym)
end

function Base.show(io::IO, client::ClientState)
    print(io, ClientState, "(client_id=$(client.client_id), $(client.status), $(length(client.ssh_hops)) SSH hops)")
end

function Base.close(client::ClientState)
    if !isnothing(client.websocket)
        close(client.websocket)
    end

    # Hangs up pi, before its SSH session goes away
    if !isnothing(client.assistant.view)
        close(client.assistant.view)
    end

    # Kill the SSH connections
    if !isnothing(client.sftp)
        close(client.sftp)
    end
    if !isnothing(client.ws_forwarder)
        close(client.ws_forwarder)
    end

    for ssh_state in Iterators.reverse(client.ssh_hops)
        close(ssh_state)
    end

    # Kill any local engine
    if !isnothing(client.engine)
        notify(client.engine.stop_event)
        wait(client.engine.stop_task)
    end

    # Delete any cached values
    empty!(safe_input_text_cache)
    empty!(client.variable_data)
end

# A baked soft drop-shadow texture plus the 9-slice geometry to draw it around a
# window. Built lazily (needs a live GL context); see build_window_shadow!.
struct WindowShadow
    tex::GLuint
    size::Int
    cell::Int
    margin::Float32
    corner::Float32
end

@kwdef mutable struct GuiState
    render_error::Maybe{String} = nothing

    # Baked drop-shadow for the Karabo source editor, built on first use.
    window_shadow::Maybe{WindowShadow} = nothing
    mono_font::Ptr{ig.lib.ImFont} = C_NULL
    terminal_fonts::Vector{Ptr{ig.lib.ImFont}} = Ptr{ig.lib.ImFont}[]
    font_percent::Cint = Cint(100)
    time_axis::TimeAxis = TimeAxis_LocalTime

    # Each undocked viewport's (Pos, Size) at the last sync_viewport_geometry() check
    viewport_geometry::Dict{ig.ImGuiID, Tuple{ImVec2, ImVec2}} = Dict{ig.ImGuiID, Tuple{ImVec2, ImVec2}}()
    # Each undocked viewport's (Pos, Size, last frame seen), for log_viewport_changes()
    logged_viewports::Dict{ig.ImGuiID, Tuple{ImVec2, ImVec2, Cint}} = Dict{ig.ImGuiID, Tuple{ImVec2, ImVec2, Cint}}()

    # Showing external tool windows
    show_imgui_demo::Bool = false
    show_imgui_metrics::Bool = false
    show_implot_metrics::Bool = false
    show_implot_demo::Bool = false
    show_stacktool::Bool = false
    show_debug_log::Bool = false
    show_state_inspector::Bool = false
    show_engine_logs::Bool = false
    select_tab::Maybe{MainTab} = nothing

    # Connections to remote things
    address::String = "$(Sys.username())@sa2-onc-mid.desy.de"
    # SSH jump hosts in front of `address`, `nothing` until auto-detected
    jump_hops::Maybe{Vector{String}} = nothing
    detecting_jump_hops::Bool = false
    client::ClientState = ClientState()
    ne_editor::Ptr{ne.EditorContext} = Ptr{ne.EditorContext}(C_NULL)
    julia_module::String = "exfel xfa"
    engine_environment::String = ""
    engine_working_dir::String = "~/xfa"
    client_type_current_item::Cint = Cint(0)

    lock::ReentrantLock = ReentrantLock()
end

function GuiState(settings::Dict; kwargs...)
    gui = get(settings, "GuiState", Dict{String, Any}())

    address = get(gui, "address", "$(Sys.username())@sa2-onc-mid.desy.de")
    julia_module = get(gui, "julia_module", "exfel xfa")
    engine_environment = get(gui, "engine_environment", "")
    engine_working_dir = get(gui, "engine_working_dir", "~/xfa")
    client_type_current_item = Cint(get(gui, "client_type", 0))
    font_percent = Cint(get(gui, "font_percent", 100))
    time_axis_name = get(gui, "time_axis", "TimeAxis_LocalTime")
    i = findfirst(x -> string(x) == time_axis_name, instances(TimeAxis))
    time_axis = isnothing(i) ? TimeAxis_LocalTime : instances(TimeAxis)[i]

    client = ClientState(settings; embedded_engine = client_type_current_item == 1)

    GuiState(; address, julia_module, engine_environment, engine_working_dir,
             client_type_current_item, font_percent, time_axis, client, kwargs...)
end

function Base.setproperty!(state::GuiState, sym::Symbol, x)
    @lock state setfield!(state, sym, x)
    save_settings(state, sym)
end

function Base.show(io::IO, state::GuiState)
    print(io, GuiState, "(engine_environment=\"$(state.engine_environment)\")")
end

function Base.close(state::GuiState)
    close(state.client)
end

function Base.lock(state::GuiState)
    lock(state.lock)
    lock(state.client.lock)
end

function Base.unlock(state::GuiState)
    unlock(state.client.lock)
    unlock(state.lock)
end
