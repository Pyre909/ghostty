//! The hint an empty field shows, such as "Find…": the search bar's, the
//! command palette's and the tab overview's, drawn by the field's subclass.
//!
//! An EDIT draws the one EM_SETCUEBANNER gives it, but in #575757 whatever
//! the field's ground is, and no message changes that. On the dark grounds
//! here that is a contrast of 1.4 to 2.4 to 1, hard to read, where 4.5 to 1
//! is asked of text.
//!
//! Ref: https://www.w3.org/TR/WCAG22/#contrast-minimum

const std = @import("std");

const win32 = @import("win32.zig");
const Overlays = @import("Overlays.zig");
const Question = @import("dialog.zig").Question;
const SearchBar = @import("SearchBar.zig");

const Hint = @This();

/// The text, for the program's time: nothing documents that the EDIT
/// copies it.
question: Question = .{},
text: ?win32.LPCWSTR = null,
/// The field an input method is composing in. The words are not in the
/// field yet: the input method shows them, over where the hint is.
composing: ?win32.HWND = null,

/// Give the field `edit` the hint `msgid` in the user's language. The EDIT
/// keeps it too, for what asks it (EM_GETCUEBANNER).
pub fn set(self: *Hint, edit: win32.HWND, comptime msgid: [:0]const u8) void {
    const text = self.question.one(msgid);
    self.text = text;
    if (self.composing == edit) self.composing = null;
    _ = win32.SendMessageW(edit, win32.EM_SETCUEBANNER, 1, @bitCast(@intFromPtr(text)));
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

/// Follow the input method in the field `edit`, which gets its messages.
pub fn follow(self: *Hint, edit: win32.HWND, msg: win32.UINT) void {
    self.composing = switch (msg) {
        win32.WM_IME_STARTCOMPOSITION => edit,
        win32.WM_IME_ENDCOMPOSITION => null,
        else => return,
    };
    changed(edit);
}

/// The field `edit`'s text changed (EN_CHANGE). Once the last of it is
/// gone the EDIT draws its own hint at once, with no WM_PAINT for `paint`
/// to answer, so it is asked for one.
pub fn changed(edit: win32.HWND) void {
    if (win32.GetWindowTextLengthW(edit) == 0) _ = win32.InvalidateRect(edit, null, .FALSE);
}
