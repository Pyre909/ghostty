//! The tab bar as the frame's title bar (`windows-titlebar-style = tabs`),
//! as `gtk-titlebar-style = tabs` merges the two on GTK. The caption
//! stays Windows' own, with its minimize, maximize and close buttons, and
//! the client area is made to reach under it (measured on build 26300):
//!
//! - WM_NCCALCSIZE takes the caption off the frame's top, and the frame
//!   is extended over the bar (`Mica.apply`): DWM then draws its buttons
//!   there, over whatever has alpha 0. Those buttons, their colours under
//!   the pointer and the pop-up over the maximize button stay DWM's, which
//!   answers for them first (DwmDefWindowProc).
//! - The bar ends where the buttons begin (`buttons`). The frame paints
//!   their place alpha 0, which shows the caption: Mica, or the colour the
//!   caption is given, the bar's own (`Window.syncCaption`). Without either
//!   it showed black.
//! - A maximized frame reaches over its monitor's edges by its sizing
//!   border. DWM answers for its buttons only while the client area starts
//!   at the frame's top, so there it does too, with the bar that much
//!   further down (`top`).
//! - The bar's empty part is the caption's: the bar lets the pointer
//!   through to the frame there (`through`), which answers HTCAPTION, so
//!   that Windows drags, maximizes and snaps the window by it. Windows
//!   opens no window menu there by itself, so the frame does (`menu`).
//!
//! https://learn.microsoft.com/en-us/windows/win32/dwm/customframe
const std = @import("std");
const builtin = @import("builtin");

const win32 = @import("win32.zig");
const Canvas = @import("Canvas.zig");
const ContextMenu = @import("ContextMenu.zig");
const TabBar = @import("TabBar.zig");
const Window = @import("Window.zig");

const log = std.log.scoped(.win32);

/// Whether `window`'s frame is to have the tab bar as its title bar: as
/// `windows-titlebar-style` asks, if it has a title bar and a bar.
pub fn wanted(window: *const Window) bool {
    if (window.quick or window.bar.hwnd == null or !window.isDecorated()) return false;
    return window.app.config.@"windows-titlebar-style" == .tabs;
}

/// How high the frame's sizing border is at its top, where Windows leaves
/// it out of the client area of a frame with a caption.
fn border(window: *const Window) i32 {
    const dpi = Window.dpiOf(window.app, window.hwnd);
    return win32.GetSystemMetricsForDpi(win32.SM_CYSIZEFRAME, dpi) +
        win32.GetSystemMetricsForDpi(win32.SM_CXPADDEDBORDER, dpi);
}

/// How far down the client area the bar starts: past what a maximized
/// frame has over its monitor's edge.
pub fn top(window: *const Window) i32 {
    if (!window.titleTabs() or !win32.IsZoomed(window.hwnd).toBool()) return 0;
    return border(window);
}

/// For tests: how wide the buttons' place is, in place of DWM's answer.
pub var test_buttons: if (builtin.is_test) ?i32 else void = if (builtin.is_test) null else {};

/// Whether `buttons` has said once that DWM did not answer.
var buttons_failed_logged = false;

/// How wide the place of Windows' buttons is, from the client area's right
/// edge. DWM is asked each time: before the frame first shows it answers
/// for 96 DPI (measured), so the frame asks again as it paints
/// (`follow`). Should DWM not answer, or answer nothing, three buttons as
/// wide as a caption's.
pub fn buttons(window: *const Window) i32 {
    if (builtin.is_test) if (test_buttons) |width| return width;
    const hwnd = window.hwnd;
    var bounds: win32.RECT = undefined;
    const hr = win32.DwmGetWindowAttribute(hwnd, win32.DWMWA_CAPTION_BUTTON_BOUNDS, &bounds, @sizeOf(win32.RECT));
    var frame: win32.RECT = undefined;
    var client: win32.RECT = undefined;
    if (hr >= 0 and bounds.right > bounds.left and
        win32.GetWindowRect(hwnd, &frame).toBool() and win32.GetClientRect(hwnd, &client).toBool())
    {
        // In the frame's own coordinates, its invisible borders with it.
        var left: win32.POINT = .{ .x = frame.left + bounds.left, .y = frame.top };
        if (win32.ScreenToClient(hwnd, &left).toBool()) return std.math.clamp(client.right - left.x, 0, client.right);
    }
    if (hr < 0 and !buttons_failed_logged) {
        buttons_failed_logged = true;
        log.warn("cannot read where a window's buttons are hr=0x{x}", .{@as(u32, @bitCast(hr))});
    }
    return 3 * win32.GetSystemMetricsForDpi(win32.SM_CXSIZE, Window.dpiOf(window.app, hwnd));
}

/// The frame's WM_NCCALCSIZE with wParam TRUE: as Windows works the client
/// area out, but from the frame's top, over the caption.
pub fn calcSize(hwnd: win32.HWND, wparam: win32.WPARAM, lparam: win32.LPARAM) win32.LRESULT {
    const params: *win32.NCCALCSIZE_PARAMS = @ptrFromInt(@as(usize, @bitCast(lparam)));
    const frame_top = params.rgrc[0].top;
    const result = win32.DefWindowProcW(hwnd, win32.WM_NCCALCSIZE, wparam, lparam);
    params.rgrc[0].top = frame_top;
    return result;
}

/// What DWM answers to the frame's `msg` for its buttons: whether the
/// pointer is on one, and what they show under it. Null for what it leaves
/// to the frame.
pub fn forButtons(hwnd: win32.HWND, msg: win32.UINT, wparam: win32.WPARAM, lparam: win32.LPARAM) ?win32.LRESULT {
    var result: win32.LRESULT = 0;
    return if (win32.DwmDefWindowProc(hwnd, msg, wparam, lparam, &result).toBool()) result else null;
}

/// The frame's WM_NCHITTEST: DWM's buttons, then Windows' borders, and
/// of the client area what is above the terminals is the caption, less the
/// sizing border along the top of a frame that is not maximized.
pub fn hitTest(window: *const Window, wparam: win32.WPARAM, lparam: win32.LPARAM) win32.LRESULT {
    const hwnd = window.hwnd;
    if (forButtons(hwnd, win32.WM_NCHITTEST, wparam, lparam)) |hit| return hit;
    const hit = win32.DefWindowProcW(hwnd, win32.WM_NCHITTEST, wparam, lparam);
    if (hit != win32.HTCLIENT) return hit;
    var at: win32.POINT = .{ .x = win32.xLparam(lparam), .y = win32.yLparam(lparam) };
    if (!win32.ScreenToClient(hwnd, &at).toBool() or at.y >= window.barBottom()) return hit;
    return if (onBorder(window, at.y)) win32.HTTOP else win32.HTCAPTION;
}

/// Whether `y`, in the client area, is on the sizing border along the top
/// of the frame, which a maximized one has over its monitor's edge.
fn onBorder(window: *const Window, y: i32) bool {
    return !win32.IsZoomed(window.hwnd).toBool() and y < border(window);
}

/// Whether the bar lets the pointer at `at`, on the bar, through to the
/// frame: where no tab and no "+" is, and on the frame's border. Not
/// while a button is held on it (its capture), as a tab dragged along the
/// bar, or to this one from another window's, is still over the bar
/// there (`TabBar.Bar.barAt`).
pub fn through(window: *const Window, at: win32.POINT, hit: TabBar.Hit) bool {
    if (!window.titleTabs() or win32.GetCapture() != null) return false;
    return hit == .none or onBorder(window, at.y);
}

/// The room the bar's tabs leave free before the buttons, so that there is
/// always some caption to drag the window by, as wide as "+".
pub fn grip(window: *const Window, m: TabBar.Metrics) i32 {
    return if (window.titleTabs()) m.plus else 0;
}

/// The least the client area may be across, for the buttons, the grip,
/// "+" and one tab.
pub fn least(window: *const Window) i32 {
    if (!window.titleTabs()) return 0;
    const m: TabBar.Metrics = .init(Window.dpiOf(window.app, window.hwnd));
    return buttons(window) + grip(window, m) + m.plus + m.tab_min;
}

/// Before the frame paints: place the bar again if the buttons' place is
/// no longer what the bar leaves free (`buttons`).
pub fn follow(window: *Window) void {
    if (!window.titleTabs()) return;
    const bar = window.bar.hwnd orelse return;
    var client: win32.RECT = undefined;
    var place: win32.RECT = undefined;
    if (!win32.GetClientRect(window.hwnd, &client).toBool() or !win32.GetClientRect(bar, &place).toBool()) return;
    if (place.right != @max(0, client.right - buttons(window))) window.placeBar();
}

/// Paint what the bar leaves of the caption's place alpha 0, for the
/// caption to show there: black, as GDI writes.
pub fn paint(window: *const Window, hdc: win32.HDC) void {
    if (!window.titleTabs()) return;
    var r: win32.RECT = undefined;
    if (!win32.GetClientRect(window.hwnd, &r).toBool()) return;
    r.bottom = window.barBottom();
    Canvas.fillGdi(hdc, r, 0);
}

/// A right click on the caption: the window's menu, at `lparam`, a point
/// on the screen, with its items as Windows shows them for the frame as
/// it is, as DefWindowProcW opens it on a caption it draws. The item
/// chosen goes to the frame as Windows sends it.
pub fn menu(window: *Window, lparam: win32.LPARAM) void {
    const hwnd = window.hwnd;
    const system = win32.GetSystemMenu(hwnd, .FALSE) orelse return;
    const zoomed = win32.IsZoomed(hwnd).toBool();
    for ([_]struct { win32.WPARAM, bool }{
        .{ win32.SC_RESTORE, zoomed },
        .{ win32.SC_MOVE, !zoomed },
        .{ win32.SC_SIZE, !zoomed },
        .{ win32.SC_MINIMIZE, true },
        .{ win32.SC_MAXIMIZE, !zoomed },
    }) |item| _ = win32.EnableMenuItem(system, @intCast(item[0]), if (item[1]) win32.MF_ENABLED else win32.MF_GRAYED);
    const id = ContextMenu.track(system, hwnd, .{ .x = win32.xLparam(lparam), .y = win32.yLparam(lparam) });
    // The menu's loop may have seen the window go.
    if (id != 0) _ = win32.PostMessageW(hwnd, win32.WM_SYSCOMMAND, id, lparam);
}
