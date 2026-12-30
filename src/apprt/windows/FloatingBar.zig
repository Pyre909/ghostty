//! A terminal's floating scroll bar (`ScrollBar.Kind.floating`): Windows'
//! own scroll bar control over the terminal's right edge, which takes none
//! of its width, as macOS's overlay scroller and GTK's overlay scrollbar
//! are over theirs. ScrollBar.zig gives it the core's rows and takes what
//! the user does on it; this file is its window, and when it shows.
//!
//! It shows as Windows' own scroll bars do since Windows 11 (`Clock`): not
//! at all while nothing is scrolled; its thumb alone, a thin line, while
//! the viewport moves and 2 seconds longer; and whole, with its track and
//! arrows, while the pointer is on it. Only a move of the pointer's makes
//! it whole, not a pointer left there while the output or the wheel moves
//! the thumb under it, and a key pressed in the terminal puts a whole bar
//! away (`pressed`): it covers the text's last columns, which are the
//! user's again as soon as they type.
//!
//! It is a child window of the terminal's **frame**, just above the
//! terminal's own window and under its overlays (`Overlays.place`), as
//! nothing drawn in a child of the window that owns a flip-model swap
//! chain is composed. It is layered (Transparency.zig), and Windows'
//! theme draws the thumb alone and the whole bar the same but for the
//! track: so the thumb alone is the bar with its track's colour, asked of
//! the theme (`trackColor`), taken away (`Transparency.setKey`). There the
//! terminal shows, and has the pointer and clicks. The first column of the
//! track is another colour in the light theme, a line beside the thumb: it
//! is cut off (`shape`).
//!
//! Its colours are of the light or the dark theme by the terminal's
//! background (`dress`), as macOS picks its scroller's appearance.
//!
//! Where Windows cannot give one, every terminal has the bar at its side
//! instead (`cannot_float`). That is also what a contrast theme has, whose
//! bars are drawn without a theme, and what the user has who asked Windows
//! to always show scroll bars (`ScrollBar.kindOf`).

const FloatingBar = @This();

const std = @import("std");
const builtin = @import("builtin");

const terminal = @import("../../terminal/main.zig");
const win32 = @import("win32.zig");
const L = win32.L;
const App = @import("App.zig").App;
const Surface = @import("Surface.zig").Surface;
const Window = @import("Window.zig");
const Overlays = @import("Overlays.zig");
const ScrollBar = @import("ScrollBar.zig");
const SearchBar = @import("SearchBar.zig");
const SystemColors = @import("SystemColors.zig");
const Transparency = @import("Transparency.zig");
const Dividers = @import("Dividers.zig");
const DragHandle = @import("DragHandle.zig");
const HideTimer = @import("HideTimer.zig").HideTimer;

const POINT = win32.POINT;
const RECT = win32.RECT;
const log = std.log.scoped(.win32);

/// The control's timer on the terminal's window, beside
/// `AppNotice.timer_id` and the others its WM_TIMER tells apart.
pub const timer_id: win32.UINT_PTR = 8;

/// What takes the look on to its next (`Clock.next`).
pub const Timer = HideTimer(timer_id);

/// The control, made the first time it shows (`make`).
hwnd: ?win32.HWND = null,

/// When it shows, and how.
clock: Clock = .{},

/// How its window shows now (`place`), which follows the clock's.
shown: Look = .hidden,

/// Fires when the look may change next (`arm`).
timer: Timer = .{},

/// Where the pointer last was on the bar or its strip, on the screen, so
/// that the move Windows sends as a window shows or goes under a pointer
/// that rests is none (`moved`). Null once it left.
pointer: ?POINT = null,

/// Whether the control was given the dark theme (`dress`); null before.
dark: ?bool = null,

/// Its track's colour in that theme (`trackColor`).
key: win32.COLORREF = 0,

/// The size its window is shaped for (`shape`).
shaped: Overlays.Size = .{ .width = 0, .height = 0 },

/// Whether a bar could not be made, layered or asked for its colours: then
/// every terminal has the bar at its side, from then on in this process
/// (`giveUp`).
pub var cannot_float = false;

/// What shows of the bar.
pub const Look = enum { hidden, thumb, whole };

/// Where the pointer is: on what shows of the bar, elsewhere over the
/// part of the terminal the whole bar takes, or on neither.
pub const Place = enum { away, strip, bar };

/// When the bar shows, and how, in the times WinUI's scroll bars take: a
/// pointer that stays 0.4 seconds makes it whole (ScrollBarExpandBeginTime)
/// and one gone for 0.5 leaves the thumb (ScrollBarContractBeginTime),
/// which goes 2 seconds after the last move (ScrollView's
/// s_noIndicatorCountdown).
/// https://github.com/microsoft/microsoft-ui-xaml/blob/76e3bc4a30d40f2751eb0d5280a5694b170269b9/controls/dev/CommonStyles/ScrollBar_themeresources.xaml
/// https://github.com/microsoft/microsoft-ui-xaml/blob/76e3bc4a30d40f2751eb0d5280a5694b170269b9/controls/dev/ScrollView/ScrollView.h
pub const Clock = struct {
    look: Look = .hidden,

    /// When the viewport last moved, or the whole bar last became the
    /// thumb.
    since: u64 = 0,

    /// Since when the pointer has been where it is to change the look: on
    /// the bar or its strip while the bar is not whole, away while it is.
    /// Null while it is not.
    turned: ?u64 = null,

    pub const expand_ms = 400;
    pub const contract_ms = 500;
    pub const hide_ms = 2000;

    /// How often the pointer's place is asked for while the bar is whole:
    /// no message says that it went to another program's window.
    pub const poll_ms = 200;

    /// The viewport moved.
    pub fn scrolled(self: *Clock, now: u64) void {
        self.since = now;
        if (self.look == .hidden) self.look = .thumb;
    }

    /// The pointer is at `at`. On the thumb it makes the bar whole at
    /// once, for the thumb to be there to press.
    pub fn pointerAt(self: *Clock, now: u64, at: Place) void {
        const turns = if (self.look == .whole) at == .away else at != .away;
        if (!turns) {
            self.turned = null;
            return;
        }
        const start = self.turned orelse now;
        self.turned = start;
        if (at != .bar and now -| start < self.wait()) return;
        self.look = if (self.look == .whole) .thumb else .whole;
        self.turned = null;
        self.since = now;
    }

    /// How long the pointer stays where it changes the look before it
    /// does.
    fn wait(self: *const Clock) u64 {
        return if (self.look == .whole) contract_ms else expand_ms;
    }

    /// A thumb whose time is over goes, unless the pointer is about to
    /// make it whole.
    pub fn rest(self: *Clock, now: u64) void {
        if (self.look == .thumb and self.turned == null and now -| self.since >= hide_ms) self.look = .hidden;
    }

    /// In how long the look may change with no message to say so; null if
    /// it cannot.
    pub fn next(self: *const Clock, now: u64) ?u32 {
        const change: ?u64 = if (self.turned) |t| (t +| self.wait()) -| now else null;
        const stay: ?u64 = switch (self.look) {
            .hidden => null,
            .thumb => if (change == null) (self.since +| hide_ms) -| now else null,
            .whole => poll_ms,
        };
        const ms = if (change) |a| (if (stay) |b| @min(a, b) else a) else stay orelse return null;
        return @intCast(ms);
    }
};

/// Whether `rows` are more than the screen shows.
fn canScroll(rows: terminal.Scrollbar) bool {
    return rows.total > rows.len;
}

/// Whether the viewport shows the last of `rows`.
fn atBottom(rows: terminal.Scrollbar) bool {
    return rows.offset +| rows.len >= rows.total;
}

/// The core's rows went from `was` to `now` (`ScrollBar.update`): the thumb
/// shows if the viewport moved, not as the output takes one at the bottom
/// along, and goes with the last row there is to scroll to. In the bar's
/// own loop, where the user holds it, the look stays.
pub fn rowsChanged(surface: *Surface, was: terminal.Scrollbar, now: terminal.Scrollbar) void {
    const self = &surface.overlays.floating_bar;
    if (surface.scroll_bar.in_loop != null) return;
    if (!canScroll(now)) {
        self.clock = .{};
    } else if (now.offset != was.offset and !(atBottom(was) and atBottom(now)) and SearchBar.visibleStyle(surface.hwnd)) {
        self.clock.scrolled(Timer.now());
    }
    follow(surface);
}

/// WM_MOUSEMOVE to the terminal, the pointer at `at` in its client area,
/// `held` if a button is down: on the strip the whole bar takes it makes
/// the bar whole, after a while; not in the middle of a selection.
pub fn pointerAt(surface: *Surface, at: POINT, held: bool) void {
    if (surface.scroll_bar.kind != .floating) return;
    const self = &surface.overlays.floating_bar;
    if (!held and onStrip(surface, at)) return moved(surface, surface.hwnd, at, .strip);
    self.pointer = null;
    // Most moves: nothing waits for the pointer to leave.
    if (self.clock.look != .whole and self.clock.turned == null) return;
    turn(surface, .away);
}

/// Whether `at`, in `surface`'s client area, is where its whole bar goes
/// (`place`).
fn onStrip(surface: *const Surface, at: POINT) bool {
    if (!canScroll(surface.scroll_bar.rows)) return false;
    var client: RECT = undefined;
    if (!win32.GetClientRect(surface.hwnd, &client).toBool()) return false;
    return at.x >= client.right - ScrollBar.barWidth(surface) and at.x < client.right and at.y >= 0 and at.y < client.bottom;
}

/// The pointer moved to `at` in the client area of `hwnd`, the bar's or
/// its terminal's, which is `to`. Windows sends one as a window shows or
/// goes under the pointer, too: with the pointer where it was, it is no
/// move.
fn moved(surface: *Surface, hwnd: win32.HWND, at: POINT, to: Place) void {
    const self = &surface.overlays.floating_bar;
    var on_screen = at;
    if (!win32.ClientToScreen(hwnd, &on_screen).toBool()) return;
    if (self.pointer) |was| if (std.meta.eql(was, on_screen)) return;
    self.pointer = on_screen;
    turn(surface, to);
}

/// The pointer is at `at`, for the clock, but not while the bar is held.
fn turn(surface: *Surface, at: Place) void {
    if (surface.scroll_bar.in_loop != null) return;
    surface.overlays.floating_bar.clock.pointerAt(Timer.now(), at);
    follow(surface);
}

/// The key `vk` was pressed in the terminal: a whole bar goes, until the
/// pointer moves on its strip again, for what is typed to be seen. Not for
/// a key that only changes others.
pub fn pressed(surface: *Surface, vk: win32.WPARAM) void {
    const self = &surface.overlays.floating_bar;
    if (self.clock.look != .whole or surface.scroll_bar.in_loop != null) return;
    switch (vk) {
        win32.VK_SHIFT, win32.VK_CONTROL, win32.VK_MENU, win32.VK_LWIN, win32.VK_RWIN, win32.VK_CAPITAL => return,
        else => {},
    }
    self.clock = .{};
    follow(surface);
}

/// The bar's loop ended (`ScrollBar.loop`): it stays whole while the
/// pointer is on it, wherever that was let go, unless there is nothing
/// left to scroll.
pub fn released(surface: *Surface) void {
    const self = &surface.overlays.floating_bar;
    self.clock.since = Timer.now();
    if (!canScroll(surface.scroll_bar.rows)) self.clock = .{};
    follow(surface);
}

/// The bar's timer on `surface` fired: the look its time has come for.
pub fn fired(surface: *Surface) void {
    const self = &surface.overlays.floating_bar;
    if (!self.timer.fired(surface, true)) return;
    if (surface.scroll_bar.in_loop == null) {
        const now = Timer.now();
        // Only what a move began: a pointer that rests on the strip makes
        // no thumb whole.
        if (self.clock.look == .whole or self.clock.turned != null) {
            const at = where(surface);
            // Where it was is no longer where it rests (`moved`).
            if (at == .away) self.pointer = null;
            self.clock.pointerAt(now, at);
        }
        self.clock.rest(now);
    }
    follow(surface);
}

/// Where the pointer is now, for `surface`'s bar: away over any other
/// window, an overlay of the terminal's too, and while another window has
/// the capture, as the terminal has in the middle of a selection.
fn where(surface: *const Surface) Place {
    const self = &surface.overlays.floating_bar;
    if (win32.GetCapture()) |owner| if (owner != self.hwnd) return .away;
    const at = Dividers.cursorPos() orelse return .away;
    const under = DragHandle.windowAt(at) orelse return .away;
    if (under == self.hwnd) return .bar;
    if (under != surface.hwnd and under != surface.render_hwnd) return .away;
    var in = at;
    if (!win32.ScreenToClient(surface.hwnd, &in).toBool()) return .away;
    return if (onStrip(surface, in)) .strip else .away;
}

/// Have the window show what the clock says, and the timer run for what it
/// says next.
fn follow(surface: *Surface) void {
    const self = &surface.overlays.floating_bar;
    if (self.clock.look != self.shown) Overlays.place(surface);
    arm(surface);
}

/// Run the timer for the clock's next change. One that fires before it is
/// left to: it is run again for the rest then, not at every row scrolled.
fn arm(surface: *Surface) void {
    const self = &surface.overlays.floating_bar;
    const now = Timer.now();
    const ms = self.clock.next(now) orelse return self.timer.stop(surface);
    if (self.timer.hides_at) |at| if (at <= now +| ms) return;
    if (self.timer.start(surface, ms)) return;
    // It would stay as it is for good.
    log.warn("cannot start the scroll bar's timer err={}", .{win32.GetLastError()});
    if (self.clock.look == .hidden and self.shown == .hidden) return;
    self.clock = .{};
    if (self.shown != .hidden) Overlays.place(surface);
}

/// Place `surface`'s bar over the right edge of its terminal, `pane` in
/// its frame, just above it, as the clock has it look; or hide it. Its
/// window if it shows, for the overlays to go above (`Overlays.place`).
///
/// A layered window shows what it was last painted with until it is
/// painted again. So one that was hidden shows at alpha 0 first, and takes
/// its look once it is painted with the rows there are now.
pub fn place(surface: *Surface, pane: RECT) ?win32.HWND {
    const self = &surface.overlays.floating_bar;
    if (cannot_float) self.clock = .{};
    if (self.clock.look == .hidden) {
        self.shown = .hidden;
        Overlays.hideWindow(self.hwnd);
        return null;
    }
    const hwnd = self.hwnd orelse make(surface) orelse return null;
    dress(surface);
    // Its new theme's colours could not be asked for.
    if (cannot_float) return null;
    const size: Overlays.Size = .{
        .width = @min(ScrollBar.barWidth(surface), pane.right - pane.left),
        .height = pane.bottom - pane.top,
    };
    self.shape(hwnd, size);
    ScrollBar.apply(surface);
    const at: RECT = .{ .left = pane.right - size.width, .top = pane.top, .right = pane.right, .bottom = pane.bottom };
    const again = self.shown == .hidden;
    if (again and !Transparency.layerAt(hwnd, 0)) {
        giveUp(surface, "layer it");
        return null;
    }
    const put = Overlays.put(surface.window, hwnd, surface.hwnd, at);
    if (put or again) _ = win32.RedrawWindow(hwnd, null, null, win32.RDW_INVALIDATE | win32.RDW_UPDATENOW);
    if (self.clock.look != self.shown and !self.lay(hwnd)) {
        giveUp(surface, "show its thumb alone");
        return null;
    }
    return hwnd;
}

/// Give the window the clock's look, the track taken away or not; whether
/// it has it.
fn lay(self: *FloatingBar, hwnd: win32.HWND) bool {
    if (!Transparency.setKey(hwnd, if (self.clock.look == .thumb) self.key else null)) return false;
    self.shown = self.clock.look;
    if (self.shown == .whole) lookAgain(hwnd);
    return true;
}

/// For tests: how many times a control was given `lookAgain`.
pub var test_looks: if (builtin.is_test) usize else void = if (builtin.is_test) 0 else {};

/// Have Windows look again at which window the pointer is over, which it
/// does for a window whose frame may have changed, though this one has
/// none. The theme draws the control's thumb wide, and its arrows at all,
/// only from a move over it, and a pointer that rests, which made the bar
/// whole, sends none. A move the control is sent instead is undone at
/// once: asked to say when the pointer leaves, Windows says it has, as it
/// still takes it to be over the terminal.
fn lookAgain(hwnd: win32.HWND) void {
    if (builtin.is_test) test_looks += 1;
    _ = win32.SetWindowPos(hwnd, null, 0, 0, 0, 0, win32.SWP_NOMOVE | win32.SWP_NOSIZE |
        win32.SWP_NOZORDER | win32.SWP_NOOWNERZORDER | win32.SWP_NOACTIVATE | win32.SWP_FRAMECHANGED);
}

/// Hide it, as with its terminal (`Overlays.hideWindows`): it shows again
/// as the viewport or the pointer next moves. Its timer finds nothing to
/// do.
pub fn hide(self: *FloatingBar) void {
    self.clock = .{};
    self.shown = .hidden;
    self.pointer = null;
    Overlays.hideWindow(self.hwnd);
}

/// The control's own window procedure, the same for every one, kept as the
/// first is made; `barProc` is in its place, as in the search field's
/// (`SearchBar.edit_proc`).
var control_proc: ?win32.WNDPROC = null;

/// Make `surface`'s control, hidden, in its frame. Null if it cannot be,
/// or not as it has to be, and then no terminal has one (`giveUp`).
fn make(surface: *Surface) ?win32.HWND {
    const self = &surface.overlays.floating_bar;
    const hwnd = win32.CreateWindowExW(
        0,
        L("SCROLLBAR"),
        null,
        win32.WS_CHILD | win32.WS_CLIPSIBLINGS | win32.SBS_VERT,
        0,
        0,
        0,
        0,
        surface.window.hwnd,
        null,
        surface.app.hinstance,
        null,
    ) orelse {
        giveUp(surface, "make it");
        return null;
    };
    _ = win32.SetWindowLongPtrW(hwnd, win32.GWLP_USERDATA, @bitCast(@intFromPtr(surface)));
    const old = win32.SetWindowLongPtrW(hwnd, win32.GWLP_WNDPROC, @bitCast(@intFromPtr(&barProc)));
    if (control_proc == null) control_proc = @ptrFromInt(@as(usize, @bitCast(old)));
    self.hwnd = hwnd;
    self.shown = .hidden;
    self.dark = null;
    self.shaped = .{ .width = 0, .height = 0 };
    surface.scroll_bar.set = null;
    // A new control's theme is the light one.
    if (!self.takeKey(hwnd)) {
        giveUp(surface, "ask for its track's colour");
        return null;
    }
    return hwnd;
}

/// A floating bar cannot `what`, now or at all: said once, and every
/// terminal has the bar at its side from now on (`ScrollBar.kindOf`), given
/// from `run` (`App.redecorate`), as its width changes. This one's window,
/// which may be in the middle of a message or of its loop, goes then too
/// (`drop`).
fn giveUp(surface: *Surface, comptime what: []const u8) void {
    const err = win32.GetLastError();
    surface.overlays.floating_bar.hide();
    if (cannot_float) return;
    cannot_float = true;
    log.warn("a terminal's scroll bar is at its side: a floating one's window cannot " ++ what ++ " err={}", .{err});
    surface.app.redecorate();
}

/// Destroy it, for a terminal that has another kind now
/// (`ScrollBar.restyle`).
pub fn drop(surface: *Surface) void {
    const self = &surface.overlays.floating_bar;
    self.hide();
    // Its WM_DESTROY forgets it.
    if (self.hwnd) |hwnd| _ = win32.DestroyWindow(hwnd);
    self.timer.stop(surface);
}

/// Give `surface`'s control the theme of its terminal's background, light
/// or dark (`Overlays.terminalBackground`): as it shows (`place`), and as
/// the background changes (`Overlays.invalidate`). "DarkMode_Explorer" is
/// not documented, as `ScrollBar.applyTheme` says. The control hears of the
/// new one by a WM_THEMECHANGED, and its colours are asked for then
/// (`barProc`).
pub fn dress(surface: *Surface) void {
    const self = &surface.overlays.floating_bar;
    const hwnd = self.hwnd orelse return;
    const dark = !SystemColors.isLight(Overlays.terminalBackground(surface));
    if (self.dark == dark) return;
    // One that is refused is not asked for at every placement.
    self.dark = dark;
    const hr = win32.SetWindowTheme(hwnd, if (dark) L("DarkMode_Explorer") else null, null);
    if (hr < 0) log.info("cannot set a floating scroll bar's theme hr=0x{x}", .{@as(u32, @bitCast(hr))});
}

/// For tests: the track's colour, in place of the theme's (`trackColor`),
/// which the test runner may be given none of.
pub var test_track: if (builtin.is_test) ?*const fn (dark: bool) ?win32.COLORREF else void =
    if (builtin.is_test) null else {};

/// Ask the control's theme for its track's colour; whether it says.
fn takeKey(self: *FloatingBar, hwnd: win32.HWND) bool {
    self.key = color: {
        if (builtin.is_test) if (test_track) |answer| break :color answer(self.dark orelse false);
        break :color trackColor(hwnd);
    } orelse return false;
    return true;
}

/// The colour `hwnd`'s theme draws the middle of its track in: drawn once
/// off the screen, as the theme has it as a picture, not as a colour to
/// ask for. Null without a theme.
fn trackColor(hwnd: win32.HWND) ?win32.COLORREF {
    const wide = win32.GetSystemMetrics(win32.SM_CXVSCROLL);
    const r: RECT = .{ .left = 0, .top = 0, .right = wide, .bottom = 4 * wide };
    const theme = win32.OpenThemeData(hwnd, L("SCROLLBAR")) orelse return null;
    defer _ = win32.CloseThemeData(theme);
    const screen = win32.GetDC(null) orelse return null;
    defer _ = win32.ReleaseDC(null, screen);
    const mem = win32.CreateCompatibleDC(screen) orelse return null;
    defer _ = win32.DeleteDC(mem);
    const bitmap = win32.CreateCompatibleBitmap(screen, r.right, r.bottom) orelse return null;
    defer _ = win32.DeleteObject(bitmap);
    const old = win32.SelectObject(mem, bitmap) orelse return null;
    defer _ = win32.SelectObject(mem, old);
    if (win32.DrawThemeBackground(theme, mem, win32.SBP_LOWERTRACKVERT, win32.SCRBS_NORMAL, &r, null) < 0) return null;
    const color = win32.GetPixel(mem, @divTrunc(r.right, 2), @divTrunc(r.bottom, 2));
    return if (color == win32.CLR_INVALID) null else color;
}

/// Cut the first column off a bar of `size`, as the file's comment says.
fn shape(self: *FloatingBar, hwnd: win32.HWND, size: Overlays.Size) void {
    if (std.meta.eql(self.shaped, size)) return;
    // Not tried again at every placement: the line is all that is wrong.
    self.shaped = size;
    const region = win32.CreateRectRgn(1, 0, size.width, size.height) orelse return;
    // The window owns it from then on.
    if (win32.SetWindowRgn(hwnd, region, .FALSE) == 0) _ = win32.DeleteObject(region);
}

/// The terminal of `window` whose floating bar is the control `lparam`
/// names, as WM_VSCROLL does; null for any other window, which another
/// program may name.
pub fn surfaceOf(window: *const Window, lparam: win32.LPARAM) ?*Surface {
    if (lparam == 0) return null;
    const hwnd: win32.HWND = @ptrFromInt(@as(usize, @bitCast(lparam)));
    for (window.tabs.items) |t| {
        var it = t.tree.iterator();
        while (it.next()) |entry| if (entry.view.overlays.floating_bar.hwnd == hwnd) return entry.view;
    }
    return null;
}

/// `msg` to the control `hwnd` for its own procedure.
pub fn callControl(hwnd: win32.HWND, msg: win32.UINT, wparam: win32.WPARAM, lparam: win32.LPARAM) win32.LRESULT {
    return win32.CallWindowProcW(control_proc.?, hwnd, msg, wparam, lparam);
}

/// The control's window procedure, before its own.
fn barProc(
    hwnd: win32.HWND,
    msg: win32.UINT,
    wparam: win32.WPARAM,
    lparam: win32.LPARAM,
) callconv(.winapi) win32.LRESULT {
    App.handler_depth += 1;
    defer App.handler_depth -= 1;
    const surface = Overlays.surfaceOf(hwnd) orelse {
        if (builtin.is_test and msg == win32.WM_DESTROY) Overlays.test_detached += 1;
        return callControl(hwnd, msg, wparam, lparam);
    };
    const self = &surface.overlays.floating_bar;
    switch (msg) {
        win32.WM_MOUSEMOVE => moved(surface, hwnd, .{ .x = win32.xLparam(lparam), .y = win32.yLparam(lparam) }, .bar),

        // A press on it, and its menu: loops its own procedure runs,
        // counted. The bar is whole for them, for a pointer that rested as
        // the thumb came under it too.
        win32.WM_LBUTTONDOWN, win32.WM_LBUTTONDBLCLK, win32.WM_CONTEXTMENU => {
            turn(surface, .bar);
            return ScrollBar.loop(surface, hwnd, msg, wparam, lparam);
        },

        // The terminal's, which is what shows under it.
        win32.WM_MOUSEWHEEL, win32.WM_MOUSEHWHEEL => return win32.SendMessageW(surface.hwnd, msg, wparam, lparam),

        win32.WM_THEMECHANGED => {
            const result = callControl(hwnd, msg, wparam, lparam);
            if (!self.takeKey(hwnd) or (self.shown == .thumb and !Transparency.setKey(hwnd, self.key))) {
                giveUp(surface, "take a new theme's colours");
            }
            return result;
        },

        win32.WM_DESTROY => {
            // Nothing places it any more, nor does it read the terminal
            // again, as an overlay (`Overlays.wndProc`).
            self.hwnd = null;
            self.clock = .{};
            self.shown = .hidden;
            surface.scroll_bar.set = null;
            _ = win32.SetWindowLongPtrW(hwnd, win32.GWLP_USERDATA, 0);
        },

        else => {},
    }
    return callControl(hwnd, msg, wparam, lparam);
}

const testing = std.testing;

test "win32: a floating scroll bar's thumb shows for two seconds from the last move" {
    var c: Clock = .{};
    try testing.expectEqual(null, c.next(1000));
    c.scrolled(1000);
    try testing.expectEqual(Look.thumb, c.look);
    try testing.expectEqual(2000, c.next(1000));
    c.scrolled(2500);
    // From the last move, not the first.
    try testing.expectEqual(1500, c.next(3000));
    c.rest(4499);
    try testing.expectEqual(Look.thumb, c.look);
    c.rest(4500);
    try testing.expectEqual(Look.hidden, c.look);
    try testing.expectEqual(null, c.next(4500));
}

test "win32: a floating scroll bar is whole once the pointer stays on its strip, or on its thumb at once" {
    for ([_]Look{ .hidden, .thumb }) |from| {
        var c: Clock = .{ .look = from, .since = 1000 };
        c.pointerAt(1000, .strip);
        try testing.expectEqual(from, c.look);
        try testing.expectEqual(400, c.next(1000));
        c.pointerAt(1399, .strip);
        try testing.expectEqual(from, c.look);
        // Gone again: it starts over.
        c.pointerAt(1399, .away);
        c.pointerAt(1400, .strip);
        try testing.expectEqual(from, c.look);
        c.pointerAt(1800, .strip);
        try testing.expectEqual(Look.whole, c.look);

        c = .{ .look = from, .since = 1000 };
        c.pointerAt(1000, .bar);
        try testing.expectEqual(Look.whole, c.look);
    }
    // A thumb whose time ends as the pointer waits on the strip stays, to
    // be made whole, rather than go and come back.
    var c: Clock = .{ .look = .thumb, .since = 1000 };
    c.pointerAt(2900, .strip);
    try testing.expectEqual(400, c.next(2900));
    c.rest(3100);
    try testing.expectEqual(Look.thumb, c.look);
    c.pointerAt(3300, .strip);
    try testing.expectEqual(Look.whole, c.look);
}

test "win32: a whole floating scroll bar is its thumb half a second after the pointer left, and then goes" {
    var c: Clock = .{ .look = .whole, .since = 1000 };
    // While the pointer is there, for as long as it is, and asked for.
    for ([_]Place{ .bar, .strip }) |at| {
        c.pointerAt(90_000, at);
        c.rest(90_000);
        try testing.expectEqual(Look.whole, c.look);
        try testing.expectEqual(200, c.next(90_000));
    }
    c.pointerAt(100_000, .away);
    try testing.expectEqual(200, c.next(100_000));
    c.pointerAt(100_400, .away);
    try testing.expectEqual(Look.whole, c.look);
    // Exactly when it is due, not up to a poll later.
    try testing.expectEqual(100, c.next(100_400));
    c.pointerAt(100_500, .away);
    try testing.expectEqual(Look.thumb, c.look);
    // The thumb's two seconds are from here.
    try testing.expectEqual(2000, c.next(100_500));
    c.rest(102_500);
    try testing.expectEqual(Look.hidden, c.look);
}

test "win32: a scroll bar's theme says what colour its track is, the one the control draws it in" {
    // A control is drawn in its theme only where a manifest asks for
    // version 6 of the common controls, as the app's does and the test
    // runner's does not: without it the track is a pattern, light in the
    // dark theme too.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "v6.manifest", .data =
        \\<assembly xmlns="urn:schemas-microsoft-com:asm.v1" manifestVersion="1.0"><dependency><dependentAssembly>
        \\<assemblyIdentity type="win32" name="Microsoft.Windows.Common-Controls" version="6.0.0.0"
        \\ processorArchitecture="*" publicKeyToken="6595b64144ccf1df" language="*"/>
        \\</dependentAssembly></dependency></assembly>
    });
    const path = try tmp.dir.realPathFileAlloc(testing.io, "v6.manifest", alloc);
    defer alloc.free(path);
    const wide = try std.unicode.wtf8ToWtf16LeAllocZ(alloc, path);
    defer alloc.free(wide);
    const context = win32.CreateActCtxW(&.{ .lpSource = wide.ptr });
    try testing.expect(context != win32.INVALID_HANDLE_VALUE);
    defer win32.ReleaseActCtx(context);
    var cookie: usize = 0;
    try testing.expect(win32.ActivateActCtx(context, &cookie).toBool());
    defer _ = win32.DeactivateActCtx(0, cookie);

    // A child, as the app's is: one without a parent draws nothing in the
    // dark theme once another test gave a terminal's own bar its rows.
    const parent = win32.CreateWindowExW(0, L("STATIC"), null, 0, 0, 0, 200, 300, null, null, null, null) orelse
        return error.TestUnexpectedResult;
    defer _ = win32.DestroyWindow(parent);
    const hwnd = win32.CreateWindowExW(0, L("SCROLLBAR"), null, win32.WS_CHILD | win32.SBS_VERT, 0, 0, 20, 200, parent, null, null, null) orelse
        return error.TestUnexpectedResult;
    // The thumb at the top, a small one: the track under it.
    const info: win32.SCROLLINFO = .{ .fMask = win32.SIF_ALL, .nMin = 0, .nMax = 999, .nPage = 50, .nPos = 0 };
    _ = win32.SetScrollInfo(hwnd, win32.SB_CTL, &info, .FALSE);
    // Without a theme, as on a desktop with none, there is none to ask.
    const theme = win32.OpenThemeData(hwnd, L("SCROLLBAR")) orelse return error.SkipZigTest;
    _ = win32.CloseThemeData(theme);
    const light = trackColor(hwnd) orelse return error.TestUnexpectedResult;
    try testing.expect(SystemColors.isLight(light));
    try testing.expectEqual(light, try testTrackDrawn(hwnd));
    try testing.expect(win32.SetWindowTheme(hwnd, L("DarkMode_Explorer"), null) >= 0);
    const dark = trackColor(hwnd) orelse return error.TestUnexpectedResult;
    try testing.expect(!SystemColors.isLight(dark));
    try testing.expectEqual(dark, try testTrackDrawn(hwnd));
}

/// For tests: the colour the control `hwnd` draws its track in, three
/// quarters down.
fn testTrackDrawn(hwnd: win32.HWND) !win32.COLORREF {
    var client: RECT = undefined;
    if (!win32.GetClientRect(hwnd, &client).toBool()) return error.TestUnexpectedResult;
    const screen = win32.GetDC(null) orelse return error.TestUnexpectedResult;
    defer _ = win32.ReleaseDC(null, screen);
    const mem = win32.CreateCompatibleDC(screen) orelse return error.TestUnexpectedResult;
    defer _ = win32.DeleteDC(mem);
    const bitmap = win32.CreateCompatibleBitmap(screen, client.right, client.bottom) orelse return error.TestUnexpectedResult;
    defer _ = win32.DeleteObject(bitmap);
    const old = win32.SelectObject(mem, bitmap) orelse return error.TestUnexpectedResult;
    defer _ = win32.SelectObject(mem, old);
    _ = win32.SendMessageW(hwnd, win32.WM_PRINTCLIENT, @intFromPtr(mem), win32.PRF_CLIENT);
    return win32.GetPixel(mem, @divTrunc(client.right, 2), @divTrunc(client.bottom * 3, 4));
}
