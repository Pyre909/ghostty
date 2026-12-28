const std = @import("std");
const builtin = @import("builtin");

const win32 = @import("win32.zig");
const L = win32.L;
const App = @import("App.zig").App;
const MessageDialog = @import("MessageDialog.zig");
const i18n = @import("../../os/main.zig").i18n;

const log = std.log.scoped(.win32);

/// A prompt's text in the user's language: a question, and under it what
/// OK then does, in the words GTK's dialogs head and say it with, which
/// are the ones translated. In a buffer of the caller's, for the prompt's
/// time.
pub const Question = struct {
    buf: [max:0]u16 = undefined,

    const max = 600;

    /// The source's own words if the translation does not fit.
    pub fn text(
        self: *Question,
        comptime heading: [:0]const u8,
        comptime body: [:0]const u8,
    ) win32.LPCWSTR {
        const source = L(heading ++ "\n\n" ++ body);
        var len: usize = 0;
        const parts = [_][]const u8{
            std.mem.span(i18n._(heading)),
            "\n\n",
            std.mem.span(i18n._(body)),
        };
        for (parts) |part| {
            // UTF-8 has no fewer bytes than UTF-16 has units.
            if (len + part.len > max) return source;
            len += std.unicode.utf8ToUtf16Le(self.buf[len..], part) catch return source;
        }
        self.buf[len] = 0;
        return &self.buf;
    }

    /// One message alone, as `text` gives two.
    pub fn one(self: *Question, comptime msgid: [:0]const u8) win32.LPCWSTR {
        const translation = std.mem.span(i18n._(msgid));
        if (translation.len > max) return L(msgid);
        const len = std.unicode.utf8ToUtf16Le(&self.buf, translation) catch return L(msgid);
        self.buf[len] = 0;
        return &self.buf;
    }
};

/// Give a dialog's control, or with no `id` its caption, the user's
/// language for `msgid`, the text its template has. The template keeps a
/// fixed size that way, whatever a translation's length.
pub fn label(hwnd: win32.HWND, id: ?c_int, comptime msgid: [:0]const u8) void {
    var buf: Question = .{};
    const text = buf.one(msgid);
    _ = if (id) |control|
        win32.SetDlgItemTextW(hwnd, control, text)
    else
        win32.SetWindowTextW(hwnd, text);
}

/// The button of a `confirm` prompt that Enter and Space press.
///
/// Prompts that grant access default to Cancel, as GTK's clipboard
/// confirmation dialog does (`default-response: "cancel"`): a program can
/// raise one at any moment, so a key the user was already typing must not
/// answer it. So does any confirmation opened while another prompt is
/// open (`confirm`), whatever it asks.
pub const ConfirmDefault = enum {
    ok,
    cancel,

    pub fn style(self: ConfirmDefault) win32.UINT {
        // MB_OKCANCEL places OK first and Cancel second.
        return switch (self) {
            .ok => win32.MB_DEFBUTTON1,
            .cancel => win32.MB_DEFBUTTON2,
        };
    }
};

/// A modal yes/no prompt, a message box (`box`). The Kitty clipboard
/// prompt, which shows what a program would read or write, is a dialog of
/// its own (`ClipboardDialog`), run as this one is.
pub fn confirm(
    app: *App,
    hwnd: ?win32.HWND,
    text: win32.LPCWSTR,
    default: ConfirmDefault,
) bool {
    // Inside another prompt, as a tick under the Save dialog asks one
    // (`App.beginUnframedPrompt`) for a program: a read-only terminal
    // whose command exits asks to close. The user is typing into the
    // dialog then, and this box can take the activation from it, so the
    // Enter meant for Save must not answer it OK.
    const pressed: ConfirmDefault = if (app.prompt_depth > 0) .cancel else default;
    return messageBox(app, hwnd, text, win32.MB_OKCANCEL | pressed.style(), null) == win32.IDOK;
}

/// The Retry/Cancel form of `confirm`: true for Retry, the default button.
/// Windows' message box has a few sets of buttons, and does not scroll; a
/// dark window shows `message` for it, which answers IDRETRY or IDCANCEL
/// under words of its own.
pub fn retry(app: *App, hwnd: ?win32.HWND, text: win32.LPCWSTR, message: *const MessageDialog.Message) bool {
    return messageBox(app, hwnd, text, win32.MB_RETRYCANCEL, message) == win32.IDRETRY;
}

/// The OK-only form of `confirm`.
pub fn notice(app: *App, hwnd: ?win32.HWND, text: win32.LPCWSTR) void {
    _ = messageBox(app, hwnd, text, win32.MB_OK, null);
}

/// For tests: answers in place of the box in `messageBox` and
/// `fatalNotice`, given its owner, its text and its buttons, as `Overlays.test_make` stands for
/// CreateWindowExW, so that a test sees what a prompt says and what each
/// answer does without a modal loop.
pub var test_message_box: if (builtin.is_test) ?*const fn (?win32.HWND, win32.LPCWSTR, win32.UINT) c_int else void =
    if (builtin.is_test) null else {};

/// For a test that reaches a prompt it set no answer for
/// (`test_message_box`): Cancel, and an error in the log, which fails the
/// test. The box itself would wait for ever for an answer, on a desktop
/// nobody sees, and hold up the whole run rather than fail one test.
fn unanswered() c_int {
    log.err("a test reached a prompt it has no answer for", .{});
    return win32.IDCANCEL;
}

/// The prompt behind `confirm`, `retry` and `notice`, with `buttons`, and in
/// a dark window `message` in its place, if any.
///
/// MessageBoxW runs a nested message loop. `prompt_depth` tells every
/// handler dispatched inside it that a core frame is probably beneath: no
/// ticks and no surface teardown until it returns (`App.canReenterCore`).
/// Output from every surface pauses while a prompt is open, so the prompt
/// is modal to every window, not only to `hwnd` (`App.beginPrompt`).
///
/// Once the windows are going for good (`App.terminating`) it is answered
/// Cancel without a box: a tick in a teardown's wait can ask, as a
/// program's clipboard read does, and no WM_QUIT would end the box's loop,
/// as `run` has taken the quit's and the wait holds the session's end's
/// until it returns (`App.waitForThread`). The box would hold up the quit,
/// or the end inside WM_ENDSESSION, until someone answered it.
fn messageBox(
    app: *App,
    hwnd: ?win32.HWND,
    text: win32.LPCWSTR,
    buttons: win32.UINT,
    message: ?*const MessageDialog.Message,
) c_int {
    if (app.terminating) {
        log.warn("a prompt while the windows close is answered Cancel", .{});
        return win32.IDCANCEL;
    }
    const owner = app.promptOwner(hwnd);
    app.beginPrompt(owner);
    defer app.endPrompt();
    if (message) |m| if (MessageDialog.show(app, owner, m)) |answer| return answer;
    return box(app, owner, L("Ghostty"), text, buttons, win32.MB_ICONWARNING);
}

/// The box itself, for a caller inside a prompt of its own
/// (`App.beginPrompt`), as `messageBox` is: MessageBoxW, or in a dark
/// window a dialog like it (`MessageDialog`), as MessageBoxW has none but
/// light ones. `buttons` are set in the user's reading order, and in tests
/// answered by `test_message_box`, which is given them without `icon`.
pub fn box(
    app: *App,
    owner: ?win32.HWND,
    caption: win32.LPCWSTR,
    text: win32.LPCWSTR,
    buttons: win32.UINT,
    icon: win32.UINT,
) c_int {
    // A language written from the right is read and set from the right;
    // without these its punctuation lands at the wrong end of each line.
    const flags = buttons | if (i18n.windows.rightToLeft())
        win32.MB_RTLREADING | win32.MB_RIGHT
    else
        0;
    if (builtin.is_test) if (test_message_box) |answer| return answer(owner, text, flags);
    if (MessageDialog.box(app, owner, caption, text, buttons, icon)) |answer| return answer;
    if (builtin.is_test) return unanswered();
    return win32.MessageBoxW(owner, text, caption, flags | icon);
}

/// A failure that ends the process before any window exists. The
/// executable runs in the Windows subsystem, where stderr reaches nobody
/// when it was launched from Explorer or the Start menu, so the error is
/// shown in a message box as well. Nothing is beneath it yet, so the
/// nesting rules of `notice` do not apply.
pub fn fatalNotice(err: anyerror) void {
    const what: []const u8 = switch (err) {
        error.D3D11DeviceFailed => "Direct3D 11 feature level 11_0 is not available, not even through WARP",
        error.D3D11SwapChainFailed => "Direct3D 11 could not create a swap chain for the window",
        error.D3DCompilerMissing => "d3dcompiler_47.dll could not be loaded",
        else => @errorName(err),
    };
    var buf: [192]u8 = undefined;
    const text = std.mem.print(
        &buf,
        "Ghostty could not start: {s}.",
        .{what},
    ) catch "Ghostty could not start.";
    // On the stack, so that OutOfMemory can still be reported. `text` is
    // valid UTF-8 no longer than `buf`, so its UTF-16 fits and cannot fail.
    var wide: [buf.len + 1]u16 = undefined;
    const n = std.unicode.utf8ToUtf16Le(&wide, text) catch unreachable;
    wide[n] = 0;
    if (builtin.is_test) {
        _ = if (test_message_box) |answer| answer(null, wide[0..n :0], win32.MB_OK) else unanswered();
        return;
    }
    _ = win32.MessageBoxW(null, wide[0..n :0], L("Ghostty"), win32.MB_OK | win32.MB_ICONERROR);
}

test "win32: a question is asked in the user's language, or as written" {
    if (comptime !i18n.windows.embedded) return error.SkipZigTest;
    const testing = std.testing;
    const alloc = testing.allocator;
    var q: Question = .{};
    const W = std.unicode.utf8ToUtf16LeStringLiteral;

    // With no catalog, and for what a catalog has nothing for.
    try testing.expectEqualSlices(u16, W("Close Tab?\n\nIt goes."), std.mem.span(q.text("Close Tab?", "It goes.")));

    const fits: [Question.max]u8 = @splat('x');
    const long: [Question.max + 1]u8 = @splat('x');
    const catalog = try @import("../../os/i18n_catalog.zig").write(alloc, &.{
        .{ "Close Tab?", "Tab schlie\u{df}en?" },
        .{ "Fits", &fits },
        .{ "Too long", &long },
    });
    defer alloc.free(catalog);
    try i18n.windows.testUse(catalog);
    defer i18n.windows.testUse(null) catch unreachable;
    try testing.expectEqualSlices(
        u16,
        W("Tab schlie\u{df}en?\n\nIt goes."),
        std.mem.span(q.text("Close Tab?", "It goes.")),
    );
    try testing.expectEqualSlices(u16, W("Tab schlie\u{df}en?"), std.mem.span(q.one("Close Tab?")));
    try testing.expectEqualSlices(u16, W("It goes."), std.mem.span(q.one("It goes.")));
    // The longest one that fits, and one unit more.
    try testing.expectEqual(Question.max, std.mem.span(q.one("Fits")).len);
    try testing.expectEqualSlices(u16, W("Too long"), std.mem.span(q.one("Too long")));
    // One that does not fit is asked as written, whole.
    try testing.expectEqualSlices(u16, W("Too long\n\nIt goes."), std.mem.span(q.text("Too long", "It goes.")));
}
