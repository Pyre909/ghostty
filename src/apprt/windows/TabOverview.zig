//! A window's tab overview, as GTK's AdwTabOverview and macOS's own show
//! one for `toggle_tab_overview`: every tab of the window as a card, in
//! the tabs' order, then one with a "+" for a new tab, and over them a
//! field that narrows them by title or directory. A card is chosen with the
//! arrows and Enter or a click, and closed with its "×", which it has under
//! the pointer, a middle click or Delete.
//!
//! The layout, the hit testing, the movement through the grid, the filter
//! and what each key in the field does are pure functions, so that they
//! can be tested on any input; the window that shows them follows.
//!
//! A card shows its tab's terminals as they were when it was first drawn,
//! as GTK's does those of a tab that is not shown. A hidden terminal has
//! no frame to copy, so its renderer draws one for the card, without the
//! terminal being told that it shows (Thumbnails.zig). Until it has, there
//! is the terminals' background.
//!
//! It is painted on a layer (Chrome.zig), its cards with round corners, or
//! with GDI and square ones, while there is no device for a layer.

const std = @import("std");
const Allocator = std.mem.Allocator;

const input = @import("../../input.zig");
const win32 = @import("win32.zig");
const App = @import("App.zig").App;
const Surface = @import("Surface.zig").Surface;
const Window = @import("Window.zig");
const Canvas = @import("Canvas.zig").Canvas;
const Chrome = @import("Chrome.zig");
const CommandPalette = @import("CommandPalette.zig");
const SearchBar = @import("SearchBar.zig");
const Hint = @import("Hint.zig");
const FrameColors = @import("FrameColors.zig");
const SystemColors = @import("SystemColors.zig");
const Transparency = @import("Transparency.zig");
const Mica = @import("Mica.zig");
const overlay_keys = @import("overlay_keys.zig");
const messageFont = @import("TabBar.zig").messageFont;
const TabBar = @import("TabBar.zig");
const TabColor = @import("tab_color.zig").TabColor;
const Thumbnails = @import("Thumbnails.zig");
const wideFromUtf8 = @import("clipboard.zig").wideFromUtf8;
const utf8FromWide = @import("clipboard.zig").utf8FromWide;

const RECT = win32.RECT;
const L = win32.L;

const log = std.log.scoped(.win32);

/// The overview's sizes at a DPI.
pub const Metrics = struct {
    /// Around the header and the grid; twice that at the grid's sides,
    /// where there is room for it.
    pad: i32,
    /// Between two cards, either way.
    gap: i32,
    /// The header's height, the field's, and the most the field is wide.
    header: i32,
    field: i32,
    /// The least and the most a card is wide.
    card_min: i32,
    card_max: i32,
    /// The row over a card's preview, with its title.
    title: i32,
    /// The close glyph's box, square, at the right of the title row.
    close: i32,
    /// Between the title row's edges and what is in it.
    inset: i32,
    /// How thick the selection's ring is, and the sign under the shown
    /// tab's card (`Layout.signRect`); and how wide the sign is.
    ring: i32,
    sign: i32,
    /// How wide and high a tab's colour mark is, the tab bar's
    /// (`TabBar.Metrics.mark_size`).
    mark: i32,
    /// The close glyph's lines, half the "+"'s, and a contrast theme's
    /// frames.
    line: i32,
    /// The radius of a card's corners on a layer, and of those of the
    /// field's box and of the close glyph's under the pointer.
    corner: i32,
    box_corner: i32,

    pub fn init(dpi: u32) Metrics {
        return .{
            .pad = scale(20, dpi),
            .gap = scale(20, dpi),
            .header = scale(32, dpi),
            .field = scale(320, dpi),
            .card_min = scale(170, dpi),
            .card_max = scale(340, dpi),
            .title = scale(26, dpi),
            .close = scale(18, dpi),
            .inset = scale(8, dpi),
            .ring = scale(3, dpi),
            .sign = scale(24, dpi),
            .mark = TabBar.Metrics.init(dpi).mark_size,
            .line = @max(1, scale(1, dpi)),
            .corner = scale(12, dpi),
            .box_corner = TabBar.Metrics.init(dpi).box_round,
        };
    }

    const scale = SearchBar.Metrics.scale;
};

/// What a point of the overview is over. A card is named by its place
/// among those shown, which the filter chooses.
pub const Hit = union(enum) {
    none,
    card: usize,
    close: usize,
    plus,
};

/// Where `count` cards, and the "+" after them, go in an overview `width`
/// by `height`, scrolled down by `scroll`.
pub const Layout = struct {
    m: Metrics,
    count: usize,
    width: i32,
    height: i32,
    columns: usize,
    /// The first column's left edge: the grid is in the middle.
    left: i32,
    card_width: i32,
    preview_height: i32,
    /// How far the grid can scroll: 0 when its rows fit.
    max_scroll: i32,
    scroll: i32,

    /// Null where the header and one card of the least size do not fit:
    /// the overview is then not shown.
    pub fn init(m: Metrics, count: usize, width: i32, height: i32, scroll: i32) ?Layout {
        if (width < 2 * m.pad + m.card_min) return null;
        if (height < cardsTop(m) + m.title + previewHeight(m.card_min) + m.pad) return null;

        // As many columns as fit at the least width, and no more than
        // there are cards with the "+"; they then take the room, up to the
        // most.
        const room = width - 2 * sideOf(m, width);
        const fit: usize = @intCast(@divTrunc(room + m.gap, m.card_min + m.gap));
        const columns = @min(fit, count + 1);
        const n: i32 = @intCast(columns);
        const card_width = @min(m.card_max, @divTrunc(room - m.gap * (n - 1), n));
        var self: Layout = .{
            .m = m,
            .count = count,
            .width = width,
            .height = height,
            .columns = columns,
            .left = @divTrunc(width - n * card_width - (n - 1) * m.gap, 2),
            .card_width = card_width,
            .preview_height = previewHeight(card_width),
            .max_scroll = 0,
            .scroll = 0,
        };
        const n_rows: i32 = @intCast(self.rows());
        const content = n_rows * self.cardHeight() + (n_rows - 1) * m.gap + m.pad;
        self.max_scroll = @max(0, content - (height - cardsTop(m)));
        self.scroll = std.math.clamp(scroll, 0, self.max_scroll);
        return self;
    }

    /// A preview is 16 by 10, about a terminal window's shape.
    fn previewHeight(card_width: i32) i32 {
        return @divTrunc(card_width * 10, 16);
    }

    /// The first row's top while nothing is scrolled.
    fn cardsTop(m: Metrics) i32 {
        return 2 * m.pad + m.header;
    }

    /// The least there is at either side of the grid: in a narrow overview
    /// no more than leaves room for a card.
    fn sideOf(m: Metrics, width: i32) i32 {
        return std.math.clamp(@divTrunc(width - m.card_min, 2), m.pad, 2 * m.pad);
    }

    /// A card's height: its title's line and its preview.
    pub fn cardHeight(self: Layout) i32 {
        return self.m.title + self.preview_height;
    }

    /// The rows the cards and the "+" fill, the last perhaps in part.
    pub fn rows(self: Layout) usize {
        return (self.count + self.columns) / self.columns;
    }

    /// The rows a page key moves by: those that fit whole, at least one.
    pub fn pageRows(self: Layout) usize {
        const view = self.height - cardsTop(self.m);
        return @intCast(@max(1, @divTrunc(view + self.m.gap, self.cardHeight() + self.m.gap)));
    }

    /// The grid's part of the overview, which what is scrolled up goes
    /// under the header at the top of: the first row is a little lower.
    pub fn gridRect(self: Layout) RECT {
        const top = cardsTop(self.m) - @divTrunc(self.m.pad, 2);
        return .{ .left = 0, .top = top, .right = self.width, .bottom = self.height };
    }

    /// Card `i`'s place, or the "+"'s after the last; it may be above or
    /// below what shows.
    pub fn cardRect(self: Layout, i: usize) RECT {
        const col: i32 = @intCast(i % self.columns);
        const row: i32 = @intCast(i / self.columns);
        const left = self.left + col * (self.card_width + self.m.gap);
        const top = cardsTop(self.m) + row * (self.cardHeight() + self.m.gap) - self.scroll;
        return .{ .left = left, .top = top, .right = left + self.card_width, .bottom = top + self.cardHeight() };
    }

    /// Card `i`'s preview, under its title: where its terminals show.
    pub fn previewRect(self: Layout, i: usize) RECT {
        var r = self.cardRect(i);
        r.top += self.m.title;
        return r;
    }

    /// Card `i`'s title line, over its preview.
    pub fn titleRect(self: Layout, i: usize) RECT {
        var r = self.cardRect(i);
        r.bottom = r.top + self.m.title;
        return r;
    }

    /// The sign that card `i` is the shown tab's, in the gap under it, as
    /// the taskbar has one under the button of the window in front.
    pub fn signRect(self: Layout, i: usize) RECT {
        const card = self.cardRect(i);
        const left = card.left + @divTrunc(self.card_width - self.m.sign, 2);
        const top = card.bottom + @divTrunc(self.m.gap, 4);
        return .{ .left = left, .top = top, .right = left + self.m.sign, .bottom = top + self.m.ring };
    }

    /// Card `i`'s close glyph, at the right of its title line.
    pub fn closeRect(self: Layout, i: usize) RECT {
        const t = self.titleRect(i);
        const right = t.right - self.m.inset;
        const top = t.top + @divTrunc(self.m.title - self.m.close, 2);
        return .{ .left = right - self.m.close, .top = top, .right = right, .bottom = top + self.m.close };
    }

    /// The "+", in the grid after the last card and as large as one.
    pub fn plusRect(self: Layout) RECT {
        return self.cardRect(self.count);
    }

    /// The field's box, in the middle of the header.
    pub fn fieldRect(self: Layout) RECT {
        const wide = @min(self.m.field, self.width - 2 * sideOf(self.m, self.width));
        const left = @divTrunc(self.width - wide, 2);
        return .{
            .left = left,
            .top = self.m.pad,
            .right = left + wide,
            .bottom = self.m.pad + self.m.header,
        };
    }

    /// What the point is over. A card's close glyph comes before the
    /// card, and what is scrolled under the header is not hit.
    pub fn hit(self: Layout, x: i32, y: i32) Hit {
        if (!contains(self.gridRect(), x, y)) return .none;
        if (contains(self.plusRect(), x, y)) return .plus;
        for (0..self.count) |i| {
            if (!contains(self.cardRect(i), x, y)) continue;
            return if (contains(self.closeRect(i), x, y)) .{ .close = i } else .{ .card = i };
        }
        return .none;
    }

    /// Whether any of card `i` shows, the ring around it and the sign
    /// under it included.
    pub fn visible(self: Layout, i: usize) bool {
        return self.signRect(i).bottom > self.gridRect().top and
            self.cardRect(i).top - self.m.ring < self.height;
    }

    /// The scroll that shows all of card `i`, moved the least from the
    /// one there is; its top, where the card is taller than the grid.
    pub fn scrollToShow(self: Layout, i: usize) i32 {
        const r = self.cardRect(i);
        const top = cardsTop(self.m);
        var scroll = self.scroll;
        if (r.bottom + self.m.pad > self.height) scroll += r.bottom + self.m.pad - self.height;
        if (r.top - (scroll - self.scroll) < top) scroll = self.scroll + r.top - top;
        return std.math.clamp(scroll, 0, self.max_scroll);
    }
};

fn contains(r: RECT, x: i32, y: i32) bool {
    return x >= r.left and x < r.right and y >= r.top and y < r.bottom;
}

/// A move of the selection through the grid.
pub const Dir = enum { left, right, up, down, next, previous, page_up, page_down };

/// The card selected after `dir` from `selected`, of `count` cards in
/// `columns` columns, a page being `page` rows. The arrows stop at the
/// grid's edges, and down from above a last row that is short goes to
/// its last card; Tab's two go round.
pub fn step(selected: usize, dir: Dir, columns: usize, count: usize, page: usize) usize {
    if (count == 0) return 0;
    const at = @min(selected, count - 1);
    const last_row = (count - 1) / columns;
    const row = at / columns;
    return switch (dir) {
        .left => at -| 1,
        .right => @min(at + 1, count - 1),
        .next => if (at + 1 == count) 0 else at + 1,
        .previous => if (at == 0) count - 1 else at - 1,
        .up, .page_up => at - columns * @min(row, if (dir == .up) 1 else page),
        .down, .page_down => @min(
            at + columns * @min(last_row - row, if (dir == .down) 1 else page),
            count - 1,
        ),
    };
}

/// What the filter reads of a tab.
pub const Card = struct {
    title: []const u8,
    /// The directory of the tab's focused terminal, or none known.
    pwd: ?[]const u8 = null,
};

/// The cards a query leaves, in their order, into `out`: those whose
/// title or directory holds it, ignoring case as the palette's filter
/// does (`CommandPalette.fold`). An empty query leaves all.
pub fn filter(
    alloc: Allocator,
    cards: []const Card,
    query: []const u8,
    out: *std.ArrayList(u32),
) Allocator.Error!void {
    out.clearRetainingCapacity();
    try out.ensureTotalCapacity(alloc, cards.len);
    const needle = try CommandPalette.fold(alloc, query);
    defer alloc.free(needle);
    for (cards, 0..) |card, i| {
        if (try holds(alloc, card.title, needle) or
            (card.pwd != null and try holds(alloc, card.pwd.?, needle)))
            out.appendAssumeCapacity(@intCast(i));
    }
}

fn holds(alloc: Allocator, text: []const u8, needle: []const u8) Allocator.Error!bool {
    if (needle.len == 0) return true;
    const folded = try CommandPalette.fold(alloc, text);
    defer alloc.free(folded);
    return std.mem.indexOf(u8, folded, needle) != null;
}

/// What a key pressed in the field does.
pub const Key = union(enum) {
    /// The field's own: it edits the query, or moves its caret.
    edit,
    move: Dir,
    /// Show the selected card's tab, and close the overview.
    choose,
    /// Close the selected card's tab.
    close_tab,
    /// Empty the field.
    clear,
    /// Close the overview.
    dismiss,
};

/// What `vk` does in the field, with Shift down or not, and the field
/// empty or not. The arrows are the grid's, as the field is one line
/// and its query short. Escape empties a query before it closes the
/// overview, and Delete closes a tab only while there is no query for
/// it to edit: a click can have put the caret before its end.
///
/// Keys with Ctrl or Alt are not asked about: they are bindings
/// (overlay_keys.zig) or the field's own.
pub fn fieldKey(vk: win32.WPARAM, shift: bool, field_empty: bool) Key {
    return switch (vk) {
        win32.VK_RETURN => .choose,
        win32.VK_ESCAPE => if (field_empty) .dismiss else .clear,
        win32.VK_DELETE => if (field_empty) .close_tab else .edit,
        win32.VK_TAB => .{ .move = if (shift) .previous else .next },
        win32.VK_LEFT => .{ .move = .left },
        win32.VK_RIGHT => .{ .move = .right },
        win32.VK_UP => .{ .move = .up },
        win32.VK_DOWN => .{ .move = .down },
        win32.VK_PRIOR => .{ .move = .page_up },
        win32.VK_NEXT => .{ .move = .page_down },
        else => .edit,
    };
}

// The overview on screen.
//
// A child window of the frame over all of its client area, the tab bar
// included, above the terminals, as the command palette is
// (CommandPalette.zig): an EDIT takes the query, and the cards and the
// "+" are drawn by the window itself. The keyboard stays in the field.
//
// One per window (`Window.overview`), made anew each time it opens. It
// keeps no tab and no terminal: what it shows is read from the window's
// tabs each time it draws or is asked something (`sync`), so a tab that
// came, went, moved or was renamed is never one it remembers, and the
// bar tells it to draw again when it does itself (`TabBar.Bar.overview`).
// The terminal's bindings that still act from a field act on the shown
// tab's focused terminal, looked up when the key comes.
//
// It closes when a card is chosen, on "+", on Escape with no query, on
// the action again, when the layout leaves no room for it, when the
// command palette or a title prompt opens, and when its window is hidden,
// minimized or goes. Not when the frame is deactivated: a tab closed from
// it may ask first, and it is still there after the answer.

/// The overview's window class, registered with the app's others.
pub const class_name = "GhosttyTabOverviewClass";

/// The field's.
pub var hint: Hint = .{};

/// What the overview shows of a tab: its label, as the bar's
/// (`Window.labelText`), its focused terminal's directory, and the
/// shortcut of its `goto_tab`, or ""; its colour, if the user gave it
/// one (`Tab.color`); and which tab it is (`Tab.id`).
const Shown = struct {
    id: u64,
    title: []const u8,
    pwd: ?[]const u8,
    shortcut: []const u8,
    color: ?TabColor = null,
};

/// A window's tab overview (`Window.overview`): its windows while it is
/// open, none while it is closed.
pub const Overview = struct {
    /// The overview's window, a child of the frame; null while closed.
    hwnd: ?win32.HWND = null,
    /// The query, an EDIT child of `hwnd`.
    edit: ?win32.HWND = null,
    /// From `open` until `close` starts: the keyboard focus the window
    /// gives goes to the field (`focusTarget`).
    open: bool = false,
    /// The tabs as `sync` last read them, in their order, their text in
    /// `arena`; and those the query keeps, by index.
    arena: ?std.heap.ArenaAllocator = null,
    tabs: []const Shown = &.{},
    kept: std.ArrayList(u32) = .empty,
    /// The selected card, among those kept.
    selected: usize = 0,
    /// The tab the window showed at the last `sync` (`Tab.id`), 0 before
    /// the first: when another shows, the selection goes to it.
    shown_tab: u64 = 0,
    scroll: i32 = 0,
    /// What is left of a high-resolution wheel's turn, in 120ths of a
    /// pixel, as the tab bar keeps it.
    wheel_rem: i32 = 0,
    /// What the pointer is over, and what the left button went down on,
    /// which acts if the button comes up on the same. A card is a place
    /// in the grid, and the tabs may change under a held button, so the
    /// press also names its card's tab (`pressed_tab`), and acts only if
    /// that tab is still the one there. `middle` is the tab the middle
    /// button went down on, likewise.
    hover: Hit = .none,
    pressed: Hit = .none,
    pressed_tab: u64 = 0,
    middle: ?u64 = null,
    /// Where the pointer was last over the window, null once it left: the
    /// highlight follows the cards as they move under a pointer that does
    /// not (`rehover`).
    pointer: ?win32.POINT = null,
    /// Whether the window has asked for the WM_MOUSELEAVE that ends
    /// `hover`.
    tracking_leave: bool = false,
    /// The system's message font at `font_dpi`, and the height of a line
    /// of it, as the search bar's.
    font: ?win32.HGDIOBJ = null,
    font_dpi: u32 = 0,
    text_height: i32 = 0,
    /// The overview's layer, and `font` as it draws it, made at its next
    /// picture.
    layer: Chrome.Layer = .{},
    formats: ?Formats = null,
    /// The brush the field is painted with, of `brush_color`.
    brush: ?win32.HGDIOBJ = null,
    brush_color: win32.COLORREF = 0,
    /// What the cards show of their terminals.
    thumbnails: Thumbnails = .{},

    /// Where the keyboard focus the window gives goes: the field while
    /// the overview is open and shows; else null.
    pub fn focusTarget(self: *const Overview) ?win32.HWND {
        if (!self.open) return null;
        const hwnd = self.hwnd orelse return null;
        if (!SearchBar.visibleStyle(hwnd)) return null;
        return self.edit;
    }

    /// Whether the keyboard focus is in the overview now.
    fn holdsFocus(self: *const Overview) bool {
        const hwnd = self.hwnd orelse return false;
        const focus = Window.keyboardFocus() orelse return false;
        return focus == hwnd or win32.IsChild(hwnd, focus).toBool();
    }

    fn applyFont(self: *Overview, dpi: u32) void {
        if (self.font != null and self.font_dpi == dpi) return;
        const edit = self.edit orelse return;
        const font = messageFont(dpi) orelse return;
        _ = win32.SendMessageW(edit, win32.WM_SETFONT, @intFromPtr(font), 1);
        if (self.font) |old| _ = win32.DeleteObject(old);
        if (self.formats) |old| old.deinit();
        self.formats = null;
        // The layer may have been refused for the font.
        self.layer.refused = false;
        self.font = font;
        self.font_dpi = dpi;
        self.text_height = SearchBar.textHeight(edit, font);
    }

    /// `font` as the layer draws it, made once for each `font`. Null if
    /// there is no font, or DirectWrite does not have it.
    fn formatsFor(self: *Overview, device: *const Chrome.Device) ?Formats {
        if (self.formats) |formats| return formats;
        const font = self.font orelse return null;
        self.formats = Formats.init(device, font) catch |err| {
            log.warn("GDI draws the tab overview, as DirectWrite cannot draw its font err={}", .{err});
            return null;
        };
        return self.formats;
    }

    fn brushOf(self: *Overview, color: win32.COLORREF) ?win32.HGDIOBJ {
        if (self.brush != null and self.brush_color == color) return self.brush;
        const brush: win32.HGDIOBJ = win32.CreateSolidBrush(color) orelse return self.brush;
        if (self.brush) |old| _ = win32.DeleteObject(old);
        self.brush = brush;
        self.brush_color = color;
        return brush;
    }

    /// The tab the selected card is, if any card is kept.
    pub fn selectedTab(self: *const Overview) ?usize {
        if (self.selected >= self.kept.items.len) return null;
        return self.kept.items[self.selected];
    }

    /// Which tab the card at `at` was at the last `sync`, 0 for none.
    fn idAt(self: *const Overview, at: usize) u64 {
        if (at >= self.kept.items.len) return 0;
        return self.tabs[self.kept.items[at]].id;
    }

    /// Which tab `hit` is on, 0 for none.
    fn idOf(self: *const Overview, hit: Hit) u64 {
        return switch (hit) {
            .card, .close => |at| self.idAt(at),
            .none, .plus => 0,
        };
    }

    /// Free everything, as its window is destroyed.
    fn free(self: *Overview, alloc: Allocator) void {
        self.layer.release(alloc, null);
        if (self.formats) |formats| formats.deinit();
        if (self.arena) |*a| a.deinit();
        self.kept.deinit(alloc);
        if (self.font) |f| _ = win32.DeleteObject(f);
        if (self.brush) |b| _ = win32.DeleteObject(b);
        self.thumbnails.deinit(alloc);
        self.* = .{};
    }
};

/// `toggle_tab_overview` on `surface`, carried out by `run`
/// (`App.Request.overview`): its window's overview closes if it is open,
/// else opens, as GTK's toggles its window's.
pub fn toggle(surface: *Surface) void {
    const window = surface.window;
    if (window.overview.hwnd != null) return close(window);
    _ = open(surface);
}

/// Open `surface`'s window's overview, the shown tab's card selected, and
/// give its field the keyboard focus; whether it opened. Not for a closing
/// terminal or window, nor for one its console's program hid
/// (`Window.hideForConsole`), nor over a title prompt, which holds the
/// frame disabled; nor where it does not fit (`place`). The window's
/// command palette closes: the two are never open together.
pub fn open(surface: *Surface) bool {
    const window = surface.window;
    const app = window.app;
    const o = &window.overview;
    if (o.hwnd != null) return true;
    if (surface.closing or window.closing or window.console_hidden) return false;
    if (window.title_prompt.hwnd != null) {
        log.info("no tab overview over a title prompt", .{});
        return false;
    }
    CommandPalette.close(window);
    const hwnd = win32.CreateWindowExW(
        0,
        L(class_name),
        null,
        win32.WS_CHILD | win32.WS_CLIPSIBLINGS | win32.WS_CLIPCHILDREN,
        0,
        0,
        0,
        0,
        window.hwnd,
        null,
        app.hinstance,
        window,
    ) orelse {
        log.warn("cannot make a tab overview err={}", .{win32.GetLastError()});
        return false;
    };
    // From here its WM_DESTROY frees all of it.
    o.hwnd = hwnd;
    window.bar.overview = hwnd;
    Transparency.chrome(window, hwnd);
    const edit = win32.CreateWindowExW(
        0,
        L("EDIT"),
        L(""),
        win32.WS_CHILD | win32.WS_VISIBLE | win32.ES_AUTOHSCROLL,
        0,
        0,
        0,
        0,
        hwnd,
        null,
        app.hinstance,
        null,
    ) orelse {
        log.warn("cannot make the tab overview's field err={}", .{win32.GetLastError()});
        _ = win32.DestroyWindow(hwnd);
        return false;
    };
    o.edit = edit;
    const old_edit = win32.SetWindowLongPtrW(edit, win32.GWLP_WNDPROC, @bitCast(@intFromPtr(&editProc)));
    if (edit_proc == null) edit_proc = @ptrFromInt(@as(usize, @bitCast(old_edit)));
    // The search field's.
    hint.set(edit, "Find\u{2026}");
    o.open = true;
    // No tab was shown at a sync yet, so this selects the shown one's card.
    sync(window);
    if (!place(window)) return false;
    // It covers a bar that is not the title bar, which the frame then need
    // not reach over (Mica.zig).
    Mica.apply(window);
    reveal(window);
    window.setKeyboardFocus(edit, true);
    return true;
}

/// Close `window`'s overview, if it is open: the shown tab's terminal
/// gets the keyboard focus if the overview had it, then the overview's
/// window is destroyed, which frees what it held.
pub fn close(window: *Window) void {
    const o = &window.overview;
    const hwnd = o.hwnd orelse return;
    const had_focus = o.holdsFocus();
    o.open = false;
    if (had_focus) {
        if (window.tab().focused) |s| window.setKeyboardFocus(Window.focusTarget(s), true);
    }
    _ = win32.DestroyWindow(hwnd);
    Mica.apply(window);
}

/// Draw the overview again, as the theme changed.
pub fn invalidate(window: *Window) void {
    const o = &window.overview;
    if (o.hwnd) |h| _ = win32.InvalidateRect(h, null, .FALSE);
    if (o.edit) |h| _ = win32.InvalidateRect(h, null, .TRUE);
}

/// The configuration changed, which the terminals were given before: they
/// are asked for new thumbnails.
pub fn configChanged(window: *Window) void {
    window.overview.thumbnails.outdate();
    invalidate(window);
}

/// `surface` draws again after it could not, as after a GPU reset: those of
/// its window that could not draw a thumbnail are asked again. A hidden one
/// has no frame to tell the same by.
pub fn drawsAgain(surface: *Surface) void {
    for (surface.app.windows.items) |window| {
        if (window.find(surface) == null) continue;
        if (window.overview.thumbnails.retry()) invalidate(window);
        return;
    }
}

/// The system's message font changed: made again and placed.
pub fn fontChanged(window: *Window) void {
    if (window.overview.hwnd == null) return;
    window.overview.font_dpi = 0;
    _ = place(window);
}

/// Read the window's tabs again, and which of them the query keeps. The
/// selection stays on its tab, wherever that tab's card now is; once the
/// tab is gone, or no longer kept, it stays on its place among the cards,
/// or the last of them, so that closing card after card with Delete goes
/// down the grid. It goes to the shown tab's card when the window shows
/// another tab than it did.
///
/// Out of memory, it shows no card until the next one: it never closes
/// here, nor moves the focus, as this runs wherever a tab changes.
fn sync(window: *Window) void {
    const o = &window.overview;
    const selected_tab = o.idAt(o.selected);
    if (o.arena) |*a| a.deinit();
    o.arena = null;
    o.tabs = &.{};
    o.kept.clearRetainingCapacity();
    read(window) catch |err| {
        log.warn("cannot list the tab overview's tabs err={}", .{err});
        if (o.arena) |*a| a.deinit();
        o.arena = null;
        o.tabs = &.{};
        o.kept.clearRetainingCapacity();
    };
    if (selected_tab != 0) {
        for (0..o.kept.items.len) |at| {
            if (o.idAt(at) == selected_tab) o.selected = at;
        }
    }
    const shown_tab = window.tab().id;
    if (shown_tab != o.shown_tab) {
        o.shown_tab = shown_tab;
        selectShown(window);
    }
    o.selected = @min(o.selected, o.kept.items.len -| 1);
}

fn read(window: *Window) !void {
    const o = &window.overview;
    const alloc = window.app.core_app.alloc;
    o.arena = .init(alloc);
    const a = o.arena.?.allocator();
    const set = &window.app.config.keybind.set;
    const tabs = try a.alloc(Shown, window.tabs.items.len);
    const cards = try a.alloc(Card, tabs.len);
    for (window.tabs.items, tabs, cards, 1..) |t, *tab, *card, number| {
        var shortcut: []const u8 = "";
        if (set.getTrigger(.{ .goto_tab = number })) |trigger| {
            var w: std.Io.Writer.Allocating = .init(a);
            if (CommandPalette.shortcutLabel(&w.writer, trigger) catch return error.OutOfMemory) shortcut = w.written();
        }
        tab.* = .{
            .id = t.id,
            .title = try window.labelText(a, t),
            .pwd = if (t.focused) |s| if (s.pwd) |pwd| try a.dupe(u8, pwd) else null else null,
            .shortcut = shortcut,
            .color = t.color,
        };
        card.* = .{ .title = tab.title, .pwd = tab.pwd };
    }
    o.tabs = tabs;
    const query = try queryOf(a, o.edit);
    try filter(alloc, cards, query, &o.kept);
}

/// The field's text.
fn queryOf(alloc: Allocator, field: ?win32.HWND) ![]u8 {
    const edit = field orelse return alloc.dupe(u8, "");
    const len: usize = @intCast(@max(win32.GetWindowTextLengthW(edit), 0));
    const wide = try alloc.alloc(u16, len + 1);
    defer alloc.free(wide);
    const n: usize = @intCast(@max(win32.GetWindowTextW(edit, wide.ptr, @intCast(wide.len)), 0));
    return utf8FromWide(alloc, wide[0..n]);
}

/// Select the shown tab's card, or the first if the query does not keep
/// it.
fn selectShown(window: *Window) void {
    const o = &window.overview;
    o.selected = for (o.kept.items, 0..) |index, at| {
        if (index == window.selected) break at;
    } else 0;
}

/// The cards' places in the overview's window as it is now.
pub fn layoutOf(window: *Window) ?Layout {
    const o = &window.overview;
    const hwnd = o.hwnd orelse return null;
    var client: RECT = undefined;
    if (!win32.GetClientRect(hwnd, &client).toBool()) return null;
    const m: Metrics = .init(Window.dpiOf(window.app, window.hwnd));
    return .init(m, o.kept.items.len, client.right, client.bottom, o.scroll);
}

/// Scroll the grid so that the selected card shows, and draw it again.
fn reveal(window: *Window) void {
    const o = &window.overview;
    if (layoutOf(window)) |l| {
        o.scroll = if (o.kept.items.len > 0) l.scrollToShow(o.selected) else 0;
    }
    if (o.hwnd) |h| _ = win32.InvalidateRect(h, null, .FALSE);
}

/// Place `window`'s open overview over the frame's client area, above the
/// terminals and their search bars; whether it shows. One the frame has
/// no room for (`Layout.init`) closes. Called by every layout
/// (`Window.relayout`), which never runs inside a core frame.
pub fn place(window: *Window) bool {
    const o = &window.overview;
    const hwnd = o.hwnd orelse return false;
    if (!o.open) return false;
    const dpi = Window.dpiOf(window.app, window.hwnd);
    o.applyFont(dpi);
    const m: Metrics = .init(dpi);
    var client: RECT = undefined;
    if (!win32.GetClientRect(window.hwnd, &client).toBool()) return false;
    // Over the bar, but not one that is the title bar.
    const top = if (window.titleTabs()) window.barBottom() else 0;
    const l = Layout.init(m, o.kept.items.len, client.right, client.bottom - top, o.scroll) orelse {
        log.info("no room for the tab overview", .{});
        close(window);
        return false;
    };
    o.scroll = l.scroll;
    _ = win32.SetWindowPos(hwnd, win32.HWND_TOP, 0, top, client.right, client.bottom - top, win32.SWP_NOACTIVATE | win32.SWP_SHOWWINDOW);
    if (o.edit) |edit| {
        // A line of text, centred down the field's box.
        const box = l.fieldRect();
        const height = @min(o.text_height, box.bottom - box.top);
        const line = box.top + @divTrunc(box.bottom - box.top - height, 2);
        _ = win32.SetWindowPos(edit, null, box.left + m.inset, line, @max(0, box.right - box.left - 2 * m.inset), height, win32.SWP_NOZORDER | win32.SWP_NOACTIVATE);
    }
    invalidate(window);
    return true;
}

/// The field's text changed (EN_CHANGE): the first card the query keeps
/// is selected, or the shown tab's when there is no query.
fn textChanged(window: *Window) void {
    const o = &window.overview;
    sync(window);
    o.selected = 0;
    const edit = o.edit orelse return;
    Hint.changed(edit);
    if (win32.GetWindowTextLengthW(edit) == 0) selectShown(window);
    o.scroll = 0;
    reveal(window);
}

/// Move the selection through the grid.
fn move(window: *Window, dir: Dir) void {
    const o = &window.overview;
    sync(window);
    const l = layoutOf(window) orelse return;
    o.selected = step(o.selected, dir, l.columns, o.kept.items.len, l.pageRows());
    reveal(window);
}

/// Show the tab at `index`, as a click on its label in the bar does
/// (`Window.clickTab`), which keeps a zoom in it, then close. In that
/// order: while the overview is open the focus stays in its field
/// (`Window.focusTarget`), so closing hands it straight to the new tab's
/// terminal. Closed first, the tab being left would get the focus for a
/// moment, which clears its bell and tells its program of a focus it
/// never had.
fn choose(window: *Window, index: usize) void {
    window.clickTab(index);
    close(window);
}

/// Close the tab at `index`, as its close glyph in the bar does: it may
/// ask first, and the last tab's takes the window with it.
fn closeTab(window: *Window, index: usize) void {
    _ = window.closeTabs(index, .this);
}

/// What `hit`, clicked, does.
fn act(window: *Window, hit: Hit) void {
    const o = &window.overview;
    switch (hit) {
        .none => {},
        .plus => {
            close(window);
            window.clickNewTab();
        },
        inline .card, .close => |at, tag| {
            if (at >= o.kept.items.len) return;
            const index = o.kept.items[at];
            if (tag == .card) choose(window, index) else closeTab(window, index);
        },
    }
}

/// The procedure every EDIT had before it was subclassed.
var edit_proc: ?win32.WNDPROC = null;

/// The window whose overview the window `hwnd` is, null once it is
/// destroyed.
fn windowOf(hwnd: win32.HWND) ?*Window {
    const v = win32.GetWindowLongPtrW(hwnd, win32.GWLP_USERDATA);
    if (v == 0) return null;
    return @ptrFromInt(@as(usize, @bitCast(v)));
}

/// The window whose overview holds the child `hwnd`, while it is open.
fn windowOfChild(hwnd: win32.HWND) ?*Window {
    const parent = win32.GetAncestor(hwnd, win32.GA_PARENT) orelse return null;
    const window = windowOf(parent) orelse return null;
    if (window.overview.hwnd != parent or !window.overview.open) return null;
    return window;
}

/// What the point of a mouse message is over, read from the tabs as they
/// are now.
fn hitOf(window: *Window, lparam: win32.LPARAM) Hit {
    sync(window);
    const l = layoutOf(window) orelse return .none;
    return l.hit(win32.xLparam(lparam), win32.yLparam(lparam));
}

/// Highlight what is under the pointer now, if it is over the window.
fn rehover(window: *Window) void {
    const at = window.overview.pointer orelse return;
    setHover(window, if (layoutOf(window)) |l| l.hit(at.x, at.y) else .none);
}

fn setHover(window: *Window, hit: Hit) void {
    const o = &window.overview;
    if (std.meta.eql(o.hover, hit)) return;
    o.hover = hit;
    if (o.hwnd) |h| _ = win32.InvalidateRect(h, null, .FALSE);
}

/// The overview's colours. Its cards lie on a ground of its own, further
/// from the terminals' background than the window's chrome is, so that they
/// stand out without a frame, as macOS's do.
pub const Colors = struct {
    ground: win32.COLORREF,
    /// A card's title row, and under the pointer; and the close glyph's
    /// box in it, under the pointer.
    row: win32.COLORREF,
    row_over: win32.COLORREF,
    box: win32.COLORREF,
    /// The "+", under the pointer, and pressed.
    plus: win32.COLORREF,
    plus_over: win32.COLORREF,
    plus_down: win32.COLORREF,
    field: win32.COLORREF,
    text: win32.COLORREF,
    dim: win32.COLORREF,
    /// Around the cards and the field, under a contrast theme, which has
    /// one colour for all their grounds.
    outline: ?win32.COLORREF = null,

    /// The field's colours are the search bar's, which its EDIT is painted
    /// with. The others go by whether the title bar is dark, or are the
    /// frame's own (`Window.frame_colors`), as far apart; or the contrast
    /// theme's. What is on them goes by those (`SystemColors.on`).
    pub fn of(window: *const Window) Colors {
        const own: SearchBar.Colors = .ofFrame(window);
        var self: Colors = .{
            .ground = win32.rgb(0x3c, 0x3c, 0x3c),
            .row = own.field,
            .row_over = win32.rgb(0x2f, 0x2f, 0x2f),
            .box = win32.rgb(0x4a, 0x4a, 0x4a),
            .plus = win32.rgb(0x56, 0x56, 0x56),
            .plus_over = win32.rgb(0x66, 0x66, 0x66),
            .plus_down = win32.rgb(0x4a, 0x4a, 0x4a),
            .field = own.field,
            .text = own.text,
            .dim = own.dim,
        };
        if (SystemColors.contrast()) |c| {
            self.ground = c.window;
            self.row_over = c.highlight;
            self.box = c.text;
            self.plus = c.window;
            self.plus_over = c.highlight;
            self.plus_down = c.text;
            self.outline = c.text;
        } else if (window.frame_colors) |c| {
            self.ground = c.toward(130);
            self.row_over = c.toward(60);
            self.box = c.toward(200);
            self.plus = c.toward(230);
            self.plus_over = c.toward(300);
            self.plus_down = c.toward(180);
        } else if (!window.dark_frame) {
            self.ground = win32.rgb(0xe6, 0xe6, 0xe6);
            self.row_over = win32.rgb(0xf2, 0xf2, 0xf2);
            self.box = win32.rgb(0xd4, 0xd4, 0xd4);
            self.plus = win32.rgb(0xd4, 0xd4, 0xd4);
            self.plus_over = win32.rgb(0xc8, 0xc8, 0xc8);
            self.plus_down = win32.rgb(0xbc, 0xbc, 0xbc);
        }
        return self;
    }
};

/// `Overview.font` as a layer draws it: a card's label, and its shortcut.
const Formats = struct {
    label: Chrome.Format,
    shortcut: Chrome.Format,

    fn init(device: *const Chrome.Device, font: win32.HGDIOBJ) !Formats {
        const label: Chrome.Format = try .init(device, font, .LEADING);
        errdefer label.deinit();
        return .{ .label = label, .shortcut = try .init(device, font, .TRAILING) };
    }

    fn deinit(self: Formats) void {
        self.label.deinit();
        self.shortcut.deinit();
    }
};

/// The overview's window procedure. WM_NCCREATE brings its window.
pub fn wndProc(
    hwnd: win32.HWND,
    msg: win32.UINT,
    wparam: win32.WPARAM,
    lparam: win32.LPARAM,
) callconv(.winapi) win32.LRESULT {
    App.handler_depth += 1;
    defer App.handler_depth -= 1;
    if (msg == win32.WM_NCCREATE) {
        const cs: *const win32.CREATESTRUCTW = @ptrFromInt(@as(usize, @bitCast(lparam)));
        if (cs.lpCreateParams) |param| {
            _ = win32.SetWindowLongPtrW(hwnd, win32.GWLP_USERDATA, @bitCast(@intFromPtr(param)));
        }
        return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
    }
    const window = windowOf(hwnd) orelse return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
    const o = &window.overview;
    // Its own window only: one being destroyed after a newer one opened
    // is no longer the window's.
    const current = o.hwnd == hwnd;

    switch (msg) {
        win32.WM_ERASEBKGND => return 1,

        win32.WM_PAINT => {
            if (current) {
                sync(window);
                // Whatever moves the cards draws them again: the wheel, a
                // key, the query, a tab that comes or goes, a resize.
                rehover(window);
            }
            paint(window, hwnd);
            if (current) askNext(window);
            return 0;
        },

        // Drawn into the DC it is given, as WM_PRINT's default asks of a
        // window's client area.
        win32.WM_PRINTCLIENT => {
            if (@as(?win32.HDC, @ptrFromInt(wparam))) |hdc| paintGdi(window, hwnd, hdc);
            return 0;
        },

        win32.WM_CTLCOLOREDIT => {
            const colors = SearchBar.Colors.ofFrame(window);
            const hdc: win32.HDC = @ptrFromInt(wparam);
            _ = win32.SetTextColor(hdc, colors.text);
            _ = win32.SetBkColor(hdc, colors.field);
            const brush = o.brushOf(colors.field) orelse return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
            return @bitCast(@intFromPtr(brush));
        },

        win32.WM_COMMAND => {
            if (current and o.open and win32.hiword(wparam) == win32.EN_CHANGE and o.edit != null and
                lparam == @as(win32.LPARAM, @bitCast(@intFromPtr(o.edit.?)))) textChanged(window);
            return 0;
        },

        // The wheel, which the field passes here, scrolls the grid by a
        // third of a card a notch.
        win32.WM_MOUSEWHEEL => {
            if (!current or !o.open) return 0;
            sync(window);
            const l = layoutOf(window) orelse return 0;
            const notch = @divTrunc(l.cardHeight(), 3);
            const delta: i32 = win32.wheelDelta(wparam);
            // A high-resolution wheel's fractions of a notch add up, as
            // in the tab bar; a turn the other way drops what was left.
            if (o.wheel_rem != 0 and (delta < 0) != (o.wheel_rem < 0)) o.wheel_rem = 0;
            o.wheel_rem += delta * notch;
            const pixels = @divTrunc(o.wheel_rem, win32.WHEEL_DELTA);
            o.wheel_rem -= pixels * win32.WHEEL_DELTA;
            const scroll = std.math.clamp(o.scroll - pixels, 0, l.max_scroll);
            // At either end nothing is kept for the way on.
            if (pixels != 0 and scroll == o.scroll) o.wheel_rem = 0;
            o.scroll = scroll;
            _ = win32.InvalidateRect(hwnd, null, .FALSE);
            return 0;
        },

        win32.WM_MOUSEMOVE => {
            if (!current or !o.open) return 0;
            if (!o.tracking_leave) {
                var tme: win32.TRACKMOUSEEVENT = .{ .cbSize = @sizeOf(win32.TRACKMOUSEEVENT), .dwFlags = win32.TME_LEAVE, .hwndTrack = hwnd, .dwHoverTime = 0 };
                o.tracking_leave = win32.TrackMouseEvent(&tme).toBool();
            }
            // Against the cards as last read, with no `sync`: every
            // change to them draws the overview again, and the highlight
            // names no tab.
            o.pointer = .{ .x = win32.xLparam(lparam), .y = win32.yLparam(lparam) };
            rehover(window);
            return 0;
        },

        win32.WM_MOUSELEAVE => {
            o.tracking_leave = false;
            o.pointer = null;
            setHover(window, .none);
            return 0;
        },

        win32.WM_LBUTTONDOWN => {
            if (!current or !o.open) return 0;
            o.pressed = hitOf(window, lparam);
            o.pressed_tab = o.idOf(o.pressed);
            if (o.pressed != .none) _ = win32.SetCapture(hwnd);
            _ = win32.InvalidateRect(hwnd, null, .FALSE);
            return 0;
        },

        win32.WM_LBUTTONUP => {
            if (!current or !o.open) return 0;
            const pressed = o.pressed;
            const pressed_tab = o.pressed_tab;
            o.pressed = .none;
            if (pressed == .none) return 0;
            const hit = hitOf(window, lparam);
            const same = std.meta.eql(hit, pressed) and o.idOf(hit) == pressed_tab;
            if (o.middle == null) _ = win32.ReleaseCapture();
            _ = win32.InvalidateRect(hwnd, null, .FALSE);
            // Nothing of the overview is touched after: it may be closed.
            if (same) act(window, hit);
            return 0;
        },

        win32.WM_MBUTTONDOWN => {
            if (!current or !o.open) return 0;
            const id = o.idOf(hitOf(window, lparam));
            o.middle = if (id != 0) id else null;
            // Captured, as the tab bar's, so that its release is seen
            // wherever it comes.
            if (o.middle != null) _ = win32.SetCapture(hwnd);
            return 0;
        },

        win32.WM_MBUTTONUP => {
            if (!current or !o.open) return 0;
            const middle = o.middle orelse return 0;
            o.middle = null;
            const hit = hitOf(window, lparam);
            const same = o.idOf(hit) == middle;
            if (o.pressed == .none) _ = win32.ReleaseCapture();
            switch (hit) {
                .card, .close => |at| if (same) act(window, .{ .close = at }),
                .none, .plus => {},
            }
            return 0;
        },

        // The capture went elsewhere, to a prompt for one of the tabs or
        // to another window: neither press acts.
        win32.WM_CAPTURECHANGED => {
            if (@as(usize, @bitCast(lparam)) == @intFromPtr(hwnd)) return 0;
            o.pressed = .none;
            o.middle = null;
            return 0;
        },

        win32.WM_DESTROY => {
            if (window.bar.overview == hwnd) window.bar.overview = null;
            return 0;
        },

        // Freed here, after the field is destroyed, which has the font
        // and is painted with the brush until then.
        win32.WM_NCDESTROY => {
            if (current) o.free(window.app.core_app.alloc);
            _ = win32.SetWindowLongPtrW(hwnd, win32.GWLP_USERDATA, 0);
        },

        else => {},
    }
    return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
}

/// The field's subclass: the grid's keys (`fieldKey`), the keys an EDIT
/// gets wrong without a dialog manager, as in the search field
/// (`SearchBar.editKey`), then the terminal's bindings that still act from
/// a field (`overlay_keys`), on the shown tab's focused terminal.
fn editProc(
    hwnd: win32.HWND,
    msg: win32.UINT,
    wparam: win32.WPARAM,
    lparam: win32.LPARAM,
) callconv(.winapi) win32.LRESULT {
    App.handler_depth += 1;
    defer App.handler_depth -= 1;
    const proc = edit_proc.?;
    const window = windowOfChild(hwnd) orelse return win32.CallWindowProcW(proc, hwnd, msg, wparam, lparam);
    const o = &window.overview;

    if (hint.answer(proc, hwnd, msg, wparam, lparam)) |result| return result;
    if (Hint.isPaint(msg)) {
        const colors = SearchBar.Colors.ofFrame(window);
        if (hint.paint(hwnd, msg, wparam, colors.field, colors.dim)) return 0;
    }
    const down = struct {
        fn f(vk: win32.WPARAM) bool {
            return win32.GetKeyState(@intCast(vk)) < 0;
        }
    }.f;
    if (msg == win32.WM_KEYDOWN and !down(win32.VK_CONTROL) and !down(win32.VK_MENU)) {
        const empty = win32.GetWindowTextLengthW(hwnd) == 0;
        switch (fieldKey(wparam, down(@intCast(win32.VK_SHIFT)), empty)) {
            .edit => {},
            .move => |dir| {
                move(window, dir);
                return 0;
            },
            // Nothing of the field is touched after either: it is
            // destroyed. The key's release is withheld from the terminal
            // that took the focus, which never saw it pressed.
            .choose => {
                sync(window);
                if (o.selectedTab()) |index| choose(window, index) else close(window);
                CommandPalette.closedByKey(window.app, lparam);
                return 0;
            },
            .dismiss => {
                close(window);
                CommandPalette.closedByKey(window.app, lparam);
                return 0;
            },
            // The field tells of its change itself (EN_CHANGE).
            .clear => {
                _ = win32.SetWindowTextW(hwnd, L(""));
                return 0;
            },
            .close_tab => {
                sync(window);
                if (o.selectedTab()) |index| closeTab(window, index);
                return 0;
            },
        }
    }
    switch (SearchBar.editKey(msg, wparam, false)) {
        // Enter and Escape with Ctrl or Alt are no key of the overview's.
        .pass, .next, .previous, .close => {},
        .swallow => return 0,
        .delete_word => {
            SearchBar.deleteWord(window.app.core_app.alloc, hwnd);
            return 0;
        },
    }
    if (window.tab().focused) |surface| {
        if (overlay_keys.keyDown(surface, hwnd, proc, msg, wparam, lparam, .overview)) return 0;
    }
    return win32.CallWindowProcW(proc, hwnd, msg, wparam, lparam);
}

/// A plus or a cross in the middle of `r`, reaching `h` from it each way,
/// drawn with lines so that it is the same in every font.
fn glyph(canvas: Canvas, r: RECT, h: i32, cross: bool, color: win32.COLORREF, width: i32) void {
    const cx = @divTrunc(r.left + r.right, 2);
    const cy = @divTrunc(r.top + r.bottom, 2);
    const a: [2]win32.POINT, const b: [2]win32.POINT = if (cross) .{
        .{ .{ .x = cx - h, .y = cy - h }, .{ .x = cx + h, .y = cy + h } },
        .{ .{ .x = cx + h, .y = cy - h }, .{ .x = cx - h, .y = cy + h } },
    } else .{
        .{ .{ .x = cx - h, .y = cy }, .{ .x = cx + h, .y = cy } },
        .{ .{ .x = cx, .y = cy - h }, .{ .x = cx, .y = cy + h } },
    };
    canvas.lines(a.len, a, width, color);
    canvas.lines(b.len, b, width, color);
}

fn paint(window: *Window, hwnd: win32.HWND) void {
    var ps: win32.PAINTSTRUCT = undefined;
    const hdc = win32.BeginPaint(hwnd, &ps) orelse return;
    defer _ = win32.EndPaint(hwnd, &ps);
    if (window.overview.hwnd != hwnd) return;
    if (!paintLayer(window, hwnd, hdc)) paintGdi(window, hwnd, hdc);
}

/// The terminals in `window`'s tabs, for `Thumbnails.sweep`.
const Terminals = struct {
    window: *Window,

    pub fn has(self: Terminals, id: u64) bool {
        for (self.window.tabs.items) |t| {
            var it = t.tree.iterator();
            while (it.next()) |entry| {
                const cs = entry.view.liveCore() orelse continue;
                if (cs.id == id) return true;
            }
        }
        return false;
    }
};

/// Ask the next terminal of the cards that show for its thumbnail, if none
/// is still to answer: after each paint, as every answer has the overview
/// painted (`answered`). In a size drag, or while a menu is open, only
/// those without any are asked: the others are drawn from the one they
/// have, and asked once it ends (WM_EXITSIZEMOVE, WM_EXITMENULOOP).
fn askNext(window: *Window) void {
    const o = &window.overview;
    if (!o.open) return;
    const all = &o.thumbnails;
    all.sweep(Terminals{ .window = window });
    if (all.asking != 0) return;
    const l = layoutOf(window) orelse return;
    const area = window.layoutArea() orelse return;
    const scale = scaleOf(l.previewRect(0), area) orelse return;
    const again = !window.modal_loops.inLoop();
    for (o.kept.items, 0..) |index, at| {
        if (!l.visible(at) or index >= window.tabs.items.len) continue;
        const tree = &window.tabs.items[index].tree;
        var it = tree.iterator();
        while (it.next()) |entry| {
            if (tree.zoomed) |zoomed| if (entry.handle != zoomed) continue;
            const surface = entry.view;
            if (surface.closing) continue;
            const cs = surface.liveCore() orelse continue;
            const size = surface.getSize() catch continue;
            const ask: Thumbnails.Ask = .{ .width = size.width, .height = size.height, .scale = scale };
            if (!all.wants(cs.id, ask, again)) continue;
            all.asked(window.app.core_app.alloc, cs.id, ask) catch return;
            surface.exportFrame(scale);
            return;
        }
    }
}

/// `surface`, whose core surface's id is `id`, answered `askNext`: with a
/// copy of its frame, which is this function's to free, or null if it
/// could not draw one. The overview may have closed since, or the terminal
/// may be in another window, whose overview did not ask.
pub fn answered(surface: *Surface, id: u64, frame: ?Thumbnails.Frame) void {
    for (surface.app.windows.items) |window| {
        if (window.find(surface) == null) continue;
        const o = &window.overview;
        if (!o.thumbnails.answered(id, frame)) break;
        if (o.hwnd) |h| _ = win32.InvalidateRect(h, null, .FALSE);
        return;
    }
    var unwanted = frame orelse return;
    unwanted.deinit();
}

/// How much smaller than in the window, where they are in `area`, a card
/// shows its terminals in `screen`: as much as leaves none of it empty, so
/// that what is too high or too wide for it is cut off at the bottom or
/// the right. Never larger than they are. Null if they have no room.
fn scaleOf(screen: RECT, area: RECT) ?f32 {
    if (area.right <= area.left or area.bottom <= area.top) return null;
    const across = @as(f32, @floatFromInt(screen.right - screen.left)) / @as(f32, @floatFromInt(area.right - area.left));
    const down = @as(f32, @floatFromInt(screen.bottom - screen.top)) / @as(f32, @floatFromInt(area.bottom - area.top));
    return @min(1, @max(across, down));
}

/// A tab's terminals as its card shows them, drawn by `Window.layout`.
const Preview = struct {
    canvas: Canvas,
    thumbnails: *const Thumbnails,
    /// Where they show, the upper part of `whole`, whose corners are
    /// rounded to `radius`.
    screen: RECT,
    whole: RECT,
    radius: i32,
    /// Where they are in the window, and how much smaller here.
    area: RECT,
    scale: f32,
    /// The colour of the dividers, whose turn it is once the terminals are
    /// drawn, or null for the terminals': a line may be thinner here than a
    /// pixel, and then lies over the edge of the terminal after it.
    dividers: ?win32.COLORREF,

    fn scaled(self: Preview, pixels: i32) i32 {
        return @intFromFloat(@round(@as(f32, @floatFromInt(pixels)) * self.scale));
    }

    /// Where `r` of the window is here, which may be out of `screen`.
    fn placed(self: Preview, r: RECT) RECT {
        return .{
            .left = self.screen.left + self.scaled(r.left - self.area.left),
            .top = self.screen.top + self.scaled(r.top - self.area.top),
            .right = self.screen.left + self.scaled(r.right - self.area.left),
            .bottom = self.screen.top + self.scaled(r.bottom - self.area.top),
        };
    }

    /// What of `r` is in `screen`.
    fn cut(self: Preview, r: RECT) ?RECT {
        const s = self.screen;
        const part: RECT = .{
            .left = @max(r.left, s.left),
            .top = @max(r.top, s.top),
            .right = @min(r.right, s.right),
            .bottom = @min(r.bottom, s.bottom),
        };
        return if (part.left < part.right and part.top < part.bottom) part else null;
    }

    /// A terminal's thumbnail from its place's upper left corner. A hidden
    /// tab's terminals have the size they last showed at until they show
    /// again, so it may be larger than its place, which then cuts it off,
    /// or smaller.
    pub fn pane(self: Preview, surface: *Surface, rect: RECT) void {
        if (self.dividers != null) return;
        const cs = surface.liveCore() orelse return;
        const kept = self.thumbnails.find(cs.id) orelse return;
        const image = kept.image() orelse return;
        const at = self.placed(rect);
        const part = self.cut(at) orelse return;
        // One made for cards of another size, until the next is there.
        const ratio = self.scale / kept.frame.?.scale;
        const width: f32 = @floatFromInt(image.width);
        const height: f32 = @floatFromInt(image.height);
        self.canvas.image(image, .{
            .left = at.left,
            .top = at.top,
            .right = at.left + @max(1, @as(i32, @intFromFloat(@round(width * ratio)))),
            .bottom = at.top + @max(1, @as(i32, @intFromFloat(@round(height * ratio)))),
        }, part, self.whole, self.radius);
    }

    /// A line between two terminals, a pixel thick at least.
    pub fn divider(self: Preview, _: Window.Tree.Node.Handle, line: RECT, _: bool, _: RECT) void {
        const color = self.dividers orelse return;
        var r = self.placed(line);
        r.right = @max(r.right, r.left + 1);
        r.bottom = @max(r.bottom, r.top + 1);
        self.canvas.roundPart(self.cut(r) orelse return, self.whole, self.radius, color);
    }

    pub fn hidden(_: Preview, _: *Surface) void {}
};

/// Paint the overview on its layer, if the device it takes is there, as the
/// tab bar is (`TabBar.paintLayer`). False if it is GDI's to paint.
fn paintLayer(window: *Window, hwnd: win32.HWND, hdc: win32.HDC) bool {
    const app = window.app;
    const alloc = app.core_app.alloc;
    const o = &window.overview;
    var client: RECT = undefined;
    if (!win32.GetClientRect(hwnd, &client).toBool()) return false;
    if (client.right <= 0 or client.bottom <= 0) return false;
    app.chrome.want(alloc, app.msg_hwnd);
    const device = app.chrome.take(alloc) orelse return false;
    if (o.layer.refused) return false;
    const formats = o.formatsFor(device) orelse {
        o.layer.refuse(alloc, device);
        return false;
    };
    // The field shows over a layer only if it is layered.
    if (o.layer.bound == null) if (o.edit) |edit| if (!Transparency.layer(edit)) {
        o.layer.refuse(alloc, device);
        return false;
    };
    const colors: Colors = .of(window);
    const painter = o.layer.begin(
        alloc,
        device,
        hwnd,
        @intCast(client.right),
        @intCast(client.bottom),
        .{ .color = colors.ground },
    ) catch |err| return TabBar.refused(app, err);
    draw(window, .{ .layer = painter }, client, hdc, colors, .{
        .label = .{ .font = null, .format = formats.label, .across = .left },
        .shortcut = .{ .font = null, .format = formats.shortcut, .across = .right },
    });
    painter.end() catch |err| return TabBar.refused(app, err);
    // Before the layer has the window's new size, what the window paints
    // itself shows.
    SearchBar.fill(hdc, client, colors.ground);
    return true;
}

/// Where a label `wide` goes in `row`, a card's title row: in its middle, or
/// as near that as `room` allows, what is left of the row; in all of `room`,
/// from its left edge, where it does not fit, to be cut short.
fn labelPlace(row: RECT, room: RECT, wide: i32) RECT {
    var r = room;
    const middle = row.left + @divTrunc(row.right - row.left - wide, 2);
    r.left = @max(room.left, @min(middle, room.right - wide));
    return r;
}

/// Where a card whose title row is `title` has its tab's colour mark,
/// if the tab has a colour: at the row's inset, the label after it. Placed
/// as the bar's (`TabBar.markBefore`).
pub fn markPlace(m: Metrics, title: RECT) TabBar.MarkPlace {
    return TabBar.markBefore(title, title.left + m.inset, m.mark, @divTrunc(m.inset, 2));
}

/// Draw the overview into `hdc` with GDI: a paint's, or the DC a
/// WM_PRINTCLIENT hands it.
fn paintGdi(window: *Window, hwnd: win32.HWND, hdc: win32.HDC) void {
    const o = &window.overview;
    if (o.hwnd != hwnd) return;

    var client: RECT = undefined;
    if (!win32.GetClientRect(hwnd, &client).toBool()) return;
    if (client.right <= 0 or client.bottom <= 0) return;

    // Drawn off the screen, then copied at once, so that it never flickers.
    const mem = win32.CreateCompatibleDC(hdc) orelse return;
    defer _ = win32.DeleteDC(mem);
    const bitmap = win32.CreateCompatibleBitmap(hdc, client.right, client.bottom) orelse return;
    defer _ = win32.DeleteObject(bitmap);
    const old_bitmap = win32.SelectObject(mem, bitmap);
    defer if (old_bitmap) |b| {
        _ = win32.SelectObject(mem, b);
    };

    const colors: Colors = .of(window);
    SearchBar.fill(mem, client, colors.ground);
    draw(window, .{ .gdi = mem }, client, mem, colors, .{
        .label = .{ .font = o.font, .format = null, .across = .left },
        .shortcut = .{ .font = o.font, .format = null, .across = .right },
    });
    _ = win32.BitBlt(hdc, 0, 0, client.right, client.bottom, mem, 0, 0, win32.SRCCOPY);
}

/// The overview's font for a card's label and for its shortcut.
const Faces = struct {
    label: Canvas.Face,
    shortcut: Canvas.Face,
};

/// Draw the overview on `canvas`, over its whole client area, `client`,
/// which has nothing but its colour yet: the cards and the "+", then the
/// header over what of them scrolled under it. A card is a row with its
/// label and its shortcut, or its close glyph under the pointer, over its
/// preview, the terminals' background and on it their thumbnails
/// (`Preview`). The selected one has a ring around it in the accent colour,
/// and the shown tab's a sign under it while another is selected. Text is
/// measured on `hdc`, on either canvas, so that both draw the same.
fn draw(
    window: *Window,
    canvas: Canvas,
    client: RECT,
    hdc: win32.HDC,
    colors: Colors,
    faces: Faces,
) void {
    const o = &window.overview;
    const alloc = window.app.core_app.alloc;
    const dpi = Window.dpiOf(window.app, window.hwnd);
    const m: Metrics = .init(dpi);
    const line = m.line;
    const l = Layout.init(m, o.kept.items.len, client.right, client.bottom, o.scroll) orelse return;

    const old_font = if (o.font) |f| win32.SelectObject(hdc, f) else null;
    defer if (old_font) |f| {
        _ = win32.SelectObject(hdc, f);
    };
    const bg = window.app.config.background;
    const line_color = Window.dividerColor(&window.app.config);
    const area = window.layoutArea();
    const accent = SystemColors.accent().on(window.dark_frame).fill;

    for (o.kept.items, 0..) |index, at| {
        if (!l.visible(at) or index >= o.tabs.len) continue;
        const tab = &o.tabs[index];
        const card = l.cardRect(at);
        const hovered = switch (o.hover) {
            .card, .close => |h| h == at,
            .none, .plus => false,
        };
        if (at == o.selected) {
            canvas.round(SearchBar.inset(card, -m.ring), m.corner + m.ring, accent);
        } else {
            if (colors.outline) |c| canvas.round(SearchBar.inset(card, -line), m.corner + line, c);
            if (index == window.selected) canvas.round(l.signRect(at), @divTrunc(m.ring, 2), accent);
        }
        const title = l.titleRect(at);
        const row = if (hovered) colors.row_over else colors.row;
        canvas.roundPart(title, card, m.corner, row);
        const preview = l.previewRect(at);
        canvas.roundPart(preview, card, m.corner, win32.rgb(bg.r, bg.g, bg.b));
        if (index < window.tabs.items.len) if (area) |a| if (scaleOf(preview, a)) |scale| {
            var terminals: Preview = .{
                .canvas = canvas,
                .thumbnails = &o.thumbnails,
                .screen = preview,
                .whole = card,
                .radius = m.corner,
                .area = a,
                .scale = scale,
                .dividers = null,
            };
            const tree = &window.tabs.items[index].tree;
            Window.layout(tree, a, Window.dividerWidth(dpi), terminals);
            terminals.dividers = win32.rgb(line_color.r, line_color.g, line_color.b);
            Window.layout(tree, a, Window.dividerWidth(dpi), terminals);
        };

        // What the row has for its label: after the tab's colour, as in the
        // bar, and as GTK's overview shows the tab's indicator; and before
        // the close glyph, also while that does not show, so that the label
        // stays where it is as the pointer comes.
        var text = title;
        text.left += m.inset;
        text.right -= m.inset;
        if (tab.color) |color| {
            const marked = markPlace(m, title);
            TabBar.drawMark(canvas, marked.mark, color, row);
            text.left = marked.text_left;
        }
        const x = l.closeRect(at);
        var end = x.left;
        if (hovered) {
            const on_close = std.meta.eql(o.hover, Hit{ .close = at });
            if (on_close) canvas.round(x, m.box_corner, colors.box);
            glyph(canvas, x, @max(2, @divTrunc(m.close, 5)), true, SystemColors.on(if (on_close) colors.box else row, colors.text), line);
        }
        if (tab.shortcut.len > 0) if (wideFromUtf8(alloc, tab.shortcut)) |s| {
            defer alloc.free(s);
            Chrome.oneLine(s);
            const wide = win32.lineWidth(hdc, s);
            // Not where it would leave the label less than half the row.
            if (wide <= @divTrunc(text.right - text.left, 2)) {
                if (!hovered) canvas.text(s, text, faces.shortcut, SystemColors.on(row, colors.dim));
                end = @min(end, text.right - wide);
            }
        } else |_| {};
        text.right = end - m.inset;
        if (wideFromUtf8(alloc, tab.title)) |s| {
            defer alloc.free(s);
            Chrome.oneLine(s);
            canvas.text(s, labelPlace(title, text, win32.lineWidth(hdc, s)), faces.label, SystemColors.on(row, colors.text));
        } else |_| {}
    }

    const plus = l.plusRect();
    const ground = if (o.pressed == .plus) colors.plus_down else if (o.hover == .plus) colors.plus_over else colors.plus;
    if (colors.outline) |c| canvas.round(SearchBar.inset(plus, -line), m.corner + line, c);
    canvas.round(plus, m.corner, ground);
    glyph(canvas, plus, plusReach(l), false, SystemColors.on(ground, colors.dim), 2 * line);

    // The header, over what is scrolled under it, and in it the field's box,
    // behind the EDIT.
    canvas.fill(.{ .left = 0, .top = 0, .right = client.right, .bottom = l.gridRect().top }, colors.ground);
    const box = l.fieldRect();
    if (colors.outline) |c| canvas.round(SearchBar.inset(box, -line), m.box_corner + line, c);
    canvas.round(box, m.box_corner, colors.field);
}

/// How far the "+" reaches from the middle of its card.
fn plusReach(l: Layout) i32 {
    return @divTrunc(l.card_width, 12);
}

/// For tests: whether the pixel at `at` may differ between the overview
/// drawn with GDI and on its layer: text's, a glyph's, a mark's, or a
/// round corner's. The header is over the cards.
pub fn testSmooth(l: Layout, at: win32.POINT) bool {
    const m = l.m;
    if (at.y < l.gridRect().top) {
        return SearchBar.inCorner(SearchBar.inset(l.fieldRect(), -m.line), m.box_corner + m.line, at);
    }
    // The "+" is the last.
    for (0..l.count + 1) |i| {
        if (i < l.count and contains(l.signRect(i), at.x, at.y)) return true;
        // As far as the ring goes, a square of its corner's radius.
        const around = SearchBar.inset(l.cardRect(i), -m.ring);
        if (!contains(around, at.x, at.y)) continue;
        if (SearchBar.inCorner(around, m.corner + m.ring, at)) return true;
        const r = if (i < l.count) l.titleRect(i) else blk: {
            const reach = plusReach(l) + 2 * m.line;
            const x = @divTrunc(around.left + around.right, 2);
            const y = @divTrunc(around.top + around.bottom, 2);
            break :blk RECT{ .left = x - reach, .top = y - reach, .right = x + reach, .bottom = y + reach };
        };
        const inset = if (i < l.count) m.inset else 0;
        return contains(.{ .left = r.left + inset, .top = r.top, .right = r.right - inset, .bottom = r.bottom }, at.x, at.y);
    }
    return false;
}

test "win32: the tab overview's parts stand out from what they lie on, whatever the window's colours" {
    const testing = std.testing;
    var window: Window = undefined;
    const Frame = struct { dark: bool, colors: ?FrameColors = null };
    for ([_]Frame{
        .{ .dark = true },
        .{ .dark = false },
        .{ .dark = true, .colors = .{ .background = .{ .r = 0x14, .g = 0x34, .b = 0x2b }, .foreground = .{ .r = 0xe8, .g = 0xf1, .b = 0xec } } },
        .{ .dark = false, .colors = .{ .background = .{ .r = 0xfd, .g = 0xf6, .b = 0xe3 }, .foreground = .{ .r = 0x47, .g = 0x5b, .b = 0x62 } } },
    }) |frame| {
        errdefer std.debug.print("{any}\n", .{frame});
        window.dark_frame = frame.dark;
        window.frame_colors = frame.colors;
        const c: Colors = .of(&window);
        try testing.expect(c.outline == null);
        // Light in a light frame, dark in a dark one.
        for ([_]win32.COLORREF{ c.ground, c.row, c.row_over, c.box, c.plus, c.plus_over, c.plus_down }) |color| {
            errdefer std.debug.print("{x:0>6}\n", .{color});
            try testing.expectEqual(!frame.dark, SystemColors.isLight(color));
        }
        // The field and the EDIT in it, which the search bar's colours
        // paint, are one.
        try testing.expectEqual(SearchBar.Colors.ofFrame(&window).field, c.field);
        for ([_][2]win32.COLORREF{
            .{ c.ground, c.row },
            .{ c.ground, c.row_over },
            .{ c.ground, c.field },
            .{ c.ground, c.plus },
            .{ c.row, c.row_over },
            .{ c.row_over, c.box },
            .{ c.plus, c.plus_over },
            .{ c.plus, c.plus_down },
            .{ c.plus_over, c.plus_down },
        }) |two| {
            errdefer std.debug.print("{x:0>6} and {x:0>6}\n", .{ two[0], two[1] });
            try testing.expect(CommandPalette.distance(two[0], two[1]) >= 8);
        }
    }

    // Under a contrast theme the cards are told from their ground by their
    // outline, and what is under the pointer by the theme's own colour for
    // it.
    window.frame_colors = null;
    defer {
        SystemColors.test_contrast = null;
        SystemColors.forget();
    }
    for (SystemColors.test_contrasts) |theme| {
        SystemColors.test_contrast = theme;
        SystemColors.forget();
        const c: Colors = .of(&window);
        try testing.expectEqual(theme.window, c.ground);
        try testing.expectEqual(theme.text, c.outline);
        for ([_]win32.COLORREF{ c.row, c.field, c.plus }) |color| try testing.expectEqual(theme.window, color);
        for ([_]win32.COLORREF{ c.row_over, c.plus_over }) |color| try testing.expectEqual(theme.highlight, color);
    }
}

test "win32: the tab overview's card has its tab's colour mark at its inset, the bar's size, and its label after" {
    const testing = std.testing;
    for ([_]u32{ 96, 120, 144, 168, 192, 240, 288, 480 }) |dpi| {
        const m: Metrics = .init(dpi);
        try testing.expectEqual(TabBar.Metrics.init(dpi).mark_size, m.mark);
        const l = Layout.init(m, 3, 3 * m.card_max, 4 * m.card_max, 0) orelse return error.TestUnexpectedResult;
        for (0..3) |at| {
            const title = l.titleRect(at);
            const marked = markPlace(m, title);
            // A square where the label would begin, inside the row, as
            // far from its top as from its bottom to a pixel.
            try testing.expectEqual(title.left + m.inset, marked.mark.left);
            try testing.expectEqual(m.mark, marked.mark.right - marked.mark.left);
            try testing.expectEqual(m.mark, marked.mark.bottom - marked.mark.top);
            try testing.expect(marked.mark.top > title.top and marked.mark.bottom < title.bottom);
            try testing.expect(@abs((marked.mark.top - title.top) - (title.bottom - marked.mark.bottom)) <= 1);
            // The label after it, and before the close glyph.
            try testing.expect(marked.text_left > marked.mark.right);
            try testing.expect(marked.text_left < l.closeRect(at).left - m.inset);
        }
    }
}

test "win32: a card shows its terminals as small as leaves none of it empty, and never larger" {
    const testing = std.testing;
    const screen: RECT = .{ .left = 10, .top = 20, .right = 210, .bottom = 145 };
    const Case = struct { area: RECT, scale: ?f32 };
    for ([_]Case{
        // As wide as the card, and too high for it; then the other way.
        .{ .area = .{ .left = 0, .top = 30, .right = 800, .bottom = 1030 }, .scale = 0.25 },
        .{ .area = .{ .left = 5, .top = 0, .right = 2005, .bottom = 250 }, .scale = 0.5 },
        .{ .area = .{ .left = 0, .top = 0, .right = 100, .bottom = 1000 }, .scale = 1 },
        .{ .area = .{ .left = 0, .top = 30, .right = 0, .bottom = 1030 }, .scale = null },
        .{ .area = .{ .left = 0, .top = 30, .right = 800, .bottom = 20 }, .scale = null },
    }) |c| try testing.expectEqual(c.scale, scaleOf(screen, c.area));
}

test "win32: the tab overview's cards fill columns by its width, and scroll by rows" {
    const testing = std.testing;
    const m = Metrics.init(96);

    // Too narrow for a card, or too short for the header and one.
    try testing.expectEqual(210, 2 * m.pad + m.card_min);
    try testing.expectEqual(null, Layout.init(m, 3, 2 * m.pad + m.card_min - 1, 600, 0));
    const least = 2 * m.pad + m.header + @divTrunc(m.card_min * 10, 16) + m.title + m.pad;
    try testing.expectEqual(null, Layout.init(m, 3, 800, least - 1, 0));
    try testing.expect(Layout.init(m, 3, 2 * m.pad + m.card_min, least, 0) != null);

    // 800 wide: the 720 between sides of 40 hold three cards of 170 with
    // two gaps of 20, and not four; each is then (720 - 40) / 3 wide, and
    // the two pixels over are shared by the sides.
    var l = Layout.init(m, 7, 800, 600, 0).?;
    try testing.expectEqual(3, l.columns);
    try testing.expectEqual(226, l.card_width);
    try testing.expectEqual(141, l.preview_height);
    try testing.expectEqual(3, l.rows());
    try testing.expectEqual(RECT{ .left = 41, .top = 72, .right = 267, .bottom = 239 }, l.cardRect(0));
    try testing.expectEqual(RECT{ .left = 287, .top = 72, .right = 513, .bottom = 239 }, l.cardRect(1));
    try testing.expectEqual(RECT{ .left = 41, .top = 259, .right = 267, .bottom = 426 }, l.cardRect(3));
    try testing.expectEqual(RECT{ .left = 41, .top = 72, .right = 267, .bottom = 98 }, l.titleRect(0));
    try testing.expectEqual(RECT{ .left = 41, .top = 98, .right = 267, .bottom = 239 }, l.previewRect(0));
    try testing.expectEqual(RECT{ .left = 241, .top = 76, .right = 259, .bottom = 94 }, l.closeRect(0));
    try testing.expectEqual(RECT{ .left = 142, .top = 244, .right = 166, .bottom = 247 }, l.signRect(0));
    // The "+" is the eighth card, the third row's second.
    try testing.expectEqual(RECT{ .left = 287, .top = 446, .right = 513, .bottom = 613 }, l.plusRect());
    try testing.expectEqual(RECT{ .left = 240, .top = 20, .right = 560, .bottom = 52 }, l.fieldRect());

    // Three rows of 167 with two gaps and the pad under them are 561,
    // and 528 show.
    try testing.expectEqual(33, l.max_scroll);
    try testing.expectEqual(2, l.pageRows());
    try testing.expectEqual(33, Layout.init(m, 7, 800, 600, 1000).?.scroll);
    try testing.expectEqual(0, Layout.init(m, 7, 800, 600, -5).?.scroll);

    // Where the last row is full, the "+" has one of its own.
    try testing.expectEqual(3, Layout.init(m, 6, 800, 600, 0).?.rows());
    try testing.expectEqual(2, Layout.init(m, 5, 800, 600, 0).?.rows());

    // No more columns than the cards and the "+", none wider than the
    // most, and in the middle.
    l = Layout.init(m, 2, 1600, 600, 0).?;
    try testing.expectEqual(3, l.columns);
    try testing.expectEqual(m.card_max, l.card_width);
    try testing.expectEqual(270, l.cardRect(0).left);
    try testing.expectEqual(1600 - 270, l.plusRect().right);
    try testing.expectEqual(1, l.rows());
    try testing.expectEqual(0, l.max_scroll);
    // No card at all, as for a query none has: the "+" alone.
    l = Layout.init(m, 0, 800, 600, 0).?;
    try testing.expectEqual(1, l.columns);
    try testing.expectEqual(1, l.rows());
    try testing.expectEqual(RECT{ .left = 230, .top = 72, .right = 570, .bottom = 310 }, l.plusRect());
    try testing.expectEqual(Hit.plus, l.hit(400, 200));
    try testing.expectEqual(Hit.none, l.hit(100, 200));

    // The narrowest: its sides are the pad, and the field between them.
    l = Layout.init(m, 3, 210, 600, 0).?;
    try testing.expectEqual(1, l.columns);
    try testing.expectEqual(RECT{ .left = 20, .top = 72, .right = 190, .bottom = 204 }, l.cardRect(0));
    try testing.expectEqual(RECT{ .left = 20, .top = 20, .right = 190, .bottom = 52 }, l.fieldRect());

    // At 144 DPI everything is half as large again.
    const big = Metrics.init(144);
    try testing.expectEqual(30, big.pad);
    try testing.expectEqual(255, big.card_min);
    l = Layout.init(big, 7, 1200, 900, 0).?;
    try testing.expectEqual(3, l.columns);
    try testing.expectEqual(340, l.card_width);

    // Whatever the size, the cards and the field are inside it with the
    // pad to spare, and the cards apart.
    for ([_]u32{ 96, 120, 144, 192, 288 }) |dpi| for (0..9) |count| {
        const n = Metrics.init(dpi);
        var width = 2 * n.pad + n.card_min;
        while (width < 9 * n.card_max) : (width += 37) {
            const at = Layout.init(n, count, width, 2 * n.card_max, 0).?;
            try testing.expect(at.card_width >= n.card_min and at.card_width <= n.card_max);
            const right = at.cardRect(at.columns - 1).right;
            try testing.expect(at.cardRect(0).left >= n.pad and right <= width - n.pad);
            // In the middle, to a pixel.
            try testing.expect(@abs(at.cardRect(0).left - (width - right)) <= 1);
            const field = at.fieldRect();
            try testing.expect(field.left >= n.pad and field.right <= width - n.pad);
            // The ring and the sign fit in the gap between two rows.
            try testing.expect(at.signRect(0).bottom < at.cardRect(at.columns).top - n.ring);
            try testing.expect(at.gridRect().top <= at.cardRect(0).top - n.ring);
        }
    };
}

test "win32: a tab overview card's label is in the middle of its row, or as near as there is room" {
    const testing = std.testing;
    const row: RECT = .{ .left = 100, .top = 10, .right = 300, .bottom = 36 };
    const room: RECT = .{ .left = 108, .top = 10, .right = 260, .bottom = 36 };
    const Case = struct { wide: i32, left: i32 };
    for ([_]Case{
        .{ .wide = 0, .left = 200 },
        .{ .wide = 100, .left = 150 },
        // As wide as leaves its middle the row's, then pushed to the left.
        .{ .wide = 120, .left = 140 },
        .{ .wide = 122, .left = 138 },
        .{ .wide = 152, .left = 108 },
        // Too wide: all of the room, from its start.
        .{ .wide = 153, .left = 108 },
        .{ .wide = 5000, .left = 108 },
    }) |c| try testing.expectEqual(
        RECT{ .left = c.left, .top = 10, .right = 260, .bottom = 36 },
        labelPlace(row, room, c.wide),
    );
    // After a mark that takes the row's start as far as its middle.
    const late: RECT = .{ .left = 210, .top = 10, .right = 260, .bottom = 36 };
    try testing.expectEqual(210, labelPlace(row, late, 40).left);
    try testing.expectEqual(210, labelPlace(row, late, 80).left);
}

test "win32: a point of the tab overview is a card, its close, the new tab button or nothing" {
    const testing = std.testing;
    const m = Metrics.init(96);
    var l = Layout.init(m, 7, 800, 600, 0).?;
    try testing.expectEqual(Hit{ .card = 0 }, l.hit(41, 72));
    try testing.expectEqual(Hit{ .card = 0 }, l.hit(266, 238));
    try testing.expectEqual(Hit{ .card = 1 }, l.hit(287, 72));
    try testing.expectEqual(Hit{ .card = 3 }, l.hit(100, 300));
    try testing.expectEqual(Hit{ .card = 6 }, l.hit(100, 500));
    // Between two cards, over the first row, and beside the "+".
    try testing.expectEqual(Hit.none, l.hit(277, 150));
    try testing.expectEqual(Hit.none, l.hit(100, 250));
    try testing.expectEqual(Hit.none, l.hit(100, 71));
    try testing.expectEqual(Hit.none, l.hit(600, 500));
    // The close glyph's box, to its edges.
    try testing.expectEqual(Hit{ .close = 0 }, l.hit(241, 76));
    try testing.expectEqual(Hit{ .close = 0 }, l.hit(258, 93));
    try testing.expectEqual(Hit{ .card = 0 }, l.hit(240, 76));
    try testing.expectEqual(Hit{ .card = 0 }, l.hit(259, 93));
    // All of the "+"'s card, and nothing in the header.
    try testing.expectEqual(Hit.plus, l.hit(287, 446));
    try testing.expectEqual(Hit.plus, l.hit(512, 599));
    try testing.expectEqual(Hit.none, l.hit(400, 30));

    // Scrolled, a card's part under the header is not it: the header ends
    // at 62, over the first row's place.
    l = Layout.init(m, 7, 800, 600, 33).?;
    try testing.expectEqual(RECT{ .left = 41, .top = 39, .right = 267, .bottom = 206 }, l.cardRect(0));
    try testing.expectEqual(62, l.gridRect().top);
    try testing.expectEqual(Hit.none, l.hit(100, 61));
    try testing.expectEqual(Hit{ .card = 0 }, l.hit(100, 62));
    try testing.expect(l.visible(0));
    try testing.expect(l.visible(6));

    // Nor is the "+", under the field.
    l = Layout.init(m, 1, 300, 230, 1000).?;
    try testing.expectEqual(1, l.columns);
    try testing.expect(l.plusRect().top < 62 and l.plusRect().bottom > 62);
    try testing.expectEqual(Hit.none, l.hit(150, 61));
    try testing.expectEqual(Hit.plus, l.hit(150, 62));

    // A grid of one row showing: the rest are not visible, and the
    // scroll that shows one moves no more than it must.
    l = Layout.init(m, 12, 800, 300, 0).?;
    try testing.expect(l.visible(0) and l.visible(3) and !l.visible(6));
    try testing.expectEqual(0, l.scrollToShow(0));
    // Card 3's bottom, 426, and the pad under it reach 446 of 300.
    try testing.expectEqual(146, l.scrollToShow(3));
    l = Layout.init(m, 12, 800, 300, 400).?;
    // From below: its top, 259, comes to the first row's place, 72.
    try testing.expectEqual(187, l.scrollToShow(3));
    // Card 6's top is 26 above that; once there, it stays.
    try testing.expectEqual(374, l.scrollToShow(6));
    try testing.expectEqual(374, Layout.init(m, 12, 800, 300, 374).?.scrollToShow(6));
    // The last card's row is not the last: that has the "+" alone.
    try testing.expectEqual(520, l.scrollToShow(11));
    try testing.expectEqual(520 + 187, l.max_scroll);

    // A card whose sign alone is under the header's edge shows, and so
    // does one whose ring alone is over the lower edge.
    try testing.expect(Layout.init(m, 12, 800, 300, 184).?.visible(0));
    try testing.expect(!Layout.init(m, 12, 800, 300, 185).?.visible(0));
    try testing.expect(Layout.init(m, 12, 800, 300, 144).?.visible(6));
    try testing.expect(!Layout.init(m, 12, 800, 300, 143).?.visible(6));
}

test "win32: the tab overview's selection moves by the arrows within the grid, and by Tab around it" {
    const testing = std.testing;
    // 0 1 2
    // 3 4 5
    // 6
    const Case = struct { usize, Dir, usize };
    for ([_]Case{
        .{ 0, .left, 0 },      .{ 1, .left, 0 },     .{ 3, .left, 2 },
        .{ 2, .right, 3 },     .{ 6, .right, 6 },    .{ 0, .up, 0 },
        .{ 2, .up, 2 },        .{ 4, .up, 1 },       .{ 6, .up, 3 },
        .{ 0, .down, 3 },      .{ 3, .down, 6 },     .{ 4, .down, 6 },
        .{ 5, .down, 6 },      .{ 6, .down, 6 },     .{ 6, .next, 0 },
        .{ 0, .next, 1 },      .{ 0, .previous, 6 }, .{ 4, .previous, 3 },
        .{ 6, .page_up, 0 },   .{ 5, .page_up, 2 },  .{ 0, .page_down, 6 },
        .{ 1, .page_down, 6 }, .{ 2, .page_up, 2 },  .{ 6, .page_down, 6 },
        // Past the end, as after a tab closed: from the last.
        .{ 9, .left, 5 },      .{ 9, .up, 3 },
    }) |case| {
        errdefer std.debug.print("from {} {t}\n", .{ case[0], case[1] });
        try testing.expectEqual(case[2], step(case[0], case[1], 3, 7, 2));
    }
    // A page of one row is the arrow's step.
    try testing.expectEqual(3, step(6, .page_up, 3, 7, 1));
    try testing.expectEqual(3, step(0, .page_down, 3, 7, 1));

    // No move leaves the grid, whatever its shape.
    for (1..5) |columns| for (0..10) |count| for (0..12) |from| {
        for (std.enums.values(Dir)) |dir| {
            const to = step(from, dir, columns, count, 2);
            try testing.expect(to < @max(count, 1));
        }
    };
}

test "win32: the tab overview's filter keeps the tabs whose title or directory holds the query" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const cards = [_]Card{
        .{ .title = "build", .pwd = "C:\\src\\ghostty" },
        .{ .title = "Logs" },
        .{ .title = "ÉDITEUR", .pwd = "C:\\Users\\me" },
        .{ .title = "vim notes.txt", .pwd = "C:\\src\\Logs" },
    };
    var out: std.ArrayList(u32) = .empty;
    defer out.deinit(alloc);

    try filter(alloc, &cards, "", &out);
    try testing.expectEqualSlices(u32, &.{ 0, 1, 2, 3 }, out.items);
    // In the title or the directory, in the tabs' order, either case.
    try filter(alloc, &cards, "LOG", &out);
    try testing.expectEqualSlices(u32, &.{ 1, 3 }, out.items);
    try filter(alloc, &cards, "src", &out);
    try testing.expectEqualSlices(u32, &.{ 0, 3 }, out.items);
    try filter(alloc, &cards, "éd", &out);
    try testing.expectEqualSlices(u32, &.{2}, out.items);
    try filter(alloc, &cards, "nothing", &out);
    try testing.expectEqualSlices(u32, &.{}, out.items);
}

test "win32: a key in the tab overview's field moves the selection, chooses, closes or edits" {
    const testing = std.testing;
    const Case = struct { win32.WPARAM, bool, bool, Key };
    for ([_]Case{
        .{ win32.VK_RETURN, false, true, .choose },
        .{ win32.VK_RETURN, false, false, .choose },
        .{ win32.VK_ESCAPE, false, true, .dismiss },
        .{ win32.VK_ESCAPE, false, false, .clear },
        .{ win32.VK_DELETE, false, true, .close_tab },
        .{ win32.VK_DELETE, false, false, .edit },
        .{ win32.VK_TAB, false, true, .{ .move = .next } },
        .{ win32.VK_TAB, true, true, .{ .move = .previous } },
        .{ win32.VK_LEFT, false, false, .{ .move = .left } },
        .{ win32.VK_RIGHT, false, false, .{ .move = .right } },
        .{ win32.VK_UP, false, false, .{ .move = .up } },
        .{ win32.VK_DOWN, true, false, .{ .move = .down } },
        .{ win32.VK_PRIOR, false, false, .{ .move = .page_up } },
        .{ win32.VK_NEXT, false, false, .{ .move = .page_down } },
        .{ win32.VK_HOME, false, false, .edit },
        .{ 'A', false, true, .edit },
        .{ win32.VK_BACK, false, false, .edit },
    }) |case| {
        try testing.expectEqual(case[3], fieldKey(case[0], case[1], case[2]));
    }
}
