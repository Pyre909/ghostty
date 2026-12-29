//! The look of the app's own dialogs, which follow their window's light or
//! dark mode, as its title bar and the command palette do. Windows draws a
//! dialog light whatever its title bar's mode is; a dark one is made of two
//! parts:
//!
//! - A dialog asks what its body, texts and fields are drawn in
//!   (WM_CTLCOLORDLG and the messages like it), and gets the search bar's
//!   dark colours (`color`).
//!   https://learn.microsoft.com/en-us/windows/win32/dlgbox/wm-ctlcolordlg
//! - Its buttons, its list and its scroll bars are drawn by the visual
//!   style, which has dark ones under classes of their own (`setTheme`).
//!   The classes are not documented, as `CommandPalette.applyListTheme`
//!   says of the one it takes. A Windows without one draws that control
//!   light, in black on white, still to be read; all but a check box, whose
//!   text would be black on the dark body (`darkCheckBox`).
//!
//! A light dialog is as Windows draws it, and so is one under a contrast
//! theme, whose colours Windows gives every part itself.

const DialogLook = @This();

const std = @import("std");
const builtin = @import("builtin");

const win32 = @import("win32.zig");
const SearchBar = @import("SearchBar.zig");
const SystemColors = @import("SystemColors.zig");

const L = win32.L;
const log = std.log.scoped(.win32);

/// Whether the body is dark.
dark: bool = false,
/// The body's brush and a field's, made for the first dark body and kept
/// while the dialog is open.
ground: ?win32.HBRUSH = null,
field: ?win32.HBRUSH = null,

pub fn deinit(self: *DialogLook) void {
    if (self.ground) |b| _ = win32.DeleteObject(b);
    if (self.field) |b| _ = win32.DeleteObject(b);
    self.* = .{};
}

/// Give the dialog `hwnd` the frames' mode, dark or not: its title bar and
/// its body. Called as it opens and as the mode or the contrast theme
/// changes.
pub fn apply(self: *DialogLook, hwnd: win32.HWND, dark_frame: bool) void {
    darkTitleBar(hwnd, dark_frame);
    const dark = dark_frame and SystemColors.contrast() == null and self.makeBrushes();
    if (dark == self.dark) return;
    self.dark = dark;

    var next = win32.GetWindow(hwnd, win32.GW_CHILD);
    while (next) |control| : (next = win32.GetWindow(control, win32.GW_HWNDNEXT)) {
        // Only a list with a field answers this. The list that opens is a
        // window of its own.
        var info: win32.COMBOBOXINFO = std.mem.zeroes(win32.COMBOBOXINFO);
        info.cbSize = @sizeOf(win32.COMBOBOXINFO);
        if (win32.GetComboBoxInfo(control, &info).toBool()) {
            setTheme(control, if (dark) L("DarkMode_CFD") else null);
            if (info.hwndList) |list| setTheme(list, if (dark) L("DarkMode_Explorer") else null);
            continue;
        }

        setTheme(control, if (dark) L("DarkMode_Explorer") else null);
        plainFrame(control, dark);
        if (dark and isCheckBox(control)) darkCheckBox(control);
    }
    _ = win32.RedrawWindow(hwnd, null, null, win32.RDW_INVALIDATE | win32.RDW_ERASE | win32.RDW_ALLCHILDREN);
}

fn setTheme(control: win32.HWND, class: ?win32.LPCWSTR) void {
    const hr = win32.SetWindowTheme(control, class, null);
    if (hr < 0) log.info("cannot set a dialog control's theme hr=0x{x}", .{@as(u32, @bitCast(hr))});
}

/// Give a field a plain frame in place of its edge, or the edge back. A
/// dialog turns a field's WS_BORDER into the edge, which the class of the
/// dark scroll bar draws nearly white.
fn plainFrame(control: win32.HWND, plain: bool) void {
    const frame: isize = win32.WS_BORDER;
    const edge: isize = win32.WS_EX_CLIENTEDGE;
    const style = win32.GetWindowLongPtrW(control, win32.GWL_STYLE);
    const ex_style = win32.GetWindowLongPtrW(control, win32.GWL_EXSTYLE);
    if (if (plain) ex_style & edge == 0 else style & frame == 0) return;
    _ = win32.SetWindowLongPtrW(control, win32.GWL_STYLE, if (plain) style | frame else style & ~frame);
    _ = win32.SetWindowLongPtrW(control, win32.GWL_EXSTYLE, if (plain) ex_style & ~edge else ex_style | edge);
    _ = win32.SetWindowPos(control, null, 0, 0, 0, 0, win32.SWP_NOMOVE | win32.SWP_NOSIZE | win32.SWP_NOZORDER | win32.SWP_NOACTIVATE | win32.SWP_FRAMECHANGED);
}

fn isCheckBox(control: win32.HWND) bool {
    if (win32.SendMessageW(control, win32.WM_GETDLGCODE, 0, 0) & win32.DLGC_BUTTON == 0) return false;
    return win32.GetWindowLongPtrW(control, win32.GWL_STYLE) & win32.BS_TYPEMASK == win32.BS_AUTOCHECKBOX;
}

/// A check box's text is drawn by the visual style, which does not ask for
/// its colour. The dark class of older builds of Windows 11 draws it black,
/// as wxWidgets says in `CommonDialogChild` of its darkmode.cpp; there the
/// box is drawn without a visual style, as wxWidgets has other buttons,
/// and then in the colour the dialog gives (`color`).
/// https://github.com/wxWidgets/wxWidgets/blob/083d5055dde8f8c098bfe93e07b961534952bf4b/src/msw/darkmode.cpp
fn darkCheckBox(control: win32.HWND) void {
    if (keepsStyle(themedText(control))) return;
    const none = L("");
    const hr = win32.SetWindowTheme(control, none, none);
    if (hr < 0) log.warn("cannot take a check box's theme off hr=0x{x}", .{@as(u32, @bitCast(hr))});
}

/// Whether a check box whose visual style draws its text in `ink` keeps
/// it on the dark ground: a light text, of any hue.
fn keepsStyle(ink: ?win32.COLORREF) bool {
    return SystemColors.isLight(ink orelse return false);
}

/// For tests: the colour to answer for the one a check box's text has.
pub var test_check_text: if (builtin.is_test) ?win32.COLORREF else void = if (builtin.is_test) null else {};

/// The colour the visual style draws a check box's text in, null when it
/// does not say.
fn themedText(control: win32.HWND) ?win32.COLORREF {
    if (builtin.is_test) if (test_check_text) |ink| return ink;
    const theme = win32.OpenThemeData(control, L("Button")) orelse return null;
    defer _ = win32.CloseThemeData(theme);
    var ink: win32.COLORREF = 0;
    const hr = win32.GetThemeColor(theme, win32.BP_CHECKBOX, win32.CBS_UNCHECKEDNORMAL, win32.TMT_TEXTCOLOR, &ink);
    return if (hr < 0) null else ink;
}

fn makeBrushes(self: *DialogLook) bool {
    const colors: SearchBar.Colors = .of(true);
    if (self.ground == null) self.ground = win32.CreateSolidBrush(colors.bar);
    if (self.field == null) self.field = win32.CreateSolidBrush(colors.field);
    if (self.ground != null and self.field != null) return true;
    log.warn("CreateSolidBrush failed, a dialog stays light", .{});
    return false;
}

/// What the dialog's procedure returns to a message that asks what a part
/// of a dark body is drawn in; null for any other message, and for a light
/// body, which Windows draws.
pub fn color(self: *const DialogLook, msg: win32.UINT, wparam: win32.WPARAM) ?isize {
    if (!self.dark) return null;
    const colors: SearchBar.Colors = .of(true);
    const back, const brush = switch (msg) {
        // A field that is only read asks as a text does.
        win32.WM_CTLCOLORDLG, win32.WM_CTLCOLORSTATIC, win32.WM_CTLCOLORBTN => .{ colors.bar, self.ground },
        win32.WM_CTLCOLOREDIT, win32.WM_CTLCOLORLISTBOX => .{ colors.field, self.field },
        else => return null,
    };
    const hdc: win32.HDC = @ptrFromInt(wparam);
    _ = win32.SetTextColor(hdc, colors.text);
    _ = win32.SetBkColor(hdc, back);
    return @bitCast(@intFromPtr(brush.?));
}

/// Give a dialog's title bar the frames' mode, dark or not.
fn darkTitleBar(hwnd: win32.HWND, dark: bool) void {
    const value: win32.BOOL = if (dark) .TRUE else .FALSE;
    const hr = win32.DwmSetWindowAttribute(
        hwnd,
        win32.DWMWA_USE_IMMERSIVE_DARK_MODE,
        &value,
        @sizeOf(win32.BOOL),
    );
    if (hr < 0) {
        log.warn("cannot set a dialog's mode dark={} hr=0x{x}", .{ dark, @as(u32, @bitCast(hr)) });
    }
}

test "win32: a dark dialog's check box keeps a visual style whose text is light" {
    for ([_]struct { ?win32.COLORREF, bool }{
        .{ null, false },
        .{ 0, false },
        .{ win32.rgb(0x57, 0x57, 0x57), false },
        .{ win32.rgb(0, 0, 0xff), false },
        .{ win32.rgb(0xff, 0xff, 0), true },
        .{ win32.rgb(0xff, 0xff, 0xff), true },
    }) |case| {
        errdefer std.debug.print("{?x}\n", .{case[0]});
        try std.testing.expectEqual(case[1], keepsStyle(case[0]));
    }
}
