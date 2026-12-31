//! About Ghostty and Ghostty Help, as items of every window's window menu
//! (Alt+Space, or a right click on the title bar or on the taskbar
//! button's thumbnail): Win32's counterpart of the main menu where GTK
//! lists About Ghostty (src/apprt/gtk/ui/1.4/window.blp) and macOS lists
//! both (AppDelegate.showAbout, showHelp). The quick terminal has no
//! window menu, and so neither item.
//!
//! About Ghostty shows a task dialog, as GTK's about dialog has it
//! (`actionAbout` in src/apprt/gtk/class/window.zig): the app's icon and
//! name, its version, "Ghostty Developers" and a link to the website,
//! which opens in the browser. Ghostty Help opens the documentation, as
//! macOS's Help menu does.
//!
//! TaskDialogIndirect is comctl32's, and only version 6's, which the
//! executable's manifest asks for (dist/windows/ghostty.manifest). It is
//! looked up when the dialog is first shown, not imported: an executable
//! without the manifest, such as the test runner, would get version 5,
//! which lacks it, and the loader would then refuse to start the whole
//! process. Without it, or if the dialog fails, the same text shows in a
//! message box, the link as a plain address. In a dark window the dialog is
//! our own (`MessageDialog`), as a task dialog is always light.
//!
//! The item's command comes from the window menu's own loop, so the
//! dialog is queued for `run` (`App.Request.about`), which shows it
//! outside any core frame: its loop then goes on ticking the core, and
//! the terminals' output goes on, as under the Save dialog
//! (`App.beginUnframedPrompt`).

const std = @import("std");
const builtin = @import("builtin");

const build_config = @import("../../build_config.zig");
const i18n = @import("../../os/main.zig").i18n;
const win32 = @import("win32.zig");
const dialog = @import("dialog.zig");
const ContextMenu = @import("ContextMenu.zig");
const MessageDialog = @import("MessageDialog.zig");
const App = @import("App.zig").App;
const openLink = @import("App.zig").openLink;
const icon_resource_id = @import("App.zig").icon_resource_id;

const L = std.unicode.utf8ToUtf16LeStringLiteral;
const log = std.log.scoped(.win32);

const HRESULT = win32.HRESULT;
const HWND = win32.HWND;
const LPCWSTR = win32.LPCWSTR;
const UINT = win32.UINT;

/// The items' command ids, as WM_SYSCOMMAND's wParam carries them. Below
/// 0xF000, where the system's own (SC_*) begin, and with the low four bits
/// clear, which the system uses for itself (`win32.SC_MASK`).
pub const about_id: win32.UINT_PTR = 0x0010;
pub const help_id: win32.UINT_PTR = 0x0020;

/// As GTK's about dialog has them.
pub const website = "https://ghostty.org";
/// As macOS's Help menu opens it.
pub const docs = "https://ghostty.org/docs";

/// GTK's label, which the catalogs translate.
const about_label = "About Ghostty";
/// macOS's, which no catalog has yet: it shows as written.
const help_label = "Ghostty Help";

/// Add the two items, below a line, to the end of `hwnd`'s window menu.
/// GetSystemMenu gives the frame a copy of the system's own to change.
pub fn addToWindowMenu(hwnd: HWND) void {
    const menu = win32.GetSystemMenu(hwnd, .FALSE) orelse {
        log.warn("no window menu for About and Help err={}", .{win32.GetLastError()});
        return;
    };
    var buf: [ContextMenu.text_max:0]u16 = undefined;
    const ok = win32.AppendMenuW(menu, win32.MF_SEPARATOR, 0, null).toBool() and
        win32.AppendMenuW(menu, win32.MF_STRING, about_id, ContextMenu.labelText(&buf, about_label).ptr).toBool() and
        win32.AppendMenuW(menu, win32.MF_STRING, help_id, ContextMenu.labelText(&buf, help_label).ptr).toBool();
    if (!ok) log.warn("About and Help not added to the window menu err={}", .{win32.GetLastError()});
}

/// A WM_SYSCOMMAND for one of the items: carried out, and true. False for
/// any other command, which the frame handles as before.
pub fn command(app: *App, hwnd: HWND, wparam: win32.WPARAM) bool {
    switch (wparam & win32.SC_MASK) {
        about_id => request(app, hwnd),
        help_id => open(docs),
        else => return false,
    }
    return true;
}

/// About Ghostty, queued for `run` (`App.Request.about`). Once: a second
/// choice before `run` gets to the first would show the dialog again
/// when the first closed.
fn request(app: *App, hwnd: HWND) void {
    for (app.requests.items) |queued| if (queued == .about) return;
    app.requests.append(app.core_app.alloc, .{ .about = hwnd }) catch |err|
        return log.warn("About Ghostty not shown err={}", .{err});
    app.wakeup();
}

/// `App.Request.about`, carried out by `run`: the dialog over `hwnd`'s
/// frame, if that is still one of the app's.
pub fn showQueued(app: *App, hwnd: HWND) void {
    const window = app.windowOf(hwnd) orelse {
        log.debug("About Ghostty not shown: its window closed", .{});
        return;
    };
    show(app, window.hwnd);
}

fn open(url: []const u8) void {
    if (builtin.is_test) {
        test_record.opened = url;
        return;
    }
    // A link of our own, not a program's, so `.html` rather than one of
    // the untrusted kinds.
    _ = openLink(.html, url); // logs its own failures
}

/// The dialog, modal to every window, as a prompt is: our own in a dark
/// window, else a task dialog, or a message box without
/// TaskDialogIndirect or if that fails. An unframed
/// prompt (`App.beginUnframedPrompt`), as `run` shows it outside any core
/// frame (`showQueued`), so its loop ticks the core. None once the app
/// quits or its windows close for good, as the Save dialog has none then
/// (`SaveDialog.ask`): nothing would end its loop.
fn show(app: *App, hwnd: HWND) void {
    if (app.quit or app.terminating) {
        log.warn("About Ghostty once the app quits is not shown", .{});
        return;
    }
    var title: dialog.Question = .{};
    const caption = title.one(about_label);
    const developers = std.mem.span(i18n._("Ghostty Developers"));

    const owner = app.promptOwner(hwnd);
    app.beginUnframedPrompt(owner);
    defer app.endPrompt();

    {
        const text = std.fmt.allocPrintSentinel(app.core_app.alloc, "{s}\n{s}", .{
            build_config.version_string,
            developers,
        }, 0) catch return oom();
        defer app.core_app.alloc.free(text);
        const wide = wideZ(app.core_app.alloc, text) orelse return oom();
        defer app.core_app.alloc.free(wide);
        if (MessageDialog.show(app, owner, &.{
            .caption = caption,
            .icon = .app,
            .heading = L("Ghostty"),
            .text = wide.ptr,
            .link = .{ .words = website["https://".len..], .url = website, .open = open },
            .buttons = &.{.{ .id = win32.IDOK, .words = "OK" }},
            .default = win32.IDOK,
            .cancel = win32.IDOK,
        }) != null) return;
    }

    if (taskDialog()) |task_dialog| {
        if (showTaskDialog(app, task_dialog, owner, caption, developers)) return;
    }

    const content = std.fmt.allocPrintSentinel(app.core_app.alloc, "Ghostty {s}\n{s}\n\n{s}", .{
        build_config.version_string,
        developers,
        website,
    }, 0) catch return oom();
    defer app.core_app.alloc.free(content);
    const wide = wideZ(app.core_app.alloc, content) orelse return oom();
    defer app.core_app.alloc.free(wide);
    _ = dialog.box(app, owner, caption, wide.ptr, win32.MB_OK, win32.MB_ICONINFORMATION);
}

/// The task dialog; false if it failed, for the message box to show
/// instead. True without the memory for it, as the message box needs
/// memory too.
fn showTaskDialog(
    app: *App,
    task_dialog: TaskDialogIndirectFn,
    owner: ?HWND,
    caption: LPCWSTR,
    developers: []const u8,
) bool {
    const alloc = app.core_app.alloc;
    const content = std.fmt.allocPrintSentinel(alloc, "{s}\n{s}\n\n<a href=\"{s}\">{s}</a>", .{
        build_config.version_string,
        developers,
        website,
        website["https://".len..],
    }, 0) catch {
        oom();
        return true;
    };
    defer alloc.free(content);
    const wide = wideZ(alloc, content) orelse {
        oom();
        return true;
    };
    defer alloc.free(wide);
    const config: TASKDIALOGCONFIG = .{
        .cbSize = @sizeOf(TASKDIALOGCONFIG),
        .hwndParent = owner,
        .hInstance = app.hinstance,
        .dwFlags = TDF_ENABLE_HYPERLINKS | TDF_ALLOW_DIALOG_CANCELLATION |
            TDF_POSITION_RELATIVE_TO_WINDOW |
            if (i18n.windows.rightToLeft()) TDF_RTL_LAYOUT else 0,
        .dwCommonButtons = TDCBF_OK_BUTTON,
        .pszWindowTitle = caption,
        .main_icon = .{ .pszMainIcon = @ptrFromInt(icon_resource_id) },
        .pszMainInstruction = L("Ghostty"),
        .pszContent = wide.ptr,
        .pfCallback = callback,
    };
    const hr = task_dialog(&config, null, null, null);
    if (hr < 0) {
        log.warn("TaskDialogIndirect failed hr=0x{x}", .{@as(u32, @bitCast(hr))});
        return false;
    }
    return true;
}

fn oom() void {
    log.warn("About Ghostty not shown err=OutOfMemory", .{});
}

/// `text`'s UTF-16, or null without the memory. Our own text and the
/// catalogs', valid UTF-8 both.
fn wideZ(alloc: std.mem.Allocator, text: []const u8) ?[:0]u16 {
    return std.unicode.utf8ToUtf16LeAllocZ(alloc, text) catch |err| switch (err) {
        error.OutOfMemory => null,
        error.InvalidUtf8 => unreachable,
    };
}

/// The dialog's link, opened in the browser. Only the website's: the
/// dialog's text is ours, and any other target is refused.
fn callback(
    _: ?HWND,
    msg: UINT,
    _: win32.WPARAM,
    lparam: win32.LPARAM,
    _: isize,
) callconv(.winapi) HRESULT {
    if (msg == TDN_HYPERLINK_CLICKED) {
        const href = std.mem.span(@as([*:0]const u16, @ptrFromInt(@as(usize, @bitCast(lparam)))));
        if (std.mem.eql(u16, href, L(website))) {
            open(website);
        } else {
            log.warn("the About dialog's link is not the website's len={}", .{href.len});
        }
    }
    return win32.S_OK;
}

// commctrl.h's task dialog.
// https://learn.microsoft.com/en-us/windows/win32/api/commctrl/nf-commctrl-taskdialogindirect

pub const TDF_ENABLE_HYPERLINKS: c_int = 0x0001;
pub const TDF_ALLOW_DIALOG_CANCELLATION: c_int = 0x0008;
pub const TDF_POSITION_RELATIVE_TO_WINDOW: c_int = 0x1000;
pub const TDF_RTL_LAYOUT: c_int = 0x2000;
const TDCBF_OK_BUTTON: c_int = 0x0001;
pub const TDN_HYPERLINK_CLICKED: UINT = 3;

/// https://learn.microsoft.com/en-us/windows/win32/api/commctrl/nc-commctrl-pftaskdialogcallback
pub const PFTASKDIALOGCALLBACK = *const fn (?HWND, UINT, win32.WPARAM, win32.LPARAM, isize) callconv(.winapi) HRESULT;

/// commctrl.h declares it between pshpack1.h and poppack.h, so it is
/// packed: each field at byte alignment.
pub const TASKDIALOGCONFIG = extern struct {
    cbSize: UINT align(1),
    hwndParent: ?HWND align(1) = null,
    hInstance: ?win32.HINSTANCE align(1) = null,
    dwFlags: c_int align(1) = 0,
    dwCommonButtons: c_int align(1) = 0,
    pszWindowTitle: ?LPCWSTR align(1) = null,
    /// A resource's id (MAKEINTRESOURCE) or a name: an id is an odd
    /// address, so the pointer is byte aligned (`win32.ResourceW`).
    main_icon: extern union { pszMainIcon: ?win32.ResourceW align(1) } align(1) = .{ .pszMainIcon = null },
    pszMainInstruction: ?LPCWSTR align(1) = null,
    pszContent: ?LPCWSTR align(1) = null,
    cButtons: UINT align(1) = 0,
    pButtons: ?*const anyopaque align(1) = null,
    nDefaultButton: c_int align(1) = 0,
    cRadioButtons: UINT align(1) = 0,
    pRadioButtons: ?*const anyopaque align(1) = null,
    nDefaultRadioButton: c_int align(1) = 0,
    pszVerificationText: ?LPCWSTR align(1) = null,
    pszExpandedInformation: ?LPCWSTR align(1) = null,
    pszExpandedControlText: ?LPCWSTR align(1) = null,
    pszCollapsedControlText: ?LPCWSTR align(1) = null,
    footer_icon: extern union { pszFooterIcon: ?LPCWSTR align(1) } align(1) = .{ .pszFooterIcon = null },
    pszFooter: ?LPCWSTR align(1) = null,
    pfCallback: ?PFTASKDIALOGCALLBACK align(1) = null,
    lpCallbackData: isize align(1) = 0,
    cxWidth: UINT align(1) = 0,
};

/// A button of the dialog's own (`TASKDIALOGCONFIG.pButtons`), packed
/// as the config is.
pub const TASKDIALOG_BUTTON = extern struct {
    nButtonID: c_int align(1),
    pszButtonText: LPCWSTR align(1),
};

pub const TaskDialogIndirectFn = *const fn (
    config: *const TASKDIALOGCONFIG,
    button: ?*c_int,
    radio: ?*c_int,
    verified: ?*win32.BOOL,
) callconv(.winapi) HRESULT;

/// For tests: what was shown, in place of the dialogs. A test that shows
/// the dialog without setting `task_dialog` gets the message box, which
/// `dialog.test_message_box` answers.
pub const TestRecord = struct {
    /// Stands for TaskDialogIndirect when set; it is given the config.
    task_dialog: ?TaskDialogIndirectFn = null,
    /// The last link opened (`open`), in place of the browser.
    opened: ?[]const u8 = null,
};
pub var test_record: if (builtin.is_test) TestRecord else void =
    if (builtin.is_test) .{} else {};

/// TaskDialogIndirect, where there is one (`comctl6`).
pub fn taskDialog() ?TaskDialogIndirectFn {
    if (builtin.is_test) return test_record.task_dialog;
    return comctl6(TaskDialogIndirectFn, "TaskDialogIndirect");
}

/// `name`, a function of comctl32's that only its version 6 has, or null
/// where this process gets another. Looked up once.
pub fn comctl6(comptime Fn: type, comptime name: [:0]const u8) ?Fn {
    // One of these for each name: a type declared in a function is another
    // one for each set of comptime values it takes from outside itself, so
    // `export_name` is what tells two names of one `Fn` apart.
    const State = struct {
        const export_name = name;
        var looked_up = false;
        var found: ?Fn = null;
    };
    if (State.looked_up) return State.found;
    State.looked_up = true;
    const module = win32.LoadLibraryExW(L("comctl32.dll"), null, win32.LOAD_LIBRARY_SEARCH_SYSTEM32) orelse {
        log.warn("cannot load comctl32 err={}", .{win32.GetLastError()});
        return null;
    };
    const proc = win32.GetProcAddress(module, State.export_name) orelse {
        log.warn("comctl32 has no {s}: not version 6", .{name});
        return null;
    };
    State.found = @ptrCast(@alignCast(proc));
    return State.found;
}

test "win32: the task dialog's config is the header's size" {
    // pshpack1: eight 32-bit fields and sixteen pointers, with no padding
    // after cbSize or any other 32-bit field.
    try std.testing.expectEqual(@as(usize, 8 * 4 + 16 * @sizeOf(usize)), @sizeOf(TASKDIALOGCONFIG));
    try std.testing.expectEqual(@as(usize, 1), @alignOf(TASKDIALOGCONFIG));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(TASKDIALOGCONFIG, "hwndParent"));
}

test "win32: a menu label doubles its ampersands" {
    var buf: [ContextMenu.text_max:0]u16 = undefined;
    try std.testing.expectEqualSlices(u16, L("Fish && Chips"), ContextMenu.labelText(&buf, "Fish & Chips"));
}

test "win32: the test runner, with no manifest, has nothing of comctl32's version 6" {
    // The paths `comctl6` leaves an executable without
    // dist/windows/ghostty.manifest: the message box, and its signs.
    try std.testing.expect(comctl6(TaskDialogIndirectFn, "TaskDialogIndirect") == null);
    try std.testing.expect(comctl6(MessageDialog.LoadIconFn, "LoadIconWithScaleDown") == null);
    // Every version has this one, which is another's answer.
    const Init = *const fn () callconv(.winapi) void;
    const init = comctl6(Init, "InitCommonControls");
    try std.testing.expect(init != null);
    try std.testing.expectEqual(init, comctl6(Init, "InitCommonControls"));
    try std.testing.expect(comctl6(Init, "TaskDialogIndirect") == null);
}

test "win32: the items' ids are the app's, not the system's" {
    inline for (.{ about_id, help_id }) |id| {
        try std.testing.expect(id < 0xF000);
        try std.testing.expectEqual(@as(usize, 0), id & ~win32.SC_MASK);
    }
}
