//! The title prompt, GTK's title dialog (src/apprt/gtk/class/title_dialog.zig
//! and title-dialog.blp): `prompt_surface_title` asks for a terminal's own
//! title, `prompt_tab_title` for its tab's and `prompt_window_title` for
//! its window's own (`Window.title_override`). The caption is the heading,
//! the text under it says that an empty title restores the default one,
//! and the field starts with the title shown now. OK, the default button,
//! sets the title, or clears it when the field is empty; Cancel changes
//! nothing.
//!
//! It is a dialog box made from a template in memory (`build`, `spec`) and
//! run modeless: `App.run` hands its keys to IsDialogMessageW, for Tab,
//! Enter and Escape, while ticks, output and `App.requests` keep running
//! in every window, with no nested message loop. It is modal to its
//! window, as GTK's alert is: its frame is disabled while it is open.
//!
//! A frame is enabled only when nothing holds it. Three things hold one:
//! a confirmation prompt holds every frame but its owner
//! (`App.beginPrompt`, `Window.prompt_disabled`), MessageBoxW holds that
//! owner while it runs, and this dialog holds its frame while it is open
//! (`Window.title_prompt`). Whoever lets go last enables it: a dialog that
//! closes while a prompt is open leaves its frame to the prompt's end
//! (`close`), and a prompt's end leaves the frame of a dialog still open
//! disabled, whatever MessageBoxW did to its owner (`App.endPrompt`). A
//! prompt also holds the dialog itself, as it holds every window of the
//! app.
//!
//! A confirmation prompt asked for by a terminal of the frame is owned by
//! the dialog (`App.promptOwner`), so that MessageBoxW disables the dialog
//! itself and, as it returns, enables it and gives it the activation back,
//! as it does for any owner; owned by the disabled frame, the activation
//! would have nowhere to go.
//!
//! Opened from `App.run` (`App.Request.title_prompt`), never inside the
//! core frame that asked: disabling the frame takes the keyboard focus
//! from its terminal, and the dialog takes it next. A frame not on screen
//! yet shows it when it is shown (`frameShown`), and presenting the frame
//! brings the dialog forward (`Window.present`). A terminal's prompt
//! closes when that terminal begins to close (`forget`); a tab's prompt
//! belongs to the tab, as GTK's does (src/apprt/gtk/class/tab.zig), and
//! passes to another terminal of it instead, closing when the tab goes
//! (`tabRemoved`). Either closes when its tab moves to a new window
//! (`followMove`). A window's prompt belongs to the window, as GTK's does
//! (src/apprt/gtk/class/window.zig `promptWindowTitle`), and stays open
//! when the terminal that asked closes. Each closes first thing in a
//! window's close (`Window.destroy`), which the app's quit goes through
//! too (`App.terminate`). Windows destroys it with its frame in any case,
//! as an owned window.
//!
//! IsDialogMessageW, which gives Tab, Enter and Escape their meaning in
//! the dialog, runs in `App.run`'s loop and in the pump of a teardown's
//! wait (`App.waitForThread`). Not in the other nested loops: a
//! confirmation prompt's disables the dialog, and the size, move and menu
//! loops deliver it no keys.

const std = @import("std");

const win32 = @import("win32.zig");
const Surface = @import("Surface.zig").Surface;
const TabBar = @import("TabBar.zig");
const Window = @import("Window.zig");
const Tab = @import("Tab.zig");
const TabOverview = @import("TabOverview.zig");
const DialogLook = @import("DialogLook.zig");
const App = @import("App.zig").App;
const label = @import("dialog.zig").label;
const i18n = @import("../../os/main.zig").i18n;
const wideFromUtf8 = @import("clipboard.zig").wideFromUtf8;
const editText = @import("clipboard.zig").editText;

const W = std.unicode.utf8ToUtf16LeStringLiteral;
const log = std.log.scoped(.win32);

/// Whose title the prompt asks for: the terminal's own, its tab's, or its
/// window's own.
pub const Target = enum { surface, tab, window };

/// A window's title prompt (`Window.title_prompt`): at most one per
/// window, as its frame takes no input while one is open.
pub const Prompt = struct {
    /// The dialog; null while none is open.
    hwnd: ?win32.HWND = null,
    /// The terminal the title is for, live while the dialog is open: the
    /// one that asked, or for a tab's prompt another terminal of the tab
    /// once that one closes (`forget`). Null for a window's prompt, which
    /// is for the window whatever terminal asked.
    surface: ?*Surface = null,
    target: Target = .surface,
    /// A tab's prompt: the tab, which the prompt belongs to; it closes
    /// when the tab goes (`tabRemoved`). Null for a terminal's.
    tab: ?*Tab = null,
    /// Disabled by `App.beginPrompt`, for `App.endPrompt` to enable again.
    prompt_disabled: bool = false,
    look: DialogLook = .{},
};

/// The field's control id.
pub const edit_id = 100;
/// A button's width, in dialog units: room for the longest of the
/// languages' labels, which a test measures. The dialog manager's usual
/// 50 cuts one.
pub const button_width = 56;
/// The title prompt's width, in dialog units.
const prompt_width = 232;
/// The line above the field.
pub const note_id = 101;

/// Room for either prompt's template, in 16-bit units (`spec`).
pub const template_capacity = 512;

/// Ask for `surface`'s title, its tab's or its window's, in a dialog over
/// its window; whether it opened. Not while the window or the terminal is
/// closing, nor while the window has a prompt open already. Called by
/// `App.run`, where `App.canReenterCore` holds: no confirmation prompt is
/// open, so the frame is enabled now.
pub fn open(surface: *Surface, target: Target) bool {
    const window = surface.window;
    const app = window.app;
    if (window.title_prompt.hwnd != null) {
        log.info("a title prompt is open in this window already", .{});
        return false;
    }
    if (surface.closing or window.closing) return false;

    const tab: ?*Tab = switch (target) {
        .surface, .window => null,
        .tab => window.tabOf(surface) orelse return false,
    };
    // The prompt holds the frame disabled, the tab overview with it.
    TabOverview.close(window);

    // The field starts with the title shown now: the override, else the
    // program's, as GTK starts it (surface.zig `promptTitle`, tab.zig
    // `promptTabTitle`); for the window, its own, else its shown tab's
    // (window.zig `promptWindowTitle`). Without the bell's prefix, which
    // is not part of the title.
    const initial: []const u8 = switch (target) {
        .surface => surface.effectiveTitle(),
        .tab => Window.tabTitle(tab.?),
        .window => window.title_override orelse Window.tabTitle(window.tab()),
    } orelse "";

    var buf: [template_capacity]u16 align(4) = undefined;
    // `spec` is fixed, and a test checks that it fits.
    const template = build(&buf, spec(target), .system()) catch unreachable;

    window.title_prompt = .{
        .surface = if (target == .window) null else surface,
        .target = target,
        .tab = tab,
    };
    const hwnd = win32.CreateDialogIndirectParamW(
        app.hinstance,
        @ptrCast(template.ptr),
        window.hwnd,
        dialogProc,
        @bitCast(@intFromPtr(window)),
    ) orelse {
        log.err("CreateDialogIndirectParamW failed err={}", .{win32.GetLastError()});
        window.title_prompt = .{};
        return false;
    };
    window.title_prompt.hwnd = hwnd;
    switch (target) {
        .surface => label(hwnd, null, "Change Terminal Title"),
        .tab => label(hwnd, null, "Change Tab Title"),
        .window => label(hwnd, null, "Change Window Title"),
    }
    label(hwnd, note_id, "Leave blank to restore the default title.");
    label(hwnd, win32.IDOK, "OK");
    label(hwnd, win32.IDCANCEL, "Cancel");

    const edit = win32.GetDlgItem(hwnd, edit_id);
    if (edit) |e| {
        const alloc = app.core_app.alloc;
        if (wideFromUtf8(alloc, initial)) |wide| {
            defer alloc.free(wide);
            _ = win32.SetWindowTextW(e, wide.ptr);
        } else |err| log.warn("cannot show the title in the prompt err={}", .{err});
        _ = win32.SendMessageW(e, win32.EM_SETSEL, 0, -1);
    }
    followWindow(window);

    // Disabled after the dialog exists and before it shows, the order
    // DialogBox keeps, so that the activation goes from the frame straight
    // to the dialog ("The correct order for disabling and enabling
    // windows", The Old New Thing).
    _ = win32.EnableWindow(window.hwnd, .FALSE);

    // Shown with its window: a frame not on screen yet has no place for
    // it, and showing it would take the activation from another app. Such
    // a frame shows it as it is shown (`frameShown`), so that it is never
    // held disabled with nothing on screen to answer.
    if (win32.IsWindowVisible(window.hwnd).toBool()) show(window);
    return true;
}

/// `window` was shown (`Window.show`): a prompt opened while it was not on
/// screen shows now, with the keyboard focus in its field.
pub fn frameShown(window: *Window) void {
    const hwnd = window.title_prompt.hwnd orelse return;
    if (win32.IsWindowVisible(hwnd).toBool()) return;
    show(window);
}

/// Centre the dialog over its frame, show it and focus its field.
fn show(window: *Window) void {
    const hwnd = window.title_prompt.hwnd orelse return;
    placeOverOwner(hwnd, window.hwnd);
    _ = win32.ShowWindow(hwnd, win32.SW_SHOW);
    if (win32.GetDlgItem(hwnd, edit_id)) |e| _ = win32.SetFocus(e);
}

/// The window to bring forward for `window` (`Window.present`): its
/// prompt if one is open, which is where the keyboard goes, as Windows
/// itself activates an owner's last active popup from Alt+Tab or the
/// taskbar; else the frame, which the prompt holds disabled.
pub fn front(window: *const Window) win32.HWND {
    return window.title_prompt.hwnd orelse window.hwnd;
}

/// After `Window.present` brought `window`'s prompt forward: its field
/// has the keyboard focus, unless a control of the dialog has it already
/// (the dialog manager gives back the one that had it when the dialog is
/// activated again). Only once the dialog is the active window: SetFocus
/// would activate it otherwise, and the foreground was refused.
pub fn focusField(window: *const Window) void {
    const hwnd = window.title_prompt.hwnd orelse return;
    if (win32.GetActiveWindow() != hwnd) return;
    if (win32.GetFocus()) |f| {
        if (f == hwnd or win32.IsChild(hwnd, f).toBool()) return;
    }
    if (win32.GetDlgItem(hwnd, edit_id)) |e| _ = win32.SetFocus(e);
}

/// Close `window`'s title prompt, if it has one, and let go of its frame
/// (see the module's note): enabled now, or by `App.endPrompt` if a
/// confirmation prompt is open. The frame is enabled before the dialog is
/// destroyed, so that the activation comes back to it.
pub fn close(window: *Window) void {
    const hwnd = window.title_prompt.hwnd orelse return;
    release(window);
    _ = win32.DestroyWindow(hwnd);
}

/// Forget `window`'s open prompt and let go of its frame (`close`).
fn release(window: *Window) void {
    window.title_prompt.look.deinit();
    window.title_prompt = .{};
    if (window.app.prompt_depth > 0) {
        window.prompt_disabled = true;
    } else {
        _ = win32.EnableWindow(window.hwnd, .TRUE);
    }
}

/// `surface` is beginning to close, or is freed. A terminal's prompt it
/// asked for, in whichever window, closes. A tab's passes to another
/// terminal of the tab that is not closing, as the tab lives on, and
/// closes only if there is none (GTK ties the tab's dialog to the tab).
/// Called by `App.forgetClosing` and `App.surfaceDestroyed`.
pub fn forget(app: *App, surface: *Surface) void {
    for (app.windows.items) |window| {
        if (window.title_prompt.surface != surface) continue;
        if (window.title_prompt.tab) |t| {
            if (heir(t, surface)) |next| {
                window.title_prompt.surface = next;
                continue;
            }
        }
        close(window);
    }
}

/// A terminal of `t` other than `gone` and not closing, for its tab's
/// prompt to pass to (`forget`). `Surface.destroy` takes `gone` out of the
/// tree before its core stops, but a terminal freed without a core may
/// still be in it.
fn heir(t: *Tab, gone: *const Surface) ?*Surface {
    if (t.focused) |f| {
        if (f != gone and !f.closing) return f;
    }
    var it = t.tree.iterator();
    while (it.next()) |entry| {
        if (entry.view != gone and !entry.view.closing) return entry.view;
    }
    return null;
}

/// `t` is leaving `window` (`Window.removeTab`): its tab's prompt closes
/// with it, before `t` is freed.
pub fn tabRemoved(window: *Window, t: *const Tab) void {
    if (window.title_prompt.tab == t) close(window);
}

/// A tab of `old` moved to a new window: if it was the prompt's tab, or
/// took the terminal a terminal's prompt is for, the prompt closes as
/// Cancel would; a window's prompt stays with `old`. It is modal to `old`,
/// which it would otherwise keep disabled for a tab now elsewhere; taking
/// it to the new frame would move the hold with it and change the owner
/// of a window on screen, for a move that can only come from another
/// window while this one takes no input.
pub fn followMove(old: *Window) void {
    const prompt = old.title_prompt;
    if (prompt.hwnd == null) return;
    const moved = if (prompt.tab) |t|
        old.tabIndex(t) == null
    else if (prompt.surface) |s|
        s.window != old
    else
        false;
    if (moved) close(old);
}

/// The key-down `msg`, which IsDialogMessageW took (`App.dialogMessage`),
/// closed `window`'s prompt: Enter or Escape. Closing it there
/// enables the frame, which takes the activation and gives its focused
/// terminal the keyboard focus (its WM_SETFOCUS) before the key is
/// released, so the key-up goes to that terminal. It never saw the press,
/// and a release without one would reach a program that asked for key
/// releases (kitty's report-events flag), so the terminal withholds it
/// (`Surface.withholdKeyUp`). Not when the focus goes to the terminal's
/// search field, which takes the key-up as an edit control does.
pub fn closedByKey(window: *Window, msg: *const win32.MSG) void {
    if (msg.message != win32.WM_KEYDOWN and msg.message != win32.WM_SYSKEYDOWN) return;
    const surface = window.tab().focused orelse return;
    if (Window.focusTarget(surface) != surface.hwnd) return;
    surface.withholdKeyUp(msg.lParam);
}

/// OK: the title in the field becomes the terminal's, the tab's or the
/// window's, or an empty one clears it, as GTK's `titleDialogSet` does;
/// then the dialog closes. Reached from `App.run`'s loop
/// (IsDialogMessageW for Enter, the button's click), never inside a core
/// frame, and only with no confirmation prompt open, which disables the
/// dialog (`App.beginPrompt`).
/// None of the titles changes the core's; the frame's caption and the tab
/// bar show it at once.
pub fn commit(window: *Window) void {
    const prompt = window.title_prompt;
    const hwnd = prompt.hwnd orelse return;
    if (prompt.target != .window and prompt.surface == null) return;
    const alloc = window.app.core_app.alloc;
    const text = fieldText(alloc, hwnd) catch |err| {
        log.warn("cannot read the title prompt's field err={}", .{err});
        return;
    };
    defer alloc.free(text);
    switch (prompt.target) {
        .surface => _ = prompt.surface.?.setTitleOverride(text),
        .tab => _ = prompt.surface.?.window.setTabTitle(prompt.surface.?, text),
        .window => _ = window.setWindowTitle(text),
    }
    close(window);
}

/// The field's text, as UTF-8; the caller frees it.
fn fieldText(alloc: std.mem.Allocator, hwnd: win32.HWND) ![:0]u8 {
    const edit = win32.GetDlgItem(hwnd, edit_id) orelse return alloc.dupeSentinel(u8, "", 0);
    return editText(alloc, edit);
}

/// Give the prompt its frame's mode, as it opens and when the mode changes
/// (`Window.invalidateControls`): it follows `window-theme` as the frames
/// do.
pub fn followWindow(window: *Window) void {
    const hwnd = window.title_prompt.hwnd orelse return;
    window.title_prompt.look.apply(hwnd, window.dark_frame);
}

/// Centre the dialog over its frame, kept inside the work area of the
/// frame's monitor, as GTK centres its alert over its window. Over a
/// minimized frame, whose own place is far off every screen, in the middle
/// of that work area: the monitor is the one it was minimized from.
pub fn placeOverOwner(hwnd: win32.HWND, owner: win32.HWND) void {
    var dialog: win32.RECT = undefined;
    var frame: win32.RECT = undefined;
    if (!win32.GetWindowRect(hwnd, &dialog).toBool()) return;
    if (!win32.GetWindowRect(owner, &frame).toBool()) return;
    const monitor = win32.MonitorFromWindow(owner, win32.MONITOR_DEFAULTTONEAREST) orelse return;
    var info: win32.MONITORINFO = std.mem.zeroes(win32.MONITORINFO);
    info.cbSize = @sizeOf(win32.MONITORINFO);
    if (!win32.GetMonitorInfoW(monitor, &info).toBool()) return;
    const over = if (win32.IsIconic(owner).toBool()) info.rcWork else frame;
    const at = placement(over, dialog, info);
    _ = win32.SetWindowPos(
        hwnd,
        null,
        at.left,
        at.top,
        0,
        0,
        win32.SWP_NOSIZE | win32.SWP_NOZORDER | win32.SWP_NOACTIVATE,
    );
}

/// Where `placeOverOwner` puts `dialog`, its current rect, over `frame` on
/// the monitor `info` describes: centred, inside the work area, which
/// leaves out the taskbar, not the whole monitor.
pub fn placement(frame: win32.RECT, dialog: win32.RECT, info: win32.MONITORINFO) win32.RECT {
    return centred(frame, dialog.right - dialog.left, dialog.bottom - dialog.top, info.rcWork);
}

/// The rect of a `width` x `height` window centred over `owner`, kept
/// inside `work` (`Window.constrainToWorkArea`).
pub fn centred(owner: win32.RECT, width: i32, height: i32, work: win32.RECT) win32.RECT {
    const x = owner.left + @divTrunc((owner.right - owner.left) - width, 2);
    const y = owner.top + @divTrunc((owner.bottom - owner.top) - height, 2);
    return Window.constrainToWorkArea(x, y, width, height, work);
}

/// The dialog's procedure. The window comes with WM_INITDIALOG; messages
/// before it find none and are left to the dialog manager.
fn dialogProc(
    hwnd: win32.HWND,
    msg: win32.UINT,
    wparam: win32.WPARAM,
    lparam: win32.LPARAM,
) callconv(.winapi) isize {
    App.handler_depth += 1;
    defer App.handler_depth -= 1;
    switch (msg) {
        // FALSE: no default focus. `open` gives the field the focus once
        // the dialog shows, and a dialog never shown takes none.
        win32.WM_INITDIALOG => {
            _ = win32.SetWindowLongPtrW(hwnd, win32.GWLP_USERDATA, lparam);
            return 0;
        },
        // Enter and OK are IDOK; Escape, Cancel and the close button are
        // IDCANCEL, which the dialog manager sends for WM_CLOSE too.
        win32.WM_COMMAND => {
            const window = windowOf(hwnd) orelse return 0;
            switch (@as(u16, @truncate(wparam))) {
                win32.IDOK => commit(window),
                win32.IDCANCEL => close(window),
                else => return 0,
            }
            return 1;
        },
        // Destroyed other than by `close`: by Windows, before its frame,
        // whose terminals then find no prompt to close (`forget`), or by
        // anything else, which must not leave the frame disabled.
        win32.WM_NCDESTROY => {
            const window = windowOf(hwnd) orelse return 0;
            if (window.title_prompt.hwnd == hwnd) release(window);
            return 0;
        },
        else => {
            const window = windowOf(hwnd) orelse return 0;
            return window.title_prompt.look.color(msg, wparam) orelse 0;
        },
    }
}

fn windowOf(hwnd: win32.HWND) ?*Window {
    const v = win32.GetWindowLongPtrW(hwnd, win32.GWLP_USERDATA);
    if (v == 0) return null;
    return @ptrFromInt(@as(usize, @bitCast(v)));
}

// ---------------------------------------------------------------------
// The template
// ---------------------------------------------------------------------

/// A control of a dialog template, of one of the predefined classes.
pub const Item = struct {
    class: Class,
    id: u16,
    style: u32,
    x: i16,
    y: i16,
    cx: i16,
    cy: i16,
    text: []const u16,

    /// The predefined window classes, by the atoms a template names them
    /// with.
    pub const Class = enum(u16) {
        button = 0x0080,
        edit = 0x0081,
        static = 0x0082,
        combobox = 0x0085,
    };
};

/// The font of our dialog boxes: the system's message font, as Windows' own
/// message boxes have and the tab bar does, by its size and family, which
/// is what a template says of one.
pub const Font = struct {
    /// In points.
    size: u16,
    face: [win32.LF_FACESIZE]u16,

    /// A height above zero, which is the line's and not the letters', is
    /// taken as if it were theirs: Windows ships a negative one.
    pub fn system() Font {
        const dpi = TabBar.systemDpi();
        const lf = TabBar.messageLogFont(dpi) orelse TabBar.fallbackLogFont(dpi);
        return .{
            .size = std.math.lossyCast(u16, @abs(TabBar.scaleDpi(lf.lfHeight, 72, dpi))),
            .face = lf.lfFaceName,
        };
    }

    /// The same, `to` for every `from` points.
    pub fn scaled(self: Font, to: u32, from: u32) Font {
        return .{ .size = std.math.lossyCast(u16, TabBar.scaleDpi(self.size, to, from)), .face = self.face };
    }

    /// The font at `dpi` as the dialog manager makes a template's. The
    /// caller deletes it.
    pub fn make(self: *const Font, dpi: u32) ?win32.HGDIOBJ {
        return win32.CreateFontW(
            -TabBar.scaleDpi(self.size, dpi, 72),
            0,
            0,
            0,
            win32.FW_NORMAL,
            0,
            0,
            0,
            win32.DEFAULT_CHARSET,
            win32.OUT_DEFAULT_PRECIS,
            win32.CLIP_DEFAULT_PRECIS,
            win32.CLEARTYPE_QUALITY,
            win32.DEFAULT_PITCH,
            @ptrCast(&self.face),
        );
    }
};

/// A dialog template: the dialog, in dialog units, its caption and its
/// controls. Its font is given as it is built (`build`).
pub const Spec = struct {
    style: u32,
    ex_style: u32 = 0,
    x: i16,
    y: i16,
    cx: i16,
    cy: i16,
    caption: []const u16,
    items: []const Item,
};

/// The title prompt's template: the heading as its caption, as GTK's
/// heading (title_dialog.zig `Target.title`), its note under it, the field,
/// then OK, the default button, and Cancel.
pub fn spec(target: Target) Spec {
    return .{
        .style = win32.WS_POPUP | win32.WS_CAPTION | win32.WS_SYSMENU |
            win32.DS_MODALFRAME | win32.DS_SETFONT,
        // Mirrored for a language written from the right, as its
        // controls are with it.
        .ex_style = if (i18n.windows.rightToLeft()) win32.WS_EX_LAYOUTRTL else 0,
        .x = 0,
        .y = 0,
        .cx = prompt_width,
        .cy = 64,
        .caption = switch (target) {
            .surface => W("Change Terminal Title"),
            .tab => W("Change Tab Title"),
            .window => W("Change Window Title"),
        },
        .items = &prompt_items,
    };
}

/// The title prompt's controls, in dialog units: the note, the field, OK
/// and Cancel, in tab order.
const prompt_items = items: {
    const child = win32.WS_CHILD | win32.WS_VISIBLE;
    break :items [_]Item{
        .{
            .class = .static,
            .id = note_id,
            .style = child | win32.SS_NOPREFIX,
            .x = 7,
            .y = 7,
            .cx = 218,
            .cy = 9,
            .text = W("Leave blank to restore the default title."),
        },
        .{
            .class = .edit,
            .id = edit_id,
            .style = child | win32.WS_BORDER | win32.WS_TABSTOP | win32.WS_GROUP | win32.ES_AUTOHSCROLL,
            .x = 7,
            .y = 19,
            .cx = 218,
            .cy = 14,
            .text = W(""),
        },
        .{
            .class = .button,
            .id = win32.IDOK,
            .style = child | win32.WS_TABSTOP | win32.WS_GROUP | win32.BS_DEFPUSHBUTTON,
            .x = prompt_width - 7 - button_width - 4 - button_width,
            .y = 43,
            .cx = button_width,
            .cy = 14,
            .text = W("OK"),
        },
        .{
            .class = .button,
            .id = win32.IDCANCEL,
            .style = child | win32.WS_TABSTOP | win32.BS_PUSHBUTTON,
            .x = prompt_width - 7 - button_width,
            .y = 43,
            .cx = button_width,
            .cy = 14,
            .text = W("Cancel"),
        },
    };
};

/// Write the DLGTEMPLATE of `s` in `font` into `buf`: the header, an empty
/// menu and the default class, the caption, the font (DS_SETFONT), then each
/// control's DLGITEMTEMPLATE, by class atom, with its text and no creation
/// data. The header and every control start on a DWORD boundary, which
/// `buf`'s alignment makes every even index; strings are null-terminated
/// UTF-16 (the layout under "DLGTEMPLATE" and "DLGITEMTEMPLATE" in the
/// Win32 documentation). Windows reads it little-endian, as every target
/// of this runtime stores a u16.
pub fn build(buf: []align(4) u16, s: Spec, font: Font) error{NoSpaceLeft}![]align(4) const u16 {
    var w: Writer = .{ .buf = buf };
    try w.dword(s.style);
    try w.dword(s.ex_style);
    try w.word(@intCast(s.items.len));
    try w.short(s.x);
    try w.short(s.y);
    try w.short(s.cx);
    try w.short(s.cy);
    try w.word(0); // no menu
    try w.word(0); // the dialog class
    try w.string(s.caption);
    try w.word(font.size);
    try w.string(std.mem.sliceTo(&font.face, 0));
    for (s.items) |item| {
        try w.alignDword();
        try w.dword(item.style);
        try w.dword(0); // extended style
        try w.short(item.x);
        try w.short(item.y);
        try w.short(item.cx);
        try w.short(item.cy);
        try w.word(item.id);
        try w.word(0xFFFF); // a class atom follows
        try w.word(@backingInt(item.class));
        try w.string(item.text);
        try w.word(0); // no creation data
    }
    return buf[0..w.len];
}

/// For tests: the font that takes the most of a template.
pub const longest_font: Font = .{ .size = 9, .face = @as([win32.LF_FACESIZE - 1]u16, @splat('W')) ++ .{0} };

const Writer = struct {
    buf: []align(4) u16,
    len: usize = 0,

    fn word(self: *Writer, v: u16) error{NoSpaceLeft}!void {
        if (self.len == self.buf.len) return error.NoSpaceLeft;
        self.buf[self.len] = v;
        self.len += 1;
    }

    fn dword(self: *Writer, v: u32) error{NoSpaceLeft}!void {
        try self.word(@truncate(v));
        try self.word(@truncate(v >> 16));
    }

    fn short(self: *Writer, v: i16) error{NoSpaceLeft}!void {
        try self.word(@bitCast(v));
    }

    fn string(self: *Writer, s: []const u16) error{NoSpaceLeft}!void {
        for (s) |unit| try self.word(unit);
        try self.word(0);
    }

    fn alignDword(self: *Writer) error{NoSpaceLeft}!void {
        if (self.len % 2 != 0) try self.word(0);
    }
};

test "win32: a dialog template is laid out as DLGTEMPLATE says" {
    const s: Spec = .{
        .style = 0x80C000C0,
        .x = 0,
        .y = 0,
        .cx = 100,
        .cy = 50,
        .caption = W("Ab"),
        .items = &.{.{
            .class = .button,
            .id = 1,
            .style = 0x50010001,
            .x = 1,
            .y = 2,
            .cx = 3,
            .cy = 4,
            .text = W("OK"),
        }},
    };
    var font: Font = .{ .size = 9, .face = @splat(0) };
    font.face[0] = 'S';
    var buf: [64]u16 align(4) = undefined;
    const got = try build(&buf, s, font);
    const want = [_]u16{
        0x00C0, 0x80C0, // style, low word first
        0, 0, // extended style
        1, // one control
        0, 0, 100, 50, // x, y, cx, cy
        0, // no menu
        0, // the dialog class
        'A', 'b', 0, // caption
        9, // point size
        'S', 0, // face
        0, // to the DWORD boundary the control starts on
        0x0001, 0x5001, // its style
        0, 0, // extended style
        1, 2, 3, 4, // x, y, cx, cy
        1, // id
        0xFFFF, 0x0080, // the button class's atom
        'O', 'K', 0, // text
        0, // no creation data
    };
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&want), std.mem.sliceAsBytes(got));

    // Too little room is an error, not a short template.
    var small: [32]u16 align(4) = undefined;
    try std.testing.expectError(error.NoSpaceLeft, build(&small, s, font));
}

test "win32: the title prompt's template fits, every control on a DWORD" {
    for (std.enums.values(Target)) |target| {
        var buf: [template_capacity]u16 align(4) = undefined;
        const s = spec(target);
        const got = try build(&buf, s, longest_font);
        // Walk it as the dialog manager does: past the header, menu,
        // class and caption, the font, then each control.
        var i: usize = 11;
        while (got[i] != 0) i += 1;
        i += 2;
        while (got[i] != 0) i += 1;
        i += 1;
        for (s.items) |item| {
            i += i % 2;
            try std.testing.expectEqual(0, (@intFromPtr(&got[i]) - @intFromPtr(got.ptr)) % 4);
            try std.testing.expectEqual(item.id, got[i + 8]);
            try std.testing.expectEqual(@backingInt(item.class), got[i + 10]);
            i += 11;
            while (got[i] != 0) i += 1;
            i += 2;
        }
        try std.testing.expectEqual(got.len, i);
    }
}

test "win32: a dialog's font is the message font's size in points, of any height" {
    defer TabBar.test_message_font = null;
    const dpi = TabBar.systemDpi();
    var lf = TabBar.fallbackLogFont(dpi);
    for ([_]struct { i32, u16 }{
        .{ -TabBar.scaleDpi(9, dpi, 72), 9 },
        .{ TabBar.scaleDpi(9, dpi, 72), 9 },
        .{ std.math.minInt(i32), std.math.maxInt(u16) },
        .{ std.math.maxInt(i32), std.math.maxInt(u16) },
    }) |case| {
        errdefer std.debug.print("a height of {d}\n", .{case[0]});
        lf.lfHeight = case[0];
        TabBar.test_message_font = lf;
        try std.testing.expectEqual(case[1], Font.system().size);
    }
}

test "win32: the title prompt is centred over its window, inside the work area" {
    const work: win32.RECT = .{ .left = 0, .top = 0, .right = 1920, .bottom = 1040 };
    const frame: win32.RECT = .{ .left = 100, .top = 100, .right = 900, .bottom = 700 };
    try std.testing.expectEqual(
        win32.RECT{ .left = 350, .top = 340, .right = 650, .bottom = 460 },
        centred(frame, 300, 120, work),
    );
    // A frame hanging off the right edge: the dialog stays on screen.
    const off: win32.RECT = .{ .left = 1800, .top = 100, .right = 2400, .bottom = 700 };
    try std.testing.expectEqual(
        win32.RECT{ .left = 1620, .top = 340, .right = 1920, .bottom = 460 },
        centred(off, 300, 120, work),
    );

    // On a monitor whose taskbar takes its bottom 40 pixels, a frame
    // reaching below the work area: the dialog stays above the taskbar.
    var info: win32.MONITORINFO = std.mem.zeroes(win32.MONITORINFO);
    info.rcMonitor = .{ .left = 0, .top = 0, .right = 1920, .bottom = 1080 };
    info.rcWork = work;
    const low: win32.RECT = .{ .left = 100, .top = 900, .right = 900, .bottom = 1300 };
    const dialog: win32.RECT = .{ .left = 0, .top = 0, .right = 300, .bottom = 120 };
    try std.testing.expectEqual(
        win32.RECT{ .left = 350, .top = 920, .right = 650, .bottom = 1040 },
        placement(low, dialog, info),
    );
}
