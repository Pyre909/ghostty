//! How far a frame reaches over its tab bar, and Mica behind the bar.
//!
//! With `windows-titlebar-style = tabs` the bar is the title bar
//! (TitleBar.zig), and the frame reaches over it for as long as it is, as
//! DWM draws the caption's buttons there: transparent or opaque, under any
//! theme, Mica behind it or not.
//!
//! Any other bar is reached over only for Mica: an opaque frame has it
//! behind its tab bar, as behind its title bar, from Windows 11 22H2
//! (`Transparency.backdrop_build`). DWM gives an opaque frame's caption
//! Mica by itself; for the tab bar, what was measured (build 26300) to
//! take:
//!
//! - The frame asks for Mica (DWMSBT_MAINWINDOW) and extends its frame
//!   over the bar (DwmExtendFrameIntoClientArea). Where the bar then draws
//!   alpha 0 the caption's Mica shows through, in the caption's colour,
//!   active and inactive. Extended under the default backdrop, the frame
//!   showed black, its caption with it; asked for Mica alone, the caption
//!   showed as before.
//! - GDI writes alpha 0, so what it draws there comes out added to the
//!   Mica (#3A3A3A showed #545C5F): the bar draws into a buffer whose
//!   pixels in the bar's own colour are then made transparent and the rest
//!   opaque (`keyOut`). Text's antialiased edges, blended with the bar's
//!   colour, stay opaque, in a colour close to the Mica's.
//! - Its title field, a child window there, is layered with alpha 255
//!   (`Transparency.layer`), as a transparent frame's chrome is.
//!
//! No Mica (`wanted`) under `window-theme = ghostty`, whose caption and bar
//! are in its own colours, or a contrast theme; nor for a transparent
//! frame, whose backdrop is `background-blur`'s (Transparency.zig); nor
//! without a title bar, or in the quick terminal, a pop-up; nor while the
//! tab overview is open, where it covers the bar: such a frame keeps the
//! default backdrop until it first has Mica behind its bar.
const std = @import("std");
const builtin = @import("builtin");

const win32 = @import("win32.zig");
const SystemColors = @import("SystemColors.zig");
const Transparency = @import("Transparency.zig");
const Window = @import("Window.zig");

const log = std.log.scoped(.win32);

/// Have `window`'s frame reach over its tab bar where the bar is the title
/// bar, or has Mica behind it, and give or take that Mica, as its bar,
/// theme, decoration and tab overview now ask (`wanted`). The backdrop is
/// asked for as the bar first is to have Mica, and then kept while the
/// frame is opaque, with buffered painting for its bar
/// (`Transparency.startBufferedPaint`): a frame that never does keeps the
/// default. The reach follows the bar. A failed call leaves
/// `Window.backdrop` and `Window.reach` as they were, so the next
/// layout tries again, and is said once for the process: a DWM that
/// refuses would refuse at every WM_SIZE of a resize. Called after every
/// layout and theme change.
pub fn apply(window: *Window) void {
    // Only in tests that answer for DWM: the others' frames keep the
    // default, as they did before.
    if (builtin.is_test and test_extend == null) return;
    // As the title bar the bar is reached over whatever is behind it
    // (TitleBar.zig), in a transparent frame too. A frame gives that up
    // when it is the title bar no longer, one refused Mica as well.
    const title = window.titleTabs();
    const had = window.backdrop == .mica;
    const mica = wanted(window) and (had or ask(window));
    const top = if (mica or title) window.barBottom() else 0;
    // As it is, unless left extended under another backdrop: a frame
    // DWM would not take the reach from as it turned transparent
    // (`leave`) asks for Mica again on turning opaque.
    if (top == window.reach and mica == window.over_mica and (had or !mica)) return;
    // For the bar, with no Mica behind it either (`TabBar.paintReached`);
    // without it, the bar is painted as well as it can be.
    if (top > 0 and !window.transparent) _ = Transparency.startBufferedPaint(window);
    if (extend(window.hwnd, top)) reaches(window, top, mica);
}

/// Ask DWM for Mica as `window`'s backdrop, and start the buffered
/// painting its bar needs over it; whether it has both.
fn ask(window: *Window) bool {
    if (!Transparency.startBufferedPaint(window)) return false;
    const hr = Transparency.askBackdrop(window.hwnd, .mica);
    if (hr < 0) {
        refused(.backdrop, hr);
        return false;
    }
    window.backdrop = .mica;
    return true;
}

/// DWM took `top` as the reach of `window`'s frame over its bar, with
/// Mica behind it if `mica`: record it, and draw the bar again.
fn reaches(window: *Window, top: i32, mica: bool) void {
    window.reach = top;
    window.over_mica = mica;
    layerField(window);
    window.bar.invalidate();
}

/// Whether what is drawn in `window`'s bar shows with the alpha it is
/// drawn with, 0 for GDI's: the frame reaches over it. Not in a transparent
/// frame, whose bar is layered.
pub fn barHasAlpha(window: *const Window) bool {
    return window.reach > 0 and !window.transparent;
}

/// Layer the title field open in `window`'s bar, if there is one, where
/// GDI's text would show added to what is behind the bar.
pub fn layerField(window: *const Window) void {
    if (!barHasAlpha(window)) return;
    if (window.bar.editor.edit) |edit| _ = Transparency.layer(edit);
}

/// If `window`'s frame reaches over its bar, or is to, take the reach away
/// and give it back; what DWM answered, not logged
/// (`Window.askDwmAgain`). After a reset of the graphics driver DWM was
/// measured showing black there instead of Mica until the reach changes:
/// the same one asked for again does nothing. What DWM refuses of it is to
/// be asked again. Until it gives the reach back the bar is drawn without
/// Mica, and the next layout asks as well (`apply`).
pub fn composedAgain(window: *Window) win32.HRESULT {
    const title = window.titleTabs();
    if (!title and (window.transparent or window.backdrop != .mica)) return win32.S_OK;
    if (window.reach != 0) {
        const hr = askExtend(window.hwnd, 0);
        if (hr < 0) return hr;
        reaches(window, 0, false);
    }
    const mica = wanted(window) and window.backdrop == .mica;
    if (!mica and !title) return win32.S_OK;
    const top = window.barBottom();
    const hr = askExtend(window.hwnd, top);
    if (hr >= 0) reaches(window, top, mica);
    return hr;
}

/// Mica goes from behind the bar, and with it the frame's reach over one
/// that is not the title bar, as `window` turns transparent
/// (`Window.setTransparent`): a transparent frame's backdrop is
/// `background-blur`'s (`Transparency.applyBlur`), which replaces Mica, and
/// its bar is layered, with the title field in it. Left extended, logged,
/// if DWM refuses; the next layout asks again (`apply`).
pub fn leave(window: *Window) void {
    if (window.over_mica) {
        const top = if (window.titleTabs()) window.reach else 0;
        if (top == window.reach or extend(window.hwnd, top)) {
            window.reach = top;
            window.over_mica = false;
        }
    }
    if (window.bar.editor.edit) |edit| _ = Transparency.unlayer(edit);
}

const Request = enum { backdrop, reach };

/// What `refused` has said once that DWM refused.
var refused_logged: std.EnumSet(Request) = .empty;

fn refused(what: Request, hr: win32.HRESULT) void {
    if (refused_logged.contains(what)) return;
    refused_logged.insert(what);
    const code: u32 = @bitCast(hr);
    switch (what) {
        .backdrop => log.warn("cannot set a window's backdrop to Mica, so its tab bar shows none behind it hr=0x{x}", .{code}),
        .reach => log.warn("cannot change how far a window's frame reaches over its tab bar, so its caption buttons or the Mica there are wrong hr=0x{x}", .{code}),
    }
}

/// Whether Mica is to show behind the tab bar. The quick terminal is a
/// pop-up with no title bar, whatever `window-decoration` says
/// (`Window.isDecorated` reads only that). The tab overview covers the
/// bar, but not one that is the title bar.
fn wanted(window: *const Window) bool {
    if (window.transparent or Transparency.build() < Transparency.backdrop_build) return false;
    if (window.frame_colors != null or window.quick) return false;
    // A contrast theme has nothing see-through, and DWM fills the frame
    // over the bar in the caption's colour, which is no pair with the bar's.
    if (SystemColors.contrast() != null) return false;
    if (!window.isDecorated() or (window.overview.open and !window.titleTabs())) return false;
    return window.barHeight() > 0;
}

/// For tests: answers in place of DwmExtendFrameIntoClientArea, given the
/// frame and the top margin; whether DWM took it. Mica is applied in tests
/// only while it is set (`apply`).
pub var test_extend: if (builtin.is_test) ?*const fn (win32.HWND, i32) bool else void =
    if (builtin.is_test) null else {};

/// Extend `frame` `top` pixels into its client area; whether DWM took it,
/// said by `refused` if not.
fn extend(frame: win32.HWND, top: i32) bool {
    const hr = askExtend(frame, top);
    if (hr >= 0) return true;
    refused(.reach, hr);
    return false;
}

/// As `extend`; what DWM answered.
fn askExtend(frame: win32.HWND, top: i32) win32.HRESULT {
    if (builtin.is_test) if (test_extend) |answer| return if (answer(frame, top)) win32.S_OK else win32.E_FAIL;
    const margins: win32.MARGINS = .{ .cxLeftWidth = 0, .cxRightWidth = 0, .cyTopHeight = top, .cyBottomHeight = 0 };
    return win32.DwmExtendFrameIntoClientArea(frame, &margins);
}

/// Make `pixels`, a buffer's rows of 32-bit BGRA, `row` pixels apart, of
/// which the first `width` are drawn, ready to show over Mica: a pixel in
/// `key` transparent (0, premultiplied), any other opaque.
pub fn keyOut(pixels: []u32, row: usize, width: usize, key: win32.COLORREF) void {
    std.debug.assert(width <= row);
    // A COLORREF is 0x00BBGGRR; a BGRA pixel read as a u32 is 0xAARRGGBB.
    const k: u32 = ((key & 0xFF) << 16) | (key & 0xFF00) | ((key >> 16) & 0xFF);
    var start: usize = 0;
    while (start + width <= pixels.len) : (start += row) {
        for (pixels[start..][0..width]) |*p| {
            p.* = if (p.* & 0x00FF_FFFF == k) 0 else p.* | 0xFF00_0000;
        }
    }
}

test "win32: over Mica the bar's colour is transparent, all else opaque" {
    const testing = std.testing;
    const key = win32.rgb(0x1F, 0x2E, 0x3D);
    // Two rows of three drawn pixels, four apart. GDI left alpha 0, or
    // anything at all: it is set either way.
    var pixels = [_]u32{
        0x001F2E3D, 0x00FFFFFF, 0x7F1F2E3D, 0x12345678,
        0x003D2E1F, 0x00000000, 0x001F2E3D, 0x001F2E3D,
    };
    keyOut(&pixels, 4, 3, key);
    try testing.expectEqualSlices(u32, &.{
        0x00000000, 0xFFFFFFFF, 0x00000000, 0x12345678,
        // The channels the other way round is another colour; black is
        // opaque black.
        0xFF3D2E1F, 0xFF000000, 0x00000000, 0x001F2E3D,
    }, &pixels);
}
