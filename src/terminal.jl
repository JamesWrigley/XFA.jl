# A terminal widget for ImGui: a program's output is fed to a GhosttyVT.Terminal
# and the screen is drawn with ImDrawList from libghostty-vt's render state.
# The program is reached through any IO plus a resize callback, e.g. a local
# `Pty` or a LibSSH `SshProcess` with a PTY.
#
# Self-contained (only GhosttyVT and CImGui) so it can move to another package.
# Linux only for now (openpty, `setsid -c`, font paths).
#
# Mouse: drag to select (double click for words, triple for lines), shift+drag
# when the program uses the mouse itself. Ctrl+Shift+C/V copy and paste, and
# right click opens a menu with both.
module TerminalWidget

using GhosttyVT: Terminal, Style, RGB, title, encode, encode_focus, encode_paste, encode_mouse, mouse_tracking,
                 select!, selected_text, on_write_pty!, on_render_hold!, on_clipboard_write!
using GhosttyVT: LibGhosttyVT as L
using CImGui: CImGui as ig
using CImGui.lib: ImVec2

const FONT_SIZE = 16f0
const FONT_DIR = "/usr/share/fonts/adwaita-mono-fonts"
const FONT_FACES = ("AdwaitaMono-Regular.ttf", "AdwaitaMono-Bold.ttf", "AdwaitaMono-Italic.ttf",
                    "AdwaitaMono-BoldItalic.ttf")
# Merged into each face for the characters it lacks.
const FALLBACK_FONTS = ["/usr/share/fonts/dejavu-sans-mono-fonts/DejaVuSansMono.ttf",
                        "/usr/share/fonts/google-noto/NotoSansSymbols2-Regular.ttf",
                        "/usr/share/fonts/google-noto-sans-cjk-vf-fonts/NotoSansCJK-VF.ttc"]
# How long to keep showing the last frame when a program never ends a synchronized update.
const RENDER_HOLD_TIMEOUT = 1.0
const SELECTION_COLOR = 0x70c87850
# The ANSI colors of VS Code's dark terminal theme, on the background of ImGui's dark style.
const PALETTE = [RGB(0x00, 0x00, 0x00), RGB(0xcd, 0x31, 0x31), RGB(0x0d, 0xbc, 0x79), RGB(0xe5, 0xe5, 0x10),
                 RGB(0x24, 0x72, 0xc8), RGB(0xbc, 0x3f, 0xbc), RGB(0x11, 0xa8, 0xcd), RGB(0xe5, 0xe5, 0xe5),
                 RGB(0x66, 0x66, 0x66), RGB(0xf1, 0x4c, 0x4c), RGB(0x23, 0xd1, 0x8b), RGB(0xf5, 0xf5, 0x43),
                 RGB(0x3b, 0x8e, 0xea), RGB(0xd6, 0x70, 0xd6), RGB(0x29, 0xb8, 0xdb), RGB(0xff, 0xff, 0xff)]
const FOREGROUND = RGB(0xcc, 0xcc, 0xcc)
const BACKGROUND = RGB(0x0f, 0x0f, 0x0f)

#######
# PTY #
#######

struct Winsize
    row::UInt16
    col::UInt16
    xpixel::UInt16
    ypixel::UInt16
end

mutable struct Pty
    tty::Base.TTY
    master::Cint
    process::Base.Process
end

function Pty(cmd::Cmd, cols, rows)
    master, slave = Ref{Cint}(), Ref{Cint}()
    ret = @ccall openpty(master::Ptr{Cint}, slave::Ptr{Cint}, C_NULL::Ptr{Cvoid}, C_NULL::Ptr{Cvoid},
                         Ref(Winsize(rows, cols, 0, 0))::Ref{Winsize})::Cint
    Base.systemerror(:openpty, ret != 0)
    # FD_CLOEXEC, otherwise the program inherits the master and closing ours
    # doesn't hang it up.
    @ccall fcntl(master[]::Cint, 2::Cint; 1::Cint)::Cint
    fd = RawFD(slave[])
    # `setsid -c` gives the program a new session with the PTY as its controlling terminal.
    env = merge(filter(p -> p.first != "TMUX", ENV), Dict("TERM" => "xterm-256color", "COLORTERM" => "truecolor"))
    process = run(pipeline(setenv(`setsid -c $cmd`, env); stdin=fd, stdout=fd, stderr=fd); wait=false)
    @ccall close(slave[]::Cint)::Cint
    return Pty(Base.TTY(RawFD(master[])), master[], process)
end

function resize_pty(pty::Pty, cols, rows)
    # TIOCSWINSZ, the program gets a SIGWINCH.
    @ccall ioctl(pty.master::Cint, 0x5414::Culong; Ref(Winsize(rows, cols, 0, 0))::Ref{Winsize})::Cint
end

#########
# State #
#########

struct BgSpan
    col::Int
    ncells::Int
    color::UInt32
end

# Text drawn from one position: a single glyph, or several ASCII glyphs that
# share a style when the font's advance is exactly the cell width.
struct TextRun
    col::Int
    ncells::Int
    color::UInt32
    text::Vector{UInt8}
    face::Int
    underline::Bool
    strikethrough::Bool
    scale::Float32
    xoff::Float32
end

# Box-drawing and block characters, drawn as shapes so that lines join up.
struct BoxGlyph
    col::Int
    codepoint::UInt32
    color::UInt32
end

# What to draw for one row, rebuilt only when libghostty marks the row dirty.
struct RowCache
    bgs::Vector{BgSpan}
    runs::Vector{TextRun}
    boxes::Vector{BoxGlyph}
end
RowCache() = RowCache(BgSpan[], TextRun[], BoxGlyph[])

mutable struct TermView
    term::Terminal
    # Taken by the reader while it writes to `term` and by each frame's drawing
    lock::ReentrantLock
    io::IO
    resize::Function
    reader::Union{Task, Nothing}
    @atomic exited::Bool
    state::L.GhosttyRenderState
    rows::L.GhosttyRenderStateRowIterator
    cells::L.GhosttyRenderStateRowCells
    utf8::Vector{UInt8}
    fonts::Vector{Ptr{ig.ImFont}}
    cache::Vector{RowCache}
    cache_key::Any
    held::Bool
    held_since::Float64
    clipboard::Union{String, Nothing}
    focused::Bool
    selecting::Bool
    pressed::Vector{Bool}
end

# `io` is the program's terminal, already sized to `cols` x `rows`, and
# `resize(cols, rows)` resizes it.
function TermView(io::IO, resize::Function, fonts; cols=100, rows=30)
    term = Terminal(cols, rows; scrollback_lines=10_000, scrollback_bytes=50_000_000, palette=PALETTE,
                    foreground=FOREGROUND, background=BACKGROUND)
    state, rowit, cells = Ref{L.GhosttyRenderState}(C_NULL), Ref{L.GhosttyRenderStateRowIterator}(C_NULL),
                          Ref{L.GhosttyRenderStateRowCells}(C_NULL)
    L.ghostty_render_state_new(C_NULL, state)
    L.ghostty_render_state_row_iterator_new(C_NULL, rowit)
    L.ghostty_render_state_row_cells_new(C_NULL, cells)
    v = TermView(term, ReentrantLock(), io, resize, nothing, false, state[], rowit[], cells[], zeros(UInt8, 64), fonts,
                 RowCache[], nothing, false, 0.0, nothing, false, false, [false, false, false])
    # The callbacks run inside write(term, ...), under the reader's lock.
    # Replies to queries (cursor position, device attributes) go back to the program.
    on_write_pty!(reply -> send_pty(v, reply), term)
    on_render_hold!(term) do held
        v.held = held
        v.held_since = time()
    end
    # OSC 52 copies, e.g. pi's. The clipboard is only set from the GUI thread, in draw_terminal.
    on_clipboard_write!(term) do text, location
        if location == :standard
            v.clipboard = text
        end
    end
    v.reader = errormonitor(Threads.@spawn try
        while !eof(io)
            data = readavailable(io)
            @lock v.lock write(term, data)
        end
    catch err
        # Reading a PTY master fails with EIO once the program has exited.
        if !(err isa Base.IOError)
            rethrow()
        end
    finally
        @atomic v.exited = true
    end)
    return v
end

# Closing the view closes the master, which hangs up the program.
TermView(pty::Pty, fonts; kwargs...) = TermView(pty.tty, (cols, rows) -> resize_pty(pty, cols, rows), fonts; kwargs...)

# Closes the program's IO, which hangs it up, and frees the view.
function Base.close(v::TermView)
    close(v.io)
    wait(v.reader)
    L.ghostty_render_state_row_cells_free(v.cells)
    L.ghostty_render_state_row_iterator_free(v.rows)
    L.ghostty_render_state_free(v.state)
    close(v.term)
end

# Send bytes to the program, unless it has gone.
function send_pty(v::TermView, bytes)
    if !isempty(bytes) && !(@atomic v.exited) && isopen(v.io)
        write(v.io, bytes)
    end
end

imcolor(c::L.GhosttyColorRgb, alpha=0xff) = UInt32(c.r) | UInt32(c.g) << 8 | UInt32(c.b) << 16 | UInt32(alpha) << 24
dim(c::L.GhosttyColorRgb) = L.GhosttyColorRgb(c.r * 2 ÷ 3, c.g * 2 ÷ 3, c.b * 2 ÷ 3)

function cell_get(cells, key, ::Type{T}) where {T}
    out = Ref{T}()
    ok = L.ghostty_render_state_row_cells_get(cells, key, out) == L.GHOSTTY_SUCCESS
    return ok ? out[] : nothing
end

function scroll_viewport(t::Terminal, tag, delta=0)
    sv = Ref(L.GhosttyTerminalScrollViewport(ntuple(_ -> 0x00, 24)))
    GC.@preserve sv begin
        p = Base.unsafe_convert(Ptr{L.GhosttyTerminalScrollViewport}, sv)
        p.tag = tag
        p.value.delta = delta
    end
    L.ghostty_terminal_scroll_viewport(t.ptr, sv[])
end

is_box(cp) = 0x2500 <= cp <= 0x259f

##############
# Row builds #
##############

function build_row!(v::TermView, rc::RowCache, baked, cw, default_fg, default_bg)
    empty!(rc.bgs)
    empty!(rc.runs)
    empty!(rc.boxes)
    cells = v.cells
    # ImGui snaps only the start of each AddText to the pixel grid, so glyphs
    # can share one call only if the font advances by exactly one cell.
    merge_text = ig.GetCharAdvance(baked[1], UInt32('M')) == cw
    col = 0
    while L.ghostty_render_state_row_cells_next(cells)
        glen = something(cell_get(cells, L.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_LEN, UInt32), 0)
        styled = something(cell_get(cells, L.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_HAS_STYLING, Bool), false)
        bg = cell_get(cells, L.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR, L.GhosttyColorRgb)
        if glen == 0 && !styled && isnothing(bg)
            col += 1
            continue
        end
        fg = something(cell_get(cells, L.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR, L.GhosttyColorRgb), default_fg)
        style = styled ? Style(cell_get(cells, L.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE, L.GhosttyStyle)) : Style()
        if style.inverse
            fg, bg = something(bg, default_bg), fg
        end
        if style.faint
            fg = dim(fg)
        end

        if !isnothing(bg)
            bgcol = imcolor(bg)
            last = isempty(rc.bgs) ? nothing : rc.bgs[end]
            if !isnothing(last) && last.col + last.ncells == col && last.color == bgcol
                rc.bgs[end] = BgSpan(last.col, last.ncells + 1, bgcol)
            else
                push!(rc.bgs, BgSpan(col, 1, bgcol))
            end
        end

        if glen > 0 && !style.invisible
            buf = v.utf8
            gb = Ref(L.GhosttyBuffer(pointer(buf), length(buf), 0))
            GC.@preserve buf L.ghostty_render_state_row_cells_get(cells, L.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8, gb)
            n = Int(gb[].len)
            underline = style.underline != :none
            fgcol = imcolor(fg)
            cp = n <= length(buf) ? UInt32(first(String(buf[1:n]))) : UInt32(0xfffd)
            face = 1 + style.bold + 2 * style.italic
            if is_box(cp)
                push!(rc.boxes, BoxGlyph(col, cp, fgcol))
            elseif cp == 0x20 && !underline && !style.strikethrough
                # A written space draws nothing.
            elseif merge_text && 0x21 <= cp <= 0x7e && !isempty(rc.runs) && rc.runs[end].col + rc.runs[end].ncells == col &&
                   rc.runs[end].text[1] < 0x80 && rc.runs[end].color == fgcol && rc.runs[end].face == face &&
                   rc.runs[end].underline == underline && rc.runs[end].strikethrough == style.strikethrough
                r = rc.runs[end]
                push!(r.text, UInt8(cp))
                rc.runs[end] = TextRun(r.col, r.ncells + 1, r.color, r.text, r.face, r.underline, r.strikethrough, 1, r.xoff)
            else
                width = 1
                if cp >= 0x80
                    raw = cell_get(cells, L.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW, L.GhosttyCell)
                    wide = Ref{L.GhosttyCellWide}()
                    L.ghostty_cell_get(raw, L.GHOSTTY_CELL_DATA_WIDE, wide)
                    width = wide[] == L.GHOSTTY_CELL_WIDE_WIDE ? 2 : 1
                end
                # Fit glyphs that the font draws wider than their cells, and centre the rest.
                adv = ig.GetCharAdvance(baked[face], cp)
                target = width * cw
                scale = adv > target ? Float32(target / adv) : 1f0
                xoff = Float32((target - adv * scale) / 2)
                push!(rc.runs, TextRun(col, width, fgcol, buf[1:min(n, length(buf))], face, underline,
                                       style.strikethrough, scale, cp < 0x80 ? 0f0 : xoff))
            end
        end
        col += 1
    end
end

##########
# Render #
##########

function draw_terminal(v::TermView)
    # One block for the whole frame: the reader may write to the terminal at any time.
    @lock v.lock begin
        t = v.term
        if !isnothing(v.clipboard)
            ig.SetClipboardText(v.clipboard)
            v.clipboard = nothing
        end
        ig.PushFont(v.fonts[1], FONT_SIZE)
        baked = [ig.GetFontBaked(f, FONT_SIZE) for f in v.fonts]
        # Whole pixels, so that every cell edge falls on the pixel grid.
        cw = max(1f0, round(ig.GetCharAdvance(baked[1], UInt32('M'))))
        ch = round(ig.GetTextLineHeight())
        avail = ig.GetContentRegionAvail()
        cols, rows = max(10, floor(Int, avail.x / cw)), max(3, floor(Int, avail.y / ch))
        if (rows, cols) != size(t)
            resize!(t, cols, rows)
            if !(@atomic v.exited)
                v.resize(cols, rows)
            end
        end

        origin = ig.GetCursorScreenPos()
        x0, y0 = origin.x, origin.y
        ig.InvisibleButton("##terminal", ImVec2(cols * cw, rows * ch),
                           ig.ImGuiButtonFlags_MouseButtonLeft | ig.ImGuiButtonFlags_MouseButtonRight |
                           ig.ImGuiButtonFlags_MouseButtonMiddle)
        focused = ig.IsWindowFocused()
        if focused != v.focused
            send_pty(v, encode_focus(t, focused))
            v.focused = focused
        end
        if focused
            handle_keys(v)
        end
        handle_mouse(v, x0, y0, cw, ch)

        # During a synchronized update keep drawing the last complete frame.
        if !v.held || time() - v.held_since > RENDER_HOLD_TIMEOUT
            L.ghostty_render_state_update(v.state, t.ptr)
        end
        colors = Ref(L.GhosttyRenderStateColors(sizeof(L.GhosttyRenderStateColors), L.GhosttyColorRgb(0, 0, 0),
                                                L.GhosttyColorRgb(0, 0, 0), L.GhosttyColorRgb(0, 0, 0), false,
                                                ntuple(_ -> L.GhosttyColorRgb(0, 0, 0), 256)))
        L.ghostty_render_state_get(v.state, L.GHOSTTY_RENDER_STATE_DATA_COLORS, colors)
        default_bg, default_fg = colors[].background, colors[].foreground
        dirty = Ref{L.GhosttyRenderStateDirty}()
        L.ghostty_render_state_get(v.state, L.GHOSTTY_RENDER_STATE_DATA_DIRTY, dirty)
        key = (cw, ch, default_fg, default_bg)
        rebuild_all = dirty[] == L.GHOSTTY_RENDER_STATE_DIRTY_FULL || key != v.cache_key
        v.cache_key = key

        dl = ig.GetWindowDrawList()
        ig.AddRectFilled(dl, origin, ImVec2(x0 + cols * cw, y0 + rows * ch), imcolor(default_bg))

        rowit = Ref(v.rows)
        L.ghostty_render_state_get(v.state, L.GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, rowit)
        cellsref = Ref(v.cells)
        nrow = 0
        while L.ghostty_render_state_row_iterator_next(v.rows)
            nrow += 1
            if nrow > length(v.cache)
                push!(v.cache, RowCache())
                row_dirty = true
            else
                rd = Ref(false)
                L.ghostty_render_state_row_get(v.rows, L.GHOSTTY_RENDER_STATE_ROW_DATA_DIRTY, rd)
                row_dirty = rd[]
            end
            rc = v.cache[nrow]
            if row_dirty || rebuild_all
                L.ghostty_render_state_row_get(v.rows, L.GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, cellsref)
                build_row!(v, rc, baked, cw, default_fg, default_bg)
                L.ghostty_render_state_row_set(v.rows, L.GHOSTTY_RENDER_STATE_ROW_OPT_DIRTY, Ref(false))
            end
            y = y0 + (nrow - 1) * ch
            draw_row(v, dl, rc, x0, y, cw, ch)
            sel = Ref(L.GhosttyRenderStateRowSelection(sizeof(L.GhosttyRenderStateRowSelection), 0, 0))
            if L.ghostty_render_state_row_get(v.rows, L.GHOSTTY_RENDER_STATE_ROW_DATA_SELECTION, sel) == L.GHOSTTY_SUCCESS
                ig.AddRectFilled(dl, ImVec2(x0 + sel[].start_x * cw, y), ImVec2(x0 + (sel[].end_x + 1) * cw, y + ch),
                                 SELECTION_COLOR)
            end
        end
        resize!(v.cache, nrow)
        L.ghostty_render_state_set(v.state, L.GHOSTTY_RENDER_STATE_OPT_DIRTY, Ref(L.GHOSTTY_RENDER_STATE_DIRTY_FALSE))

        draw_cursor(v, dl, x0, y0, cw, ch, colors[])
        ig.PopFont()
    end
end

function draw_row(v::TermView, dl, rc::RowCache, x0, y, cw, ch)
    for s in rc.bgs
        ig.AddRectFilled(dl, ImVec2(x0 + s.col * cw, y), ImVec2(x0 + (s.col + s.ncells) * cw, y + ch), s.color)
    end
    for r in rc.runs
        x = x0 + r.col * cw
        size = FONT_SIZE * r.scale
        text = r.text
        GC.@preserve text begin
            p = Ptr{Cchar}(pointer(text))
            ig.AddText(dl, v.fonts[r.face], size, ImVec2(x + r.xoff, y + (FONT_SIZE - size) / 2), r.color, p,
                       p + length(text))
        end
        if r.underline
            ig.AddLine(dl, ImVec2(x, y + ch - 1.5f0), ImVec2(x + r.ncells * cw, y + ch - 1.5f0), r.color)
        end
        if r.strikethrough
            ig.AddLine(dl, ImVec2(x, y + ch / 2), ImVec2(x + r.ncells * cw, y + ch / 2), r.color)
        end
    end
    for b in rc.boxes
        draw_box(dl, b.codepoint, x0 + b.col * cw, y, cw, ch, b.color)
    end
end

function draw_cursor(v::TermView, dl, x0, y0, cw, ch, colors)
    cur = Ref(L.GhosttyRenderStateCursor(sizeof(L.GhosttyRenderStateCursor), false, 0, 0, false, false, false, false,
                                         L.GHOSTTY_CURSOR_STYLE_BLOCK))
    L.ghostty_render_state_get(v.state, L.GHOSTTY_RENDER_STATE_DATA_CURSOR, cur)
    c = cur[]
    blink_off = c.blinking && v.focused && mod(time(), 1.2) > 0.6
    if !c.visible || !c.viewport_has_value || blink_off
        return
    end
    p0 = ImVec2(x0 + c.viewport_x * cw, y0 + c.viewport_y * ch)
    p1 = ImVec2(p0.x + (c.wide_tail ? 2 : 1) * cw, p0.y + ch)
    col = imcolor(colors.cursor_has_value ? colors.cursor : colors.foreground)
    if !v.focused || c.visual_style == L.GHOSTTY_CURSOR_STYLE_BLOCK_HOLLOW
        ig.AddRect(dl, p0, p1, col)
    elseif c.visual_style == L.GHOSTTY_CURSOR_STYLE_BAR
        ig.AddRectFilled(dl, p0, ImVec2(p0.x + 2, p1.y), col)
    elseif c.visual_style == L.GHOSTTY_CURSOR_STYLE_UNDERLINE
        ig.AddRectFilled(dl, ImVec2(p0.x, p1.y - 2), p1, col)
    else
        ig.AddRectFilled(dl, p0, p1, col)
        # Redraw the character under the block in the background colour.
        row = c.viewport_y + 1
        if row <= length(v.cache)
            for r in v.cache[row].runs
                if r.col <= c.viewport_x < r.col + r.ncells
                    # Merged runs are ASCII, one byte per cell.
                    text = r.ncells == 1 ? r.text : r.text[c.viewport_x - r.col + 1:c.viewport_x - r.col + 1]
                    GC.@preserve text begin
                        p = Ptr{Cchar}(pointer(text))
                        ig.AddText(dl, v.fonts[r.face], FONT_SIZE * r.scale, ImVec2(p0.x + r.xoff, p0.y),
                                   imcolor(colors.background), p, p + length(text))
                    end
                end
            end
        end
    end
end

###############
# Box drawing #
###############

# Arms (up, right, down, left) of U+2500-U+257F: 0 none, 1 light, 2 heavy, 3 double.
# Dashed lines are drawn solid.
const BOX_ARMS = Dict{UInt32, NTuple{4, Int}}()
let table = [
        (0,1,0,1), (0,2,0,2), (1,0,1,0), (2,0,2,0), (0,1,0,1), (0,2,0,2), (1,0,1,0), (2,0,2,0),  # 2500
        (0,1,0,1), (0,2,0,2), (1,0,1,0), (2,0,2,0), (0,1,1,0), (0,2,1,0), (0,1,2,0), (0,2,2,0),  # 2508
        (0,0,1,1), (0,0,1,2), (0,0,2,1), (0,0,2,2), (1,1,0,0), (1,2,0,0), (2,1,0,0), (2,2,0,0),  # 2510
        (1,0,0,1), (1,0,0,2), (2,0,0,1), (2,0,0,2), (1,1,1,0), (1,2,1,0), (2,1,1,0), (1,1,2,0),  # 2518
        (2,1,2,0), (2,2,1,0), (1,2,2,0), (2,2,2,0), (1,0,1,1), (1,0,1,2), (2,0,1,1), (1,0,2,1),  # 2520
        (2,0,2,1), (2,0,1,2), (1,0,2,2), (2,0,2,2), (0,1,1,1), (0,1,1,2), (0,2,1,1), (0,2,1,2),  # 2528
        (0,1,2,1), (0,1,2,2), (0,2,2,1), (0,2,2,2), (1,1,0,1), (1,1,0,2), (1,2,0,1), (1,2,0,2),  # 2530
        (2,1,0,1), (2,1,0,2), (2,2,0,1), (2,2,0,2), (1,1,1,1), (1,1,1,2), (1,2,1,1), (1,2,1,2),  # 2538
        (2,1,1,1), (1,1,2,1), (2,1,2,1), (2,1,1,2), (2,2,1,1), (1,1,2,2), (1,2,2,1), (2,2,1,2),  # 2540
        (1,2,2,2), (2,1,2,2), (2,2,2,1), (2,2,2,2), (0,1,0,1), (0,2,0,2), (1,0,1,0), (2,0,2,0),  # 2548
        (0,3,0,3), (3,0,3,0), (0,3,1,0), (0,1,3,0), (0,3,3,0), (0,0,1,3), (0,0,3,1), (0,0,3,3),  # 2550
        (1,3,0,0), (3,1,0,0), (3,3,0,0), (1,0,0,3), (3,0,0,1), (3,0,0,3), (1,3,1,0), (3,1,3,0),  # 2558
        (3,3,3,0), (1,0,1,3), (3,0,3,1), (3,0,3,3), (0,3,1,3), (0,1,3,1), (0,3,3,3), (1,3,0,3),  # 2560
        (3,1,0,1), (3,3,0,3), (1,3,1,3), (3,1,3,1), (3,3,3,3)]                                  # 2568
    for (i, arms) in enumerate(table)
        BOX_ARMS[0x24ff + i] = arms
    end
    halves = [(0,0,0,1), (1,0,0,0), (0,1,0,0), (0,0,1,0), (0,0,0,2), (2,0,0,0), (0,2,0,0), (0,0,2,0),
              (0,2,0,1), (1,0,2,0), (0,1,0,2), (2,0,1,0)]
    for (i, arms) in enumerate(halves)
        BOX_ARMS[0x2573 + i] = arms
    end
end

# Rounded corners U+256D-U+2570 as (right, down) directions of their two arms.
const ARCS = Dict(0x256d => (1, 1), 0x256e => (-1, 1), 0x256f => (-1, -1), 0x2570 => (1, -1))
const QUADRANTS = Dict(0x2596 => 0b0100, 0x2597 => 0b1000, 0x2598 => 0b0001, 0x2599 => 0b1101, 0x259a => 0b1001,
                       0x259b => 0b0111, 0x259c => 0b1011, 0x259d => 0b0010, 0x259e => 0b0110, 0x259f => 0b1110)

function draw_box(dl, cp, x, y, w, h, col)
    light = max(1f0, round(h / 16))
    rect(fx0, fy0, fx1, fy1, c=col) = ig.AddRectFilled(dl, ImVec2(round(x + fx0 * w), round(y + fy0 * h)),
                                                       ImVec2(round(x + fx1 * w), round(y + fy1 * h)), c)
    cx, cy = floor(x + w / 2), floor(y + h / 2)
    if haskey(BOX_ARMS, cp)
        up, right, down, left = BOX_ARMS[cp]
        # Each arm runs from the cell edge to past the centre, so arms meet without gaps.
        reach = maximum((up, right, down, left)) >= 2 ? light : light / 2
        for (weight, horizontal, sign) in ((up, false, -1), (right, true, 1), (down, false, 1), (left, true, -1))
            if weight == 0
                continue
            end
            t = weight == 2 ? 2light : light
            offsets = weight == 3 ? (-light, light) : (0f0,)
            for o in offsets
                if horizontal
                    xa, xb = sign > 0 ? (cx - reach, x + w) : (x, cx + reach + light)
                    ig.AddRectFilled(dl, ImVec2(xa, cy + o - floor(t / 2)), ImVec2(xb, cy + o - floor(t / 2) + t), col)
                else
                    ya, yb = sign > 0 ? (cy - reach, y + h) : (y, cy + reach + light)
                    ig.AddRectFilled(dl, ImVec2(cx + o - floor(t / 2), ya), ImVec2(cx + o - floor(t / 2) + t, yb), col)
                end
            end
        end
    elseif haskey(ARCS, cp)
        dx, dy = ARCS[cp]
        r = min(w, h) / 2
        # Quarter circle around the corner the two arms bend towards, then straight to the edges.
        ccx, ccy = cx + light / 2 + dx * r, cy + light / 2 + dy * r
        a0 = atan(-dy, 0)
        a1 = atan(0, -dx)
        ig.PathArcTo(dl, ImVec2(ccx, ccy), r, a0, a0 + mod(a1 - a0 + pi, 2pi) - pi, 8)
        ig.PathStroke(dl, col, light)
        ig.AddLine(dl, ImVec2(ccx, cy + light / 2), ImVec2(dx > 0 ? x + w : x, cy + light / 2), col, light)
        ig.AddLine(dl, ImVec2(cx + light / 2, ccy), ImVec2(cx + light / 2, dy > 0 ? y + h : y), col, light)
    elseif 0x2571 <= cp <= 0x2573
        if cp != 0x2572
            ig.AddLine(dl, ImVec2(x, y + h), ImVec2(x + w, y), col, light)
        end
        if cp != 0x2571
            ig.AddLine(dl, ImVec2(x, y), ImVec2(x + w, y + h), col, light)
        end
    elseif cp == 0x2580
        rect(0, 0, 1, 0.5)
    elseif 0x2581 <= cp <= 0x2588
        rect(0, 1 - (cp - 0x2580) / 8, 1, 1)
    elseif 0x2589 <= cp <= 0x258f
        rect(0, 0, (0x2590 - cp) / 8, 1)
    elseif cp == 0x2590
        rect(0.5, 0, 1, 1)
    elseif 0x2591 <= cp <= 0x2593
        alpha = round(UInt32, (col >> 24) * (cp - 0x2590) / 4)
        rect(0, 0, 1, 1, (col & 0x00ffffff) | alpha << 24)
    elseif cp == 0x2594
        rect(0, 0, 1, 1 / 8)
    elseif cp == 0x2595
        rect(7 / 8, 0, 1, 1)
    elseif haskey(QUADRANTS, cp)
        q = QUADRANTS[cp]
        for (bit, (fx, fy)) in enumerate(((0, 0), (0.5, 0), (0, 0.5), (0.5, 0.5)))
            if q & (1 << (bit - 1)) != 0
                rect(fx, fy, fx + 0.5, fy + 0.5)
            end
        end
    end
end

#########
# Input #
#########

const SPECIAL_KEYS = Dict(
    ig.ImGuiKey_Enter => :enter, ig.ImGuiKey_KeypadEnter => :enter, ig.ImGuiKey_Backspace => :backspace,
    ig.ImGuiKey_Tab => :tab, ig.ImGuiKey_Escape => :escape, ig.ImGuiKey_UpArrow => :up,
    ig.ImGuiKey_DownArrow => :down, ig.ImGuiKey_LeftArrow => :left, ig.ImGuiKey_RightArrow => :right,
    ig.ImGuiKey_Home => :home, ig.ImGuiKey_End => :end, ig.ImGuiKey_PageUp => :page_up,
    ig.ImGuiKey_PageDown => :page_down, ig.ImGuiKey_Delete => :delete, ig.ImGuiKey_Insert => :insert,
    (getfield(ig, Symbol(:ImGuiKey_F, i)) => Symbol(:f, i) for i in 1:12)...)

# Keys that type a character: sent from the key only in a chord with Ctrl or
# Alt, otherwise their text comes from the character queue.
const PRINTABLE_KEYS = Dict(
    (ig.ImGuiKey(Int(ig.ImGuiKey_A) + i) => Char('a' + i) for i in 0:25)...,
    (ig.ImGuiKey(Int(ig.ImGuiKey_0) + i) => Char('0' + i) for i in 0:9)...,
    ig.ImGuiKey_Space => ' ', ig.ImGuiKey_Apostrophe => '\'', ig.ImGuiKey_Comma => ',', ig.ImGuiKey_Minus => '-',
    ig.ImGuiKey_Period => '.', ig.ImGuiKey_Slash => '/', ig.ImGuiKey_Semicolon => ';', ig.ImGuiKey_Equal => '=',
    ig.ImGuiKey_LeftBracket => '[', ig.ImGuiKey_Backslash => '\\', ig.ImGuiKey_RightBracket => ']',
    ig.ImGuiKey_GraveAccent => '`')

function paste(v::TermView)
    ptr = ig.GetClipboardText()
    if ptr != C_NULL
        send_pty(v, encode_paste(v.term, unsafe_string(ptr)))
    end
end

function copy_selection(v::TermView)
    text = selected_text(v.term)
    if !isempty(text)
        ig.SetClipboardText(text)
    end
end

function handle_keys(v::TermView)
    t = v.term
    io = ig.GetIO()
    ctrl, shift = unsafe_load(io.KeyCtrl), unsafe_load(io.KeyShift)
    # Right Alt is AltGr on many layouts, which types characters rather than chords.
    alt = ig.IsKeyDown(ig.ImGuiKey_LeftAlt)
    q = io.InputQueueCharacters
    if unsafe_load(io.KeySuper)
        unsafe_store!(Ptr{Cint}(q), 0)  # ImVector Size, its first field
        return
    end
    mods = Symbol[]
    for (on, mod) in ((ctrl, :ctrl), (shift, :shift), (alt, :alt))
        if on
            push!(mods, mod)
        end
    end
    out = IOBuffer()

    if ctrl && shift && ig.IsKeyPressed(ig.ImGuiKey_C)
        copy_selection(v)
    elseif ctrl && shift && ig.IsKeyPressed(ig.ImGuiKey_V)
        paste(v)
    elseif ctrl || alt
        for (key, c) in PRINTABLE_KEYS
            if ig.IsKeyPressed(key)
                write(out, encode(t, c; mods))
            end
        end
    end
    # AltGr types nothing with these keys, so either Alt key is Alt here.
    special_mods = copy(mods)
    if unsafe_load(io.KeyAlt) && !alt
        push!(special_mods, :alt)
    end
    for (key, name) in SPECIAL_KEYS
        if ig.IsKeyPressed(key)
            write(out, encode(t, name; mods = special_mods))
        end
    end
    # Text with dead keys, AltGr and IME already applied. It still goes through
    # the encoder, which reports it as a key event in kitty keyboard mode.
    queue = unsafe_load(q)
    if !ctrl && !alt
        textmods = filter(!=(:shift), mods)
        consumed = shift ? (:shift,) : ()
        for i in 1:queue.Size
            c = Char(unsafe_load(queue.Data, i))
            if !iscntrl(c)
                write(out, encode(t, c; mods = textmods, consumed))
            end
        end
    end
    # Taken, so other widgets don't see it as well.
    unsafe_store!(Ptr{Cint}(q), 0)  # ImVector Size, its first field

    if out.size > 0
        # Typing scrolls back to the live screen.
        scroll_viewport(t, L.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM)
        send_pty(v, take!(out))
    end
end

function handle_mouse(v::TermView, x0, y0, cw, ch)
    t = v.term
    rows, cols = size(t)
    io = ig.GetIO()
    # The position is -FLT_MAX while the pointer is outside every window.
    if !ig.IsMousePosValid()
        return
    end
    m = ig.GetMousePos()
    x, y = m.x - x0, m.y - y0
    row, col = clamp(floor(Int, y / ch) + 1, 1, rows), clamp(floor(Int, x / cw) + 1, 1, cols)
    hovered = ig.IsItemHovered()
    shift = unsafe_load(io.KeyShift)
    wheel = unsafe_load(io.MouseWheel)

    # Shift gives the mouse back to the terminal, e.g. to select text in a program that uses it.
    if mouse_tracking(t) && !shift && !v.selecting
        mods = unsafe_load(io.KeyCtrl) ? (:ctrl,) : ()
        send(action, button) = send_pty(v, encode_mouse(t, action, button, x, y; mods, cell_size=(cw, ch),
                                                             screen_size=(cols * cw, rows * ch),
                                                             any_pressed=any(v.pressed)))
        for (i, button) in enumerate((:left, :right, :middle))
            if hovered && ig.IsMouseClicked(i - 1)
                v.pressed[i] = true
                send(:press, button)
            elseif v.pressed[i] && ig.IsMouseReleased(i - 1)
                v.pressed[i] = false
                send(:release, button)
            end
        end
        delta = unsafe_load(io.MouseDelta)
        if (hovered || any(v.pressed)) && (delta.x != 0 || delta.y != 0)
            i = findfirst(v.pressed)
            send(:motion, isnothing(i) ? nothing : (:left, :right, :middle)[i])
        end
        if hovered && wheel != 0
            for _ in 1:max(1, round(Int, abs(wheel)))
                send(:press, wheel > 0 ? :wheel_up : :wheel_down)
            end
        end
        return
    end

    kw = (x = x, y = y, cell_width = cw, screen_height = rows * ch)
    if hovered && ig.IsMouseClicked(0)
        select!(t, :press, row, col; kw...)
        v.selecting = true
    elseif v.selecting && ig.IsMouseReleased(0)
        select!(t, :release, row, col; kw...)
        v.selecting = false
    elseif v.selecting && ig.IsMouseDragging(0, 1)
        select!(t, :drag, row, col; kw...)
    end
    if hovered && wheel != 0
        scroll_viewport(t, L.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA, round(Int, -3 * wheel))
    end
    if hovered && ig.IsMouseClicked(1)
        ig.OpenPopup("terminal_menu")
    end
    if ig.BeginPopup("terminal_menu")
        if ig.MenuItem("Copy", "Ctrl+Shift+C", false, !isempty(selected_text(t)))
            copy_selection(v)
        end
        if ig.MenuItem("Paste", "Ctrl+Shift+V")
            paste(v)
        end
        ig.EndPopup()
    end
end

#########
# Fonts #
#########

# Must be called before the font atlas is built.
function load_fonts()
    atlas = unsafe_load(ig.GetIO().Fonts)
    fonts = Ptr{ig.ImFont}[]
    for face in FONT_FACES
        push!(fonts, ig.AddFontFromFileTTF(atlas, joinpath(FONT_DIR, face), FONT_SIZE))
        cfg = ig.ImFontConfig_ImFontConfig()
        cfg.MergeMode = true
        for file in FALLBACK_FONTS
            if isfile(file)
                ig.AddFontFromFileTTF(atlas, file, FONT_SIZE, cfg)
            end
        end
        ig.ImFontConfig_destroy(cfg)
    end
    return fonts
end

########
# Demo #
########

# Runs `cmd` in a local PTY in its own ImGui window. Needs GLFW and ModernGL loaded.
function demo(cmd::Cmd=`bash`)
    ig.set_backend(:GlfwOpenGL3)
    ctx = ig.CreateContext()
    ig.StyleColorsDark()
    fonts = load_fonts()
    pty = nothing
    view = nothing
    frame_ms = 0.0
    on_exit = () -> begin
        close(view)
        wait(pty.process)
    end
    ig.render(ctx; window_size=(1100, 700), window_title="Terminal demo", on_exit) do
        if isnothing(view)
            pty = Pty(cmd, 100, 30)
            view = TermView(pty, fonts)
        end
        ig.SetNextWindowSize(ImVec2(950, 600), ig.ImGuiCond_FirstUseEver)
        if ig.Begin("Terminal: $(title(view.term))###terminal")
            status = (@atomic view.exited) ? " (exited)" : ""
            ig.Text("Draw time: $(round(frame_ms; digits=2)) ms, $(join(reverse(size(view.term)), "x")) cells$status")
            t = time_ns()
            draw_terminal(view)
            frame_ms = 0.9 * frame_ms + 0.1 * (time_ns() - t) / 1e6
        end
        ig.End()
    end
end

end
