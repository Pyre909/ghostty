//! A terminal's notice, as GTK's window shows its in-app notifications
//! in toasts (`addToast` in src/apprt/gtk/class/window.zig, with
//! `app-notifications`): a line of text low over the terminal for three
//! seconds, GTK's timeout, when something was copied to the clipboard or
//! the clipboard was cleared (`clipboard-copy`), and when the
//! configuration was reloaded (`config-reload`). Not a toast in Windows'
//! sense, a desktop notification (toast.zig).
//!
//! GTK's toasts belong to the window, which shows one at a time and
//! queues the others; a notice belongs to a terminal and a new one takes
//! the place of the one showing, its three seconds starting again. A
//! window with no split shows it where GTK does, low at its centre; with
//! splits it is over the terminal that copied, or the focused one. GTK
//! shows `config-reload` for every change of the app's configuration,
//! which includes the one a change of the system's color scheme makes;
//! this one for a reload from disk alone, which is what its words say.
//!
//! It is one of the terminal's overlays (Overlays.zig): a child window of
//! its frame, above the others, as GTK's toast overlay is over all of its
//! window's content, which every layout places, hidden with its terminal
//! and following it to a new frame; the pointer and clicks over it go to
//! the terminal under it. Its window is made the first time it shows, and
//! again at the next notice if it could not be.

const std = @import("std");

const apprt = @import("../../apprt.zig");
const configpkg = @import("../../config.zig");
const i18n = @import("../../os/main.zig").i18n;
const win32 = @import("win32.zig");
const Surface = @import("Surface.zig").Surface;
const Overlays = @import("Overlays.zig");
const Written = @import("clipboard.zig").Written;
const SearchBar = @import("SearchBar.zig");
const HideTimer = @import("HideTimer.zig").HideTimer;

const RECT = win32.RECT;
const L = win32.L;
const Size = Overlays.Size;
const log = std.log.scoped(.win32);

pub const class_name = "GhosttyAppNoticeClass";

/// The WM_TIMER on the terminal's window that hides the notice (`timer`),
/// beside `ResizeOverlay.timer_id` and the others its WM_TIMER tells
/// apart.
pub const timer_id: win32.UINT_PTR = 7;

/// How long a notice shows: GTK's (`toast.setTimeout(3)`).
pub const duration_ms: u32 = 3000;

/// The longest text a notice shows, in UTF-16 code units; in place of a
/// longer translation it shows GTK's English.
const max_text = 128;

/// What a notice says, in GTK's words.
pub const Message = enum {
    copied,
    cleared,
    reloaded,

    /// The words, which the user's language is looked up by.
    pub fn msgid(self: Message) [:0]const u8 {
        return switch (self) {
            .copied => "Copied to clipboard",
            .cleared => "Cleared clipboard",
            .reloaded => "Reloaded the configuration",
        };
    }

    /// What a write to the clipboard `clipboard` that left `written`
    /// there is told with under `config`, as GTK's window tells it
    /// (`surfaceClipboardWrite` in gtk/class/window.zig): the standard
    /// clipboard's alone, with `clipboard-copy`; cleared if nothing with
    /// data in it was written (`clipboard.Written`).
    pub fn ofWrite(
        config: *const configpkg.Config,
        clipboard: apprt.Clipboard,
        written: Written,
    ) ?Message {
        if (clipboard != .standard) return null;
        if (!config.@"app-notifications".@"clipboard-copy") return null;
        return switch (written) {
            .data => .copied,
            .nothing => .cleared,
        };
    }
};

/// The timer that hides the notice.
pub const Timer = HideTimer(timer_id);

/// A terminal's notice (`Overlays.app_notice`).
pub const Notice = struct {
    /// Its window, a child of the terminal's frame, made the first time it
    /// shows; null until then, if it could not be made, and once it is
    /// destroyed (its WM_DESTROY).
    hwnd: ?win32.HWND = null,
    /// What it shows, in `buf`; null once its timer or a failure has
    /// hidden it, kept while its terminal is hidden. The notice is never
    /// moved, being in its terminal's `Surface`, whose address the core
    /// keeps.
    text: ?[:0]const u16 = null,
    buf: [max_text:0]u16 = undefined,
    /// The size of `text` in the overlays' font; measured again when
    /// either changes.
    text_size: Size = .{ .width = 0, .height = 0 },
    measured: bool = false,
    /// What hides it, `duration_ms` after it last showed.
    timer: Timer = .{},

    /// Nothing is owned: the text is in `buf`.
    pub fn deinit(self: *Notice, alloc: std.mem.Allocator) void {
        _ = alloc;
        self.text = null;
    }

    /// Show `message` in the user's language, which its window draws and
    /// is named; in GTK's English if the translation is not UTF-8 or is
    /// longer than a notice holds.
    fn setText(self: *Notice, message: Message) void {
        const len = wide(&self.buf, std.mem.span(i18n._(message.msgid().ptr))) orelse
            wide(&self.buf, message.msgid()).?;
        self.buf[len] = 0;
        self.text = self.buf[0..len :0];
        self.measured = false;
        const hwnd = self.hwnd orelse return;
        // Its name, for what reads windows' text, as screen readers do.
        _ = win32.SetWindowTextW(hwnd, self.buf[0..len :0].ptr);
        _ = win32.InvalidateRect(hwnd, null, .FALSE);
    }

    /// Hide it, until it shows again; its place in the stack is kept.
    fn hide(self: *Notice) void {
        self.text = null;
        if (self.hwnd) |hwnd| _ = win32.SetWindowTextW(hwnd, L(""));
        Overlays.hideWindow(self.hwnd);
    }

    /// Where the notice goes over a terminal `pane` big at `dpi`, in the
    /// terminal's client coordinates (`rectIn`), for `Overlays.place`.
    pub fn placeIn(self: *const Notice, dpi: u32, pane: Size) ?Overlays.Placed {
        const in = rectIn(.init(dpi), pane, self.text_size) orelse return null;
        return .{ .in = in, .redraw = false };
    }

    /// Where the text goes in the notice at `dpi`: inside its padding,
    /// which centres it; cut at the right in one narrower than the text.
    pub fn textIn(self: *const Notice, dpi: u32, width: i32) RECT {
        _ = width;
        const m = Metrics.init(dpi);
        return .{ .left = m.pad_x, .top = m.pad_y, .right = m.pad_x + self.text_size.width, .bottom = m.pad_y + self.text_size.height };
    }

    /// Its ends, round by half its height, which is less than a toast's
    /// radius (`Metrics`), as CSS cuts one to what fits.
    pub fn corners(self: *const Notice, dpi: u32) Overlays.Corners {
        _ = self;
        return .all(SearchBar.Metrics.scale(150, dpi));
    }
};

/// `utf8` in UTF-16 in `buf`; how many code units, or null if it is not
/// UTF-8 or is longer than the buffer.
fn wide(buf: *[max_text:0]u16, utf8: []const u8) ?usize {
    // Validated first: calcUtf16LeLen slices the sequence a lead byte
    // announces without checking that the input holds it, so a text that
    // ends partway through a character would be read past its end.
    if (!std.unicode.utf8ValidateSlice(utf8)) return null;
    const len = std.unicode.calcUtf16LeLen(utf8) catch return null;
    if (len > max_text) return null;
    return std.unicode.utf8ToUtf16Le(buf, utf8) catch null;
}

// GTK's words fit, so a notice always has those to fall back on.
comptime {
    for (std.enums.values(Message)) |m| std.debug.assert(m.msgid().len <= max_text);
}

/// Show `message` over `surface` for `duration_ms`, in place of the notice
/// it shows, its window made first if it has none. If its window cannot
/// be made, or its timer cannot be started, which would leave it shown,
/// it does not show.
pub fn show(surface: *Surface, message: Message) void {
    const self = &surface.overlays.app_notice;
    if (self.hwnd == null) {
        // A text kept from a window since destroyed: named and drawn
        // again in the new one.
        self.text = null;
        self.hwnd = Overlays.make(surface, class_name) orelse {
            log.warn("cannot make a notice err={}", .{win32.GetLastError()});
            return;
        };
    }
    // Replaces the timer an earlier notice started.
    if (!self.timer.start(surface, duration_ms)) {
        log.warn("cannot start the notice's timer err={}", .{win32.GetLastError()});
        self.hide();
        return;
    }
    self.setText(message);
    Overlays.place(surface);
}

/// The notice's timer on `surface` fired: it hides once `duration_ms` has
/// passed since it last showed (`HideTimer.fired`).
pub fn timer(surface: *Surface) void {
    const self = &surface.overlays.app_notice;
    if (self.timer.fired(surface, self.text != null)) self.hide();
}

/// The notice's sizes at a DPI, from those of a toast at 96 (libadwaita's
/// `toast`): the padding before its text, 12 pixels and the text's margin
/// of 6, and over it, 6; and how far its bottom is from the terminal's.
/// Its radius is 150 (`Notice.corners`).
/// https://gitlab.gnome.org/GNOME/libadwaita/-/blob/ad446167acf3e6d1ee693f98ca636268be8592a1/src/stylesheet/widgets/_misc.scss#L38
pub const Metrics = struct {
    /// Between the text and the notice's left and right edges.
    pad_x: i32,
    /// Between the text and its top and bottom edges.
    pad_y: i32,
    /// Between the notice and the terminal's bottom edge.
    margin: i32,

    pub fn init(dpi: u32) Metrics {
        return .{
            .pad_x = SearchBar.Metrics.scale(18, dpi),
            .pad_y = SearchBar.Metrics.scale(6, dpi),
            .margin = SearchBar.Metrics.scale(24, dpi),
        };
    }
};

/// Where a notice of text `text` big goes over a terminal `pane` big, in
/// the terminal's client coordinates: centred across, its margin above
/// the bottom, as wide and tall as the text with its padding but no wider
/// or taller than the terminal, and against the top of one too short for
/// the margin; null for a terminal with no area. The extra pixel of an
/// odd remainder is after it.
pub fn rectIn(m: Metrics, pane: Size, text: Size) ?RECT {
    if (pane.width <= 0 or pane.height <= 0) return null;
    const width = @min(@max(0, text.width) + 2 * m.pad_x, pane.width);
    const height = @min(@max(0, text.height) + 2 * m.pad_y, pane.height);
    const left = @divTrunc(pane.width - width, 2);
    const top = @max(0, pane.height - m.margin - height);
    return .{ .left = left, .top = top, .right = left + width, .bottom = top + height };
}

test "win32: a notice is low at its terminal's centre, inside a terminal too small for it" {
    const testing = std.testing;
    const m = Metrics.init(96);
    try testing.expectEqual(24, m.margin);
    try testing.expectEqual(36, Metrics.init(144).margin);

    const text: Size = .{ .width = 100, .height = 16 };
    // 136 by 28 with its padding; an odd remainder's extra pixel after it.
    try testing.expectEqual(
        RECT{ .left = 332, .top = 549, .right = 468, .bottom = 577 },
        rectIn(m, .{ .width = 801, .height = 601 }, text).?,
    );
    // Too short for the margin: against the top. Smaller than the text:
    // as big as the terminal.
    try testing.expectEqual(RECT{ .left = 332, .top = 0, .right = 468, .bottom = 28 }, rectIn(m, .{ .width = 801, .height = 40 }, text).?);
    try testing.expectEqual(RECT{ .left = 0, .top = 0, .right = 50, .bottom = 10 }, rectIn(m, .{ .width = 50, .height = 10 }, text).?);
    try testing.expect(rectIn(m, .{ .width = 0, .height = 600 }, text) == null);
    try testing.expect(rectIn(m, .{ .width = 800, .height = 0 }, text) == null);
}

test "win32: a clipboard write is told for the standard clipboard alone, as copied or cleared, with clipboard-copy" {
    const testing = std.testing;
    var config = try configpkg.Config.default(testing.allocator);
    defer config.deinit();

    // The default tells it.
    try testing.expectEqual(Message.copied, Message.ofWrite(&config, .standard, .data).?);
    try testing.expectEqual(Message.cleared, Message.ofWrite(&config, .standard, .nothing).?);
    try testing.expect(Message.ofWrite(&config, .selection, .data) == null);
    try testing.expect(Message.ofWrite(&config, .primary, .data) == null);

    config.@"app-notifications".@"clipboard-copy" = false;
    try testing.expect(Message.ofWrite(&config, .standard, .data) == null);
    try testing.expect(Message.ofWrite(&config, .standard, .nothing) == null);
}

test "win32: a notice is in the user's language, or GTK's English for a translation it cannot hold" {
    if (comptime !i18n.windows.embedded) return error.SkipZigTest;
    const testing = std.testing;
    const alloc = testing.allocator;
    const W = std.unicode.utf8ToUtf16LeStringLiteral;
    const long: [max_text + 1]u8 = @splat('x');
    const catalog = try @import("../../os/i18n_catalog.zig").write(alloc, &.{
        .{ "Copied to clipboard", "In die Zwischenablage kopiert" },
        .{ "Cleared clipboard", &long },
    });
    defer alloc.free(catalog);
    try i18n.windows.testUse(catalog);
    defer i18n.windows.testUse(null) catch unreachable;

    var notice: Notice = .{};
    notice.setText(.copied);
    try testing.expectEqualSlices(u16, W("In die Zwischenablage kopiert"), notice.text.?);
    notice.setText(.cleared);
    try testing.expectEqualSlices(u16, W("Cleared clipboard"), notice.text.?);
    notice.setText(.reloaded);
    try testing.expectEqualSlices(u16, W("Reloaded the configuration"), notice.text.?);

    // As long as it holds: taken whole.
    var buf: [max_text:0]u16 = undefined;
    try testing.expectEqual(max_text, wide(&buf, long[0..max_text]).?);
    // A text that ends partway through a character is not UTF-8.
    try testing.expect(wide(&buf, "a\xc3") == null);
    try testing.expect(wide(&buf, "\xf0\x9f\x98") == null);
    try testing.expect(wide(&buf, &long) == null);
    // Not UTF-8, which the catalog's writer refuses: not taken.
    try testing.expect(wide(&buf, "\xff") == null);
}
