using Printf: @sprintf
import Base.ScopedValues: ScopedValue, @with

using CImGui: CImGui as ig, ImVec2, ImVec4, IM_COL32
using CImGui.CSyntax: @c
using ImPlot: ImPlot
using GLFW: GLFW
using ModernGL
import ImGuiNodeEditor as ne
using ImGuiColorTextEdit: ImGuiColorTextEdit as cte, TextEditor, REPLCompleter

using LibSSH: LibSSH as ssh
using HTTP: HTTP, WebSockets
using XfaEngine: EngineState, getavailableport, RoutingRule, RemapRule, RemapKind,
    RemapKind_Simple, RemapKind_Proxy
using Dates: Dates
using DataStructures: CircularBuffer, OrderedDict
using Accessors: @set
using XfaEngine.ZfpWorkspaces: ZfpWorkspace, CompressedArray, decompress_array,
    decompress_array!, allocate_array, restore_dims
using XfaEngine: XfaEngine, Protocol, ContextEdit as edit
using XfaContext: Parameter, OptionalDims, KaraboDevice, SourceInfo, Dependency, karabo_dependency,
    ArrayMetadata, VariableData, AbstractROI, RectROI, LinearROI, IndexSelection, VariableSpec, VariableKind_Variable, VariableKind_Input,
    BinnedSequence, Scalar1dScan, Scalar2dScan, positions, upstream_closure,
    PlotSpec, LayerSpec, ChannelDef, LookupTransform, RoiParam, ModelOverlay,
    Mark_Line, Mark_Point, Mark_Bar, Mark_Rect, Mark_Rule,
    FieldType_Quantitative, FieldType_Nominal, FieldType_Ordinal,
    LookupKey_TrainId, LookupKey_Index, ModelFunction_Gaussian, ModelFunction_Linear,
    DamnitEntry, RunStatus
include("terminal.jl")
include("states.jl")
include("imgui_helpers.jl")

using NaNStatistics: nanpctile
using DimensionalData: DimensionalData as DD, DimVector, DimArray, At, lookup
include("plot_spec.jl")
include("plotting.jl")

using TOML: TOML
using JSON: JSON
using Sockets: Sockets
using Random: randstring
using CRC32c: crc32c
using LibGit2: LibGit2
using Sentry: Sentry
using LoggingExtras: TeeLogger
using Base.CoreLogging: CoreLogging
using Base.Filesystem: Filesystem, JL_O_WRONLY, JL_O_CREAT, JL_O_APPEND
using XfaContext: XfaContext
using Serialization
using XfaEngine.Protocol
using XfaContext: Dependency, DependencyKind, DepKind_Variable, DepKind_Subvariable, DepKind_Karabo, DepKind_Group,
    subvariable_dependency,
    karabo_dependency, karabo_dep_string, Parameter, KaraboDevice, VariableData, ArrayMetadata, OptionalDims

include("state_inspector.jl")
include("client.jl")
include("context_edit.jl")
include("assistant.jl")
include("variable_widgets.jl")

import Revise

const state = ScopedValue{GuiState}()

# The node editor persists its own state (node positions, pan, zoom) through
# these callbacks. It hands us a JSON string to stash and reads it back on load;
# save_settings writes ne_settings out to settings.toml.
function ne_save_settings(data::Ptr{Cchar}, size::Csize_t, reason, user::Ptr{Cvoid})::Bool
    client = (unsafe_pointer_to_objref(user)::GuiState).client
    client.ne_settings = unsafe_string(data, size)
    return true
end

# Called first with a null buffer to query the size, then with a buffer to fill.
function ne_load_settings(data::Ptr{Cchar}, user::Ptr{Cvoid})::Csize_t
    client = (unsafe_pointer_to_objref(user)::GuiState).client
    blob = client.ne_settings
    if data != C_NULL && !isempty(blob)
        unsafe_copyto!(Ptr{UInt8}(data), pointer(blob), ncodeunits(blob))
    end
    return Csize_t(ncodeunits(blob))
end

# Create the editor with our save/load callbacks wired up. ne_settings must hold
# the current context's blob first so the editor's initial LoadSettings restores
# the layout. The editor is recreated this way by switch_layout!.
function create_node_editor!(state::GuiState)
    save_cb = @cfunction(ne_save_settings, Bool, (Ptr{Cchar}, Csize_t, ne.SaveReasonFlags, Ptr{Cvoid}))
    load_cb = @cfunction(ne_load_settings, Csize_t, (Ptr{Cchar}, Ptr{Cvoid}))

    config = ne.Config()
    config.SettingsFile = Ptr{Cchar}(C_NULL)
    config.SaveSettings = save_cb
    config.LoadSettings = load_cb
    config.UserPointer = pointer_from_objref(state)

    # CreateEditor copies the config by value, so the transient one can go.
    state.ne_editor = ne.CreateEditor(config)
    ne.Destroy(config)
end

# Swap in the node editor, plots and window layout saved for the context the
# engine has loaded, after saving those of the previous context.
function switch_layout!(state::GuiState)
    client = state.client
    path = client.context.context_path
    if path == client.layout_path && state.ne_editor != C_NULL
        return
    end

    save_settings(client)
    if state.ne_editor != C_NULL
        ne.DestroyEditor(state.ne_editor)
    end
    foreach(close, client.plots)
    empty!(client.plots)

    saved = load_context_settings(path)
    client.ne_settings = get(saved, "node_editor_state", "")
    client.ne_node_widths = Dict{String, Float32}(name => w for (name, w) in get(saved, "node_widths", Dict()))
    create_node_editor!(state)

    for entry in get(saved, "plots", [])
        plot = restore_plot(entry)
        if !isnothing(plot)
            push!(client.plots, plot)
        end
    end
    client.plot_counter = get(saved, "plot_counter", 0)

    layout = get(saved, "saved_layout", "")
    if !isempty(layout)
        client.pending_layout = layout
    end
    client.layout_path = path
end

# NewFramePre hook that loads the layout set by switch_layout!. Loading it in
# the middle of a frame breaks docking.
function load_pending_layout(ctx::Ptr{Cvoid}, hook::Ptr{ig.lib.ImGuiContextHook})::Cvoid
    # The client is replaced on disconnect, so look it up through the GuiState
    client = (unsafe_pointer_to_objref(unsafe_load(hook).UserData)::GuiState).client
    if !isnothing(client.pending_layout)
        ig.LoadIniSettingsFromMemory(client.pending_layout)
        client.pending_layout = nothing
    end
    return nothing
end

# The graph can only be edited while the pipeline is idle or fully running,
# anything else means the engine is busy and would reject an edit.
function graph_editable(client)
    return client.context.pipeline_status in (PipelineStatus_Stopped, PipelineStatus_Started) &&
           isnothing(client.pending_parameter_change)
end

# Draw a pin marker. The pivot anchors the link to the left edge of input rows and
# the right edge of output rows, reproducing the imnodes left-in/right-out wiring.
function draw_pin(client, id, kind)
    pivot = kind == ne.PinKind_Input ? ImVec2(0f0, 0.5f0) : ImVec2(1f0, 0.5f0)
    ne.PushStyleVar(ne.StyleVar_PivotAlignment, pivot)
    ne.BeginPin(ne.PinId(id), kind)

    # Get the alpha from the current style so we respect the current disabled state
    alpha = graph_editable(client) ? 1f0 : unsafe_load(ig.GetStyle().DisabledAlpha)
    sz = ig.GetTextLineHeight()
    p = ig.GetCursorScreenPos()
    ig.AddCircleFilled(ig.GetWindowDrawList(), (p.x + sz * 0.5f0, p.y + sz * 0.5f0),
                       sz * 0.35f0, IM_COL32(204, 204, 204, round(Int, 255 * alpha)))
    ig.Dummy(sz, sz)

    ne.EndPin()
    ne.PopStyleVar()
end

# Show a tooltip at the mouse. An ImGui tooltip created while drawing a node is
# captured by the editor's zoomed canvas and lands in the wrong place; Suspend()ing
# to escape it corrupts the node/pin draw list. So inside the editor we draw the
# tooltip directly on the foreground draw list, which is screen space and never
# touched by the canvas. Outside the editor, a normal tooltip is fine.
function node_tooltip(text)
    if ne.GetCurrentEditor() == C_NULL
        ig.SetTooltip(text)
        return
    end

    # While the canvas is active GetMousePos() is in zoomed canvas space; map it
    # back to screen space for the (unscaled) foreground draw list. Scale the text
    # and box by the canvas magnification so they match the zoomed node text, but
    # clamp to between the default and twice the default so it stays readable.
    scale = clamp(ne.current_scale(), 1f0, 2f0)
    font = ig.GetFont()
    font_size = ig.GetFontSize() * scale

    draw_list = ig.GetForegroundDrawList()
    mouse = ne.CanvasToScreen(ig.GetMousePos())
    text_size = ig.CalcTextSize(text)
    pad = ImVec2(8 * scale, 6 * scale)
    pos = ImVec2(mouse.x + 16 * scale, mouse.y + 8 * scale)

    # The canvas leaves the foreground list clipped to the (zoom-shrunk) local
    # viewport, which culls the tooltip when zoomed in; clip to the full screen.
    ig.PushClipRectFullScreen(draw_list)
    ig.AddRectFilled(draw_list, (pos.x - pad.x, pos.y - pad.y),
                     (pos.x + text_size.x * scale + pad.x, pos.y + text_size.y * scale + pad.y),
                     IM_COL32(35, 35, 40, 240), 4f0 * scale)
    # The foreground list is unscaled screen space, but when zoomed in the frame
    # density is cranked up for the canvas-magnified node text; that bakes this
    # tooltip oversized and minifies it (aliasing). Bake at the displayed size.
    frame_density = ne.get_pixel_density()
    ne.set_pixel_density(1f0)
    ig.AddText(draw_list, font, font_size, pos, IM_COL32(230, 230, 230, 255), text)
    ne.set_pixel_density(frame_density)
    ig.PopClipRect(draw_list)
end

## Helper functions for the GUI

function revise()
    Revise.retry()

    client = state[].client
    if client.status == RemoteStatus_Connected
        revise_engine(state[])
    end
end

function draw_revise()
    can_revise = length(Revise.revision_queue) > 0
    @Disabled !can_revise begin
        if ig.Button(can_revise ? "Revise*" : "Revise")
            revise()
        end
    end
end

function draw_main_menubar()
    client = state[].client

    if ig.BeginMenuBar()
        if ig.BeginMenu("Developer tools")
            can_revise = length(Revise.revision_queue) > 0
            if ig.MenuItem(can_revise ? "Revise*" : "Revise", C_NULL, false, can_revise)
                revise()
            end

            can_sync = client.status == RemoteStatus_Connected && !client.syncing
            if ig.MenuItem("Sync", C_NULL, false, can_sync)
                @guiasync sync_files()
            end

            ig.Separator()

            if ig.BeginMenu("Demos")
                @c MenuItem("ImGui demo", &state[].show_imgui_demo)
                ig.EndMenu()
            end

            @c MenuItem("ImGui metrics", &state[].show_imgui_metrics)
            @c MenuItem("Stack tool", &state[].show_stacktool)
            @c MenuItem("Debug log", &state[].show_debug_log)
            @c MenuItem("State inspector", &state[].show_state_inspector)

            ig.EndMenu()
        end

        if ig.BeginMenu("View")
            if @c MenuItem("Engine logs", &state[].show_engine_logs)
                state[].select_tab = MainTab_EngineLogs
            end

            if ig.BeginMenu("Time axis")
                for (mode, label) in ((TimeAxis_TrainId, "Train ID"), (TimeAxis_LocalTime, "Local time"),
                                      (TimeAxis_UTC, "UTC"), (TimeAxis_TimeAgo, "Time ago"))
                    if ig.MenuItem(label, C_NULL, state[].time_axis == mode)
                        state[].time_axis = mode
                    end
                end
                ig.EndMenu()
            end
            ig.EndMenu()
        end

        if client.syncing
            Spinner()
        end

        # This scales all fonts, including the size pushed by the context editor
        style = ig.GetStyle()
        font_percent = Ref(round(Cint, unsafe_load(style).FontScaleMain * 100))

        # Pin it to the right edge, otherwise it moves under the mouse as the
        # items before it resize, which changes the value again.
        slider_x = ig.GetWindowWidth() - 130 - unsafe_load(style).WindowPadding.x
        label = "Font size: "
        ig.SetCursorPosX(slider_x - ig.CalcTextSize(label).x - unsafe_load(style).ItemInnerSpacing.x)
        ig.Text(label)
        ig.SetCursorPosX(slider_x)
        ig.SetNextItemWidth(130)
        if ig.SliderInt("##font-size", font_percent, 50, 200, "%d%%", ig.ImGuiSliderFlags_AlwaysClamp)
            style.FontScaleMain = font_percent[] / 100
        end

        # Don't write the settings file on every step of a drag
        if ig.IsItemDeactivatedAfterEdit()
            state[].font_percent = font_percent[]
        end

        ig.EndMenuBar()
    end
end

function draw_parameter_widget(name, param::Parameter{Float64})
    ret = @c ig.InputDouble("##$(name)", &param.value, 0.0, 0.0, "%.3f0", ig.ImGuiInputTextFlags_EnterReturnsTrue)

    return ret, param.value
end

function draw_parameter_widget(name, param::Parameter{Int})
    int32_ref = Ref(Int32(param.value))
    ret = ig.InputInt("##$(name)", int32_ref, 1, 100, ig.ImGuiInputTextFlags_EnterReturnsTrue)
    if ret
        param.value = Int(int32_ref[])
    end

    return ret, param.value
end

function draw_parameter_widget(name, param::Parameter{String})
    return SafeInputText("##$(name)"; current_text=param.value)
end

# True if `param_name` is a fully-qualified "<group>.<field>" name belonging to
# a group node in the current context.
function is_group_param(client, param_name::String)
    dot = findfirst('.', param_name)
    if isnothing(dot)
        return false
    end
    group_name = param_name[1:dot-1]
    var_data = get(client.context.context_state, group_name, nothing)
    return !isnothing(var_data) && get(var_data, "type", nothing) === :group
end

function draw_parameter_widget(name, param::Parameter{Vector{String}})
    ig.Text("Vector{String}")

    return false, nothing
end

function draw_numeric_vector_widget(name, param::Parameter{Vector{T}}) where {T <: Number}
    current = join(param.value, ", ")
    edited, new_text = SafeInputText("##$(name)"; current_text=current)
    if !edited
        return false, nothing
    end
    parts = [strip(s) for s in split(new_text, ","; keepempty=false)]
    parsed = [tryparse(T, p) for p in parts]
    if any(isnothing, parsed)
        return false, nothing
    end
    return true, T[parsed...]
end

function draw_parameter_widget(name, param::Parameter{Vector{Int}})
    return draw_numeric_vector_widget(name, param)
end

function draw_parameter_widget(name, param::Parameter{Vector{Float64}})
    return draw_numeric_vector_widget(name, param)
end

function index_selection_validator(text)
    try
        IndexSelection(text)
        return nothing
    catch ex
        return ex.msg
    end
end

function draw_parameter_widget(name, param::Parameter{IndexSelection})
    current = string(param.value)
    # Leave room for the marker within the width draw_parameter set
    marker_w = ig.CalcTextSize("[?]").x + unsafe_load(ig.GetStyle().ItemSpacing.x)
    ig.SetNextItemWidth(max(50f0, ig.CalcItemWidth() - marker_w))
    edited, new_text = SafeInputText("##$(name)"; current_text=current, validator=index_selection_validator)
    ig.SameLine()
    InfoMarker("Indices and ranges, e.g.:\n  1-10\n  1, 5, 8\n  1-10, 50, 51")
    if edited
        return true, IndexSelection(new_text)
    end
    return false, nothing
end

# (lo, hi) range editor. We only commit a new value once lo < hi so the engine
# isn't bombarded with half-edited input. Tracking of "user-pinned vs auto" is
# handled engine-side via the parameter's `set_by_user` flag.
function draw_parameter_widget(name, param::Parameter{Tuple{Float64, Float64}})
    lo, hi = param.value
    buf = Cdouble[lo, hi]
    edited = ig.InputScalarN("##$(name)", ig.ImGuiDataType_Double, buf, 2,
                             C_NULL, C_NULL, "%.3f0", ig.ImGuiInputTextFlags_EnterReturnsTrue)
    if !edited || !(buf[1] < buf[2])
        return false, nothing
    end
    return true, (buf[1], buf[2])
end

function draw_parameter_widget(name, param::Parameter{OptionalDims})
    ps = state[].client.parameter_states[param.name]::OptionalDimsState

    checkbox_changed = @c ig.Checkbox("All##$(name)", &ps.all_dims)
    if checkbox_changed
        if ps.all_dims
            return true, OptionalDims()
        end
    end

    if !ps.all_dims
        current = join(param.value.dims, ", ")
        text = isempty(ps.pending_text) ? current : ps.pending_text
        if ps.pending_text == current
            ps.pending_text = ""
        end
        ig.SetNextItemWidth(ig.GetContentRegionAvail().x)
        edited, new_text = SafeInputText("##dims_$(name)"; current_text=text)

        if edited || checkbox_changed
            ps.pending_text = new_text
            parts = [strip(s) for s in split(new_text, ","; keepempty=false)]
            dims = try
                Int[parse(Int, p) for p in parts]
            catch
                String[parts...]
            end
            return true, OptionalDims(dims)
        end
    end

    return false, nothing
end

function draw_parameter_widget(name, param::Parameter{KaraboDevice})
    client = state[].client
    dep_key = hash(param.name)
    dep_state = get!(client.karabo_dep_states, dep_key, KaraboDepTextState())

    sources = param.filter_topics ? client.source_list : client.device_list
    classes = param.filter_device_classes
    device = param.value
    text = isnothing(device) ? "" : "$(device.topic)//$(device.name)"
    edited, new_text = KaraboDepText("param-$(param.name)", text, dep_state,
                                     sources, client; device_only=true, device_classes=classes)
    if edited
        new_device = KaraboDevice(new_text)
        if isempty(new_device.topic)
            idx = findfirst(s -> s.name == new_device.name && (isempty(classes) || s.class_id in classes),
                            sources)
            if !isnothing(idx)
                new_device = KaraboDevice(sources[idx].topic, new_device.name)
            end
        end
        return true, new_device
    end

    return false, nothing
end

# Draw a dependency editor (type selector + autocomplete text field).
# Returns (edited::Bool, new_dep::Dependency). Used for both dependency pins
# and Parameter{Dependency} widgets.
function draw_dep_editor(label, dep::Dependency, dep_id::Integer;
                         device_only::Bool=false, variable_name::String="")
    client = state[].client
    dep_state = get!(client.dep_text_states, dep_id) do
        DepTextState(; is_karabo=dep.kind == DepKind_Karabo)
    end
    return DepText(label, dep, dep_state, client.source_list,
                   client.variable_names, client; device_only, variable_name)
end

function draw_parameter_widget(name, param::Parameter{Dependency})
    dep = something(param.value, Dependency(""))
    dep_id = hash(param.name)
    edited, new_dep = draw_dep_editor("param-dep-$(param.name)", dep, dep_id)
    if edited
        return true, new_dep
    end
    return false, nothing
end

function draw_parameter_widget(name, param::Parameter{<:AbstractROI})
    text = edit.format_param_value(param.value)
    buf = Vector{UInt8}(undef, length(text) + 1)
    Util.strcpy!(buf, text)
    ig.InputText("##$(name)", buf, length(buf), ig.ImGuiInputTextFlags_ReadOnly)
    return false, nothing
end

function draw_parameter_widget(name, param::Parameter{Bool})
    changed = @c ig.Checkbox("##$(name)", &param.value)
    return changed, param.value
end

function draw_parameter_widget(name, ::Parameter{T}) where T
    ig.TextDisabled("Unsupported parameter type: $(T)")
    return false, nothing
end

function get_variable_typeinfo(name)
    variable_data = state[].client.variable_data
    if haskey(variable_data, name)
        data = variable_data[name].data
        if data isa ArrayMetadata
            return "$(data.eltype)$(Tuple(data.size))"
        else
            T = eltype(data)
            return "$T$(size(data))"
        end
    else
        return ""
    end
end

# Number of dimensions of the array (or array metadata) backing a variable, or
# nothing for non-array data (scalars).
function variable_ndims(name)
    variable_data = state[].client.variable_data
    if !haskey(variable_data, name)
        return nothing
    end
    data = variable_data[name].data
    if data isa ArrayMetadata
        return length(data.size)
    elseif data isa CircularBuffer
        return nothing
    else
        return ndims(data)
    end
end

# Plot button that's disabled with a tooltip when the variable has more than
# four dimensions. Returns true on click. `button` is the imgui button function
# to use (e.g. ig.Button or ig.SmallButton).
function plot_button(label, name; button=ig.Button)
    nd = variable_ndims(name)
    too_many_dims = !isnothing(nd) && nd > 4

    if too_many_dims
        ig.BeginDisabled()
    end

    clicked = button(label)

    if too_many_dims
        ig.EndDisabled()
        if ig.IsItemHovered(ig.ImGuiHoveredFlags_AllowWhenDisabled)
            node_tooltip("Plotting arrays with more than 4 dimensions is not supported")
        end
    end

    return clicked
end

# On the same line, a button listing the records `output` holds, if it holds
# any. The list is a popup drawn after the nodes, see draw_records_popup.
function records_button(output)
    client = state[].client
    records = client.variable_data[output].records
    if !isempty(records)
        ig.SameLine()
        if ig.SmallButton("\uf1da $(length(records))###records-$(output)")
            client.records_popup = output
            client.records_popup_trigger = true
        end
        if ig.IsItemHovered()
            node_tooltip("Records")
        end
    end
end

# At the start of an output's row, a toggle for saving it to DAMNIT by adding
# or removing its entry in DAMNIT_VARIABLES. Outputs also saved by another
# pattern (e.g. a wildcard) can't be toggled off here.
function damnit_toggle(output; button=ig.Button)
    client = state[].client
    context = client.context
    if output in context.saveable_outputs
        saved = haskey(context.saved_outputs, output)
        other_patterns = saved ? filter(!=(output), context.saved_outputs[output]) : String[]

        text_color = saved ? ImVec4(0.3, 0.8, 0.4, 1) : unsafe_load(ig.GetStyleColorVec4(ig.ImGuiCol_TextDisabled))
        ig.PushStyleColor(ig.ImGuiCol_Text, text_color)
        @Disabled !graph_editable(client) || is_pending(client, client.damnit_variables_request) || !isempty(other_patterns) begin
            if button("\uf0c7###damnit-$(output)")
                entries = if saved
                    filter(entry -> entry.pattern != output, context.damnit_entries)
                else
                    [context.damnit_entries; DamnitEntry(output, nothing)]
                end
                request_damnit_variables(state[], entries)
            end
        end
        ig.PopStyleColor()

        if ig.IsItemHovered(ig.ImGuiHoveredFlags_AllowWhenDisabled)
            tooltip = if !isempty(other_patterns)
                "Saved to DAMNIT by $(join(other_patterns, ", ")) in DAMNIT_VARIABLES"
            elseif saved
                "Saved to DAMNIT"
            else
                "Not saved to DAMNIT"
            end
            node_tooltip(tooltip)
        end
        ig.SameLine()
    end
end

# The records of `client.records_popup`, picking one opens it in a plot
function draw_records_popup(client)
    output = client.records_popup
    if !isnothing(output)
        popup_id = "records-popup-$(output)"
        if client.records_popup_trigger
            ig.OpenPopup(popup_id)
            client.records_popup_trigger = false
        end
        if ig.BeginPopup(popup_id)
            # The output may have gone away with a context reload
            records = haskey(client.variable_data, output) ? client.variable_data[output].records : String[]
            if isempty(records)
                ig.TextDisabled("No records")
            end
            # Newest first
            for key in Iterators.reverse(records)
                if ig.Selectable(key)
                    push!(client.plots, record_plot(output, key, client.plot_counter))
                    client.plot_counter += 1
                end
            end
            ig.EndPopup()
        else
            client.records_popup = nothing
        end
    end
end

function clear_variable_data(store)
    # Only scalar histories accumulate; array data is replaced wholesale and
    # may not even be resizable (e.g. a view into a decompression buffer).
    if store.data isa CircularBuffer
        empty!(store.data)
    end
    if !isnothing(store.scalar_history)
        empty!(store.scalar_history)
    end
end

function clear_variables()
    client = state[].client

    for store in values(client.variable_data)
        clear_variable_data(store)
    end

    for plot in client.plots
        clear_plot(plot)
    end
end

function get_source_properties(client, topic::AbstractString, device_name::AbstractString)
    key = (topic, device_name)
    return get!(client.source_properties, key) do
        id = send(client, GetDeviceSchema(topic, device_name))
        client.device_schema_requests[key] = id
        DeviceProperties()
    end
end

# Draw a single parameter with appropriate width, and send a change message
# if modified.
function draw_parameter(name, param, widget_args...; pending=false)
    ig.Text(name * ":")
    ig.SameLine()
    ig.SetNextItemWidth(max(50f0, state[].client.ne_node_right - ig.GetCursorScreenPos().x))
    modified, new_value = draw_parameter_widget(name, param, widget_args...)
    if modified
        if pending
            # A not-yet-added node: keep the edit local, don't touch the engine.
            param.value = new_value
        else
            state[].client.pending_source_edit = param.name
            change_parameter(Parameter(param.name, new_value))
        end
    end
    return modified, new_value
end

# Draw the parameters section of a variable node. Can be called from custom
# draw_variable_content() methods to include the default parameter UI.
function draw_parameters(var_data; pending=false)
    if haskey(var_data, "parameters")
        ig.Text("Parameters:")
        for (param_name, param) in var_data["parameters"]
            draw_parameter(param_name, param; pending)
        end
    end
end

function draw_callbacks(var_data)
    client = state[].client
    for (name, title) in var_data["callbacks"]
        running = haskey(client.callback_requests, name) && is_pending(client, client.callback_requests[name])
        @Disabled running begin
            if ig.Button("$(title)###callback-$(name)")
                invoke_callback(name)
            end
        end
    end
end

# Specialize on Val{Symbol("ModulePath.function_name")} to draw custom content
# inside a variable node. Called after the titlebar and before parameters.
# Return a gui state object to persist custom state across frames, or nothing.
draw_variable_content(::Val, name, var_data, gui_state) = nothing

# Specialize on Val{Symbol("ModulePath.PostprocessorType")} to draw a custom
# parameter UI for a postprocessor. Default: list every parameter.
function draw_postprocessor_params(::Val, pp)
    for (param_name, param) in pp.params
        draw_parameter(param_name, param)
    end
end

# Tint for pending (not-yet-committed) nodes: their background, the links into
# them, and the drag-accept preview. Alpha is varied per use via pending_color.
const PENDING_NODE_COLOR = ImVec4(0.32f0, 0.10f0, 0.10f0, 1f0)
pending_color(alpha) = ImVec4(PENDING_NODE_COLOR.x, PENDING_NODE_COLOR.y, PENDING_NODE_COLOR.z, alpha)

# The dependency that points at an output pin. A subvariable output (variable !=
# name) becomes a subvariable dependency so its pin id resolves correctly; a plain
# variable output becomes a variable dependency.
function output_dependency(output::OutputPinInfo)
    if output.variable == output.name
        return Dependency(output.name)
    end
    return subvariable_dependency(output.variable, chopprefix(output.name, "$(output.variable)."))
end

# The pending node (if any) that owns this node id, else nothing. Used by
# draw_variable to route edits to local pending state instead of the source.
function pending_node_for(client, id)
    idx = findfirst(p -> p.id == id, client.pending_nodes)
    return isnothing(idx) ? nothing : client.pending_nodes[idx]
end

# Whether a pending node's dependency arg is backed by an optional group
# parameter, and so may be left unwired.
function optional_dep(pending::PendingNode, arg::AbstractString)
    param = get(pending.spec.group_parameters, Symbol(arg), nothing)
    return !isnothing(param) && param.optional
end

# A default node name for a freshly-added spec that doesn't collide with an
# existing variable or another pending node, suffixing a counter if needed.
function unique_pending_name(client, base)
    taken = Set(keys(client.context.context_state))
    for p in client.pending_nodes
        push!(taken, p.name)
    end
    if !(base in taken)
        return base
    end
    i = 1
    while "$(base)$(i)" in taken
        i += 1
    end
    return "$(base)$(i)"
end

# Start assembling a new node from a spec: mint a synthetic id, seed its
# dependencies from the spec's declared args, and drop it into the editor as a
# pending node.
function add_pending_node!(client, spec::VariableSpec)
    client.pending_node_counter += 1
    id = hash(("<pending>", client.pending_node_counter))
    name = unique_pending_name(client, spec.name)

    dep_values = OrderedDict{String, Dependency}()
    param_values = OrderedDict{Symbol, Parameter}()
    if spec.kind == VariableKind_Variable
        for (arg_name, dep) in spec.dependencies
            dep_values[arg_name] = dep
        end
    else
        # Group/input: Parameter{Dependency} fields become dep pins, the rest are
        # editable value parameters (copied so edits don't touch the shared spec).
        for (fname, param) in spec.group_parameters
            if param isa Parameter{Dependency}
                dep_values[string(fname)] = isnothing(param.value) ? Dependency("") : param.value
            else
                param_values[fname] = deepcopy(param)
            end
        end
    end

    push!(client.pending_nodes, PendingNode(; id, spec, name, dep_values, param_values))
end

# Build a var_data dict (the schema draw_variable consumes) for a pending node,
# so the add-variable preview reuses the exact same node-drawing machinery as
# real nodes. All pin/attr ids derive from the node's synthetic id so they don't
# collide with real nodes or other pending nodes.
function spec_to_var_data(pending::PendingNode)
    spec = pending.spec
    base = pending.id
    is_var = spec.kind == VariableKind_Variable
    var_data = Dict{String, Any}(
        "id" => base,
        "origin" => spec.origin,
        "type" => is_var ? :variable : :group,
        "draw_parameters" => !is_var,
        "dependencies" => [],
        "outputs" => OutputPin[OutputPin(hash("$(base).outputs."), "")],
        "postprocessors" => [],
    )

    if is_var
        for subvar in spec.subvariables
            push!(var_data["outputs"], OutputPin(hash("$(base).outputs.$(subvar)"), subvar, true))
        end
    else
        var_data["parameters"] = OrderedDict{String, Any}(
            string(fname) => param for (fname, param) in pending.param_values)
    end

    # Dependency pins, wired from local state (variable args or group dep fields).
    for (arg_name, dep) in pending.dep_values
        push!(var_data["dependencies"],
              DependencyPin(; id=hash("$(base).dependencies.$(arg_name)"), arg_name, dep,
                            field=is_var ? nothing : arg_name, optional=optional_dep(pending, arg_name)))
    end

    return var_data
end

# Commit a pending node to the context source. The reload apply_source_edit
# triggers clears the pending nodes, and the committed node comes back through
# the normal ContextInfo path.
function commit_pending_node(state, pending)
    # Once there's a second input, pin the existing sources to the first one's topic
    topics = state.client.context.input_topics
    topic = if pending.spec.kind == VariableKind_Input && length(topics) == 1
        only(values(topics))
    else
        nothing
    end

    apply_source_edit(state) do source
        if !isnothing(topic)
            source = edit.add_karabo_topics(source, topic)
        end
        edit.add_variable_source(source, pending.spec, pending.name, pending.dep_values, pending.param_values)
    end
end

# Draws a variable node. The node shell (titlebar, dependencies, outputs) is
# always the same, but draw_variable_content() is called inside to allow
# custom rendering for specific variables.
function draw_variable(name, var_data)
    client = state[].client
    pending = pending_node_for(client, var_data["id"])
    variable_store = get(client.variable_data, name, nothing)

    ig.PushID(name)
    # Tint pending nodes so they read as drafts, not committed graph nodes.
    if !isnothing(pending)
        ne.PushStyleColor(ne.StyleColor_NodeBg, pending_color(0.9f0))
    end
    handle = ne.NodeId(var_data["id"])
    ne.BeginNode(handle)

    # Nodes have a fixed width that the user can drag with the resize grip at the
    # bottom. Content that doesn't fit still widens the node so it stays visible.
    node_width = get(client.ne_node_widths, name, 250f0)
    node_left = ig.GetCursorScreenPos().x
    client.ne_node_right = node_left + node_width

    @Disabled !graph_editable(client) begin
        # Draw the titlebar at a fixed 1.5x canvas size (1.5*current_scale() keeps
        # the local size constant across zoom) so it doesn't grow the node's
        # canvas-space width when zoomed out and strand the right-aligned pins.
        title_pos = ig.GetCursorPos()
        edited, new_name = ne.@with_font_scale 1.5f0 * ne.current_scale() ElidedText("var-name-$(name)", name;
            editable=true, validator=variable_name_validator(name))
        if edited
            if !isnothing(pending)
                pending.name = new_name
            else
                @guiasync rename_variable(state[], name, new_name)
            end
        end
        # Bottom of the title, used to size the header background drawn after
        # EndNode. The Dummy adds breathing room between the header and content.
        title_bottom = ig.GetItemRectMax().y

        # Logs and delete buttons, right-aligned on the title row
        del_w = ig.GetTextLineHeight()
        spacing = unsafe_load(ig.GetStyle().ItemSpacing.x)

        # The logs button shows the number of unseen errors, and widens for it
        logs = get(client.variable_logs, name, nothing)
        has_logs = !isnothing(logs) && !isempty(logs.records)
        unseen_errors = has_logs ? logs.unseen_errors : 0
        logs_text = unseen_errors > 0 ? "\uf03a $(unseen_errors)" : "\uf03a"
        logs_w = unseen_errors > 0 ? ig.CalcTextSize(logs_text).x + del_w / 2 : del_w

        after_title = ig.GetCursorPos()
        # The icons only fit in the buttons without frame padding
        ig.PushStyleVar(ig.ImGuiStyleVar_FramePadding, ImVec2(0, 0))

        ig.SetCursorPos((title_pos.x + node_width - del_w - spacing - logs_w, title_pos.y))
        if unseen_errors > 0
            ig.PushStyleColor(ig.ImGuiCol_Button, ImVec4(0.8, 0.2, 0.2, 1))
            ig.PushStyleColor(ig.ImGuiCol_ButtonHovered, ImVec4(0.9, 0.3, 0.3, 1))
        end
        @Disabled !has_logs begin
            if ig.Button("$(logs_text)###logs-$(var_data["id"])", (logs_w, del_w))
                logs.window_open = true
                logs.unseen_errors = 0
                ig.SetWindowFocus("###logs-$(name)")
            end
        end
        if unseen_errors > 0
            ig.PopStyleColor(2)
        end

        ig.SetCursorPos((title_pos.x + node_width - del_w, title_pos.y))
        if ig.Button("##delete-$(var_data["id"])", (del_w, del_w))
            if !isnothing(pending)
                filter!(p -> p !== pending, client.pending_nodes)
            end
        end
        ig.PopStyleVar()
        ig.SetCursorPos(after_title)

        if !isnothing(pending)
            ig.TextDisabled("(pending)")
        end

        ig.Dummy(0, 6)
        origin = var_data["origin"]
        # Skip custom content for pending nodes: it targets live engine state
        # (fires parameter changes, reads runtime data) that a not-yet-added node
        # doesn't have. Pending nodes fall back to the default parameter UI.
        if isnothing(pending)
            gui_state = get(client.variable_gui_states, name, nothing)
            # Ending the editor with a node still open crashes it, so an error
            # here is reported and the frame finished; the render loop's crash
            # screen takes over from the next frame.
            new_gui_state = try
                draw_variable_content(Val(Symbol(origin)), name, var_data, gui_state)
            catch ex
                bt = catch_backtrace()
                @error "Error while drawing node '$(name)'" exception=(ex, bt)
                state[].render_error = sprint(showerror, ex, bt)
                nothing
            end
            if !isnothing(new_gui_state) && !haskey(client.variable_gui_states, name)
                client.variable_gui_states[name] = new_gui_state
            end
        end

        if var_data["draw_parameters"]
            draw_parameters(var_data; pending=!isnothing(pending))
        end
        if haskey(var_data, "callbacks")
            draw_callbacks(var_data)
        end

        ig.Dummy(0, 20)

        # Draw dependencies
        for pin in var_data["dependencies"]
            dep_id, arg_name, dep = pin.id, pin.arg_name, pin.dep
            # Don't draw pins for parameters
            if dep isa Parameter
                continue
            end

            dep_ts = get!(client.dep_text_states, dep_id) do
                DepTextState(; is_karabo=dep isa Dependency && dep.kind == DepKind_Karabo)
            end

            # The pin wraps only the icon so its hover rect doesn't span the whole
            # row; the label/editor are drawn after EndPin on the same line.
            draw_pin(client, dep_id, ne.PinKind_Input)
            ig.SameLine()
            ig.BeginGroup()
            if var_data["type"] == :group
                label = something(pin.field, arg_name)
                if pin.readonly || pin.optional
                    ig.TextDisabled(label * ":")
                else
                    ig.Text(label * ":")
                end
                if pin.optional && !pin.readonly && ig.IsItemHovered()
                    node_tooltip("This dependency is optional, it may be left unwired")
                end
                ig.SameLine()
            end
            if pin.readonly
                ig.BeginDisabled()
            end
            edited, new_dep = draw_dep_editor("dep-$(dep_id)", dep, dep_id; variable_name=name)
            if pin.readonly
                ig.EndDisabled()
            end
            ig.EndGroup()
            if pin.readonly && ig.IsItemHovered(ig.ImGuiHoveredFlags_AllowWhenDisabled)
                node_tooltip(isempty(dep.name) ? "Set by the engine, not known yet" :
                             "Set by the engine to $(dep.name)")
            end
            if edited
                if !isnothing(pending)
                    pending.dep_values[arg_name] = new_dep
                else
                    # For group nodes the kwarg in the constructor uses the group
                    # struct field name, not the @Variable's arg name.
                    @guiasync rename_dep(state[], name, something(pin.field, arg_name), dep, new_dep)
                end
            end
        end
    end # @Disabled

    ig.Dummy(0, 10)

    ig.TextDisabled("Outputs")
    draw_list = ig.GetWindowDrawList()
    start_pos = ig.GetCursorScreenPos()
    gray = ig.IM_COL32(100, 100, 100, 255)
    ig.AddLineH(draw_list, start_pos.x, start_pos.x + node_width / 2f0, start_pos.y, gray, 2)
    ig.Dummy(0, 2)

    # Draw outputs
    for output in var_data["outputs"]
        label = output.label
        output_name = isempty(label) ? name : "$(name).$(label)"
        pin_start = ig.GetCursorPos()

        ig.BeginGroup()
        typestr = get_variable_typeinfo(output_name)
        if !isempty(typestr)
            label = isempty(label) ? typestr : "$(label) - $(typestr)"
        end

        if !isempty(label)
            damnit_toggle(output_name)
            if haskey(client.variable_data, output_name)
                if plot_button("$(label)###$(output_name)-plot_button", output_name)
                    push!(client.plots, variable_plot(output_name, client.plot_counter))
                    client.plot_counter += 1
                end
                records_button(output_name)
            else
                ig.Text(label)
            end
        end

        if !output.is_subvariable
            rate = if haskey(client.variable_data, output_name)
                client.variable_data[output_name].update_rate
            else
                get(client.context.input_rates, output_name, nothing)
            end
            if !isnothing(rate)
                ig.SameLine()
                ig.TextDisabled(@sprintf "%.2f Hz" rate)
            end
        end

        # Advertised plot specs are openable in addition to the default plot.
        if haskey(client.variable_data, output_name)
            specs = client.variable_data[output_name].plot_specs
            if !isempty(specs)
                ig.Indent()
                for spec in specs
                    if ig.SmallButton("\uf201 $(spec.name)###$(output_name)-spec-$(spec.name)")
                        push!(client.plots, spec_plot(output_name, spec.name, client.plot_counter))
                        client.plot_counter += 1
                    end
                end
                ig.Unindent()
            end
        end
        ig.EndGroup()
        after_label = ig.GetCursorPos()

        # Right-aligned output pin on the label's row. Drawing it (icon Dummy) after
        # the rightward SetCursorPos validates the extent (no boundary assert).
        icon_w = ig.GetTextLineHeight()
        ig.SetCursorPos((pin_start.x + node_width - icon_w, pin_start.y))
        draw_pin(client, output.id, ne.PinKind_Output)
        # Continue below both the label and the pin icon so rows don't overlap.
        # The trailing Dummy validates the SetCursorPos extent so ImGui's boundary
        # check doesn't warn.
        ig.SetCursorPos((pin_start.x, max(after_label.y, pin_start.y + icon_w)))
        ig.Dummy(0f0, 0f0)
    end

    # Draw postprocessors
    postprocessors = get(var_data, "postprocessors", [])
    if !isempty(postprocessors)
        ig.Dummy(0, 8)
        ig.TextDisabled("Postprocessors")
        pp_sep_pos = ig.GetCursorScreenPos()
        ig.AddLineH(draw_list, pp_sep_pos.x, pp_sep_pos.x + node_width / 2f0, pp_sep_pos.y, gray, 2)
        ig.Dummy(0, 2)

        for pp in postprocessors
            label = pp.display_name * pp.tree_id_suffix
            pin_start = ig.GetCursorPos()
            icon_w = ig.GetTextLineHeight()

            # The pin wraps only the icon (right-aligned to the node edge) so its
            # hover rect doesn't span the whole row; the tree is drawn after EndPin
            # from the left.
            ig.SetCursorPos((pin_start.x + node_width - icon_w, pin_start.y))
            draw_pin(client, pp.id, ne.PinKind_Output)
            ig.SetCursorPos(pin_start)

            # Constrain the tree widget width with the old Columns API, otherwise
            # the TreeNode's clickable area stretches to the window edge (see the
            # imgui-node-editor widgets example).
            ig.BeginColumns("##pp-$(pp.id)", 2,
                            ig.ImGuiOldColumnFlags_NoBorder | ig.ImGuiOldColumnFlags_NoResize |
                            ig.ImGuiOldColumnFlags_NoPreserveWidths | ig.ImGuiOldColumnFlags_NoForceWithinWindow)
            ig.SetColumnWidth(0, node_width - icon_w)

            damnit_toggle(pp.name; button=ig.SmallButton)
            expanded = ig.TreeNode(label)
            if haskey(client.variable_data, pp.name)
                typestr = get_variable_typeinfo(pp.name)
                if !isempty(typestr)
                    ig.SameLine()
                    if plot_button("$(typestr)$(pp.tree_id_suffix)_plot", pp.name; button=ig.SmallButton)
                        push!(client.plots, variable_plot(pp.name, client.plot_counter))
                        client.plot_counter += 1
                    end
                end
                records_button(pp.name)
            end

            if expanded
                if isempty(pp.params)
                    ig.TextDisabled("(no parameters)")
                else
                    draw_postprocessor_params(Val(Symbol(pp.origin)), pp)
                end
                ig.TreePop()
            end

            ig.EndColumns()
        end
    end

    # Commit button for a pending node. Enabled once the name is valid and every
    # dependency has been wired to something.
    if !isnothing(pending)
        ig.Dummy(0, 8)
        valid = isnothing(variable_name_validator(name, name)) &&
                all(!isempty(dep.name) for (arg, dep) in pending.dep_values
                    if !optional_dep(pending, arg))
        @Disabled !valid begin
            if ig.Button("Add###commit-$(var_data["id"])")
                @guiasync commit_pending_node(state[], pending)
            end
        end
    end

    # Resize grip in the bottom-right corner, drawn like ImGui's window grip
    grip_w = round(0.75f0 * ig.GetTextLineHeight())
    ig.SetCursorPosX(ig.GetCursorPos().x + node_width - grip_w)
    ig.InvisibleButton("##resize-$(var_data["id"])", (grip_w, grip_w))
    grip_active = ig.IsItemActive()
    grip_hovered = item_has_hover()
    if ig.IsItemActivated()
        client.ne_resize_min = 0f0
    end
    if grip_active
        client.ne_node_widths[name] = max(100f0, ig.GetMousePos().x - node_left + grip_w / 2)
    end
    if grip_active || grip_hovered
        ig.SetMouseCursor(ig.ImGuiMouseCursor_ResizeEW)
    end
    grip_color = if grip_active
        ig.GetColorU32(ig.ImGuiCol_ResizeGripActive)
    elseif grip_hovered
        ig.GetColorU32(ig.ImGuiCol_ResizeGripHovered)
    else
        ig.GetColorU32(ig.ImGuiCol_ResizeGrip)
    end
    grip_max = ig.GetItemRectMax()
    ig.AddTriangleFilled(draw_list, grip_max, (grip_max.x, grip_max.y - grip_w),
                         (grip_max.x - grip_w, grip_max.y), grip_color)

    ne.EndNode()

    # Content that can't shrink overflows once the node is dragged narrow enough,
    # and that width becomes the minimum for the rest of the drag.
    if grip_active
        padding = unsafe_load(ne.GetStyle().NodePadding)
        content_w = ne.GetNodeSize(handle).x - padding.x - padding.z
        if content_w > node_width + 1
            client.ne_resize_min = max(client.ne_resize_min, content_w)
        end
        client.ne_node_widths[name] = max(client.ne_node_widths[name], client.ne_resize_min)
    end

    # Dark blue header background behind the title (following builders.cpp
    # BlueprintNodeBuilder::End): drawn after EndNode on the node's background draw
    # list so it sits above the node fill but below the title text.
    node_pos = ne.GetNodePosition(handle)
    node_size = ne.GetNodeSize(handle)
    border = unsafe_load(ne.GetStyle().NodeBorderWidth)
    # Shrink the radius with the inset so the band's corner stays concentric with
    # the border's inner edge.
    rounding = max(0f0, unsafe_load(ne.GetStyle().NodeRounding) - border)
    # Match the band's alpha to the node body so it's translucent like the rest.
    node_alpha = round(Int, unsafe_load(ne.GetStyle().Colors)[ne.StyleColor_NodeBg + 1].w * 255)
    # Inset by the border width so the band stays inside the node's (selection)
    # border instead of painting over it.
    ig.AddRectFilled(ne.GetNodeBackgroundDrawList(handle),
                     (node_pos.x + border, node_pos.y + border),
                     (node_pos.x + node_size.x - border, title_bottom),
                     IM_COL32(55, 62, 82, node_alpha), rounding, ig.ImDrawFlags_RoundTop)

    if !isnothing(pending)
        ne.PopStyleColor()
    end
    ig.PopID()
end

# Handle a link dragged between two pins. A dependency has exactly one source, so
# accepting a link rewrites that dependency in the context source, replacing
# whatever it was wired to before. EndCreate() must be called even when
# BeginCreate() returns false, otherwise the editor's create action is left open.
function handle_link_creation(client)
    if ne.BeginCreate()
        if ne.QueryNewLink(client.ne_new_link_start, client.ne_new_link_end)
            start_id = client.ne_new_link_start[].value
            end_id = client.ne_new_link_end[].value

            # Both ids are only set once the drag hovers a second pin.
            if start_id != 0 && end_id != 0
                # The drag can start at either end, so normalise to (output, dep).
                output_id, dep_id = if haskey(client.ne_dep_pins, start_id)
                    (end_id, start_id)
                else
                    (start_id, end_id)
                end
                output = get(client.ne_output_pins, output_id, nothing)
                dep_pin = get(client.ne_dep_pins, dep_id, nothing)

                # Only the pins of input nodes are in neither registry.
                is_input_pin(id) = !haskey(client.ne_output_pins, id) && !haskey(client.ne_dep_pins, id)

                # A link must go from an output pin to a dependency pin of an editable
                # graph, and must not close a cycle (self-links land there too).
                acceptable = !is_input_pin(output_id) && !is_input_pin(dep_id) &&
                    !isnothing(output) && !isnothing(dep_pin) && graph_editable(client) &&
                    !(dep_pin.variable in upstream_closure(client.context.dag, [output.variable]))

                if acceptable
                    # Pending targets get the tint of the pending nodes.
                    is_pending_target = haskey(client.pending_dep_pins, dep_id)
                    accept_color = is_pending_target ? pending_color(1f0) :
                                                        ImVec4(0.4f0, 0.9f0, 0.4f0, 1f0)
                    # AcceptNewItem() only returns true once the mouse is released.
                    if ne.AcceptNewItem(accept_color, 3f0)
                        if is_pending_target
                            node_id, arg = client.pending_dep_pins[dep_id]
                            target = pending_node_for(client, node_id)
                            if !isnothing(target)
                                target.dep_values[arg] = output_dependency(output)
                            end
                        else
                            @guiasync rename_dep(state[], dep_pin.node, dep_pin.arg,
                                                 dep_pin.dep, Dependency(output.name))
                        end
                    end
                else
                    ne.RejectNewItem(ImVec4(1f0, 0.3f0, 0.3f0, 1f0), 2f0)
                end
            end
        end
    end
    ne.EndCreate()
end

# Deletes a selected link with the Del key. Only links into pending nodes can be
# deleted, by clearing the dependency; committed links come from the source, so
# they're rejected. Deleted nodes aren't queried, so Del ignores nodes.
function handle_link_deletion(client)
    if ne.BeginDelete()
        while ne.QueryDeletedLink(client.ne_deleted_link)
            link_id = client.ne_deleted_link[].value
            attr_id = nothing
            for id in keys(client.pending_dep_pins)
                if hash("pending-link-$(id)") == link_id
                    attr_id = id
                    break
                end
            end

            if isnothing(attr_id)
                ne.RejectDeletedItem()
            elseif ne.AcceptDeletedItem()
                node_id, arg = client.pending_dep_pins[attr_id]
                target = pending_node_for(client, node_id)
                if !isnothing(target)
                    target.dep_values[arg] = Dependency("")
                end
            end
        end
    end
    ne.EndDelete()
end

# Link color for a channel-fill ratio (load ∈ [0, 1]). Ramps from muted green
# (empty) through orange (half-full) to bright red (at capacity). The green
# ceiling is lowered so idle channels don't glare.
function link_load_color(load)
    green_ceiling = 0xa0 / 0xff
    r = load < 0.5 ? 2 * load : 1
    g = load < 0.5 ? green_ceiling : green_ceiling * 2 * (1 - load)
    return ImVec4(r, g, 0, 1)
end

function draw_routing_rules()
    client = state[].client

    topics = sort!(collect(keys(client.trainmatchers)))

    routing_rules_pending = is_pending(client, client.routing_rules_set_request)
    @Disabled routing_rules_pending begin
        if ig.Button("Add rule")
            default_topic = isempty(topics) ? "" : first(topics)
            push!(client.routing_rules, RoutingRule(default_topic, "*", ""))
            set_routing_rules(client, client.routing_rules)
        end
        ig.SameLine()
        if ig.Button("Refresh devices")
            get_devices(client)
        end
        if client.devices_request_status == RequestStatus_Waiting
            ig.SameLine()
            Spinner()
        end
        if routing_rules_pending
            ig.SameLine()
            Spinner()
        end

        if client.routing_rules_request_status == RequestStatus_Waiting
            Spinner("Waiting for routing rules")
        else
            ig.BeginTable("##routing-rules", 4,
                          ig.ImGuiTableFlags_Borders | ig.ImGuiTableFlags_RowBg |
                          ig.ImGuiTableFlags_Resizable)
            ig.TableSetupColumn("", ig.ImGuiTableColumnFlags_WidthFixed |
                                     ig.ImGuiTableColumnFlags_NoResize)
            ig.TableSetupColumn("Topic")
            ig.TableSetupColumn("Source")
            ig.TableSetupColumn("Input (trainmatcher device)")
            ig.TableHeadersRow()

            # Mutations are deferred to after the iteration loop so we don't
            # shift indices out from under ourselves mid-row.
            rules_changed = false
            delete_idx = nothing
            move_idx = nothing
            for (i, rule) in enumerate(client.routing_rules)
                ig.TableNextRow()

                # Column 1: row controls (drag-to-reorder grip + delete button).
                ig.TableNextColumn()
                grip_icon = "\uf58d"
                ig.PushStyleVar(ig.ImGuiStyleVar_SelectableTextAlign, ImVec2(0.5, 0.5))
                ig.Selectable("$(grip_icon)##rule-grip-$i", false, 0,
                              ImVec2(ig.CalcTextSize(grip_icon).x + 4, ig.GetFrameHeight()))
                ig.PopStyleVar()
                if ig.IsItemHovered()
                    ig.SetTooltip("Drag to reorder")
                end

                if ig.BeginDragDropSource()
                    payload = Ref{Cint}(i)
                    ig.SetDragDropPayload("ROUTING_RULE_ROW", payload, sizeof(Cint))
                    ig.Text(rule.topic * "  /  " * rule.source)
                    ig.EndDragDropSource()
                end
                if ig.BeginDragDropTarget()
                    accepted = ig.AcceptDragDropPayload("ROUTING_RULE_ROW")
                    if accepted != C_NULL
                        from = unsafe_load(Ptr{Cint}(unsafe_load(accepted).Data))
                        if from != i
                            move_idx = (Int(from), i)
                        end
                    end
                    ig.EndDragDropTarget()
                end

                ig.SameLine()
                if ig.Button("\uf2ed##rule-$i")
                    delete_idx = i
                end
                if ig.IsItemHovered()
                    ig.SetTooltip("Delete rule")
                end

                # Column 2: topic glob (free-form text).
                ig.TableNextColumn()
                ig.SetNextItemWidth(-1)
                edited, new_topic = SafeInputText("##rule-topic-$i"; current_text=rule.topic)
                if edited
                    client.routing_rules[i] = RoutingRule(new_topic, rule.source, rule.input)
                    rules_changed = true
                end

                # Column 3: source autocomplete, restricted to devices in the row's topic.
                ig.TableNextColumn()
                ig.SetNextItemWidth(-1)
                src_state = get!(client.routing_rule_source_states, i, KaraboDepTextState())
                filtered_sources = get(client.sources_by_topic, rule.topic, SourceInfo[])
                edited, new_source = KaraboDepText("##rule-source-$i", rule.source, src_state,
                                                   filtered_sources, client;
                                                   allow_slow=false)
                if edited
                    client.routing_rules[i] = RoutingRule(rule.topic, new_source, rule.input)
                    rules_changed = true
                end

                # Column 4: trainmatcher combo, populated with devices from the row's topic.
                # A yellow warning icon appears when the selected device isn't whitelisted
                # in the topic's webproxy.
                ig.TableNextColumn()
                tm_names = get(client.trainmatchers, rule.topic, String[])
                tm_warn = rule.input in tm_names &&
                          !(KaraboDevice(rule.topic, rule.input) in client.whitelisted_devices)

                # Reserve space at the right edge of the cell for the warning icon
                # so the combo doesn't push it out of the column.
                warning_icon = "\uf06a"
                icon_w = ig.CalcTextSize(warning_icon).x
                ig.SetNextItemWidth(-(icon_w + 8))
                tm_idx = findfirst(==(rule.input), tm_names)
                tm_sel = Ref(Cint(isnothing(tm_idx) ? -1 : tm_idx - 1))
                if CopyableCombo("rule-input-$i", tm_names, tm_sel)
                    new_input = tm_names[tm_sel[] + 1]
                    client.routing_rules[i] = RoutingRule(rule.topic, rule.source, new_input)
                    rules_changed = true
                end

                if tm_warn
                    ig.SameLine()
                    ig.TextColored(ImVec4(1.0, 0.7, 0.0, 1.0), warning_icon)
                    if ig.IsItemHovered() && ig.BeginTooltip()
                        ig.Text("""This trainmatcher is not in the webproxy whitelist. That means
                                   that it cannot be used with XFA because it cannot be automatically
                                   reconfigured.

                                   To use $(rule.input), you have to add it to the
                                   `devices` property of `karabo/WebProxy/device` in the $(rule.topic) topic.""")
                        ig.EndTooltip()
                    end
                end
            end

            # Apply deferred reorder/delete now that the row loop is done.
            if !isnothing(move_idx)
                from, to = move_idx
                rule = client.routing_rules[from]
                deleteat!(client.routing_rules, from)
                insert!(client.routing_rules, to, rule)
                rules_changed = true
            end

            if !isnothing(delete_idx)
                deleteat!(client.routing_rules, delete_idx)
                rules_changed = true
            end

            if rules_changed
                set_routing_rules(client, client.routing_rules)
            end

            ig.EndTable()
        end
    end
end

function draw_dag()
    client = state[].client
    context = client.context
    ctx_state = context.context_state

    ig.Dummy(0, 10)
    @Disabled isempty(ctx_state) || context.pipeline_status != PipelineStatus_Stopped begin
        ig.PushStyleColor(ig.ImGuiCol_Button, ig.ImVec4(0.15, 0.55, 0.2, 1))
        ig.PushStyleColor(ig.ImGuiCol_ButtonHovered, ig.ImVec4(0.2, 0.7, 0.25, 1))
        ig.PushStyleColor(ig.ImGuiCol_ButtonActive, ig.ImVec4(0.1, 0.45, 0.15, 1))
        if ig.Button(" Start ")
            start(state[])
        end
        ig.PopStyleColor(3)
    end

    ig.SameLine()

    @Disabled context.pipeline_status != PipelineStatus_Started begin
        ig.PushStyleColor(ig.ImGuiCol_Button, ig.ImVec4(0.65, 0.15, 0.15, 1))
        ig.PushStyleColor(ig.ImGuiCol_ButtonHovered, ig.ImVec4(0.8, 0.2, 0.2, 1))
        ig.PushStyleColor(ig.ImGuiCol_ButtonActive, ig.ImVec4(0.55, 0.1, 0.1, 1))
        if ig.Button(" Stop ")
            stop(state[])
        end
        ig.PopStyleColor(3)
    end

    ig.SameLine()
    @Disabled isempty(client.variable_data) begin
        if ig.Button("Clear all")
            clear_variables()
        end
    end

    ig.SameLine()
    @Disabled !client.context_path_valid begin
        if ig.Button("Edit context")
            open_context_editor(client)
        end
    end

    ig.SameLine()
    changing_states = (PipelineStatus_Starting, PipelineStatus_Stopping, PipelineStatus_LoadingContext)
    @Disabled context.pipeline_status in changing_states begin
        if ig.Button("Load context")
            load_context(state[])
        end
    end

    ig.SameLine()
    @Disabled isempty(client.variable_data) begin
        if ig.Button("Correlate")
            push!(client.plots, correlation_plot(client.plot_counter))
            client.plot_counter += 1
        end
    end

    if context.pipeline_status in changing_states
        ig.SameLine()
        Spinner()
    end

    ig.SameLine()
    @Disabled is_pending(client, client.damnit_enabled_request) begin
        if ig.Checkbox("Save to DAMNIT", client.damnit_enabled)
            set_damnit_enabled(client)
        end
    end
    if ig.IsItemHovered(ig.ImGuiHoveredFlags_AllowWhenDisabled)
        ig.SetTooltip("Save the outputs in DAMNIT_VARIABLES to DAMNIT when a run finishes")
    end

    run_status = context.run_status
    # A save carries on even if saving was turned off meanwhile
    if !isnothing(run_status) && (run_status.saving || client.damnit_enabled[])
        ig.SameLine()
        nbytes = Base.format_bytes(run_status.nbytes; binary=false)
        (; proposal, run, ntrains) = run_status
        if run_status.saving
            ig.TextDisabled("Saving p$(proposal), r$(run) to DAMNIT: $(ntrains) trains, $(nbytes)")
            ig.SameLine()
            Spinner()
        else
            ig.TextDisabled("Recording p$(proposal), r$(run): $(ntrains) trains, $(nbytes)")
        end
    end

    ig.SameLine()
    label = "Add variable"
    button_width = ig.CalcTextSize(label).x + 2 * unsafe_load(ig.GetStyle()).FramePadding.x
    ig.SetCursorPosX(ig.GetCursorPos().x + ig.GetContentRegionAvail().x - button_width)
    @Disabled isempty(ctx_state) begin
        if ig.Button(label)
            ig.OpenPopup("add_variable_popup")
        end
    end
    if ig.BeginPopup("add_variable_popup")
        if ig.Selectable("Karabo property ($(VariableKind_Variable))")
            add_pending_node!(client, VariableSpec("karabo_property", VariableKind_Variable, "",
                                                   OrderedDict("data" => Dependency(; kind=DepKind_Karabo, name="")),
                                                   String[], String[], OrderedDict{Symbol, Parameter}()))
        end
        for spec in client.available_variables
            if ig.Selectable("$(spec.name) ($(spec.kind))")
                add_pending_node!(client, spec)
            end
        end
        ig.EndPopup()
    end

    ig.Dummy(0, 10)

    # Left edge of the canvas in screen space, used to keep deferred popups from
    # spilling off the side of the window.
    canvas_min_x = ig.GetCursorScreenPos().x

    @NodeEditor state[].ne_editor "dag-editor" begin
        # The editor zooms by scaling the draw list, which blurs text baked at the
        # base size. Match the font rasterizer density to the magnification (snapped
        # up to a power of two so the bake cache stays warm) to keep text crisp.
        magnification = ne.current_scale()
        ne.set_pixel_density(exp2(ceil(log2(max(magnification, 1f0)))))

        for (name, var_data) in ctx_state
            ig.PushID(name)

            draw_variable(name, var_data)

            # Apply the auto-layout position only to nodes the editor didn't restore
            # (new nodes sit at the origin); restored nodes keep their saved spot.
            pos = context.node_positions[name]
            if pos != Point2d(-1, -1)
                handle = ne.NodeId(var_data["id"])
                editor_pos = ne.GetNodePosition(handle)
                if editor_pos.x == 0 && editor_pos.y == 0
                    ne.SetNodePosition(handle, (pos.x, pos.y))
                end
                context.node_positions[name] = Point2d(-1, -1)
            end

            ig.PopID()
        end

        # Draw pending nodes. Copy since the delete button mutates the vector.
        empty!(client.pending_dep_pins)
        for pending in copy(client.pending_nodes)
            pending.var_data = spec_to_var_data(pending)
            # Register the node's dep pins so links can be dragged onto them.
            for pin in pending.var_data["dependencies"]
                client.ne_dep_pins[pin.id] = DepPinInfo(pending.name, pin.arg_name, pending.name, pin.dep)
                client.pending_dep_pins[pin.id] = (pending.id, pin.arg_name)
            end
            ig.PushID("pending-$(pending.id)")
            draw_variable(pending.name, pending.var_data)
            ig.PopID()

            if !pending.centered
                ne.CenterNodeOnScreen(ne.NodeId(pending.id))
                pending.centered = true
            end
        end

        # The dep-kind and CopyableCombo dropdowns are drawn here, after all nodes,
        # under Suspend/Resume so they escape the node canvas and position in screen
        # space (a popup opened mid-node lands in the wrong place). Only one of each is
        # open at a time; the in-node widgets set the request and a one-shot trigger.
        ne.Suspend()
        if !isnothing(client.dep_kind_popup)
            popup_label, dep_state = client.dep_kind_popup
            if client.dep_kind_popup_trigger
                ig.OpenPopup(popup_label)
                client.dep_kind_popup_trigger = false
            end
            if ig.BeginPopup(popup_label)
                for (is_karabo, kind_label) in ((true, "Karabo"), (false, "Variable"))
                    if ig.Selectable(kind_label, dep_state.is_karabo == is_karabo)
                        if dep_state.is_karabo != is_karabo
                            dep_state.is_karabo = is_karabo
                            dep_state.wants_focus = true
                        end
                        ig.CloseCurrentPopup()
                    end
                end
                ig.EndPopup()
            else
                client.dep_kind_popup = nothing
            end
        end

        draw_records_popup(client)

        popup = client.combo_popup
        if !isnothing(popup.label)
            popup_id = "combo-popup-$(popup.label)"
            if popup.trigger
                ig.OpenPopup(popup_id)
                popup.trigger = false
            end
            anchor = ImVec2(max(popup.anchor.x, canvas_min_x), popup.anchor.y)
            ig.SetNextWindowPos(anchor)
            new_idx = draw_combo_popup(popup_id, popup.items, popup.width)
            if !isnothing(new_idx)
                popup.result_label = popup.label
                popup.result_index = new_idx
                popup.label = nothing
            elseif !ig.IsPopupOpen(popup_id)
                popup.label = nothing
            end
        end

        # The autocomplete popup of the ElidedText being edited, if any. The request is
        # re-recorded every frame the widget is edited, so consuming it here also stops
        # the popup once editing ends.
        completions = client.completion_popup
        if !isnothing(completions.label)
            result, hovered = draw_autocomplete_popup(completions.label, completions.state,
                                                      completions.completions,
                                                      completions.input_min, completions.input_max)
            completions.drawn_label = completions.label
            completions.result = result
            completions.hovered = hovered
            completions.label = nothing
        end
        ne.Resume()

        channel_stats = context.channel_stats
        for var_data in values(ctx_state)
            for link in var_data["links"]
                stat = get(channel_stats, link.channel_key, nothing)
                colored = !isnothing(stat) && stat.capacity > 0
                color = colored ? link_load_color(stat.size / stat.capacity) : ImVec4(1, 1, 1, 1)
                ne.Link(ne.LinkId(link.id), ne.PinId(link.start_id),
                        ne.PinId(link.end_id), color)
            end
        end

        # Links into pending nodes, drawn in the pending tint.
        for pending in client.pending_nodes
            for pin in pending.var_data["dependencies"]
                dep = pin.dep
                if dep.kind ∉ (DepKind_Variable, DepKind_Subvariable) || isempty(dep.name)
                    continue
                end
                owner, pin_suffix = dep.kind == DepKind_Variable ? (dep.name, "") : (dep.parent, dep.name)
                start_id = hash("$(owner).outputs.$(pin_suffix)")
                link_id = hash("pending-link-$(pin.id)")
                ne.Link(ne.LinkId(link_id), ne.PinId(start_id),
                        ne.PinId(pin.id), ImVec4(1f0, 0.8f0, 0.8f0, 0.5f0))
            end
        end

        handle_link_creation(client)
        handle_link_deletion(client)
    end

    # Timer to save the current settings periodically. Mostly useful for the
    # node positions.
    framerate = round(Int, unsafe_load(ig.GetIO().Framerate))
    if framerate > 0 && ig.GetFrameCount() % (5 * framerate) == 0
        if !isempty(ctx_state)
            save_settings(client)
        end
    end
end

function draw_jump_hops_editor()
    gui = state[]
    hops = gui.jump_hops
    if isnothing(hops)
        if !gui.detecting_jump_hops
            gui.detecting_jump_hops = true
            @guiasync detect_jump_hops(gui)
        end
        Spinner("Detecting...")
        return
    end

    remove_idx = nothing
    button_w = ig.GetFrameHeight()
    for i in eachindex(hops)
        ig.PushID(i)
        ig.SetNextItemWidth(-(button_w + unsafe_load(ig.GetStyle().ItemSpacing.x)))
        _, hops[i] = SafeInputText("##jump-hop"; hint="host", current_text=hops[i])
        ig.SameLine()
        if ig.Button("-", ImVec2(button_w, button_w))
            remove_idx = i
        end
        ig.PopID()
    end

    if !isnothing(remove_idx)
        deleteat!(hops, remove_idx)
    end

    if isempty(hops)
        ig.AlignTextToFramePadding()
        ig.TextDisabled("None (direct connection)")
        ig.SameLine()
    end
    if ig.Button("Add jump")
        push!(hops, "")
    end
    ig.SameLine()
    if ig.Button("Reset to defaults")
        gui.jump_hops = nothing
    end
end

function draw_ssh_auth()
    client = state[].client

    for (hop_idx, ssh_state) in enumerate(client.ssh_hops)
        if ssh_state.auth_state == ssh.AuthStatus_Success
            ig.BulletText("Successfully authenticated to $(ssh_state.address)")
            continue
        elseif isnothing(ssh_state.session)
            if ssh_state.auth_state == :connecting
                ig.BulletText("Connecting to $(ssh_state.address) ")
                ig.SameLine()
                Spinner()
            else
                ig.BulletText("Next hop: $(ssh_state.address)")
            end
            continue
        end

        host = if isnothing(ssh_state.session) || !isopen(ssh_state.session)
            ssh_state.address
        else
            "$(ssh_state.session.user)@$(ssh_state.address)"
        end

        ig.BulletText("Connecting to $host:")

        # Only continue if we're connected
        if isnothing(ssh_state.session)
            continue
        end

        ig.Indent()

        auth_state = ssh_state.auth_state
        auth_method = ssh_state.auth_method

        can_authenticate = false

        if auth_method == ssh.AuthMethod_Password
            ig.Text("Password: ")
            ig.SameLine()
            edited, new_password = SafeInputText("##password"; password=true, max_len=127,
                                                 current_text=ssh_state.password[])
            if edited
                ssh_state.password[] = new_password
            end

            can_authenticate = !isempty(ssh_state.password[])
        elseif auth_method == ssh.AuthMethod_Interactive
            all_answers_filled = true

            for prompt in ssh_state.kbdint_prompts
                ig.Text(prompt.msg)
                ig.SameLine()
                edited, new_answer = SafeInputText("##$prompt"; password=!prompt.display, max_len=127,
                                                   current_text=prompt.answer)
                if edited
                    prompt.answer = new_answer
                end

                if isempty(prompt.answer)
                    all_answers_filled = false
                end
            end

            can_authenticate = all_answers_filled
        elseif ssh_state.auth_state == ssh.KnownHosts_Unknown
            ig.Text("The host is unrecognized, would you like to add it to the known hosts file?")
            ig.SameLine()
            if ig.Button("Yes")
                ssh.update_known_hosts(ssh_state.session)
                @guiasync ssh_authenticate_hop(state[], hop_idx)
                can_authenticate = true
            end
            ig.SameLine()
            ig.Text("/")
            ig.SameLine()
            if ig.Button("No")
                # If they refuse to recognize the host then we can't do anything
                @guiasync disconnect_engine(state[], false)
            end
        else
            can_authenticate = true
        end
        can_authenticate &= auth_state != :authenticating

        ig.Spacing()

        @Disabled !can_authenticate begin
            if ig.Button(auth_state == :authenticating ? "Authenticating" : "Authenticate")
                @guiasync ssh_authenticate_hop(state[], hop_idx)
            end
        end

        if auth_state == :authenticating
            ig.SameLine()
            Spinner()
        elseif auth_state isa ssh.AuthStatus && auth_state != ssh.AuthStatus_Success
            status_str = split(string(auth_state), "_")[2]

            ig.SameLine()
            ig.PushStyleColor(ig.ImGuiCol_Text, ig.IM_COL32(245, 80, 81, 255))
            ig.Text("Error, please try again: '$(status_str)'")
            ig.PopStyleColor()
        end

        ig.Unindent()
    end
end

# Decode one array frame, reusing `spare` in place when its shape/eltype match.
# Runs on a background task, so it touches only `ws`, `ca`, and `spare` — never
# the store's live `data`.
function decode_frame(ws::ZfpWorkspace, ca::CompressedArray, spare)
    if spare isa Array && eltype(spare) === ca.original_eltype && size(spare) == Tuple(ca.shape)
        decompress_array!(ws, spare, ca)
        return restore_dims(spare, ca)
    else
        return decompress_array(ws, ca)
    end
end

# Apply the updates queued for a variable since the last frame. Returns the
# train IDs that updated it.
function update_store!(client, name, store)
    new_tids = Set{Int}()

    # Pick up a finished background decode (may finish on an idle frame, so
    # this runs before the isready check).
    if !isnothing(store.decode_task) && istaskdone(store.decode_task)
        # Clear before fetching so a failed decode drops the frame instead of
        # wedging the variable on a task that rethrows every frame.
        task = store.decode_task
        variable = store.decode_variable
        store.decode_task = nothing
        store.decode_variable = nothing
        decoded = try
            fetch(task)
        catch err
            @error "Failed to decompress array for $name" exception=(err, catch_backtrace())
            nothing
        end
        if !isnothing(decoded)
            prev = store.data
            # Retire the old display buffer as the next spare. nothing (fresh
            # alloc) when prev isn't a plain array, else the spare would alias
            # the just-decoded buffer and a later decode would clobber it.
            store.spare_buffer = prev isa DimArray ? parent(prev) : prev isa Array ? prev : nothing
            store.data = decoded
            store.trainId = variable.tid
            apply_metadata!(store, variable)
            push!(new_tids, variable.tid)
            if !isnothing(store.scalar_history)
                empty!(store.scalar_history)
            end
        end
    end

    if isready(store.updates)
        latest_array = nothing  # only the last array frame is kept
        while isready(store.updates)
            variable = take!(store.updates)
            x = variable.data
            push!(new_tids, variable.tid)
            if x isa Number
                apply_metadata!(store, variable)
                # Start a fresh history if there isn't one parallel to
                # `data`, e.g. after client.jl replaced it with ArrayMetadata.
                if !(store.data isa CircularBuffer) || isnothing(store.scalar_history)
                    store.data = CircularBuffer{Float64}(SCALAR_BUFFER_CAPACITY)
                    store.scalar_history = CircularBuffer{Tuple{Int, Float64}}(SCALAR_BUFFER_CAPACITY)
                end
                push!(store.data, x)
                push!(store.scalar_history, (variable.tid, variable.timestamp))
            else
                # Arrays are latest-wins: discard intermediate frames and
                # decompress only the most recent one after the loop.
                latest_array = variable
            end
        end

        if !isnothing(latest_array)
            x = latest_array.data
            if x isa CompressedArray
                # Skip if already decoding (drop the frame, a newer one will
                # arrive); otherwise decode off-thread into the spare buffer.
                if isnothing(store.decode_task)
                    ws = get!(() -> ZfpWorkspace(), client.zfp_workspaces, name)
                    spare = store.spare_buffer
                    store.decode_variable = latest_array
                    store.decode_task = Threads.@spawn decode_frame(ws, x, spare)
                end
            else
                store.data = x
                store.trainId = latest_array.tid
                apply_metadata!(store, latest_array)
                if !isnothing(store.scalar_history)
                    empty!(store.scalar_history)
                end
            end
        end

        # Update contiguous caches for scalar data so plotting doesn't allocate
        if !isnothing(store.scalar_history) && store.data isa CircularBuffer
            n = length(store.data)
            resize!(store.scalar_data_cache, n)
            resize!(store.scalar_tids_cache, n)
            resize!(store.scalar_timestamps_cache, n)
            copyto!(store.scalar_data_cache, store.data)
            for (i, (tid, timestamp)) in enumerate(store.scalar_history)
                store.scalar_tids_cache[i] = tid
                store.scalar_timestamps_cache[i] = timestamp
            end
        end
    end

    return new_tids
end

function draw_plots()
    client = state[].client

    # Update all the observables
    updated_variables = Dict{String, Set{Int}}()
    for (name, store) in client.variable_data
        new_tids = update_store!(client, name, store)
        if !isempty(new_tids)
            updated_variables[name] = new_tids
        end
    end

    # Don't draw restored plots until their layout is loaded
    if isnothing(client.pending_layout)
        for plot in client.plots
            draw_plot(plot, updated_variables)
        end
    end

    # Remove closed plots
    n = length(client.plots)
    for i in reverse(eachindex(client.plots))
        if !client.plots[i].open[]
            close(client.plots[i])
            deleteat!(client.plots, i)
        end
    end
    if length(client.plots) != n
        save_settings(client)
    end
end

function draw_logs(records::CircularBuffer{Protocol.LogRecord}; expanded::Bool=false)
    ig.Dummy(0, 5)
    if ig.Button("Clear all logs")
        empty!(records)
    end

    ig.Dummy(0, 5)
    ig.Separator()

    ig.BeginChild("##logs")
    for (i, log) in enumerate(records)
        ig.PushID(i)

        timestamp = Libc.strftime("%Y-%m-%d %H:%M:%S", log.timestamp)
        ig.Text(timestamp)
        ig.SameLine(ig.CalcTextSize("0000-00-00 00:00:00  ").x)

        if log.level >= CoreLogging.Error
            ig.TextColored(ImVec4(0.9, 0.3, 0.3, 1), string(log.level))
        elseif log.level >= CoreLogging.Warn
            ig.TextColored(ImVec4(0.9, 0.7, 0.2, 1), string(log.level))
        else
            ig.TextDisabled(string(log.level))
        end
        ig.SameLine(ig.CalcTextSize("0000-00-00 00:00:00  Error  ").x)

        message = log.message
        if log.count > 1
            message *= " (x$(log.count))"
        end

        if !isempty(log.details)
            CopyButton("log", message * "\n" * log.details)
            ig.SameLine()
            if expanded
                ig.SetNextItemOpen(true, ig.ImGuiCond_Once)
            end
            if ig.TreeNode("$(message)###log")
                ig.TextUnformatted(log.details)
                ig.TreePop()
            end
        else
            CopyButton("log", message)
            ig.SameLine()
            # Not BulletText(), which would treat the message as a format string
            ig.Bullet()
            ig.TextUnformatted(message)
        end

        ig.PopID()
    end

    # Follow new logs while scrolled to the bottom
    if ig.GetScrollY() >= ig.GetScrollMaxY()
        ig.SetScrollHereY(1.0)
    end
    ig.EndChild()
end

function draw_variable_logs(client::ClientState)
    for (name, logs) in client.variable_logs
        if logs.window_open
            ig.SetNextWindowSize((800, 400), ig.ImGuiCond_FirstUseEver)
            if @c ig.Begin("Logs: $(name)###logs-$(name)", &logs.window_open)
                draw_logs(logs.records; expanded=true)
            end
            ig.End()
        end
    end
end

function draw_context_editor(client::ClientState)
    context_editor = client.context_editor

    # Follow changes to the context source unless there are local changes
    source = client.context.source
    if source != context_editor.synced_source
        text = cte.GetText(context_editor.editor)
        if text == context_editor.synced_source
            set_editor_text(context_editor.editor, source)
            context_editor.disk_changed = false
        else
            # Local edits, unless the new source is them (e.g. they were just saved)
            context_editor.disk_changed = text != source
        end
        context_editor.synced_source = source
    end

    if context_editor.window_open
        text = context_editor.pending_text
        if !isnothing(text)
            set_editor_text(context_editor.editor, text)
            context_editor.pending_text = nothing
            context_editor.disk_changed = false
        end

        ig.SetNextWindowSize((800, 600), ig.ImGuiCond_FirstUseEver)
        if @c ig.Begin("Context: $(client.context_path)###context-editor", &context_editor.window_open)
            busy = context_editor.busy
            @Disabled busy begin
                # Shortcut() ignores the disabled state, so check busy explicitly
                if ig.Button("Save") || (!busy && ig.Shortcut(ig.ImGuiMod_Ctrl | ig.ImGuiKey_S))
                    save_context_editor(client)
                end
                ig.SetItemTooltip("Ctrl+S")

                ig.SameLine()
                if ig.Button("Reload from disk")
                    reload_context_editor(client)
                end

                # TODO: GetText() copies the whole document every frame (~0.2ms for
                # 120KB), only compare when the text or loaded source changes.
                source = client.context.source
                in_sync = cte.GetText(context_editor.editor) == source
                ig.SameLine()
                @Disabled isempty(source) || in_sync begin
                    if ig.Button("Reset to loaded context")
                        set_editor_text(context_editor.editor, client.context.source)
                    end
                end
            end

            ig.SameLine()
            if ig.Button("Assistant")
                client.assistant.window_open = true
                ig.SetWindowFocus("Assistant###assistant")
            end

            if busy
                ig.SameLine()
                Spinner()
            end

            if context_editor.disk_changed && !in_sync
                ig.TextColored(ImVec4(0.9, 0.7, 0.2, 1),
                               "The context file has changed on disk, click 'Reload from disk' to load the changes (this will discard local changes).")
            end

            # The editor ignores the disabled state, so it needs to be read-only too
            cte.SetReadOnlyEnabled(context_editor.editor, busy)
            @Disabled busy begin
                ig.PushFont(state[].mono_font, 18f0)
                cte.Render(context_editor.editor, "##context-editor")
                ig.PopFont()
            end
        end
        ig.End()
    end
end

## Main GUI function

default(value, default="") = something(value, default)

# Consumes a pending state[].select_tab request for `tab`
function tab_flags(tab::MainTab)
    if state[].select_tab == tab
        state[].select_tab = nothing
        ig.ImGuiTabItemFlags_SetSelected
    else
        ig.ImGuiTabItemFlags_None
    end
end

function draw_gui()
    switch_layout!(state[])

    # Dock the main window by default
    viewport = ig.igGetMainViewport()
    central_dock_id = ig.DockSpaceOverViewport(ig.GetWindowDockID(), viewport, ig.ImGuiDockNodeFlags_PassthruCentralNode)

    ig.SetNextWindowDockID(central_dock_id, ig.ImGuiCond_Once)

    main_window_flags = ig.ImGuiWindowFlags_NoCollapse
    main_window_flags |= ig.ImGuiWindowFlags_MenuBar
    main_window_flags |= ig.ImGuiWindowFlags_HorizontalScrollbar

    client = state[].client
    fully_authenticated = ssh_fully_authenticated(client)

    # Draw the main window
    if ig.Begin("Main window", C_NULL, main_window_flags)
        # Draw the menubar
        draw_main_menubar()

        if Threads.threadid() == 1
            BorderedText("Warning: GUI is running on thread 1, this may cause performance issues. Start Julia with e.g. `julia -t auto,2` instead.")
        end

        ig.BeginTabBar("main-tab-bar")
        if ig.BeginTabItem("Setup", C_NULL, tab_flags(MainTab_Setup))
            ig.EndTabItem()

            initializing = client.status == RemoteStatus_Initializing
            disconnecting = client.status == RemoteStatus_Disconnecting
            can_connect = if client.embedded_engine
                client.status != RemoteStatus_Connecting && client.status != RemoteStatus_Connected
            else
                client.status != RemoteStatus_Connecting && !fully_authenticated
            end
            can_connect = can_connect && !initializing && !disconnecting

            @Disabled !can_connect begin
                @c ig.Combo("##client-type", &state[].client_type_current_item,
                           ["Connect to remote", "Create local engine"])
                client.embedded_engine = state[].client_type_current_item == 1

                ig.Spacing()

                if !state[].client.embedded_engine && ig.BeginTable("##connection-settings", 2, 0,
                                                                    (ig.GetFontSize() * 40, 0f0))
                    ig.TableSetupColumn("label", ig.ImGuiTableColumnFlags_WidthFixed)
                    ig.TableSetupColumn("input", ig.ImGuiTableColumnFlags_WidthStretch)

                    ig.TableNextColumn()
                    ig.AlignTextToFramePadding()
                    ig.Text("Connect to node:")
                    ig.TableNextColumn()
                    ig.SetNextItemWidth(-1)
                    edited, new_address = SafeInputText("##client"; hint="sa2-onc-mid.desy.de",
                                                        current_text=default(state[].address))
                    if edited && new_address != state[].address
                        state[].address = new_address
                        state[].jump_hops = nothing
                    end

                    ig.TableNextColumn()
                    ig.AlignTextToFramePadding()
                    ig.Text("SSH jumps:")
                    ig.TableNextColumn()
                    draw_jump_hops_editor()

                    ig.TableNextColumn()
                    ig.AlignTextToFramePadding()
                    ig.Text("Julia module:")
                    ig.TableNextColumn()
                    ig.SetNextItemWidth(-1)
                    module_edited, new_module = SafeInputText("##julia-module";
                                                              current_text=default(state[].julia_module))
                    if module_edited
                        state[].julia_module = new_module
                    end

                    ig.TableNextColumn()
                    ig.AlignTextToFramePadding()
                    ig.Text("Use environment:")
                    ig.TableNextColumn()
                    ig.SetNextItemWidth(-1)
                    env_edited, new_environment = SafeInputText("##engine-environment"; hint="(optional)",
                                                                current_text=default(state[].engine_environment))
                    if env_edited
                        state[].engine_environment = new_environment
                    end

                    ig.TableNextColumn()
                    ig.AlignTextToFramePadding()
                    ig.Text("Working directory:")
                    ig.TableNextColumn()
                    ig.SetNextItemWidth(-1)
                    wd_edited, new_working_dir = SafeInputText("##engine-working-dir";
                                                               current_text=default(state[].engine_working_dir))
                    if wd_edited
                        state[].engine_working_dir = new_working_dir
                    end

                    ig.EndTable()
                end
            end

            ig.Spacing()

            disable_connect = !can_connect || length(state[].address) == 0
            if !client.embedded_engine && isnothing(state[].jump_hops)
                disable_connect = true
            end
            @Disabled disable_connect begin
                if ig.Button("Connect")
                    client.cmd_output = ""
                    client.last_error = ""
                    client.status = RemoteStatus_Initializing
                    @guiasync connect_engine()
                end
            end
            ig.SameLine()

            @Disabled can_connect || initializing || disconnecting begin
                if ig.Button("Disconnect")
                    @guiasync disconnect_engine(state[], false)
                end
            end

            ig.SameLine()

            @Disabled client.status != RemoteStatus_Connected begin
                if ig.Button("Disconnect & shutdown")
                    @guiasync disconnect_engine(state[], true)
                end
            end

            ig.SameLine()

            @Disabled client.status != RemoteStatus_Connected begin
                if ig.Button("Restart")
                    @guiasync restart_engine(state[])
                end
            end

            ig.Dummy(0, 20)
            if client.status == RemoteStatus_Disconnecting
                Spinner("Disconnecting...")
            elseif client.status == RemoteStatus_Initializing
                Spinner("Initializing...")
            elseif client.status == RemoteStatus_Connecting && !fully_authenticated
                draw_ssh_auth()
            elseif client.status == RemoteStatus_Connecting && fully_authenticated
                Spinner("Starting engine...")
                BoxedText("##client_cmd_output", state[].client.cmd_output)
            elseif client.status == RemoteStatus_Error
                @Disabled !fully_authenticated begin
                    if ig.Button("Restart engine")
                        @guiasync initialize_engine(state[])
                    end
                end

                ig.Spacing()

                ig.Text(fully_authenticated ? "Error starting engine:" : "Error connecting to node:")
                BoxedText("##client_last_error", client.last_error)
            elseif client.status == RemoteStatus_Connected
                ig.Text("Connected with client ID: $(client.client_id)")

                ig.Dummy(0, 2)
                ig.Separator()
                ig.Dummy(0, 2)

                @Disabled is_pending(client, client.debug_mode_request) begin
                    ig.Text("Debug mode")
                    ig.SameLine()
                    if ig.Checkbox("##debug-mode", client.debug_mode)
                        set_debug_mode(state[])
                    end

                    if is_pending(client, client.debug_mode_request)
                        ig.SameLine()
                        Spinner()
                    end
                end

                ig.Text("Use context file:")
                ig.SameLine()
                edited, new_context_path = SafeInputText("##context-file";
                                                         current_text=default(client.context_path))
                if edited
                    client.context_path = new_context_path
                    @guiasync check_context_path(client)
                end

                if !client.context_path_valid
                    if !isempty(client.context_path)
                        ig.TextColored(ImVec4(1, 0.2, 0.5, 1), "Path does not point to a valid file!")
                        ig.SameLine()
                    end
                    ig.Text("(would you like to")
                    ig.SameLine()
                    if ig.SmallButton("initialize a context file")
                        @guiasync begin
                            initialize_context_file(client)
                            load_context(state[])
                            state[].select_tab = MainTab_Pipeline
                        end
                    end
                    ig.SameLine(0, 0)
                    ig.Text("?)")
                end

                ig.Dummy(0, 30)

                draw_routing_rules()
            end
        end

        @Disabled client.status != RemoteStatus_Connected || isempty(client.context_path) begin
            if ig.BeginTabItem("Analysis pipeline", C_NULL, tab_flags(MainTab_Pipeline))
                draw_dag()
                ig.EndTabItem()
            end
        end

        if state[].show_engine_logs
            if @c ig.BeginTabItem("Engine logs", &state[].show_engine_logs, tab_flags(MainTab_EngineLogs))
                draw_logs(client.engine_logs)
                ig.EndTabItem()
            end
        end

        ig.EndTabBar()
    end
    ig.End()

    draw_plots()

    # The Karabo source editor, opened by any inline KaraboDepText widget. Drawn
    # here at the top level so it escapes the node canvas and works from any tab.
    draw_karabo_editor(client)

    draw_variable_logs(client)
    draw_context_editor(client)
    draw_assistant(client)

    # Display tooling windows
    for (window_sym, window_func) in [(:show_imgui_demo,     ig.ShowDemoWindow),
                                      (:show_imgui_metrics,  ig.ShowMetricsWindow),
                                      (:show_stacktool,      ig.ShowIDStackToolWindow),
                                      (:show_debug_log,      ig.ShowDebugLogWindow),
                                      (:show_state_inspector, draw_state_inspector)]
        do_show = getproperty(state[], window_sym)
        if do_show
            @c window_func(&do_show)
            setproperty!(state[], window_sym, do_show)
        end
    end

    # If the main window is split off from an emptied central node, the
    # passthrough node leaves a hole in the viewport, so move it back in. This
    # runs after all windows are drawn so the central node's contents are known.
    central_node = ig.DockBuilderGetCentralNode(central_dock_id)
    main_node = unsafe_load(ig.FindWindowByName("Main window").DockNode)
    if main_node != C_NULL && main_node != central_node && unsafe_load(central_node.Windows).Size == 0
        if unsafe_load(ig.DockNodeGetRootNode(main_node).ID) == central_dock_id
            ig.DockBuilderDockWindow("Main window", unsafe_load(central_node.ID))
        end
    end

    # Save layout when ImGui signals changes
    io = ig.GetIO()
    if unsafe_load(io.WantSaveIniSettings) && !isempty(state[].client.plots)
        save_settings(client)
        io.WantSaveIniSettings = false
    end
end

function timestamped_metafmt(level, _module, group, id, file, line)
    color, prefix, suffix = Base.CoreLogging.default_metafmt(level, _module, group, id, file, line)
    ts = Dates.format(Dates.now(), "yyyy-mm-dd HH:MM:SS")
    return color, "$(ts) $(prefix)", suffix
end

# glibc's struct mallinfo2
struct Mallinfo2
    arena::Csize_t
    ordblks::Csize_t
    smblks::Csize_t
    hblks::Csize_t
    hblkhd::Csize_t
    usmblks::Csize_t
    fsmblks::Csize_t
    uordblks::Csize_t
    fordblks::Csize_t
    keepcost::Csize_t
end

function rss_mib()
    rss = Ref{Csize_t}(0)
    @ccall uv_resident_set_memory(rss::Ref{Csize_t})::Cint
    return round(Int, rss[] / 2^20)
end

# malloc_trim() returns freed arena memory to the OS, so the RSS drop measures
# how much of the RSS is memory retained by glibc rather than leaked.
function log_memory_stats(client, trim::Bool)
    mi = @ccall mallinfo2()::Mallinfo2
    gc = Base.gc_num()
    queued = sum(store -> Base.n_avail(store.updates), values(client.variable_data); init=0)
    @info "Memory stats" rss_mib=rss_mib() live_mib=round(Int, Base.gc_live_bytes() / 2^20) malloc_used_mib=round(Int, mi.uordblks / 2^20) malloc_free_mib=round(Int, mi.fordblks / 2^20) malloc_arena_mib=round(Int, mi.arena / 2^20) malloc_mmap_mib=round(Int, mi.hblkhd / 2^20) full_sweeps=gc.full_sweep collections=gc.pause plots=length(client.plots) variables=length(client.variable_data) queued

    if trim
        rss_before = rss_mib()
        elapsed = @elapsed @ccall malloc_trim(0::Csize_t)::Cint
        @info "malloc_trim" rss_before rss_after=rss_mib() seconds=round(elapsed; digits=3)
    end
end

# GLFW clips each monitor's work area to the WM's single _NET_WORKAREA rect,
# which mutter computes wrongly for non-rectangular multi-monitor layouts, and
# can leave a monitor with a thin strip. ImGui caps popups to the work area, so
# they become invisible. So in this case we fall back to the whole monitor.
function fix_monitor_work_areas()
    monitors = unsafe_load(ig.GetPlatformIO().Monitors)
    fixed = false
    min_x, min_y, max_x, max_y = Inf32, Inf32, -Inf32, -Inf32
    for i in 0:monitors.Size - 1
        monitor = monitors.Data + i * sizeof(ig.ImGuiPlatformMonitor)
        main_size = unsafe_load(monitor.MainSize)
        work_size = unsafe_load(monitor.WorkSize)
        if work_size.x < main_size.x / 2 || work_size.y < main_size.y / 2
            unsafe_store!(monitor.WorkPos, unsafe_load(monitor.MainPos))
            unsafe_store!(monitor.WorkSize, main_size)
            fixed = true
        end

        work_pos = unsafe_load(monitor.WorkPos)
        work_size = unsafe_load(monitor.WorkSize)
        min_x = min(min_x, work_pos.x)
        min_y = min(min_y, work_pos.y)
        max_x = max(max_x, work_pos.x + work_size.x)
        max_y = max(max_y, work_pos.y + work_size.y)
    end

    # ImGui::NewFrame() already computed the bounds of all work areas from the
    # unfixed ones, and windows being dragged are clamped to it. Otherwise they
    # can't be moved into the affected monitors.
    if fixed
        full_rect = ig.ImRect(ig.ImVec2(min_x, min_y), ig.ImVec2(max_x, max_y))
        unsafe_store!(ig.GetCurrentContext().PlatformMonitorsFullWorkRect, full_rect)
    end
end

# The WM may refuse geometry that ImGui asks for: mutter pushes windows that
# were fully on screen back inside its work areas. The GLFW backend ignores the
# resulting events, so ImGui draws the window offset from where it really is
# (ocornut/imgui#9398). When a viewport's real geometry stays different from
# ImGui's, we adopt it the way NewFrame() would for a platform move/resize. This
# must run before any Begin(), which then syncs the windows to their viewports.
function sync_viewport_geometry(last_geometry::Dict{ig.ImGuiID, Tuple{ImVec2, ImVec2}})
    # Don't fight drags and resizes, and only check every few frames because
    # each query is an X server round trip. It also gives the WM time to
    # answer ImGui's last request.
    if ig.IsAnyMouseDown() || ig.GetFrameCount() % 4 != 0
        return
    end

    viewports = unsafe_load(ig.GetPlatformIO().Viewports)
    # The first viewport is the main one, which ImGui syncs from the platform itself
    for i in 2:viewports.Size
        viewport = unsafe_load(viewports.Data, i)
        minimized = (unsafe_load(viewport.Flags) & ig.ImGuiViewportFlags_IsMinimized) != 0
        if !unsafe_load(viewport.PlatformWindowCreated) || minimized
            continue
        end

        handle = unsafe_load(viewport.PlatformHandle)
        x, y, w, h = Ref{Cint}(), Ref{Cint}(), Ref{Cint}(), Ref{Cint}()
        @ccall GLFW.libglfw.glfwGetWindowPos(handle::Ptr{Cvoid}, x::Ref{Cint}, y::Ref{Cint})::Cvoid
        @ccall GLFW.libglfw.glfwGetWindowSize(handle::Ptr{Cvoid}, w::Ref{Cint}, h::Ref{Cint})::Cvoid

        id = unsafe_load(viewport.ID)
        pos = unsafe_load(viewport.Pos)
        size = unsafe_load(viewport.Size)
        # ImGui may have just changed the geometry, and the WM may not have
        # applied that yet, so only act when it's the same as at the last check
        unchanged = haskey(last_geometry, id) && last_geometry[id] == (pos, size)

        # The backend truncates when it sets the geometry
        moved = trunc(Cint, pos.x) != x[] || trunc(Cint, pos.y) != y[]
        resized = trunc(Cint, size.x) != w[] || trunc(Cint, size.y) != h[]
        if unchanged && (moved || resized)
            @info "Adopting real viewport geometry" id xid=x11_window(handle) imgui_pos=pos imgui_size=size real_pos=(x[], y[]) real_size=(w[], h[])
        end
        if unchanged && moved
            pos = ImVec2(x[], y[])
            unsafe_store!(viewport.Pos, pos)
            unsafe_store!(viewport.PlatformRequestMove, true)
        end
        if unchanged && resized
            size = ImVec2(w[], h[])
            unsafe_store!(viewport.Size, size)
            unsafe_store!(viewport.PlatformRequestResize, true)
        end
        last_geometry[id] = (pos, size)
    end
end

# The X window ID of a GLFW window, to match log lines against X tools
function x11_window(handle::Ptr{Cvoid})
    if Sys.islinux()
        string(@ccall(GLFW.libglfw.glfwGetX11Window(handle::Ptr{Cvoid})::Culong); base=16)
    else
        ""
    end
end

# Logs undocked viewports being created and destroyed, and ImGui changing their
# geometry outside of mouse drags, to debug windows jumping around.
function log_viewport_changes(logged::Dict{ig.ImGuiID, Tuple{ImVec2, ImVec2, Cint}})
    frame = ig.GetFrameCount()
    viewports = unsafe_load(ig.GetPlatformIO().Viewports)
    for i in 2:viewports.Size
        viewport = unsafe_load(viewports.Data, i)
        if !unsafe_load(viewport.PlatformWindowCreated)
            continue
        end

        id = unsafe_load(viewport.ID)
        pos = unsafe_load(viewport.Pos)
        size = unsafe_load(viewport.Size)
        if !haskey(logged, id)
            @info "Viewport created" id xid=x11_window(unsafe_load(viewport.PlatformHandle)) pos size
        else
            old_pos, old_size, _ = logged[id]
            if (old_pos != pos || old_size != size) && !ig.IsAnyMouseDown()
                @info "Viewport geometry changed" id xid=x11_window(unsafe_load(viewport.PlatformHandle)) old_pos old_size pos size
            end
        end
        logged[id] = (pos, size, frame)
    end

    filter!(logged) do (id, (_, _, last_frame))
        if last_frame != frame
            @info "Viewport destroyed" id
        end
        last_frame == frame
    end
end

# Reports exceptions to Sentry when a DSN is configured
function setup_sentry(settings)
    sentry_settings = get(settings, "Sentry", Dict{String, Any}())
    if haskey(sentry_settings, "dsn") || haskey(ENV, "SENTRY_DSN")
        Sentry.init(get(sentry_settings, "dsn", nothing);
                    environment=get(sentry_settings, "environment", nothing),
                    release="xfa@$(pkgversion(XFA))",
                    in_app_include=[XFA, XfaContext, XfaEngine])
    end
end

# Everything outside FontAwesome's Private Use Area (E000-F8FF). Glyphs load
# lazily so ImGui keeps this pointer.
const ICON_EXCLUDE_RANGES = ig.ImWchar[0x1, 0xdfff, 0xf900, 0x10ffff, 0]

"""Start the XFA GUI."""
function main(; test_engine=nothing, fps_limit=nothing, memory_log=false)
    # Append the logs to gui.log
    mkpath(config_dir())
    log_file = Filesystem.open(joinpath(config_dir(), "gui.log"), JL_O_WRONLY | JL_O_CREAT | JL_O_APPEND, 0o644)
    Base.CoreLogging.global_logger(TeeLogger(Base.CoreLogging.ConsoleLogger(; meta_formatter=timestamped_metafmt),
                                             Base.CoreLogging.ConsoleLogger(log_file; meta_formatter=timestamped_metafmt)))

    settings = load_settings()
    setup_sentry(settings)
    gui_state = GuiState(settings)

    # Setup Dear ImGui context
    ig.set_backend(:GlfwOpenGL3)
    imgui_ctx = ig.CreateContext()
    ig.SetCurrentContext(imgui_ctx)

    # Setup Dear ImGui style
    ig.StyleColorsDark()
    style = ig.GetStyle()
    style.FrameBorderSize = 1
    style.FontScaleMain = gui_state.font_percent / 100

    # Load fonts
    font_config = ig.ImFontConfig()
    font_config.MergeMode = true
    # FontAwesome maps some non-icon codepoints (e.g. Greek) to blank glyphs, which
    # would shadow the fallback font, so only merge its icon range.
    icon_config = ig.ImFontConfig()
    icon_config.MergeMode = true
    icon_config.GlyphExcludeRanges = pointer(ICON_EXCLUDE_RANGES)
    # Merged glyphs are put on the base font's baseline, which leaves the icons
    # too high (see ocornut/imgui#4127)
    icon_config.GlyphOffset = ImVec2(0, 2)
    font_atlas = unsafe_load(ig.GetIO().Fonts)
    font_dir = joinpath(@__DIR__, "fonts")
    fonts=[
        (joinpath(font_dir, "Atkinson_Hyperlegible", "AtkinsonHyperlegible-Regular.ttf"), 20),
        (joinpath(font_dir, "Inter-Regular.otf"), 17),
        (joinpath(font_dir, "JuliaMono-Regular.ttf"), 15),
        (joinpath(font_dir, "JuliaMono-Regular.ttf"), 16),
    ]
    for (font, font_size) in fonts
        # This ends up as the last font, which must be monospaced for the context editor
        gui_state.mono_font = ig.AddFontFromFileTTF(font_atlas, font, font_size)
        ig.AddFontFromFileTTF(font_atlas, joinpath(font_dir, "fa-regular-400.otf"), 20, icon_config)
        ig.AddFontFromFileTTF(font_atlas, joinpath(font_dir, "fa-solid-900.otf"), 20, icon_config)
        # Fallback for glyphs missing from the base font (e.g. Greek/math symbols in names)
        ig.AddFontFromFileTTF(font_atlas, joinpath(font_dir, "JuliaMono-Regular.ttf"), font_size, font_config)
    end
    # Regular, bold, italic and bold italic faces for the assistant's terminal
    gui_state.terminal_fonts = [gui_state.mono_font;
                                [ig.AddFontFromFileTTF(font_atlas, joinpath(font_dir, file), 16)
                                 for file in ("JuliaMono-Bold.ttf", "JuliaMono-RegularItalic.ttf",
                                              "JuliaMono-BoldItalic.ttf")]]

    # Setup ImPlot context
    implot_ctx = ImPlot.CreateContext()
    ImPlot.GetStyle().Use24HourClock = true
    ImPlot.GetStyle().UseISO8601 = true

    # Enable docking and viewports by default
    io = ig.GetIO()
    io.ConfigFlags = unsafe_load(io.ConfigFlags) | ig.ImGuiConfigFlags_DockingEnable
    io.ConfigFlags = unsafe_load(io.ConfigFlags) | ig.ImGuiConfigFlags_ViewportsEnable

    # Disable built-in INI file — we manage layout persistence ourselves
    io.IniFilename = C_NULL
    layout_cb = @cfunction(load_pending_layout, Cvoid, (Ptr{Cvoid}, Ptr{ig.lib.ImGuiContextHook}))
    layout_hook = ig.lib.ImGuiContextHook(0, ig.lib.ImGuiContextHookType_NewFramePre, 0, layout_cb,
                                          pointer_from_objref(gui_state))
    ig.AddContextHook(imgui_ctx, Ref(layout_hook))

    on_exit = () -> begin
        client = gui_state.client

        # Save layout and node positions before tearing down
        if !isempty(client.plots) || !isempty(client.context.context_state)
            save_settings(client)
        end

        # Disconnect from engine if connected
        if client.status == RemoteStatus_Connected && !isnothing(client.websocket)
            if !WebSockets.isclosed(client.websocket)
                try
                    send(client.websocket, Shutdown())
                    timedwait(() -> WebSockets.isclosed(client.websocket), 5)
                catch
                end
            end
        end

        # Clean up GPU heatmap resources before destroying contexts
        for plot in client.plots
            for layer in plot.view.layers
                if !isnothing(layer.image)
                    close(layer.image)
                end
            end
        end
        destroy_heatmap_context!()

        ImPlot.DestroyContext(implot_ctx)
        if gui_state.ne_editor != C_NULL
            ne.DestroyEditor(gui_state.ne_editor)
        end
        empty!(safe_input_text_cache)
        close(gui_state)
    end

    last_memory_log = Ref(0.0)
    last_malloc_trim = Ref(time())
    t =ig.render(imgui_ctx; on_exit, window_title="XFA", wait=false, spawn=true, engine=test_engine, fps_limit) do
        # Bake GL-backed resources on the first frame, once a GL context exists.
        if isnothing(gui_state.window_shadow)
            gui_state.window_shadow = build_window_shadow()
        end

        # The GLFW backend rebuilds the monitor list in every NewFrame(), so
        # this has to be reapplied every frame.
        fix_monitor_work_areas()
        log_viewport_changes(gui_state.logged_viewports)
        sync_viewport_geometry(gui_state.viewport_geometry)

        if !isnothing(gui_state.render_error)
            # Occasionally an exception will occur in the middle of a disabled
            # section, which helpfully also disables the continue button
            # below. So here we check if we're currently disabled and end it if
            # so.
            if IsItemDisabled()
                ig.igEndDisabled()
            end

            message = gui_state.render_error
            @with state => gui_state draw_revise()
            ig.SameLine()
            if ig.Button("Continue")
                gui_state.render_error = nothing
            end
            ig.Text("Render loop crashed, continue when ready:")
            BoxedText("##render-error", message)
            return
        end

        try
            @lock gui_state begin
                if memory_log && time() - last_memory_log[] >= 60
                    trim = time() - last_malloc_trim[] >= 30 * 60
                    log_memory_stats(gui_state.client, trim)
                    last_memory_log[] = time()
                    if trim
                        last_malloc_trim[] = time()
                    end
                end
                @with state => gui_state @invokelatest draw_gui()
            end
        catch ex
            bt = catch_backtrace()
            @error "Error while rendering:" exception=(ex, bt)
            gui_state.render_error = sprint(showerror, ex, bt)
        end
    end

    return t, gui_state
end
