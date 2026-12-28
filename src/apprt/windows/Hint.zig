//! The hint an empty field shows, such as "Find…": the search bar's, the
//! command palette's and the tab overview's, drawn by the field's subclass.
//!
//! An EDIT draws the one EM_SETCUEBANNER gives it, but in #575757 whatever
//! the field's ground is, and no message changes that. On the dark grounds
//! here that is a contrast of 1.4 to 2.4 to 1, hard to read, where 4.5 to 1
//! is asked of text. So it is given none. UI Automation asks for it
//! (EM_GETCUEBANNER) and tells a screen reader, which has nothing else that
//! says what the field is for, so that is answered here: an empty field's
//! UIA_HelpTextPropertyId was the answer, and empty without one (measured
//! with an IUIAutomation client, build 26300).
//!
//! Ref: https://www.w3.org/TR/WCAG22/#contrast-minimum

const std = @import("std");
const builtin = @import("builtin");

const win32 = @import("win32.zig");
const Overlays = @import("Overlays.zig");
const Question = @import("dialog.zig").Question;
const SearchBar = @import("SearchBar.zig");

const Hint = @This();

/// The text, in the user's language.
question: Question = .{},
text: ?win32.LPCWSTR = null,
/// The field an input method is composing in. The words are not in the
/// field yet: the input method shows them, over where the hint is.
composing: ?win32.HWND = null,

/// Give the field `edit` the hint `msgid` in the user's language.
pub fn set(self: *Hint, edit: win32.HWND, comptime msgid: [:0]const u8) void {
    self.text = self.question.one(msgid);
    if (self.composing == edit) self.composing = null;
}

/// Whether the message has the field draw itself, so that `paint` is to be
/// asked first.
pub fn isPaint(msg: win32.UINT) bool {
    return msg == win32.WM_PAINT or msg == win32.WM_PRINTCLIENT;
}

/// Draw the field `edit` for one of the messages of `isPaint`, if it is
/// empty: the hint in `color` on `ground`, where the EDIT puts its text.
/// Whether it did; the message is the EDIT's else. With the focus in the
/// field as without, as on GTK and macOS, and not while an input method
/// composes in it, as on GTK.
pub fn paint(
    self: *const Hint,
    edit: win32.HWND,
    msg: win32.UINT,
    wparam: win32.WPARAM,
    ground: win32.COLORREF,
    color: win32.COLORREF,
) bool {
    const text = self.text orelse return false;
    if (win32.GetWindowTextLengthW(edit) != 0) return false;
    var client: win32.RECT = undefined;
    if (!win32.GetClientRect(edit, &client).toBool()) return false;

    var ps: win32.PAINTSTRUCT = undefined;
    const own = msg == win32.WM_PAINT;
    const hdc = (if (own) win32.BeginPaint(edit, &ps) else @as(?win32.HDC, @ptrFromInt(wparam))) orelse return false;
    defer if (own) {
        _ = win32.EndPaint(edit, &ps);
    };
    SearchBar.fill(hdc, client, ground);
    if (self.composing == edit) return true;
    var at = client;
    _ = win32.SendMessageW(edit, win32.EM_GETRECT, 0, @bitCast(@intFromPtr(&at)));
    const font: ?win32.HGDIOBJ = @ptrFromInt(@as(usize, @bitCast(win32.SendMessageW(edit, win32.WM_GETFONT, 0, 0))));
    Overlays.drawText(hdc, font, std.mem.span(text), at, color, win32.DT_SINGLELINE | win32.DT_NOPREFIX);
    return true;
}

/// For tests: how often a field was given a hint of Windows' own.
pub var test_banners: if (builtin.is_test) usize else void = if (builtin.is_test) 0 else {};

/// What the field `edit`, an EDIT of the procedure `proc`, answers to a
/// message that concerns its hint, or null: the message is the field's.
pub fn answer(
    self: *Hint,
    proc: win32.WNDPROC,
    edit: win32.HWND,
    msg: win32.UINT,
    wparam: win32.WPARAM,
    lparam: win32.LPARAM,
) ?win32.LRESULT {
    if (builtin.is_test and msg == win32.EM_SETCUEBANNER) test_banners += 1;
    switch (msg) {
        win32.EM_GETCUEBANNER => return self.give(wparam, lparam),
        // The EDIT draws itself at both, empty.
        win32.WM_SETFOCUS, win32.WM_KILLFOCUS => {
            const result = win32.CallWindowProcW(proc, edit, msg, wparam, lparam);
            changed(edit);
            return result;
        },
        win32.WM_IME_STARTCOMPOSITION => self.composing = edit,
        win32.WM_IME_ENDCOMPOSITION => self.composing = null,
        else => return null,
    }
    changed(edit);
    return null;
}

/// EM_GETCUEBANNER: the hint into the `lparam` characters at `wparam`, as
/// much as goes in before the NUL. Whether there is one, as the EDIT
/// answers for its own, cut off or not.
fn give(self: *const Hint, wparam: win32.WPARAM, lparam: win32.LPARAM) win32.LRESULT {
    const text = std.mem.span(self.text orelse return 0);
    if (wparam == 0) return 0;
    const room = std.math.cast(usize, lparam) orelse 0;
    if (room > 0) {
        const to: [*]align(1) u16 = @ptrFromInt(wparam);
        const len = @min(text.len, room - 1);
        @memcpy(to[0..len], text[0..len]);
        to[len] = 0;
    }
    return 1;
}

/// The field `edit` may be empty now: its text changed (EN_CHANGE), or it
/// drew itself. The EDIT draws the last letter's end at once and with no
/// WM_PAINT for `paint` to answer, so the hint is drawn at once too, before
/// the field without it can reach the screen.
pub fn changed(edit: win32.HWND) void {
    if (win32.GetWindowTextLengthW(edit) != 0) return;
    _ = win32.RedrawWindow(edit, null, null, win32.RDW_INVALIDATE | win32.RDW_UPDATENOW);
}
