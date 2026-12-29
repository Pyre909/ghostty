//! The app's questions and messages in a dark window: what `dialog.box`,
//! About Ghostty and the updater show there in place of Windows' message
//! box and task dialog, which are light whatever the program asks for. As
//! on the other platforms they follow the app's light or dark mode: macOS
//! draws its alerts in the app's appearance (`syncAppearance` in
//! AppDelegate.swift), and GTK its dialogs in the style manager's scheme
//! (`syncStyleManager` in src/apprt/gtk/class/application.zig). In a light
//! window, and under a contrast theme, the two of Windows are what is
//! wanted, and are kept (`show` returns null).
//!
//! One is laid out as Windows' message box is: an icon, the text beside
//! it, and the buttons at the right under both; and works as one: Enter
//! presses the default button, Escape and the close button answer Cancel,
//! Ctrl+C copies the text, and a warning is heard. What a task dialog has
//! more, a heading and a link, it has too (`Message`), and a field that
//! scrolls for what may be longer than the screen is high.
//!
//! A modal dialog box made from a template in memory (`TitleDialog.build`),
//! run as the Kitty clipboard prompt is (`ClipboardDialog`), inside its
//! caller's `App.beginPrompt` or `App.beginUnframedPrompt` and `endPrompt`.
//! Its text decides its size, so it is laid out by the font first.

const MessageDialog = @This();

const std = @import("std");
const builtin = @import("builtin");

const i18n = @import("../../os/main.zig").i18n;
const win32 = @import("win32.zig");
const About = @import("About.zig");
const App = @import("App.zig").App;
const icon_resource_id = @import("App.zig").icon_resource_id;
const DialogLook = @import("DialogLook.zig");
const SearchBar = @import("SearchBar.zig");
const SystemColors = @import("SystemColors.zig");
const TabBar = @import("TabBar.zig");
const TitleDialog = @import("TitleDialog.zig");
const Window = @import("Window.zig");
const clipboard = @import("clipboard.zig");

const Item = TitleDialog.Item;
const L = std.unicode.utf8ToUtf16LeStringLiteral;
const log = std.log.scoped(.win32);

/// What one says and asks.
pub const Message = struct {
    caption: win32.LPCWSTR,
    icon: Icon,
    /// In larger letters over the text, as a task dialog's main
    /// instruction.
    heading: ?win32.LPCWSTR = null,
    text: win32.LPCWSTR,
    /// Under the text, in a field of its own size that scrolls, as GTK
    /// shows a configuration's errors. Its lines end in "\r\n", the only
    /// end the field takes.
    details: ?win32.LPCWSTR = null,
    link: ?Link = null,
    /// In their order, from the left; at most `max_buttons`.
    buttons: []const Button,
    /// The button Enter presses.
    default: u16,
    /// What Escape and the close button answer.
    cancel: u16,

    pub const Icon = enum { warning, information, app };

    pub const Button = struct {
        /// None of the dialog's other controls' (`icon_id` and those after
        /// it), or Windows' own box is shown.
        id: u16,
        /// Shown in the user's language where a catalog has it; at most
        /// `Label.max` bytes, as a link's.
        words: [:0]const u8,
    };

    /// A line under these that opens `url`, by a click, Space or Enter.
    pub const Link = struct {
        words: [:0]const u8,
        url: []const u8,
        open: *const fn ([]const u8) void,
    };
};

/// The controls, by id, besides the buttons. The text has the id it has in
/// Windows' own message box, by which other programs read what one says.
pub const icon_id = 200;
pub const heading_id = 201;
pub const text_id = 0xffff;
pub const link_id = 202;
pub const details_id = 203;

const max_buttons = 2;
const max_items = 5 + max_buttons;
/// No control's text is in the template (`init`), so the largest has room.
const template_capacity = 256;

/// For tests: what runs the dialog in place of DialogBoxIndirectParamW,
/// given it made from the same template and procedure, modeless and
/// hidden. It answers as the user would, by the controls and WM_COMMAND,
/// or posts WM_QUIT, which ends the loop without an answer. With none,
/// `show` shows nothing.
pub var test_run: if (builtin.is_test) ?*const fn (win32.HWND) void else void =
    if (builtin.is_test) null else {};

/// For tests: the dialog cannot be made.
pub var test_fail: if (builtin.is_test) bool else void = if (builtin.is_test) false else {};

/// For tests: how many warnings were heard.
pub var test_beeps: if (builtin.is_test) u32 else void = if (builtin.is_test) 0 else {};

/// For tests: how many dialogs were told to end.
pub var test_ended: if (builtin.is_test) u32 else void = if (builtin.is_test) 0 else {};

/// For tests: a device context cannot be saved.
pub var test_no_saved_dc: if (builtin.is_test) bool else void = if (builtin.is_test) false else {};

app: *App,
message: *const Message,
/// The window it is over, whose mode it takes; null for one of no window.
window: ?*Window,
/// The window's one below this one, if any, still open (`Window.message`).
below: ?*MessageDialog = null,
hwnd: ?win32.HWND = null,
look: DialogLook = .{},
font: TitleDialog.Font,
labels: [max_buttons]Label = undefined,
link: Label = undefined,
/// The buttons' own procedure, the one of their class (`buttonProc`).
button_proc: ?win32.WNDPROC = null,
answer: u16,

/// Show `message` over `owner` and return the id of the button chosen.
/// Null where Windows' own box is to be shown instead: in a light window,
/// under a contrast theme, or as the dialog cannot be made, which is
/// logged.
pub fn show(app: *App, owner: ?win32.HWND, message: *const Message) ?u16 {
    if (builtin.is_test and test_run == null) return null;
    if (message.buttons.len > max_buttons) {
        log.warn("a dark message box cannot have {d} buttons, Windows' own shows", .{message.buttons.len});
        return null;
    }
    for (message.buttons) |button| switch (button.id) {
        icon_id, heading_id, text_id, link_id, details_id => {
            log.warn("a dark message box's button cannot have the id {d} of another control, Windows' own shows", .{button.id});
            return null;
        },
        else => {},
    };
    if (SystemColors.contrast() != null) return null;
    const window = if (owner) |o| app.windowOf(o) else null;
    if (!if (window) |w| w.dark_frame else Window.nextDark(app)) return null;

    var self: MessageDialog = .{ .app = app, .message = message, .window = window, .font = .system(), .answer = message.cancel };
    defer self.look.deinit();
    for (message.buttons, self.labels[0..message.buttons.len]) |button, *l| l.* = .of(button.words);
    if (message.link) |link| self.link = .of(link.words);

    var items: [max_items]Item = undefined;
    const spec = self.layout(dpiOf(owner), &items) orelse {
        log.warn("a dark message box cannot be laid out, Windows' own shows", .{});
        return null;
    };
    var buf: [template_capacity]u16 align(4) = undefined;
    // The largest template fits, which a test checks.
    const template = TitleDialog.build(&buf, spec, self.font) catch unreachable;

    if (window) |w| {
        self.below = w.message;
        w.message = &self;
    }
    // Once the dialog returns it is gone.
    defer if (window) |w| {
        w.message = self.below;
    };
    const result = if (builtin.is_test)
        self.testDialog(owner, template)
    else
        win32.DialogBoxIndirectParamW(
            app.hinstance,
            @ptrCast(template.ptr),
            owner,
            dialogProc,
            @bitCast(@intFromPtr(&self)),
        );
    // Without a button when the app's WM_QUIT ends its loop: Cancel's
    // answer, as it was shown.
    if (result <= 0 and self.hwnd == null) {
        log.warn("a dark message box could not be made, Windows' own shows err={}", .{win32.GetLastError()});
        return null;
    }
    return self.answer;
}

/// `show`, for what a message box of `buttons` asks (MB_OK or MB_OKCANCEL,
/// with MB_DEFBUTTON2 or not) under `icon`, MB_ICONWARNING or
/// MB_ICONINFORMATION; null for any other buttons.
pub fn box(
    app: *App,
    owner: ?win32.HWND,
    caption: win32.LPCWSTR,
    text: win32.LPCWSTR,
    buttons: win32.UINT,
    icon: win32.UINT,
) ?c_int {
    const cancel: Message.Button = .{ .id = win32.IDCANCEL, .words = "Cancel" };
    const list: []const Message.Button = switch (buttons & win32.MB_TYPEMASK) {
        win32.MB_OK => &.{.{ .id = win32.IDOK, .words = "OK" }},
        win32.MB_OKCANCEL => &.{ .{ .id = win32.IDOK, .words = "OK" }, cancel },
        else => return null,
    };
    const answer = show(app, owner, &.{
        .caption = caption,
        .icon = if (icon == win32.MB_ICONWARNING) .warning else .information,
        .text = text,
        .buttons = list,
        .default = if (buttons & win32.MB_DEFMASK == win32.MB_DEFBUTTON2) list[list.len - 1].id else list[0].id,
        .cancel = list[list.len - 1].id,
    }) orelse return null;
    return answer;
}

/// A control's words in the user's language.
const Label = struct {
    buf: [max:0]u16,

    const max = 64;

    /// The source's own words if the translation does not fit.
    fn of(words: [:0]const u8) Label {
        var self: Label = undefined;
        for ([_][]const u8{ std.mem.span(i18n._(words)), words }) |text| {
            // UTF-8 has no fewer bytes than UTF-16 has units.
            if (text.len > max) continue;
            const n = std.unicode.utf8ToUtf16Le(&self.buf, text) catch continue;
            self.buf[n] = 0;
            return self;
        }
        log.warn("a message box's words are too long to show: {s}", .{words});
        self.buf[0] = 0;
        return self;
    }
};

// ---------------------------------------------------------------------
// The layout
// ---------------------------------------------------------------------

const margin = 7;
/// The icon's place, and what is between it and the text.
const icon_size = 20;
const icon_gap = 7;
const button_height = 14;
const button_gap = 4;
/// Between the heading and the text.
const heading_gap = 3;
/// Between the text, the details and the link.
const part_gap = 5;
/// Between what it says and the buttons.
const buttons_gap = 10;
/// The longest line of the text, and of one that in lines so long would be
/// higher than `max_text_height`.
const text_width = 240;
const wide_text_width = 340;
const max_text_height = 160;
/// GTK's 500 pixels (config-errors-dialog.blp), and eight lines.
const details_width = 286;
const details_height = 64;
/// What a button has beside its words, on both sides together.
const button_padding = 12;
const min_width = 120;

/// A dialog's units as Windows takes them from its font, and texts
/// measured in them.
/// https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-mapdialogrect
const Units = struct {
    dc: win32.HDC,
    saved: c_int,
    font: win32.HGDIOBJ,
    heading_font: win32.HGDIOBJ,
    /// The pixels in 4 units across and in 8 down.
    x: i32,
    y: i32,

    const Size = struct { cx: i32, cy: i32 };

    fn init(dialog: *const MessageDialog, dpi: u32) ?Units {
        const dc = win32.GetDC(null) orelse return null;
        const font = dialog.font.make(dpi);
        const heading_font = dialog.headingFont(dpi);
        const saved = saveDC(dc);
        if (font == null or heading_font == null or saved == 0) {
            if (saved != 0) _ = win32.RestoreDC(dc, saved);
            if (font) |f| _ = win32.DeleteObject(f);
            if (heading_font) |f| _ = win32.DeleteObject(f);
            _ = win32.ReleaseDC(null, dc);
            return null;
        }
        var self: Units = .{
            .dc = dc,
            .saved = saved,
            .font = font.?,
            .heading_font = heading_font.?,
            .x = undefined,
            .y = undefined,
        };
        _ = win32.SelectObject(dc, self.font);
        var tm: win32.TEXTMETRICW = std.mem.zeroes(win32.TEXTMETRICW);
        _ = win32.GetTextMetricsW(dc, &tm);
        const letters = L("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz");
        var r: win32.RECT = std.mem.zeroes(win32.RECT);
        _ = win32.DrawTextW(dc, letters, letters.len, &r, win32.DT_SINGLELINE | win32.DT_NOPREFIX | win32.DT_CALCRECT);
        self.x = @max(@divTrunc(@divTrunc(r.right, 26) + 1, 2), 1);
        self.y = @max(tm.tmHeight, 1);
        return self;
    }

    fn deinit(self: *Units) void {
        _ = win32.RestoreDC(self.dc, self.saved);
        _ = win32.DeleteObject(self.font);
        _ = win32.DeleteObject(self.heading_font);
        _ = win32.ReleaseDC(null, self.dc);
    }

    /// The units `text` takes in `font`, broken into lines no longer than
    /// `width` units.
    fn size(self: *const Units, font: win32.HGDIOBJ, text: win32.LPCWSTR, width: i32, format: win32.UINT) Size {
        _ = win32.SelectObject(self.dc, font);
        var r: win32.RECT = .{ .left = 0, .top = 0, .right = @divTrunc(width * self.x, 4), .bottom = 0 };
        _ = win32.DrawTextW(self.dc, text, -1, &r, format | win32.DT_CALCRECT);
        return .{
            .cx = @divTrunc(r.right * 4 + self.x - 1, self.x),
            .cy = @divTrunc(r.bottom * 8 + self.y - 1, self.y),
        };
    }
};

/// SaveDC, whose RestoreDC takes a font of ours out of `dc` before it is
/// deleted: one still selected is not, and leaks. Without it (0) none is to
/// be selected.
fn saveDC(dc: win32.HDC) c_int {
    if (builtin.is_test) if (test_no_saved_dc) return 0;
    return win32.SaveDC(dc);
}

/// The DPI a dialog over `owner` is made at.
fn dpiOf(owner: ?win32.HWND) u32 {
    return if (owner) |o| win32.GetDpiForWindow(o) else TabBar.systemDpi();
}

/// The heading's font at `dpi`: 12 points where the text has the 9 Windows
/// ships its message font with, as a task dialog's main instruction. The
/// caller deletes it.
pub fn headingFont(self: *const MessageDialog, dpi: u32) ?win32.HGDIOBJ {
    return self.font.scaled(12, 9).make(dpi);
}

/// How a static control of the text's style draws it.
pub const text_format = win32.DT_WORDBREAK | win32.DT_EXPANDTABS | win32.DT_NOPREFIX | win32.DT_EDITCONTROL;

/// The dialog's template: the icon, the heading, the text, the details and
/// the link beside it, then the buttons, in the dialog units of `dpi`.
/// Null without the fonts to measure them by.
fn layout(self: *const MessageDialog, dpi: u32, items: *[max_items]Item) ?TitleDialog.Spec {
    var units = Units.init(self, dpi) orelse return null;
    defer units.deinit();
    const message = self.message;
    const child = win32.WS_CHILD | win32.WS_VISIBLE;
    var list: std.ArrayList(Item) = .initBuffer(items);
    const left = margin + icon_size + icon_gap;

    list.appendAssumeCapacity(item(.static, icon_id, child | win32.SS_OWNERDRAW, margin, margin, icon_size, icon_size));
    var y: i32 = margin;
    var inner: i32 = 0;
    if (message.heading) |heading| {
        const s = units.size(units.heading_font, heading, 0, win32.DT_SINGLELINE | win32.DT_NOPREFIX);
        list.appendAssumeCapacity(item(.static, heading_id, child | win32.SS_OWNERDRAW, left, y, s.cx + 2, s.cy));
        inner = s.cx + 2;
        y += s.cy + heading_gap;
    }

    // Wider for a long text, as one of many lines may not fit the screen.
    const first_width: i32 = if (message.details == null) text_width else details_width;
    const first = units.size(units.font, message.text, first_width, text_format);
    const text = if (first.cy <= max_text_height) first else units.size(units.font, message.text, wide_text_width, text_format);
    // Larger than it was measured, as the dialog is scaled by the DPI on a
    // monitor of another, which its font's lines are not: they are 15
    // pixels high at 96 DPI and 30 at 168. A last line that does not fit
    // whole would not show (SS_EDITCONTROL).
    const width_kept = text.cx + @divTrunc(text.cx, 32) + 2;
    const slack = @divTrunc(text.cy + 5, 6);
    // One line alone is level with the icon.
    const alone = message.heading == null and message.details == null and message.link == null;
    if (alone and text.cy < icon_size) y += @divTrunc(icon_size - text.cy, 2);
    list.appendAssumeCapacity(item(.static, text_id, child | win32.SS_NOPREFIX | win32.SS_EDITCONTROL, left, y, width_kept, text.cy + slack));
    inner = @max(inner, width_kept);
    // The slack goes into the gap below, as far as there is one.
    y += text.cy + @max(slack - part_gap, 0);
    if (message.details != null) {
        const style = child | win32.WS_BORDER | win32.WS_TABSTOP | win32.WS_VSCROLL |
            win32.ES_MULTILINE | win32.ES_READONLY | win32.ES_AUTOVSCROLL;
        y += part_gap;
        list.appendAssumeCapacity(item(.edit, details_id, style, left, y, details_width, details_height));
        inner = @max(inner, details_width);
        y += details_height;
    }
    if (message.link != null) {
        const s = units.size(units.font, &self.link.buf, 0, win32.DT_SINGLELINE);
        y += part_gap;
        list.appendAssumeCapacity(item(.button, link_id, child | win32.WS_TABSTOP | win32.WS_GROUP | win32.BS_OWNERDRAW, left, y, s.cx + 2, s.cy + 1));
        inner = @max(inner, s.cx + 2);
        y += s.cy + 1;
    }
    y = @max(y, margin + icon_size) + buttons_gap;

    var widths: [max_buttons]i32 = undefined;
    var row: i32 = -button_gap;
    for (message.buttons, 0..) |_, i| {
        const s = units.size(units.font, &self.labels[i].buf, 0, win32.DT_SINGLELINE);
        widths[i] = @max(s.cx + button_padding, TitleDialog.button_width);
        row += widths[i] + button_gap;
    }
    const width = @max(left + inner, margin + row, min_width) + margin;
    var x = width - margin - row;
    for (message.buttons, 0..) |button, i| {
        const kind: u32 = if (button.id == message.default) win32.BS_DEFPUSHBUTTON else win32.BS_PUSHBUTTON;
        const group: u32 = if (i == 0) win32.WS_GROUP else 0;
        list.appendAssumeCapacity(item(.button, button.id, child | win32.WS_TABSTOP | group | kind, x, y, widths[i], button_height));
        x += widths[i] + button_gap;
    }

    return .{
        // DS_CENTER where `init` cannot place it over its owner.
        .style = win32.WS_POPUP | win32.WS_CAPTION | win32.WS_SYSMENU |
            win32.DS_MODALFRAME | win32.DS_SETFONT | win32.DS_CENTER,
        // Mirrored for a language written from the right, as the title
        // prompt is.
        .ex_style = if (i18n.windows.rightToLeft()) win32.WS_EX_LAYOUTRTL else 0,
        .x = 0,
        .y = 0,
        .cx = std.math.lossyCast(i16, width),
        .cy = std.math.lossyCast(i16, y + button_height + margin),
        .caption = L(""),
        .items = list.items,
    };
}

fn item(class: Item.Class, id: u16, style: u32, x: i32, y: i32, cx: i32, cy: i32) Item {
    return .{
        .class = class,
        .id = id,
        .style = style,
        .x = std.math.lossyCast(i16, x),
        .y = std.math.lossyCast(i16, y),
        .cx = std.math.lossyCast(i16, cx),
        .cy = std.math.lossyCast(i16, cy),
        .text = L(""),
    };
}

// ---------------------------------------------------------------------
// The dialog
// ---------------------------------------------------------------------

/// WM_INITDIALOG: its mode, its place over the owner, its texts, the
/// keyboard focus on the default button, and what a warning sounds like.
fn init(self: *MessageDialog, hwnd: win32.HWND) void {
    self.hwnd = hwnd;
    self.look.apply(hwnd, true);
    if (win32.GetWindow(hwnd, win32.GW_OWNER)) |owner| TitleDialog.placeOverOwner(hwnd, owner);
    const message = self.message;
    _ = win32.SetWindowTextW(hwnd, message.caption);
    if (message.heading) |heading| _ = win32.SetDlgItemTextW(hwnd, heading_id, heading);
    _ = win32.SetDlgItemTextW(hwnd, text_id, message.text);
    if (message.details) |details| _ = win32.SetDlgItemTextW(hwnd, details_id, details);
    if (message.link != null) self.initButton(hwnd, link_id, &self.link);
    for (message.buttons, self.labels[0..message.buttons.len]) |button, *l| self.initButton(hwnd, button.id, l);
    if (win32.GetDlgItem(hwnd, message.default)) |button| _ = win32.SetFocus(button);
    const sound = switch (message.icon) {
        .warning => win32.MB_ICONWARNING,
        .information => win32.MB_ICONINFORMATION,
        // Its version, or an update: nothing went wrong.
        .app => return,
    };
    if (builtin.is_test) test_beeps += 1 else _ = win32.MessageBeep(sound);
}

/// Its words, and a procedure of ours before its own, for the keys the
/// dialog manager has no meaning for.
fn initButton(self: *MessageDialog, hwnd: win32.HWND, id: u16, words: *const Label) void {
    const button = win32.GetDlgItem(hwnd, id) orelse return;
    _ = win32.SetWindowTextW(button, &words.buf);
    const own = win32.GetWindowLongPtrW(button, win32.GWLP_WNDPROC);
    if (own == 0) return log.warn("a message box's button has no procedure err={}", .{win32.GetLastError()});
    self.button_proc = @ptrFromInt(@as(usize, @bitCast(own)));
    _ = win32.SetWindowLongPtrW(button, win32.GWLP_WNDPROC, @bitCast(@intFromPtr(&buttonProc)));
}

/// Give the dialogs over `window` its mode again, as it or a colour of the
/// system's changed (`Window.invalidateControls`).
pub fn followWindow(window: *const Window) void {
    var next = window.message;
    while (next) |self| : (next = self.below) {
        const hwnd = self.hwnd orelse continue;
        self.look.apply(hwnd, window.dark_frame);
        // In the accent colour, which can change alone.
        if (win32.GetDlgItem(hwnd, link_id)) |link| _ = win32.InvalidateRect(link, null, .FALSE);
    }
}

fn dialogProc(
    hwnd: win32.HWND,
    msg: win32.UINT,
    wparam: win32.WPARAM,
    lparam: win32.LPARAM,
) callconv(.winapi) isize {
    App.handler_depth += 1;
    defer App.handler_depth -= 1;
    // FALSE: `init` gives the default button the focus.
    if (msg == win32.WM_INITDIALOG) {
        _ = win32.SetWindowLongPtrW(hwnd, win32.GWLP_USERDATA, lparam);
        if (of(hwnd)) |self| self.init(hwnd);
        return 0;
    }
    // Messages before WM_INITDIALOG are the dialog manager's.
    const self = of(hwnd) orelse return 0;
    switch (msg) {
        // Clicks alone, which are also how the dialog manager says Enter and
        // Escape: a second click on the link is another notification of it.
        win32.WM_COMMAND => {
            if (win32.hiword(wparam) != win32.BN_CLICKED) return 0;
            return @intFromBool(self.command(hwnd, @truncate(wparam)));
        },
        win32.WM_DRAWITEM => {
            self.draw(@ptrFromInt(@as(usize, @bitCast(lparam))));
            return 1;
        },
        win32.WM_COPY => {
            self.copy(hwnd) catch |err| log.warn("cannot copy a message box's text err={}", .{err});
            return 1;
        },
        else => return self.look.color(msg, wparam) orelse 0,
    }
}

/// The one `hwnd` is of, or null before its WM_INITDIALOG.
pub fn of(hwnd: win32.HWND) ?*MessageDialog {
    const v = win32.GetWindowLongPtrW(hwnd, win32.GWLP_USERDATA);
    if (v == 0) return null;
    return @ptrFromInt(@as(usize, @bitCast(v)));
}

/// A button, the link, or IDCANCEL, which the dialog manager sends for
/// Escape and the close button whether there is a Cancel or not.
fn command(self: *MessageDialog, hwnd: win32.HWND, id: u16) bool {
    if (id == link_id) {
        const link = self.message.link orelse return false;
        link.open(link.url);
        return true;
    }
    self.answer = for (self.message.buttons) |button| {
        if (button.id == id) break id;
    } else if (id == win32.IDCANCEL) self.message.cancel else return false;
    if (builtin.is_test) test_ended += 1;
    _ = win32.EndDialog(hwnd, 1);
    return true;
}

/// A button's messages, and the link's: Ctrl+C copies, as in a message
/// box, and the link is one to the pointer and to Enter, which presses the
/// default button from any other.
fn buttonProc(
    hwnd: win32.HWND,
    msg: win32.UINT,
    wparam: win32.WPARAM,
    lparam: win32.LPARAM,
) callconv(.winapi) win32.LRESULT {
    const dialog = win32.GetAncestor(hwnd, win32.GA_PARENT) orelse return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
    const self = of(dialog) orelse return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
    const is_link = win32.GetDlgItem(dialog, link_id) == hwnd;
    switch (msg) {
        win32.WM_KEYDOWN => switch (wparam) {
            'C' => if (win32.GetKeyState(@intCast(win32.VK_CONTROL)) < 0) {
                _ = win32.SendMessageW(dialog, win32.WM_COPY, 0, 0);
                return 0;
            },
            win32.VK_RETURN => if (is_link) {
                _ = win32.SendMessageW(dialog, win32.WM_COMMAND, link_id, @bitCast(@intFromPtr(hwnd)));
                return 0;
            },
            else => {},
        },
        win32.WM_GETDLGCODE => if (is_link and lparam != 0) {
            const key: *const win32.MSG = @ptrFromInt(@as(usize, @bitCast(lparam)));
            if (key.message == win32.WM_KEYDOWN and key.wParam == win32.VK_RETURN) return win32.DLGC_WANTMESSAGE;
        },
        win32.WM_SETCURSOR => if (is_link) {
            _ = win32.SetCursor(win32.LoadCursorW(null, win32.IDC_HAND));
            return 1;
        },
        else => {},
    }
    return win32.CallWindowProcW(self.button_proc.?, hwnd, msg, wparam, lparam);
}

/// https://learn.microsoft.com/en-us/windows/win32/api/commctrl/nf-commctrl-loadiconwithscaledown
pub const LoadIconFn = *const fn (
    inst: ?win32.HINSTANCE,
    name: win32.ResourceW,
    cx: c_int,
    cy: c_int,
    icon: *?win32.HICON,
) callconv(.winapi) win32.HRESULT;

/// For tests: stands for LoadIconWithScaleDown, which the test runner's
/// comctl32 does not have (`About.comctl6`).
pub var test_load_icon: if (builtin.is_test) ?LoadIconFn else void = if (builtin.is_test) null else {};

/// LoadIconWithScaleDown, where there is one.
fn loadIcon() ?LoadIconFn {
    if (builtin.is_test) return test_load_icon;
    return About.comctl6(LoadIconFn, "LoadIconWithScaleDown");
}

/// The message's icon, `size` pixels square. LoadIconWithScaleDown gives
/// one made for that size, and of the system's signs those that Windows'
/// own box shows. LoadIconW, where that fails or the process has an older
/// comctl32, gives them as older versions of Windows drew them, in one
/// size.
fn drawIcon(self: *const MessageDialog, dc: win32.HDC, at: win32.RECT, size: c_int) void {
    const inst: ?win32.HINSTANCE, const name: win32.ResourceW = switch (self.message.icon) {
        .warning => .{ null, win32.IDI_WARNING },
        .information => .{ null, win32.IDI_INFORMATION },
        .app => .{ self.app.hinstance, @ptrFromInt(icon_resource_id) },
    };
    var made: ?win32.HICON = null;
    if (loadIcon()) |load| {
        const hr = load(inst, name, size, size, &made);
        if (hr < 0) log.warn("LoadIconWithScaleDown failed hr=0x{x}", .{@as(u32, @bitCast(hr))});
    }
    defer if (made) |icon| {
        _ = win32.DestroyIcon(icon);
    };
    const icon = made orelse win32.LoadIconW(inst, name) orelse return;
    _ = win32.DrawIconEx(dc, at.left, at.top, icon, size, size, 0, null, win32.DI_NORMAL | win32.DI_NOMIRROR);
}

/// WM_DRAWITEM: the icon, the heading and the link, on the body's ground.
fn draw(self: *const MessageDialog, it: *const win32.DRAWITEMSTRUCT) void {
    const dc = it.hDC;
    const dark: SearchBar.Colors = .of(true);
    const ground, const ink = if (self.look.dark)
        .{ dark.bar, dark.text }
    else
        .{ win32.GetSysColor(win32.COLOR_BTNFACE), win32.GetSysColor(win32.COLOR_BTNTEXT) };
    if (if (self.look.dark) self.look.ground else win32.GetSysColorBrush(win32.COLOR_BTNFACE)) |brush| {
        _ = win32.FillRect(dc, &it.rcItem, brush);
    }
    const dpi = if (it.hwndItem) |h| win32.GetDpiForWindow(h) else win32.USER_DEFAULT_SCREEN_DPI;

    const font: ?win32.HGDIOBJ = switch (it.CtlID) {
        icon_id => return self.drawIcon(dc, it.rcItem, win32.GetSystemMetricsForDpi(win32.SM_CXICON, dpi)),
        heading_id => self.headingFont(dpi),
        link_id => underlined(it.hwndItem),
        else => return,
    };
    defer if (font) |f| {
        _ = win32.DeleteObject(f);
    };
    const text = if (it.CtlID == link_id) &self.link.buf else self.message.heading orelse return;
    const color = if (it.CtlID == link_id) SystemColors.on(ground, SystemColors.accent().on(self.look.dark).text) else SystemColors.on(ground, ink);

    const saved = saveDC(dc);
    if (saved == 0) return;
    defer _ = win32.RestoreDC(dc, saved);
    if (font) |f| _ = win32.SelectObject(dc, f);
    _ = win32.SetBkMode(dc, win32.TRANSPARENT);
    _ = win32.SetTextColor(dc, color);
    var r = it.rcItem;
    _ = win32.DrawTextW(dc, text, -1, &r, win32.DT_SINGLELINE | win32.DT_NOPREFIX | win32.DT_END_ELLIPSIS);
    if (it.CtlID == link_id and it.itemState & win32.ODS_FOCUS != 0 and it.itemState & win32.ODS_NOFOCUSRECT == 0) {
        // Its dots are where the ground and white differ.
        _ = win32.SetTextColor(dc, 0xffffff);
        _ = win32.SetBkColor(dc, 0);
        _ = win32.DrawFocusRect(dc, &it.rcItem);
    }
}

/// The font of `control`, underlined.
fn underlined(control: ?win32.HWND) ?win32.HGDIOBJ {
    const own = win32.SendMessageW(control orelse return null, win32.WM_GETFONT, 0, 0);
    if (own == 0) return null;
    var lf: win32.LOGFONTW = undefined;
    if (win32.GetObjectW(@ptrFromInt(@as(usize, @bitCast(own))), @sizeOf(win32.LOGFONTW), &lf) == 0) return null;
    lf.lfUnderline = 1;
    return win32.CreateFontIndirectW(&lf);
}

/// Ctrl+C: what the dialog says, laid out as a message box copies it.
fn copy(self: *const MessageDialog, hwnd: win32.HWND) !void {
    const alloc = self.app.core_app.alloc;
    const message = self.message;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    const line = "---------------------------\r\n";
    try out.appendSlice(alloc, line);
    try append(alloc, &out, message.caption);
    try out.appendSlice(alloc, line);
    if (message.heading) |heading| try append(alloc, &out, heading);
    try append(alloc, &out, message.text);
    if (message.details) |details| try append(alloc, &out, details);
    if (message.link) |link| {
        try out.appendSlice(alloc, link.url);
        try out.appendSlice(alloc, "\r\n");
    }
    try out.appendSlice(alloc, line);
    for (message.buttons, self.labels[0..message.buttons.len]) |_, *l| {
        const words = try clipboard.utf8FromWide(alloc, std.mem.span(@as(win32.LPCWSTR, &l.buf)));
        defer alloc.free(words);
        // Without the mark of a key; two of them are one "&".
        var marked = false;
        for (words) |c| {
            marked = c == '&' and !marked;
            if (!marked) try out.append(alloc, c);
        }
        try out.appendSlice(alloc, "   ");
    }
    try out.appendSlice(alloc, "\r\n" ++ line);
    try clipboard.writeClipboard(alloc, hwnd, .text(out.items));
}

/// `text` and the end of its line, its own lines ended as Windows' are.
fn append(alloc: std.mem.Allocator, out: *std.ArrayList(u8), text: win32.LPCWSTR) !void {
    const utf8 = try clipboard.utf8FromWide(alloc, std.mem.span(text));
    defer alloc.free(utf8);
    try appendLines(alloc, out, utf8);
    try out.appendSlice(alloc, "\r\n");
}

/// `text` with every line of it ended as Windows' are.
pub fn appendLines(alloc: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    for (text, 0..) |c, i| {
        if (c == '\n' and (i == 0 or text[i - 1] != '\r')) try out.append(alloc, '\r');
        try out.append(alloc, c);
    }
}

/// Run in place of DialogBoxIndirectParamW in tests (`test_run`).
fn testDialog(self: *MessageDialog, owner: ?win32.HWND, template: []align(4) const u16) isize {
    if (test_fail) return -1;
    const run = test_run.?;
    const hwnd = win32.CreateDialogIndirectParamW(
        self.app.hinstance,
        @ptrCast(template.ptr),
        owner,
        dialogProc,
        @bitCast(@intFromPtr(self)),
    ) orelse return -1;
    defer _ = win32.DestroyWindow(hwnd);
    run(hwnd);
    // As the dialog's own loop: every message, not a peek for WM_QUIT
    // alone, which comes out only once no other posted one is waiting.
    var quit = false;
    var msg: win32.MSG = undefined;
    while (win32.PeekMessageW(&msg, null, 0, 0, win32.PM_REMOVE).toBool()) {
        if (msg.message == win32.WM_QUIT) {
            quit = true;
            continue;
        }
        _ = win32.TranslateMessage(&msg);
        _ = win32.DispatchMessageW(&msg);
    }
    return @intFromBool(!quit);
}

test "win32: a dark question's text still fits on a monitor of another scale" {
    // The dialog is made for the scale of its owner's monitor, and Windows
    // scales it on another by the ratio of the two, in which its font's
    // letters and lines are not.
    const alloc = std.testing.allocator;
    const scales = [_]i32{ 96, 120, 144, 168, 192, 216, 240, 288, 384 };
    for ([_]struct { []const u8, usize }{
        .{ "Short.", 1 },
        .{ "Close Window?\n\nAll terminal sessions in this window will be terminated.", 1 },
        .{ "One.\nTwo.\nThree.", 1 },
        .{ "word ", 60 },
        .{ "theme: a line of a config's error\n", 20 },
    }, 0..) |case, n| {
        var utf8: std.ArrayList(u8) = .empty;
        defer utf8.deinit(alloc);
        for (0..case[1]) |_| try utf8.appendSlice(alloc, case[0]);
        const text = try std.unicode.utf8ToUtf16LeAllocZ(alloc, utf8.items);
        defer alloc.free(text);
        const message: Message = .{
            .caption = L("Ghostty"),
            .icon = .warning,
            .text = text,
            .buttons = &.{},
            .default = win32.IDOK,
            .cancel = win32.IDOK,
        };
        const dialog: MessageDialog = .{ .app = undefined, .message = &message, .window = null, .font = .system(), .answer = 0 };
        for (scales) |from| {
            var items: [max_items]Item = undefined;
            const spec = dialog.layout(@intCast(from), &items) orelse return error.TestUnexpectedResult;
            const text_item = for (spec.items) |it| {
                if (it.id == text_id) break it;
            } else return error.TestUnexpectedResult;
            const made: win32.SIZE = made: {
                var units = Units.init(&dialog, @intCast(from)) orelse return error.TestUnexpectedResult;
                defer units.deinit();
                break :made .{ .cx = @divTrunc(text_item.cx * units.x, 4), .cy = @divTrunc(text_item.cy * units.y, 8) };
            };
            for (scales) |to| {
                errdefer std.debug.print("text {d}, from {d} to {d}\n", .{ n, from, to });
                const width = @divTrunc(made.cx * to, from);
                const height = @divTrunc(made.cy * to, from);
                var units = Units.init(&dialog, @intCast(to)) orelse return error.TestUnexpectedResult;
                defer units.deinit();
                _ = win32.SelectObject(units.dc, units.font);
                var r: win32.RECT = .{ .left = 0, .top = 0, .right = width, .bottom = 0 };
                _ = win32.DrawTextW(units.dc, text.ptr, -1, &r, text_format | win32.DT_CALCRECT);
                errdefer std.debug.print("{d}x{d} for {any}\n", .{ width, height, r });
                try std.testing.expect(r.right <= width and r.bottom <= height);
            }
        }
    }
}

test "win32: the largest message box's template has room" {
    // Everything one can have, in the font with the longest name.
    const open = struct {
        fn open(_: []const u8) void {}
    }.open;
    const words = "Reload Configuration";
    const message: Message = .{
        .caption = L("Ghostty"),
        .icon = .warning,
        .heading = L("Configuration Errors"),
        .text = L("Some."),
        .details = L("One.\r\nTwo.\r\n"),
        .link = .{ .words = words, .url = "", .open = &open },
        .buttons = &@as([max_buttons]Message.Button, @splat(.{ .id = win32.IDOK, .words = words })),
        .default = win32.IDOK,
        .cancel = win32.IDOK,
    };
    const dialog: MessageDialog = .{
        .app = undefined,
        .message = &message,
        .window = null,
        .font = .system(),
        .labels = @splat(.of(words)),
        .link = .of(words),
        .answer = 0,
    };
    var items: [max_items]Item = undefined;
    const spec = dialog.layout(96, &items) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(max_items, spec.items.len);
    var buf: [template_capacity]u16 align(4) = undefined;
    _ = try TitleDialog.build(&buf, spec, TitleDialog.longest_font);
}
