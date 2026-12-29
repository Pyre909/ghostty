//! A terminal's overlays: windows that show something about the terminal
//! over it, as GTK stacks overlays over its surface
//! (src/apprt/gtk/ui/1.0/surface.blp): the read-only badge (ReadOnly.zig),
//! the progress bar (ProgressBar.zig), the bell border (BellBorder.zig),
//! the child-exited banner (ChildExited.zig), the resize overlay
//! (ResizeOverlay.zig), the link preview (LinkPreview.zig), the renderer
//! error view (RendererHealth.zig, which GTK lacks, over those as macOS
//! stacks it), the key-state indicator (KeyState.zig) and the dim of an
//! unfocused split (UnfocusedSplit.zig), the drag handle (DragHandle.zig)
//! and the preview of where a dragged terminal goes (DropPreview.zig),
//! and the notice (AppNotice.zig), over them all as GTK's toast is over
//! its window.
//! This file does for each what they all need: their window class and
//! procedure, their place in the Z order, their font, colours and frame,
//! and their teardown; each overlay's own file says what it shows and where
//! (`placeIn`, `textIn`), and in what colours if not the search bar's
//! (`look`), or draws itself (`draw`).
//!
//! Like the search bar (SearchBar.zig), an overlay is a child window of
//! the terminal's **frame**, placed above the terminal's own window: GDI
//! drawn in a child of the window that owns a flip-model swap chain is
//! never composed. So every path that lays terminals out places them
//! (`place`, from `Window.relayout`), a hidden tab's are hidden with its
//! terminals, and they follow their terminal to a new frame. They sit
//! just above their own terminal, in GTK's order (`stack`), under the
//! terminal's search bar and the window's command palette.
//!
//! They are passive but for the child-exited banner's button and the drag
//! handle: each answers WM_NCHITTEST with HTTRANSPARENT, so the pointer
//! and clicks over it go to the terminal under it, and none is ever given
//! the focus. The banner and the handle take their own messages first
//! (`handle`), and answer HTCLIENT, the banner over its button alone.
//! Each draws a line of text in the system's message font, one for all
//! of a terminal's overlays (`font`), on the search bar's colours
//! (`SearchBar.Colors.ofFrame`: under `window-theme = ghostty` the
//! frame's, as GTK gives these overlays its header bar's), framed as
//! GTK's labels are, or in its own (`Look`); the banner draws two
//! (`draw`). Those whose corners GTK rounds (`corners`) are drawn into a
//! bitmap their windows get their pixels from (`give`), its corners cut
//! away: as sharp as a layer of Direct2D's (Chrome.zig), measured at the
//! cost of the square ones, with no graphics memory. The bell border has
//! no text: it shows by a flag of its own (`shows`), draws itself, and
//! its window is shaped to what it draws (`shape`).

const Overlays = @This();

const std = @import("std");
const builtin = @import("builtin");

const win32 = @import("win32.zig");
const App = @import("App.zig").App;
const Dib = @import("Dib.zig");
const Surface = @import("Surface.zig").Surface;
const Window = @import("Window.zig");
const Transparency = @import("Transparency.zig");
const SearchBar = @import("SearchBar.zig");
const LinkPreview = @import("LinkPreview.zig");
const ReadOnly = @import("ReadOnly.zig");
const BellBorder = @import("BellBorder.zig");
const ProgressBar = @import("ProgressBar.zig");
const RendererHealth = @import("RendererHealth.zig");
const ChildExited = @import("ChildExited.zig");
const ResizeOverlay = @import("ResizeOverlay.zig");
const KeyState = @import("KeyState.zig");
const UnfocusedSplit = @import("UnfocusedSplit.zig");
const DragHandle = @import("DragHandle.zig");
const DropPreview = @import("DropPreview.zig");
const FloatingBar = @import("FloatingBar.zig");
const AppNotice = @import("AppNotice.zig");
const SystemColors = @import("SystemColors.zig");
const messageFont = @import("TabBar.zig").messageFont;

const terminal = @import("../../terminal/main.zig");
const CommandPalette = @import("CommandPalette.zig");

const RECT = win32.RECT;
const L = win32.L;
const log = std.log.scoped(.win32);

/// The terminal's floating scroll bar, a control of Windows' under them
/// all (FloatingBar.zig): not one of `stack`, it is given its place and
/// goes with them.
floating_bar: FloatingBar = .{},

/// The read-only badge, made the first time the terminal is made
/// read-only (`ReadOnly.set`).
readonly: ReadOnly.Badge = .{},

/// The progress bar, made the first time the terminal reports progress
/// (`ProgressBar.set`).
progress_bar: ProgressBar.Bar = .{},

/// The bell border, made the first time the terminal's bell rings with
/// `bell-features` `border` (`BellBorder.set`).
bell_border: BellBorder.Border = .{},

/// The renderer error view, made the first time the renderer is
/// unhealthy (`RendererHealth.set`).
renderer_health: RendererHealth.View = .{},

/// The child-exited banner, made when the core asks for it
/// (`ChildExited.show`).
child_exited: ChildExited.Banner = .{},

/// The resize overlay, made the first time the terminal's size changes
/// after its first delay (`ResizeOverlay.resized`).
resize_overlay: ResizeOverlay.Overlay = .{},

/// The link preview, made, hidden, with its terminal (`create`).
link_preview: LinkPreview.Preview = .{},

/// The key-state indicator, made the first time it has something to show
/// (`KeyState.sequence`, `KeyState.table`).
key_state: KeyState.Indicator = .{},

/// The dim of a split without the focus, made the first time it shows
/// (`UnfocusedSplit.sync`, from `place`).
dim: UnfocusedSplit.Dim = .{},

/// The drag handle, made the first time the pointer comes over the top
/// of the terminal (`DragHandle.pointerAt`).
drag_handle: DragHandle.Handle = .{},

/// The preview of where a terminal dragged by its handle goes, made the
/// first time one is dragged over this terminal (`DropPreview.set`).
drop_preview: DropPreview.Preview = .{},

/// The notice, made the first time the terminal has something to tell
/// (`AppNotice.show`).
app_notice: AppNotice.Notice = .{},

/// The system's message font at `font_dpi`, which every overlay draws
/// in, made as the first of them is placed with something to show
/// (`applyFont`).
font: ?win32.HGDIOBJ = null,
font_dpi: u32 = 0,

/// The background the terminal shows as the core last reported it with
/// `color_change` (`colorChanged`): one a program set (OSC 11), or the
/// configuration's that a reset (OSC 111) went back to. None until the
/// first, or once a configuration change leaves the terminal on the new
/// configuration's (`configChanged`). The overlays are drawn on it
/// (`terminalBackground`).
background: ?terminal.color.RGB = null,

/// The overlays, by their fields, bottom to top, as GTK stacks them over
/// its surface (surface.blp). Each has a window `hwnd`, `placeIn`,
/// `deinit`, and either the `text` it draws, `text_size` and `measured`
/// for that text in `font`, or `shows` (whether it shows, with no text);
/// and `textIn` or `draw`. It may have `look`, `measureMore` (more than
/// its text to measure), `shape` (its window's region, or its pixels),
/// `handle` (messages of its own), `hidden` (what it does as its
/// window is hidden), `own_layering` (layered by itself in any frame,
/// which `chromeAgain` leaves as it is) and `corners` (its round ones at a
/// DPI: its window is layered for its pixels, unless `square`).
pub const stack = [_][]const u8{ "readonly", "progress_bar", "bell_border", "child_exited", "resize_overlay", "link_preview", "renderer_health", "key_state", "dim", "drag_handle", "drop_preview", "app_notice" };

/// Each overlay's window class, all with `wndProc`: one for each, so that
/// what reads windows can tell them apart.
const classes = [_][]const u8{ ReadOnly.class_name, ProgressBar.class_name, BellBorder.class_name, ChildExited.class_name, ResizeOverlay.class_name, LinkPreview.class_name, RendererHealth.class_name, KeyState.class_name, UnfocusedSplit.class_name, DragHandle.class_name, DropPreview.class_name, AppNotice.class_name };

/// For tests: how many WM_DESTROYs an overlay's window got after its
/// terminal had let go of it (`deinit`), which the default procedure
/// handled.
pub var test_detached: if (builtin.is_test) usize else void = if (builtin.is_test) 0 else {};

pub const Size = struct { width: i32, height: i32 };

/// Where an overlay goes over its terminal, in the terminal's client
/// coordinates (`placeIn`), and whether it must be drawn again though it
/// stays there.
pub const Placed = struct { in: RECT, redraw: bool };

/// What an overlay is drawn in: the line around it, inside that line, and
/// its text. The search bar's colours (`SearchBar.Colors`) unless the
/// overlay says otherwise (`look`), from those or its terminal's
/// background (`lookOf`).
pub const Look = struct { line: win32.COLORREF, fill: win32.COLORREF, text: win32.COLORREF };

/// The radii of an overlay's round corners (`corners`).
pub const Corners = Dib.Corners;

/// Whether an overlay with round corners could not be given its pixels:
/// then all of them are drawn square by GDI, from then on in this process
/// (`allSquare`).
pub var square = false;

/// One line, `&` drawn as itself: CR and LF in the text break nothing.
const text_format = win32.DT_SINGLELINE | win32.DT_NOPREFIX;

/// Hide the windows, as when their terminal is hidden; what they show
/// stays.
pub fn hideWindows(self: *Overlays) void {
    self.floating_bar.hide();
    inline for (stack) |name| hide(&@field(self, name));
}

/// Hide the overlay `o`'s window, if it has one, after its own `hidden`
/// if it has that.
fn hide(o: anytype) void {
    const hwnd = o.hwnd orelse return;
    if (@hasDecl(@TypeOf(o.*), "hidden")) o.hidden(hwnd);
    hideWindow(hwnd);
}

/// Hide `hwnd`, if there is one and it shows.
pub fn hideWindow(hwnd: ?win32.HWND) void {
    const h = hwnd orelse return;
    if (SearchBar.visibleStyle(h)) _ = win32.ShowWindow(h, win32.SW_HIDE);
}

/// Destroy the windows, for a terminal leaving its window
/// (`Surface.destroy`) or never put in one (`Surface.discard`).
pub fn destroy(self: *const Overlays) void {
    if (self.floating_bar.hwnd) |hwnd| _ = win32.DestroyWindow(hwnd);
    inline for (stack) |name| {
        if (@field(self, name).hwnd) |hwnd| _ = win32.DestroyWindow(hwnd);
    }
}

/// Let go of the windows and free what they show and the font, as the
/// terminal is freed (`Surface.deinit`). A window may outlive the terminal
/// by a few messages: when a frame is destroyed, Windows sends WM_DESTROY
/// to its children in an order of its own, so each window loses its
/// back-pointer, as the search bar's does, and goes with its frame.
pub fn deinit(self: *Overlays, alloc: std.mem.Allocator) void {
    if (self.floating_bar.hwnd) |hwnd| _ = win32.SetWindowLongPtrW(hwnd, win32.GWLP_USERDATA, 0);
    self.floating_bar.hwnd = null;
    inline for (stack) |name| {
        const o = &@field(self, name);
        if (o.hwnd) |hwnd| _ = win32.SetWindowLongPtrW(hwnd, win32.GWLP_USERDATA, 0);
        o.hwnd = null;
        o.deinit(alloc);
    }
    if (self.font) |f| _ = win32.DeleteObject(f);
    self.font = null;
    self.font_dpi = 0;
}

/// Layer them, or take it off, as their window turned transparent or
/// opaque (`Transparency.chromeAgain`); not those layered for their own
/// alpha or pixels whatever the frame (`own_layering`, `corners`).
/// `window` is their terminal's.
pub fn chromeAgain(self: *const Overlays, window: *const Window) void {
    inline for (stack) |name| {
        const o = &@field(self, name);
        const T = @TypeOf(o.*);
        if (comptime @hasDecl(T, "own_layering")) continue;
        const own_pixels = comptime @hasDecl(T, "corners");
        if (!own_pixels or square) Transparency.chromeAgain(window, o.hwnd);
    }
}

/// Draw them again: the theme or the terminal's background changed, which
/// the floating scroll bar takes its own theme from.
pub fn invalidate(self: *const Overlays) void {
    if (self.floating_bar.hwnd) |hwnd| if (surfaceOf(hwnd)) |surface| FloatingBar.dress(surface);
    inline for (stack) |name| {
        if (@field(self, name).hwnd) |hwnd| _ = win32.InvalidateRect(hwnd, null, .FALSE);
    }
}

/// The system's message font changed: made again at the next placement,
/// and every overlay drawn again. One whose place does not change with it
/// (the renderer error view, which makes its fonts as it paints, or text
/// whose new size happens to be the old one) is not moved, so placing it
/// alone would leave it drawn in the old font.
pub fn fontChanged(self: *Overlays) void {
    self.font_dpi = 0;
    self.invalidate();
}

/// The message font at `dpi`, made once for each DPI, the new one before
/// the old one goes, which is kept if it cannot be made; every overlay's
/// text is measured again in a new one.
fn applyFont(self: *Overlays, dpi: u32) void {
    if (self.font == null or self.font_dpi != dpi) {
        if (messageFont(dpi)) |font| {
            if (self.font) |old| _ = win32.DeleteObject(old);
            self.font = font;
            self.font_dpi = dpi;
            inline for (stack) |name| {
                const o = &@field(self, name);
                if (@hasField(@TypeOf(o.*), "measured")) o.measured = false;
            }
        }
    }
}

/// The size of `text` in `font`, as `hwnd` draws it; none if it cannot be
/// measured.
pub fn measure(hwnd: win32.HWND, font: ?win32.HGDIOBJ, text: [:0]const u16) Size {
    const hdc = win32.GetDC(hwnd) orelse return .{ .width = 0, .height = 0 };
    defer _ = win32.ReleaseDC(hwnd, hdc);
    const old = if (font) |f| win32.SelectObject(hdc, f) else null;
    defer if (old) |o| {
        _ = win32.SelectObject(hdc, o);
    };
    var r: RECT = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
    _ = win32.DrawTextW(hdc, text.ptr, std.math.lossyCast(c_int, text.len), &r, text_format | win32.DT_CALCRECT);
    return .{ .width = r.right - r.left, .height = r.bottom - r.top };
}

/// Make the overlays made with `surface`'s own window (`Surface.create`),
/// hidden, in its frame: its link preview. Without one, logged, the
/// terminal shows no previews.
pub fn create(surface: *Surface) void {
    const preview = &surface.overlays.link_preview;
    if (preview.hwnd != null) return;
    preview.hwnd = make(surface, LinkPreview.class_name) orelse {
        log.warn("cannot make a link preview err={}", .{win32.GetLastError()});
        return;
    };
}

/// For tests: answers in place of CreateWindowExW in `make`, given the
/// overlay's class, as `Window.test_get_focus` stands for GetFocus, so
/// that a test sees what an overlay does when its window cannot be made,
/// as when the process has used up its window handles.
pub var test_make: if (builtin.is_test) ?*const fn ([]const u8) ?win32.HWND else void =
    if (builtin.is_test) null else {};

/// A hidden window of the overlay class `class` in `surface`'s frame,
/// whose procedure finds `surface` from its WM_NCCREATE, layered if the
/// window is transparent (`Transparency.chrome`), or as it shows if its
/// corners are round (`place`); null if it cannot be made.
pub fn make(surface: *Surface, comptime class: []const u8) ?win32.HWND {
    if (builtin.is_test) if (test_make) |answer| return answer(class);
    const hwnd = win32.CreateWindowExW(
        0,
        L(class),
        null,
        win32.WS_CHILD | win32.WS_CLIPSIBLINGS,
        0,
        0,
        0,
        0,
        surface.window.hwnd,
        null,
        surface.app.hinstance,
        surface,
    ) orelse return null;
    if (comptime isRound(class)) if (!square) return hwnd;
    Transparency.chrome(surface.window, hwnd);
    return hwnd;
}

/// Whether the overlay whose window class is `class` has round corners.
fn isRound(comptime class: []const u8) bool {
    for (stack, classes) |name, c| {
        if (std.mem.eql(u8, c, class)) return @hasDecl(@FieldType(Overlays, name), "corners");
    }
    @compileError("no overlay's class: " ++ class);
}

/// An overlay could not be given its pixels, for `err`, or does not stay
/// layered for them (null): said once, and it and all others with round
/// corners are square from now on, layered as other chrome is
/// (`Transparency.chromeAgain`) and drawn by GDI.
fn allSquare(app: *App, err: ?win32.Win32Error) void {
    if (square) return;
    square = true;
    const why = "a terminal's labels have square corners: one ";
    if (err) |e| log.warn(why ++ "could not be given its pixels err={}", .{e}) else log.warn(why ++ "does not stay layered", .{});
    for (app.surfaces.items) |surface| {
        inline for (stack) |name| {
            const o = &@field(surface.overlays, name);
            if (comptime @hasDecl(@TypeOf(o.*), "corners")) if (o.hwnd) |hwnd| {
                _ = Transparency.unlayer(hwnd);
                Transparency.chrome(surface.window, hwnd);
                _ = win32.InvalidateRect(hwnd, null, .FALSE);
            };
        }
    }
}

/// Place `surface`'s overlays over its terminal, each where its own file
/// says (`placeIn`), the first that shows just above the terminal, or its
/// floating scroll bar (`FloatingBar.place`), and each other one just above
/// the one under it in `stack`; or hide those with nothing to show, and all
/// of them while the terminal is hidden (a hidden tab, a zoom). Overlays
/// whose terminal moved to another frame
/// (`Window.moveTabTo`) go there first; one that cannot is destroyed and
/// logged. The link preview, made only with its terminal, is not made
/// again, so the terminal shows no more previews; the key-state
/// indicator is made again at its next change that leaves something to
/// show (`KeyState.update`), the read-only badge the next time the
/// terminal is made read-only (`ReadOnly.set`), the progress bar at the
/// terminal's next report (`ProgressBar.set`), the bell border the next
/// time it shows (`BellBorder.set`), the renderer error view the next
/// time the renderer is unhealthy (`RendererHealth.set`), the resize
/// overlay at its terminal's next change of size
/// (`ResizeOverlay.resized`), the dim of an unfocused split the next
/// time it is placed (`UnfocusedSplit.sync`, from here), the floating
/// scroll bar as it next shows (`FloatingBar.place`), the drag handle
/// the next time the pointer is over the terminal's top
/// (`DragHandle.pointerAt`), and the drop preview the next time a drag
/// is over the terminal (`DropPreview.set`), and the notice at the next
/// one (`AppNotice.show`); the child-exited banner,
/// asked for once, is not.
///
/// The terminals tile their area, and the search bars are placed above
/// all of them (`SearchBar.place`), so just above its own terminal an
/// overlay covers nothing but that terminal, under its search bar,
/// wherever it is placed from; the command palette, a pop-up, is over
/// them all.
pub fn place(surface: *Surface) void {
    const self = &surface.overlays;
    const window = surface.window;
    // Whether it is dimmed changes with its tab's focus, its search bar
    // and the configuration, each of which places it again.
    UnfocusedSplit.sync(surface, &surface.app.config);
    // Whether it has a handle changes with its tab's splits and the
    // configuration, each of which places it again.
    DragHandle.sync(surface, &surface.app.config);
    if (self.floating_bar.hwnd) |hwnd| reparent(hwnd, window, "floating_bar");
    inline for (stack) |name| {
        if (@field(self, name).hwnd) |hwnd| reparent(hwnd, window, name);
    }
    const pane = paneRect(surface) orelse return self.hideWindows();
    const size: Size = .{ .width = pane.right - pane.left, .height = pane.bottom - pane.top };
    const dpi = Window.dpiOf(surface.app, window.hwnd);
    var under = FloatingBar.place(surface, pane) orelse surface.hwnd;
    inline for (stack) |name| {
        const o = &@field(self, name);
        if (o.hwnd) |hwnd| {
            if (self.placed(o, hwnd, dpi, size)) |p| {
                const at: RECT = .{ .left = pane.left + p.in.left, .top = pane.top + p.in.top, .right = pane.left + p.in.right, .bottom = pane.top + p.in.bottom };
                // Shaped before it shows, and not shown unshaped.
                if (@hasDecl(@TypeOf(o.*), "shape") and !o.shape(hwnd, dpi, at)) {
                    hide(o);
                } else {
                    // Nothing, not what it showed last, until it is painted.
                    if (comptime @hasDecl(@TypeOf(o.*), "corners")) {
                        if (!square and !SearchBar.visibleStyle(hwnd) and !Transparency.layerForPixels(hwnd)) allSquare(surface.app, null);
                    }
                    const moved = put(window, hwnd, under, at);
                    if (moved or p.redraw) _ = win32.InvalidateRect(hwnd, null, .FALSE);
                    under = hwnd;
                }
            } else hide(o);
        }
    }
}

/// Where the overlay `o`, whose window is `hwnd`, goes over a terminal
/// `pane` big (`placeIn`), its text measured first in the font at `dpi`;
/// null while it has nothing to show, or no place.
fn placed(self: *Overlays, o: anytype, hwnd: win32.HWND, dpi: u32, pane: Size) ?Placed {
    if (@hasDecl(@TypeOf(o.*), "shows")) return if (o.shows()) o.placeIn(dpi, pane) else null;
    const text = o.text orelse return null;
    self.applyFont(dpi);
    if (!o.measured) {
        o.measured = true;
        o.text_size = measure(hwnd, self.font, text);
        if (@hasDecl(@TypeOf(o.*), "measureMore")) o.measureMore(hwnd, self.font);
    }
    return o.placeIn(dpi, pane);
}

/// Move `hwnd` into `window`'s frame if it is not there: its terminal
/// moved to another frame. If it cannot, it is destroyed (its WM_DESTROY
/// forgets it).
fn reparent(hwnd: win32.HWND, window: *const Window, comptime name: []const u8) void {
    if (win32.GetAncestor(hwnd, win32.GA_PARENT) != window.hwnd) {
        if (win32.SetParent(hwnd, window.hwnd) == null) {
            log.warn("cannot move an overlay to its terminal's new frame overlay={s} err={}", .{ name, win32.GetLastError() });
            _ = win32.DestroyWindow(hwnd);
        }
    }
}

/// `surface`'s client area in its frame's client coordinates, which leaves
/// out a scroll bar at its side (`ScrollBar`); null while the terminal is
/// hidden: a hidden tab's terminals are hidden (`Window.selectTab`), and so
/// is one a zoom hides (`Window.layout`).
pub fn paneRect(surface: *const Surface) ?RECT {
    if (!SearchBar.visibleStyle(surface.hwnd)) return null;
    var client: RECT = undefined;
    var origin: win32.POINT = .{ .x = 0, .y = 0 };
    if (!win32.GetClientRect(surface.hwnd, &client).toBool() or
        !win32.ClientToScreen(surface.hwnd, &origin).toBool() or
        !win32.ScreenToClient(surface.window.hwnd, &origin).toBool()) return null;
    return .{ .left = origin.x, .top = origin.y, .right = origin.x + client.right, .bottom = origin.y + client.bottom };
}

/// Show `hwnd` at `at`, in its frame's client coordinates, just above
/// `under`. Whether it was moved, sized, shown or put back in its place
/// in the Z order, and so is to be drawn again; nothing is done for one
/// already there.
pub fn put(window: *const Window, hwnd: win32.HWND, under: win32.HWND, at: RECT) bool {
    const above = win32.GetWindow(under, win32.GW_HWNDPREV);
    var now: RECT = undefined;
    const in_place = SearchBar.visibleStyle(hwnd) and above == hwnd and
        win32.GetWindowRect(hwnd, &now).toBool() and window.toClient(&now) and
        std.meta.eql(now, at);
    if (in_place) return false;
    // Just under the window above `under`, or the top if none is.
    const flags = win32.SWP_NOACTIVATE | win32.SWP_SHOWWINDOW | if (above == hwnd) win32.SWP_NOZORDER else 0;
    _ = win32.SetWindowPos(hwnd, above, at.left, at.top, at.right - at.left, at.bottom - at.top, flags);
    return true;
}

/// Register `classes`, with `cursor`, which shows only over the
/// child-exited banner's button: elsewhere the terminal under an overlay
/// takes the pointer (WM_NCHITTEST). Each overlay draws itself through GDI
/// and is invalidated when it is placed somewhere new, its text changes or
/// the theme does (`place`, `invalidate`).
pub fn registerClasses(hinstance: win32.HINSTANCE, cursor: ?win32.HCURSOR) App.Error!void {
    inline for (classes, 0..) |name, i| {
        const class: win32.WNDCLASSEXW = .{
            .cbSize = @sizeOf(win32.WNDCLASSEXW),
            .style = 0,
            .lpfnWndProc = &wndProc,
            .cbClsExtra = 0,
            .cbWndExtra = 0,
            .hInstance = hinstance,
            .hIcon = null,
            .hCursor = cursor,
            .hbrBackground = null,
            .lpszMenuName = null,
            .lpszClassName = L(name),
            .hIconSm = null,
        };
        if (win32.RegisterClassExW(&class) == 0) {
            log.err("failed to register an overlay class class={s} err={}", .{ name, win32.GetLastError() });
            unregisterFirst(hinstance, i);
            return App.Error.Win32ClassRegistrationFailed;
        }
    }
}

pub fn unregisterClasses(hinstance: win32.HINSTANCE) void {
    unregisterFirst(hinstance, classes.len);
}

fn unregisterFirst(hinstance: win32.HINSTANCE, n: usize) void {
    inline for (classes, 0..) |name, i| {
        if (i < n) _ = win32.UnregisterClassW(L(name), hinstance);
    }
}

/// The terminal whose overlay the window `hwnd` is, null once it is freed.
pub fn surfaceOf(hwnd: win32.HWND) ?*Surface {
    const v = win32.GetWindowLongPtrW(hwnd, win32.GWLP_USERDATA);
    if (v == 0) return null;
    return @ptrFromInt(@as(usize, @bitCast(v)));
}

/// Every overlay's window procedure. WM_NCCREATE brings its terminal.
pub fn wndProc(
    hwnd: win32.HWND,
    msg: win32.UINT,
    wparam: win32.WPARAM,
    lparam: win32.LPARAM,
) callconv(.winapi) win32.LRESULT {
    App.handler_depth += 1;
    defer App.handler_depth -= 1;
    switch (msg) {
        win32.WM_NCCREATE => {
            const cs: *const win32.CREATESTRUCTW = @ptrFromInt(@as(usize, @bitCast(lparam)));
            if (cs.lpCreateParams) |param| {
                _ = win32.SetWindowLongPtrW(hwnd, win32.GWLP_USERDATA, @bitCast(@intFromPtr(param)));
            }
            return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
        },
        else => {},
    }
    const surface = surfaceOf(hwnd) orelse {
        // Passive, as below.
        if (msg == win32.WM_NCHITTEST) return win32.HTTRANSPARENT;
        if (builtin.is_test and msg == win32.WM_DESTROY) test_detached += 1;
        return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
    };

    // An overlay that takes input sees its messages first.
    inline for (stack) |name| {
        const o = &@field(surface.overlays, name);
        if (@hasDecl(@TypeOf(o.*), "handle") and o.hwnd == hwnd) {
            if (o.handle(surface, hwnd, msg, wparam, lparam)) |result| return result;
        }
    }

    switch (msg) {
        // The pointer and clicks over it are the terminal's under it,
        // which Windows gives them to instead, being of the same thread.
        win32.WM_NCHITTEST => return win32.HTTRANSPARENT,

        // All of it is painted, from a bitmap.
        win32.WM_ERASEBKGND => return 1,

        win32.WM_PAINT => {
            var ps: win32.PAINTSTRUCT = undefined;
            const hdc = win32.BeginPaint(hwnd, &ps) orelse return 0;
            defer _ = win32.EndPaint(hwnd, &ps);
            if (!give(surface, hwnd)) draw(surface, hwnd, hdc);
            return 0;
        },

        // Drawn into the DC it is given, as WM_PRINT's default asks of a
        // window's client area (PrintWindow, without DWM's copy).
        win32.WM_PRINTCLIENT => {
            if (wparam != 0) draw(surface, hwnd, @ptrFromInt(wparam));
            return 0;
        },

        win32.WM_DESTROY => {
            // Nothing places or draws into a destroyed window; what it
            // shows and the font are freed with the terminal. Nor does it
            // read the terminal again: a frame being destroyed may free the
            // terminal before this window's WM_NCDESTROY, and its `deinit`
            // no longer knows this window to let go of it.
            inline for (stack) |name| {
                const o = &@field(surface.overlays, name);
                if (o.hwnd == hwnd) o.hwnd = null;
            }
            _ = win32.SetWindowLongPtrW(hwnd, win32.GWLP_USERDATA, 0);
            return 0;
        },

        win32.WM_NCDESTROY => {
            _ = win32.SetWindowLongPtrW(hwnd, win32.GWLP_USERDATA, 0);
        },

        else => {},
    }
    return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
}

/// The overlay whose window is `hwnd`, drawn into `hdc` (`drawOverlay`).
fn draw(surface: *Surface, hwnd: win32.HWND, hdc: win32.HDC) void {
    var client: RECT = undefined;
    if (!win32.GetClientRect(hwnd, &client).toBool()) return;
    if (client.right <= 0 or client.bottom <= 0) return;

    // Drawn off the screen, then copied at once, so that it never flickers.
    const mem = win32.CreateCompatibleDC(hdc) orelse return;
    defer _ = win32.DeleteDC(mem);
    const bitmap = win32.CreateCompatibleBitmap(hdc, client.right, client.bottom) orelse return;
    defer _ = win32.DeleteObject(bitmap);
    const old_bitmap = win32.SelectObject(mem, bitmap);
    defer if (old_bitmap) |b| {
        _ = win32.SelectObject(mem, b);
    };

    const dpi = Window.dpiOf(surface.app, hwnd);
    const background = terminalBackground(surface);
    const colors = SearchBar.Colors.ofFrame(surface.window);
    inline for (stack) |name| {
        const o = &@field(surface.overlays, name);
        if (o.hwnd == hwnd) drawOverlay(o, mem, client, dpi, surface.window.dark_frame, colors, background, surface.overlays.font);
    }

    _ = win32.BitBlt(hdc, 0, 0, client.right, client.bottom, mem, 0, 0, win32.SRCCOPY);
}

/// Give `hwnd` the pixels of its overlay (`drawOverlay`), its corners
/// round, if they are; false for one that has none, or once one was
/// refused (`square`), which `draw` draws then. One whose bitmap cannot be
/// made keeps what it shows, as in `draw`.
fn give(surface: *Surface, hwnd: win32.HWND) bool {
    if (square) return false;
    inline for (stack) |name| {
        const o = &@field(surface.overlays, name);
        if (comptime @hasDecl(@TypeOf(o.*), "corners")) if (o.hwnd == hwnd) {
            var client: RECT = undefined;
            if (!win32.GetClientRect(hwnd, &client).toBool()) return true;
            if (client.right <= 0 or client.bottom <= 0) return true;
            const dc = win32.CreateCompatibleDC(null) orelse return true;
            defer _ = win32.DeleteDC(dc);
            const dib = Dib.init(dc, client.right, client.bottom) orelse return true;
            defer dib.deinit();
            const old = win32.SelectObject(dc, dib.bitmap) orelse return true;
            defer _ = win32.SelectObject(dc, old);

            const window = surface.window;
            const dpi = Window.dpiOf(surface.app, hwnd);
            const background = terminalBackground(surface);
            const colors = SearchBar.Colors.ofFrame(window);
            drawOverlay(o, dc, client, dpi, window.dark_frame, colors, background, surface.overlays.font);
            // What GDI drew is in the bitmap only once it is flushed.
            _ = win32.GdiFlush();
            const line = lookOf(o, colors, background).line;
            Dib.roundOff(dib.pixels, @intCast(client.right), lineOf(dpi), line, o.corners(dpi));
            if (Transparency.setPixels(hwnd, dc, .{ .cx = client.right, .cy = client.bottom })) return true;
            allSquare(surface.app, win32.GetLastError());
            return false;
        };
    }
    return false;
}

/// How wide the line around an overlay is at `dpi`.
fn lineOf(dpi: u32) i32 {
    return @max(1, SearchBar.Metrics.scale(1, dpi));
}

/// The overlay `o`, `client` big, drawn into `hdc` at `dpi` over a
/// terminal whose background is `background`: as it draws itself
/// (`draw`), by whether the title bar is `dark`, or its text in `font`,
/// framed as GTK's labels are, where its own file puts it (`textIn`), in
/// its colours (`lookOf`) from the frame's chrome's (`colors`).
fn drawOverlay(o: anytype, hdc: win32.HDC, client: RECT, dpi: u32, dark: bool, colors: SearchBar.Colors, background: win32.COLORREF, font: ?win32.HGDIOBJ) void {
    if (@hasDecl(@TypeOf(o.*), "draw")) return o.draw(hdc, client, dpi, dark, background, font);
    const look = lookOf(o, colors, background);
    SearchBar.fill(hdc, client, look.line);
    SearchBar.fill(hdc, SearchBar.inset(client, lineOf(dpi)), look.fill);
    const text = o.text orelse return;
    drawText(hdc, font, text, o.textIn(dpi, client.right), look.text, text_format);
}

/// `text` drawn into `hdc` in `font` and `color` within `at`, as
/// `DrawTextW` lays it out by `format`, over what is there.
pub fn drawText(hdc: win32.HDC, font: ?win32.HGDIOBJ, text: [:0]const u16, at: RECT, color: win32.COLORREF, format: win32.UINT) void {
    _ = win32.SetBkMode(hdc, win32.TRANSPARENT);
    _ = win32.SetTextColor(hdc, color);
    const old_font = if (font) |f| win32.SelectObject(hdc, f) else null;
    defer if (old_font) |f| {
        _ = win32.SelectObject(hdc, f);
    };
    var r = at;
    _ = win32.DrawTextW(hdc, text.ptr, std.math.lossyCast(c_int, text.len), &r, format);
}

/// The colours the overlay `o` is drawn in, by the search bar's `colors`
/// and its terminal's `background`: its own (`look`), or the search
/// bar's, which every one has under a contrast theme.
pub fn lookOf(o: anytype, colors: SearchBar.Colors, background: win32.COLORREF) Look {
    if (@hasDecl(@TypeOf(o.*), "look")) if (SystemColors.contrast() == null) return o.look(colors, background);
    return .{ .line = colors.border, .fill = colors.bar, .text = colors.text };
}

/// The background `surface`'s terminal shows, as far as the core has
/// said: the one a program gave it (`background`), else the
/// configuration's. The unfocused split's dim does not use it
/// (`UnfocusedSplit.Dim.fill`).
pub fn terminalBackground(surface: *const Surface) win32.COLORREF {
    const bg = surface.overlays.background orelse surface.app.config.background.toTerminalRGB();
    return win32.rgb(bg.r, bg.g, bg.b);
}

/// A program changed `surface`'s background to `rgb` (`color_change`, as
/// macOS keeps it for its window's colours): its overlays, and the
/// command palette over it, drawn again on it if it is new.
pub fn colorChanged(surface: *Surface, rgb: terminal.color.RGB) void {
    const self = &surface.overlays;
    if (self.background) |old| if (old.eql(rgb)) return;
    self.background = rgb;
    self.invalidate();
    if (!surface.parked and surface.window.palette.surface == surface) CommandPalette.invalidate(surface.window);
}

/// The configuration changed from one whose background was `old`. The
/// core keeps a colour a program set across it and changes only the one
/// a reset goes back to (`Termio.changeConfig`), so the terminal keeps
/// showing `background` unless that is `old`: a reset's, or a program's
/// that happened to be `old`, which this cannot tell apart and takes as a
/// reset. macOS forgets it instead whenever the new configuration's
/// differs, for its title bar to follow a new theme; here the overlays
/// follow the terminal under them. They are drawn again by the
/// configuration change itself.
///
/// This decides before the terminal has the new configuration: the core
/// queues it to the termio thread and then reports the change here
/// (`Surface.updateConfig`). A reset parsed in between reports the old
/// configuration's background, which arrives after this and is kept, so
/// the overlays stay on it while the terminal shows the new one, until
/// the program changes a colour again. macOS's cache takes that late
/// report the same way. Reading the terminal's colour under the
/// renderer's lock at paint time would close it only with a repaint
/// once termio has applied the configuration, which the core does not
/// send.
pub fn configChanged(self: *Overlays, old: terminal.color.RGB) void {
    const bg = self.background orelse return;
    if (bg.eql(old)) self.background = null;
}
