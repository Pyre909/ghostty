//! A window's tab bar: a strip of our own under the title bar, as GTK's
//! AdwTabBar sits under its header bar, or, with
//! `windows-titlebar-style = tabs`, the title bar itself (TitleBar.zig);
//! with a button per tab (its title, a close glyph, the shown one marked)
//! and a "+" button for a new tab.
//! A tab the user gave a colour (`Tab.color`) has a circle of it before
//! its title, where GTK's tab shows its indicator (`drawMark`).
//!
//! This part is the layout and the hit testing, pure functions of the
//! bar's width, the number of tabs and the DPI, so that they can be tested
//! on any input: tabs share the width between a minimum and a maximum
//! size, and once even the minimum does not fit they scroll, the "+"
//! button then kept at the right end.
//!
//! A tab is dragged with the left button, as on GTK's AdwTabBar, in
//! Windows Terminal and in Edge: once the pointer has moved past the
//! system's drag threshold (`pastDragThreshold`), the tab follows it and
//! the others make room (`Layout.dropIndex`), the tabs scrolling while it
//! is held near either end (`Layout.autoScrollStep`); dropped on another
//! window's bar, it moves to that window (`Window.dropTabInto`), as a tab
//! dropped on another window's AdwTabBar does; dropped anywhere else
//! outside the window, it moves to a new one (`Window.dropTabOut`). See
//! `Drag`.

const std = @import("std");
const builtin = @import("builtin");

const App = @import("App.zig").App;
const win32 = @import("win32.zig");
const Window = @import("Window.zig");
const Canvas = @import("Canvas.zig").Canvas;
const Chrome = @import("Chrome.zig");
const fillGdi = @import("Canvas.zig").fillGdi;
const FrameColors = @import("FrameColors.zig");
const Transparency = @import("Transparency.zig");
const Mica = @import("Mica.zig");
const TitleBar = @import("TitleBar.zig");
const ContextMenu = @import("ContextMenu.zig");
const DragHandle = @import("DragHandle.zig");
const SearchBar = @import("SearchBar.zig");
const TabTitleEditor = @import("TabTitleEditor.zig");
const TabColor = @import("tab_color.zig").TabColor;
const Dib = @import("Dib.zig");
const SystemColors = @import("SystemColors.zig");

const RECT = win32.RECT;
const L = win32.L;
const log = std.log.scoped(.win32);

pub const class_name = "GhosttyTabBarClass";

/// A window's bar: a child window of its frame, shown above the terminals
/// while the window shows it (`Window.barShown`).
pub const Bar = struct {
    hwnd: ?win32.HWND = null,
    /// How far the tabs are scrolled, in pixels (`Layout.scroll`).
    scroll: i32 = 0,
    /// What the pointer is over, for its highlight.
    hover: Hit = .none,
    /// Where the pointer was last over the bar, null once it left: the
    /// highlight follows the tabs when they move under a pointer that
    /// does not (`rehover`).
    pointer: ?win32.POINT = null,
    /// What the left button went down on, so that a close or a "+" is
    /// made only when it comes up on the same. The bar holds the mouse
    /// capture meanwhile, so that it sees the button come up wherever it
    /// does; a capture taken away, or a change to the tabs, which moves
    /// what an index names, cancels the press (`tabsChanged`).
    pressed: Hit = .none,
    /// The tab the middle button went down on, which a middle click
    /// closes only if it comes up on the same; cancelled as `pressed` is.
    middle: ?usize = null,
    /// The tab the right button went down on, whose menu opens only if it
    /// comes up on the same; cancelled as `pressed` is.
    right: ?usize = null,
    /// A left press on a tab's label, which becomes a drag once the
    /// pointer moves far enough with the button down; null without one.
    /// Ended by the release, and cancelled as `pressed` is.
    drag: ?Drag = null,
    /// While a tab dragged from another window's bar is held over this
    /// one: the place it would take among these tabs if dropped now, from
    /// 0 to their count (`Layout.insertIndex`), where a mark is drawn
    /// (`Layout.markRect`). Set and cleared by that drag (`markDrop`), and
    /// cleared when these tabs change, which moves what it names.
    drop_mark: ?usize = null,
    /// Whether the last left press was on the bar's empty part. A double
    /// click opens a tab only if both of its presses were there: its first
    /// press may have closed the last tab, leaving empty space under the
    /// second. Windows sends a WM_LBUTTONDOWN before each WM_LBUTTONDBLCLK.
    /// Kept when the tabs change, which moves what an index names but not
    /// where that press was.
    down_on_empty: bool = false,
    /// The tab whose label the last left press was on, null if it was
    /// elsewhere. A double click edits a tab's title only if both of its
    /// presses were on that tab's label: a first press on "+" or a close
    /// glyph may have put another tab's label under the second. Kept by
    /// its pointer, as the tabs' indexes move when they change; only
    /// compared, never followed.
    down_on_label: ?*const Window.Tab = null,
    /// Wheel movement not yet scrolled, in pixels times WHEEL_DELTA: a
    /// high-resolution wheel sends fractions of a notch, as `Notches` in
    /// Surface.zig keeps them.
    wheel_rem: i32 = 0,
    /// The window's tab overview while it is open (TabOverview.zig),
    /// which shows the same labels: drawn again whenever the bar is.
    overview: ?win32.HWND = null,
    /// A tab's title edited in place on its label (TabTitleEditor.zig).
    editor: TabTitleEditor.Editor = .{},
    font: ?win32.HGDIOBJ = null,
    /// The message font, for the close glyph and the "+" button, made
    /// with `font` where `window-title-font-family` sets a family: those
    /// are icons on GTK and macOS, which no title font changes. Null with
    /// no family, `font` then being the message font (`glyphFont`).
    glyph_font: ?win32.HGDIOBJ = null,
    font_dpi: u32 = 0,
    /// What shows the bar while there is a device to draw it with
    /// (`paintLayer`); GDI paints it otherwise.
    layer: Chrome.Layer = .{},
    /// The fonts as the layer draws them, made at its next picture after
    /// they are (`formatsFor`).
    formats: ?Formats = null,

    /// Make the bar's window in `window`'s frame, hidden, layered if the
    /// window is transparent (`Transparency.chrome`); nothing, logged, if
    /// it cannot be made: the window then has no bar.
    pub fn create(self: *Bar, window: *Window) void {
        const hwnd = win32.CreateWindowExW(
            0,
            L(class_name),
            null,
            // Clipping its children: the title field (`editor`) shows over
            // what the bar paints.
            win32.WS_CHILD | win32.WS_CLIPSIBLINGS | win32.WS_CLIPCHILDREN,
            0,
            0,
            0,
            0,
            window.hwnd,
            null,
            window.app.hinstance,
            window,
        ) orelse {
            log.warn("cannot make a tab bar err={}", .{win32.GetLastError()});
            return;
        };
        self.hwnd = hwnd;
        Transparency.chrome(window, hwnd);
    }

    /// Draw the bar again: a tab came, went, moved or was renamed, another
    /// is shown, or the theme changed.
    pub fn invalidate(self: *const Bar) void {
        if (self.overview) |hwnd| _ = win32.InvalidateRect(hwnd, null, .FALSE);
        const hwnd = self.hwnd orelse return;
        _ = win32.InvalidateRect(hwnd, null, .FALSE);
    }

    /// The tabs came, went or moved: a press names a tab by its index,
    /// which may now name another, so it is cancelled; and the highlight
    /// follows what is now under the pointer. A drag ends where it is: the
    /// tabs changed under it, so where it began no longer says where its
    /// tab was. A drag's own moves do not come here (`Window.reorderTab`).
    pub fn tabsChanged(self: *Bar, window: *Window) void {
        self.pressed = .none;
        self.middle = null;
        self.right = null;
        self.endDrag(window);
        self.drop_mark = null;
        self.rehover(window);
        self.placeEditor(window);
        self.invalidate();
    }

    /// Keep the title field over its tab's label, wherever the tab now
    /// is, or end it if the tab left (`TabTitleEditor.place`).
    pub fn placeEditor(self: *Bar, window: *Window) void {
        const t = self.editor.tab orelse return;
        const hwnd = self.hwnd orelse return;
        const index = std.mem.indexOfScalar(*Window.Tab, window.tabs.items, t) orelse
            return TabTitleEditor.place(window, null);
        const l = layoutOf(window, hwnd);
        TabTitleEditor.place(window, labelIn(l.m, l.tabRect(index), t.color != null));
    }

    /// A left press at `at` on the label of tab `index`, once the click
    /// has shown it (`Window.clickTab`): it may become a drag. Where the
    /// label was grabbed is read after that, as showing the tab may have
    /// scrolled it, and kept within it.
    fn pressTab(self: *Bar, window: *Window, hwnd: win32.HWND, index: usize, at: win32.POINT) void {
        self.endDrag(window);
        if (window.closing or window.app.terminating) return;
        if (index >= window.tabs.items.len) return;
        const l = layoutOf(window, hwnd);
        self.drag = .{
            .index = index,
            .from = index,
            .press = at,
            .grab = .{ .x = std.math.clamp(at.x - l.tabRect(index).left, 0, @max(0, l.tab - 1)), .y = at.y },
            .threshold = dragThreshold(Window.dpiOf(window.app, hwnd)),
            .pointer = at,
        };
    }

    /// The pointer moved to `at` with the left button down. Past the drag
    /// threshold, the press becomes a drag: the tab follows the pointer
    /// from then on. Not while the core may not be re-entered, as under a
    /// prompt, whose caller may count on the order of the tabs
    /// (`Window.requestCloseTabs`): the press stays a click.
    fn dragTo(self: *Bar, window: *Window, hwnd: win32.HWND, at: win32.POINT) void {
        const d = if (self.drag) |*d| d else return;
        d.pointer = at;
        if (!d.active) {
            if (!pastDragThreshold(d.press, at, d.threshold)) return;
            if (!window.app.canReenterCore()) return;
            d.active = true;
            // For as long as the pointer is held near an end of the bar,
            // which sends no WM_MOUSEMOVE (`autoScroll`).
            if (win32.SetTimer(hwnd, drag_timer, drag_timer_ms, null) == 0) {
                log.warn("cannot start the tab drag's timer, the tabs will not scroll err={}", .{win32.GetLastError()});
            }
        }
        self.follow(window, hwnd);
    }

    /// Put the dragged tab where the pointer now puts it among the others
    /// (`Layout.dropIndex`), and draw it there. Only the order changes
    /// (`Window.reorderTab`); while the core may not be re-entered it waits
    /// for the next move, as it does in `dragTo`.
    fn follow(self: *Bar, window: *Window, hwnd: win32.HWND) void {
        const d = &self.drag.?;
        if (window.app.canReenterCore() and d.index < window.tabs.items.len) {
            const to = layoutOf(window, hwnd).dropIndex(d.grab.x, d.pointer.x);
            window.reorderTab(d.index, to);
            d.index = to;
        }
        self.markDrop(window, hwnd);
        self.invalidate();
    }

    /// Show, in the bar of another window that the dragged tab is held
    /// over, where it would go if dropped now (`drop_mark`), as `drop`
    /// would place it; and take the mark off the bar it has left. No bar
    /// is marked while the core may not be re-entered: a drop then moves
    /// nothing (`Window.dropTabInto`).
    fn markDrop(self: *Bar, window: *Window, hwnd: win32.HWND) void {
        const d = if (self.drag) |*d| d else return;
        var screen = d.pointer;
        const to: ?*Window = to: {
            if (!d.active or !window.app.canReenterCore()) break :to null;
            if (!win32.ClientToScreen(hwnd, &screen).toBool()) break :to null;
            const w = barAt(window.app, screen) orelse break :to null;
            break :to if (w == window) null else w;
        };
        const over: ?win32.HWND = if (to) |w| w.bar.hwnd else null;
        if (d.over != over) clearMark(window.app, d.over);
        d.over = over;
        if (to) |w| w.bar.setMark(insertAt(w, screen));
    }

    /// Mark the place `mark` (`drop_mark`), or none, drawn again if it
    /// changed.
    fn setMark(self: *Bar, mark: ?usize) void {
        if (self.drop_mark == mark) return;
        self.drop_mark = mark;
        self.invalidate();
    }

    /// Take the mark off the bar `over`, if it is still a window's: found
    /// among the app's windows by its handle, which is never followed, as
    /// that window may have closed since the mark was set.
    fn clearMark(app: *App, over: ?win32.HWND) void {
        const hwnd = over orelse return;
        for (app.windows.items) |w| {
            if (w.bar.hwnd == hwnd) w.bar.setMark(null);
        }
    }

    /// The drag's timer: with the pointer held near either end of tabs
    /// that do not all fit, they scroll (`Layout.autoScrollStep`), and the
    /// dragged tab finds its place among those that come into view.
    fn autoScroll(self: *Bar, window: *Window, hwnd: win32.HWND) void {
        const d = self.drag orelse return self.endDrag(window);
        if (!d.active) return self.endDrag(window);
        if (d.over) |over| return self.scrollOver(window, hwnd, over);
        const l = layoutOf(window, hwnd);
        const scroll = std.math.clamp(l.scroll + l.autoScrollStep(d.pointer.x, d.pointer.y), 0, l.max_scroll);
        if (scroll == l.scroll) return;
        self.scroll = scroll;
        self.wheel_rem = 0;
        self.follow(window, hwnd);
        // The tabs moved under a pointer that did not, as for the wheel.
        self.rehover(window);
    }

    /// A tick of the drag's timer with the tab held over `over`, another
    /// window's bar: that bar's tabs scroll, as this one's do under a
    /// drag of its own (`autoScroll`), so that a place among tabs that do
    /// not all fit can be reached, and the mark follows them. `over` is
    /// looked for among the bars there are, as `clearMark` looks for it.
    fn scrollOver(self: *Bar, window: *Window, hwnd: win32.HWND, over: win32.HWND) void {
        const d = self.drag orelse return;
        const to: *Window = for (window.app.windows.items) |w| {
            if (w.bar.hwnd == over) break w;
        } else return;
        var at = d.pointer;
        if (!win32.ClientToScreen(hwnd, &at).toBool() or !win32.ScreenToClient(over, &at).toBool()) return;
        const l = layoutOf(to, over);
        const scroll = std.math.clamp(l.scroll + l.autoScrollStep(at.x, at.y), 0, l.max_scroll);
        if (scroll == l.scroll) return;
        to.bar.scroll = scroll;
        to.bar.wheel_rem = 0;
        to.bar.rehover(to);
        to.bar.invalidate();
        self.markDrop(window, hwnd);
    }

    /// The left button came up at `at`, ending a drag that began: in
    /// place; or, released over another window's bar, with its tab moved
    /// to that window, where it was dropped among its tabs
    /// (`Window.dropTabInto`); or, released anywhere else outside the
    /// window, with its tab moved to a new one (`Window.dropTabOut`), the
    /// label where it was grabbed. Another window's bar comes first: that
    /// window may lie over this one, and its bar is then what the pointer
    /// is over, though the point is inside this frame.
    fn drop(window: *Window, hwnd: win32.HWND, d: Drag, at: win32.POINT) void {
        var screen = at;
        if (!win32.ClientToScreen(hwnd, &screen).toBool()) return;
        if (barAt(window.app, screen)) |to| if (to != window) {
            return window.dropTabInto(d.index, to, insertAt(to, screen));
        };
        const frame = visibleBounds(window.hwnd) orelse return;
        if (contains(frame, screen.x, screen.y)) return;
        window.dropTabOut(d.index, .{ .at = screen, .grab = d.grab });
    }

    /// The window of `app` whose bar is what shows at `at`, on the
    /// screen: none where another window, of this program or any other,
    /// covers the bar, nor for a window being closed.
    fn barAt(app: *App, at: win32.POINT) ?*Window {
        const under = DragHandle.windowAt(at) orelse return null;
        for (app.windows.items) |w| {
            if (w.bar.hwnd != under) continue;
            if (w.closing or !w.barShown()) return null;
            return w;
        }
        return null;
    }

    /// Where among `to`'s tabs a tab dropped at `at`, on the screen, goes
    /// (`Layout.insertIndex`); at the end if the bar cannot be measured.
    fn insertAt(to: *Window, at: win32.POINT) usize {
        const hwnd = to.bar.hwnd orelse return to.tabs.items.len;
        var client = at;
        if (!win32.ScreenToClient(hwnd, &client).toBool()) return to.tabs.items.len;
        return layoutOf(to, hwnd).insertIndex(client.x);
    }

    /// The capture was taken away: the button will come up unseen, so a
    /// drag puts its tab back where it began. Not while the core may not
    /// be re-entered (`dragTo`): a prompt taking the capture disables the
    /// window (WM_CANCELMODE), and its caller may count on the order, so
    /// the drag then ends where it is.
    fn cancelDrag(self: *Bar, window: *Window) void {
        const d = self.drag orelse return;
        self.endDrag(window);
        if (!d.active or !window.app.canReenterCore()) return;
        if (d.index >= window.tabs.items.len or d.from >= window.tabs.items.len) return;
        window.reorderTab(d.index, d.from);
    }

    /// End a press or a drag where it is, stop the drag's timer, and take
    /// its mark off another window's bar (`markDrop`).
    fn endDrag(self: *Bar, window: *Window) void {
        const d = self.drag orelse return;
        self.drag = null;
        clearMark(window.app, d.over);
        if (!d.active) return;
        if (self.hwnd) |hwnd| _ = win32.KillTimer(hwnd, drag_timer);
        // Drawn again without the tab under the pointer.
        self.invalidate();
    }

    /// Scroll so that all of tab `index` shows (`Layout.scrollToShow`),
    /// for the bar's width now.
    pub fn scrollToShow(self: *Bar, window: *Window, index: usize) void {
        const hwnd = self.hwnd orelse return;
        const scroll = layoutOf(window, hwnd).scrollToShow(index);
        if (scroll == self.scroll) return;
        self.scroll = scroll;
        self.wheel_rem = 0;
        self.rehover(window);
        self.invalidate();
    }

    /// Highlight what is under the pointer now, if it is over the bar.
    fn rehover(self: *Bar, window: *Window) void {
        const hwnd = self.hwnd orelse return;
        const now: Hit = if (self.pointer) |p| layoutOf(window, hwnd).hit(p.x, p.y) else .none;
        if (std.meta.eql(now, self.hover)) return;
        self.hover = now;
        self.invalidate();
    }

    /// Free what the bar drew with, its layer, its font and its title
    /// field's brush, as its window goes: from its WM_DESTROY, and from
    /// `App.windowDestroyed` for a frame that `terminate` could not
    /// destroy, whose bar has no WM_DESTROY.
    pub fn release(self: *Bar, alloc: std.mem.Allocator) void {
        self.layer.release(alloc, null);
        self.editor.deinit();
        self.freeFont();
    }

    /// Delete the fonts.
    pub fn freeFont(self: *Bar) void {
        if (self.font) |f| _ = win32.DeleteObject(f);
        if (self.glyph_font) |f| _ = win32.DeleteObject(f);
        if (self.formats) |formats| formats.deinit();
        self.formats = null;
        // The layer may have been refused for the font.
        self.layer.refused = false;
        self.font = null;
        self.glyph_font = null;
        self.font_dpi = 0;
    }

    /// The font of the close glyph and the "+" button (`glyph_font`).
    pub fn glyphFont(self: *const Bar) ?win32.HGDIOBJ {
        return self.glyph_font orelse self.font;
    }

    /// `font` and `glyphFont` as the layer draws them, made once for each
    /// `font`. Null if there is no font, or DirectWrite does not have it.
    fn formatsFor(self: *Bar, device: *const Chrome.Device) ?Formats {
        if (self.formats) |formats| return formats;
        const font = self.font orelse return null;
        const glyph_font = self.glyphFont() orelse return null;
        const title: Chrome.Format = Chrome.Format.init(device, font, .LEADING) catch |err| {
            log.warn("GDI draws the tab bar, as DirectWrite cannot draw its font err={}", .{err});
            return null;
        };
        const glyph: Chrome.Format = Chrome.Format.init(device, glyph_font, .CENTER) catch |err| {
            log.warn("GDI draws the tab bar, as DirectWrite cannot draw its glyphs' font err={}", .{err});
            title.deinit();
            return null;
        };
        self.formats = .{ .title = title, .glyph = glyph };
        return self.formats;
    }

    /// The system's message font or `window-title-font-family` changed:
    /// made again at the next paint (`fontFor`). Not deleted now, as the
    /// title field still draws with it until it has the new one.
    pub fn fontChanged(self: *Bar) void {
        self.font_dpi = 0;
    }

    /// The font for `dpi` (`titleFont` for `family`), made once for each
    /// DPI, and again after `fontChanged`. The new
    /// one is made before the old one goes, which is kept if it cannot be:
    /// the next paint tries again. The title field, which shares it, is
    /// given the new one before the old one is deleted, as WM_SETFONT
    /// leaves deleting a font to its owner, and its line measured again.
    pub fn fontFor(self: *Bar, dpi: u32, family: ?[:0]const u8) ?win32.HGDIOBJ {
        if (self.font != null and self.font_dpi == dpi) return self.font;
        const font = titleFont(dpi, family) orelse return self.font;
        // With no glyph font the glyphs take the title font, as they do
        // with no family.
        const glyphs: ?win32.HGDIOBJ = if (family != null) messageFont(dpi) else null;
        if (self.editor.edit) |edit| {
            _ = win32.SendMessageW(edit, win32.WM_SETFONT, @intFromPtr(font), 1);
            self.editor.line = SearchBar.textHeight(edit, font);
        }
        self.freeFont();
        self.font = font;
        self.glyph_font = glyphs;
        self.font_dpi = dpi;
        return font;
    }
};

/// `Bar.font` and `Bar.glyphFont` as a layer draws them.
const Formats = struct {
    title: Chrome.Format,
    glyph: Chrome.Format,

    fn deinit(self: Formats) void {
        self.title.deinit();
        self.glyph.deinit();
    }
};

/// A left press on a tab's label and, once the pointer has moved past the
/// system's drag threshold with the button down, the drag of that tab
/// (`Bar.dragTo`): the tab is drawn under the pointer, held where it was
/// grabbed, and the others make room as it passes them. The bar holds the
/// mouse capture throughout, as for any press. Released inside the window
/// the tab stays where it is; over another window's bar, it moves to that
/// window; elsewhere outside, to a new window (`Bar.drop`). A capture
/// taken away puts it back (`Bar.cancelDrag`).
pub const Drag = struct {
    /// The tab's index now: the drag moves it (`Window.reorderTab`).
    index: usize,
    /// Its index when pressed, where a cancelled drag puts it back.
    from: usize,
    /// Where the button went down, in the bar's client coordinates.
    press: win32.POINT,
    /// Where the label was grabbed, from its top-left corner.
    grab: win32.POINT,
    /// How far the pointer may go from `press` and still click: SM_CXDRAG
    /// and SM_CYDRAG at the bar's DPI, read at the press.
    threshold: win32.POINT,
    /// The pointer's last place, in the bar's client coordinates.
    pointer: win32.POINT,
    /// Whether the pointer went past the threshold: the tab follows it.
    active: bool = false,
    /// The bar of another window that the tab is held over, which shows
    /// where it would go (`Bar.markDrop`); only compared with the bars
    /// there are, as its window may close under the drag.
    over: ?win32.HWND = null,
};

/// The frame `hwnd` as it shows on the screen, for whether a drop is
/// outside it: DWM's extended frame bounds, which leave out the invisible
/// resize borders that GetWindowRect includes on Windows 10 and 11, a few
/// pixels wide on the left, the right and the bottom ("the Window Rect now
/// includes the area occupied by the drop shadow", GetWindowRect's
/// remarks); else, as without DWM, GetWindowRect's rect. Null if the
/// window rect cannot be read.
///
/// "Unlike the Window Rect, the DWM Extended Frame Bounds are not
/// adjusted for DPI" (DWMWINDOWATTRIBUTE): for a caller Windows scales,
/// as an exe without the app's manifest (the tests'), they are in other
/// units than the pointer's, and need not lie inside the window rect.
/// Then the window rect is used.
pub fn visibleBounds(hwnd: win32.HWND) ?RECT {
    var window: RECT = undefined;
    if (!win32.GetWindowRect(hwnd, &window).toBool()) return null;
    var frame: RECT = undefined;
    if (win32.DwmGetWindowAttribute(hwnd, win32.DWMWA_EXTENDED_FRAME_BOUNDS, &frame, @sizeOf(RECT)) < 0) {
        return window;
    }
    const inside = frame.left >= window.left and frame.top >= window.top and
        frame.right <= window.right and frame.bottom <= window.bottom;
    return if (inside) frame else window;
}

/// The bar's timer while a tab is dragged (`Bar.autoScroll`), and how often
/// it fires: about once a frame at 60 Hz.
pub const drag_timer: win32.UINT_PTR = 1;
const drag_timer_ms: win32.UINT = 16;

/// Whether the pointer at `now` is past the drag threshold from a press at
/// `press`: more than `threshold`'s pixels away on either side, across or
/// down, as SM_CXDRAG and SM_CYDRAG are documented ("the number of pixels
/// on either side of a mouse-down point that the mouse pointer can move
/// before a drag operation begins"), whatever their sign.
pub fn pastDragThreshold(press: win32.POINT, now: win32.POINT, threshold: win32.POINT) bool {
    return @abs(now.x - press.x) > @abs(threshold.x) or @abs(now.y - press.y) > @abs(threshold.y);
}

/// SM_CXDRAG and SM_CYDRAG at `dpi`, from GetSystemMetricsForDpi. Windows
/// 11 25H2 gives the same at 96 and 192 DPI (4 by default): it does not
/// scale these two.
pub fn dragThreshold(dpi: u32) win32.POINT {
    return .{
        .x = win32.GetSystemMetricsForDpi(win32.SM_CXDRAG, dpi),
        .y = win32.GetSystemMetricsForDpi(win32.SM_CYDRAG, dpi),
    };
}

/// The system's message font, the one the user sets for the UI, which
/// varies by language (Segoe UI 9 points by default, Yu Gothic UI on
/// Japanese Windows), at `dpi`; else Segoe UI at 9 points. Windows gives
/// it for the system DPI, whatever the monitor's.
pub fn messageFont(dpi: u32) ?win32.HGDIOBJ {
    if (messageLogFont(dpi)) |lf| {
        if (win32.CreateFontIndirectW(&lf)) |font| return font;
        log.warn("cannot make the message font err={}", .{win32.GetLastError()});
    }
    const lf = fallbackLogFont(dpi);
    return win32.CreateFontIndirectW(&lf);
}

/// The font the tab titles are drawn in, at `dpi`: `messageFont`, its
/// face the family `window-title-font-family` names (`titleLogFont`), as
/// macOS gives its title bar that family at the system font's size. The
/// message font itself where the option is unset or its family cannot be
/// had.
pub fn titleFont(dpi: u32, family: ?[:0]const u8) ?win32.HGDIOBJ {
    const name = family orelse return messageFont(dpi);
    if (titleLogFont(dpi, name)) |lf| {
        if (win32.CreateFontIndirectW(&lf)) |font| return font;
        log.warn("cannot make the window title font err={}", .{win32.GetLastError()});
    }
    return messageFont(dpi);
}

/// The system's message font at `dpi` (or `fallbackLogFont`'s), its face
/// `family`; null where `family` is not valid UTF-8, does not fit
/// LOGFONT's 31 characters, or names no family installed. GDI would make
/// some other family for a name it does not have, where macOS's
/// `NSFont(name:)` gives none and its title bar keeps the system font, as
/// here.
pub fn titleLogFont(dpi: u32, family: []const u8) ?win32.LOGFONTW {
    return titleLogFontFrom(messageLogFont(dpi) orelse fallbackLogFont(dpi), family);
}

/// `titleLogFont` from `base`, the message font. Its character set
/// becomes DEFAULT_CHARSET, as `familyInstalled` asks with: a LOGFONT's
/// character set should be its face's, and GDI ranks a match of it above
/// one of the face, so a message font of a CJK script's character set
/// (SHIFTJIS_CHARSET, say) would have it make that script's face instead
/// of the family.
fn titleLogFontFrom(base: win32.LOGFONTW, family: []const u8) ?win32.LOGFONTW {
    // GDI lists a CJK family's vertical variant, its glyphs turned for
    // text drawn down the page, as a family of its own named with an "@"
    // ("@Yu Gothic"): across the bar every title would lie on its side.
    // macOS's NSFont(name:) has no such name either.
    if (family.len > 0 and family[0] == '@') {
        log.warn("window-title-font-family names a vertical face, which tab titles cannot take: {s}", .{family});
        return null;
    }
    var lf = base;
    lf.lfCharSet = win32.DEFAULT_CHARSET;
    if (!setFaceName(&lf, family)) {
        log.warn("window-title-font-family is not a font family name GDI takes: {s}", .{family});
        return null;
    }
    if (!familyInstalled(&lf)) {
        log.warn("window-title-font-family names no font family installed: {s}", .{family});
        return null;
    }
    return lf;
}

/// `lf`'s face `family`, NUL-terminated, if it fits.
fn setFaceName(lf: *win32.LOGFONTW, family: []const u8) bool {
    // First: calcUtf16LeLen slices a sequence its lead byte announces
    // without checking that the input holds it, so a value that ends
    // partway through a character would read past its end (Zig 0.17.0,
    // std/unicode.zig calcUtf16LeLenImpl). The config keeps the value's
    // bytes as written, as upstream's own config strings check with this.
    if (!std.unicode.utf8ValidateSlice(family)) return false;
    const len = std.unicode.calcUtf16LeLen(family) catch return false;
    if (len == 0 or len >= lf.lfFaceName.len) return false;
    @memset(&lf.lfFaceName, 0);
    _ = std.unicode.utf8ToUtf16Le(lf.lfFaceName[0..len], family) catch return false;
    return true;
}

/// Whether a family is installed with `lf`'s face name, which GDI matches
/// without regard to case, by its English or its localized name. True
/// where the screen cannot be asked: GDI then makes what it makes.
fn familyInstalled(lf: *const win32.LOGFONTW) bool {
    const screen = win32.GetDC(null) orelse return true;
    defer _ = win32.ReleaseDC(null, screen);
    // Any character set, so every script of the family counts.
    var probe = std.mem.zeroes(win32.LOGFONTW);
    probe.lfCharSet = win32.DEFAULT_CHARSET;
    probe.lfFaceName = lf.lfFaceName;
    var found = false;
    _ = win32.EnumFontFamiliesExW(screen, &probe, &foundOne, @bitCast(@intFromPtr(&found)), 0);
    return found;
}

/// `familyInstalled`'s FONTENUMPROCW: the first font found is enough.
fn foundOne(
    _: *const win32.LOGFONTW,
    _: *const anyopaque,
    _: win32.DWORD,
    lparam: win32.LPARAM,
) callconv(.winapi) c_int {
    const found: *bool = @ptrFromInt(@as(usize, @bitCast(lparam)));
    found.* = true;
    return 0;
}

/// The font `messageFont` falls back on where the system's cannot be
/// read or made: Segoe UI, 12 pixels at 96 DPI, scaled to `dpi`; its
/// precisions and pitch zero, the defaults.
pub fn fallbackLogFont(dpi: u32) win32.LOGFONTW {
    var lf = std.mem.zeroes(win32.LOGFONTW);
    lf.lfHeight = -scaleDpi(12, dpi, win32.USER_DEFAULT_SCREEN_DPI);
    lf.lfWeight = win32.FW_NORMAL;
    lf.lfCharSet = win32.DEFAULT_CHARSET;
    lf.lfQuality = win32.CLEARTYPE_QUALITY;
    const face = std.unicode.utf8ToUtf16LeStringLiteral("Segoe UI");
    @memcpy(lf.lfFaceName[0..face.len], face);
    return lf;
}

/// For tests: the system's message font, at its DPI, in place of the one
/// set in the session they run in.
pub var test_message_font: if (builtin.is_test) ?win32.LOGFONTW else void = if (builtin.is_test) null else {};

/// The system's message font as `messageFont` makes it, scaled to `dpi`.
pub fn messageLogFont(dpi: u32) ?win32.LOGFONTW {
    var lf = systemMessageFont() orelse return null;
    lf.lfHeight = scaleDpi(lf.lfHeight, dpi, systemDpi());
    return lf;
}

/// The system's message font, made for `systemDpi`.
fn systemMessageFont() ?win32.LOGFONTW {
    if (builtin.is_test) if (test_message_font) |lf| return lf;
    var ncm = std.mem.zeroes(win32.NONCLIENTMETRICSW);
    ncm.cbSize = @sizeOf(win32.NONCLIENTMETRICSW);
    if (!win32.SystemParametersInfoW(win32.SPI_GETNONCLIENTMETRICS, ncm.cbSize, &ncm, 0).toBool()) {
        log.warn("cannot read the system's message font err={}", .{win32.GetLastError()});
        return null;
    }
    return ncm.lfMessageFont;
}

/// The DPI the system's metrics are given at.
pub fn systemDpi() u32 {
    if (win32.GetDC(null)) |screen| {
        defer _ = win32.ReleaseDC(null, screen);
        const v = win32.GetDeviceCaps(screen, win32.LOGPIXELSY);
        if (v > 0) return @intCast(v);
    }
    return win32.USER_DEFAULT_SCREEN_DPI;
}

/// A length at DPI `from` scaled to DPI `to`, rounded half away from
/// zero, as MulDiv rounds; its sign kept (a negative LOGFONT height is the
/// character height, a positive one the cell's). One past an i32, from a
/// height no font has, is the largest there is.
pub fn scaleDpi(height: i32, to: u32, from: u32) i32 {
    const n = @as(i64, height) * to;
    const d: i64 = from;
    const q = @divTrunc(@as(i64, @intCast(@abs(n))) * 2 + d, 2 * d);
    return std.math.lossyCast(i32, if (n < 0) -q else q);
}

/// The bar's colours: a contrast theme's while one is on
/// (`SystemColors.contrast`); the frame's own under `window-theme = ghostty`
/// (`Window.shownColors`, darker while it is inactive), else by whether
/// the title bar is dark (`Window.dark_frame`), as the frame follows
/// `window-theme`.
pub const Colors = struct {
    bar: win32.COLORREF,
    shown: win32.COLORREF,
    hover: win32.COLORREF,
    text: win32.COLORREF,
    dim: win32.COLORREF,
    /// Of a line around the shown tab and under the rest of the bar; null
    /// for none, as the shown tab's own ground shows it.
    line: ?win32.COLORREF = null,

    /// The caption's, for one that shows beside the bar
    /// (`Window.syncCaption`).
    pub fn caption(self: Colors) FrameColors {
        return .{ .background = FrameColors.rgbOf(self.bar), .foreground = FrameColors.rgbOf(self.text) };
    }

    pub fn of(window: *const Window) Colors {
        // As WinUI's TabView, but for the shown tab's title: there it is in
        // the highlight on the window's colour, which are no pair, and may
        // look the same. Here it is in the window's text, and a line of the
        // highlight marks the tab.
        // https://github.com/microsoft/microsoft-ui-xaml/blob/76e3bc4a30d40f2751eb0d5280a5694b170269b9/controls/dev/TabView/TabView_themeresources.xaml#L160
        if (SystemColors.contrast()) |c| return .{
            .bar = c.face,
            .shown = c.window,
            .hover = c.highlight,
            .text = c.text,
            .dim = c.face_text,
            .line = c.highlight,
        };
        if (window.shownColors()) |c| {
            const t = c.tabBar();
            return .{ .bar = t.bar, .shown = t.shown, .hover = t.hover, .text = t.text, .dim = t.dim };
        }
        return if (window.dark_frame) .{
            .bar = win32.rgb(0x1f, 0x1f, 0x1f),
            .shown = win32.rgb(0x3a, 0x3a, 0x3a),
            .hover = win32.rgb(0x2d, 0x2d, 0x2d),
            .text = win32.rgb(0xff, 0xff, 0xff),
            .dim = win32.rgb(0xb4, 0xb4, 0xb4),
        } else .{
            .bar = win32.rgb(0xf0, 0xf0, 0xf0),
            .shown = win32.rgb(0xff, 0xff, 0xff),
            .hover = win32.rgb(0xe2, 0xe2, 0xe2),
            .text = win32.rgb(0x1a, 0x1a, 0x1a),
            .dim = win32.rgb(0x5c, 0x5c, 0x5c),
        };
    }
};

/// The bar's window procedure. WM_NCCREATE brings the window it belongs to.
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
    const window: *Window = ptr: {
        const v = win32.GetWindowLongPtrW(hwnd, win32.GWLP_USERDATA);
        if (v == 0) return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
        break :ptr @ptrFromInt(@as(usize, @bitCast(v)));
    };
    const bar = &window.bar;

    switch (msg) {
        // All of it is painted, from a bitmap.
        win32.WM_ERASEBKGND => return 1,

        win32.WM_PAINT => {
            paint(window, hwnd);
            return 0;
        },

        // The bar drawn into a DC another window hands it, as a frame's
        // WM_PRINT asks each child: what a paint draws, less the buffer
        // that shows it over Mica, which is for the screen.
        win32.WM_PRINTCLIENT => {
            // No DC, nothing drawn: the check is the conversion's own,
            // as a pointer that cannot be null is never made from 0.
            const hdc = @as(?win32.HDC, @ptrFromInt(wparam)) orelse return 0;
            var client: RECT = undefined;
            if (!win32.GetClientRect(hwnd, &client).toBool()) return 0;
            const font = window.bar.fontFor(Window.dpiOf(window.app, hwnd), window.app.config.@"window-title-font-family");
            drawGdi(window, hwnd, hdc, client, Colors.of(window), font);
            return 0;
        },

        // As the title bar, its empty part is the frame's caption.
        win32.WM_NCHITTEST => if (window.titleTabs()) {
            var at: win32.POINT = pointAt(lparam);
            if (win32.ScreenToClient(hwnd, &at).toBool() and
                TitleBar.through(window, at, layoutOf(window, hwnd).hit(at.x, at.y))) return win32.HTTRANSPARENT;
        },

        win32.WM_MOUSEMOVE => {
            // Asked once each time the pointer comes over the bar.
            if (bar.pointer == null) {
                var track: win32.TRACKMOUSEEVENT = .{
                    .cbSize = @sizeOf(win32.TRACKMOUSEEVENT),
                    .dwFlags = win32.TME_LEAVE,
                    .hwndTrack = hwnd,
                    .dwHoverTime = 0,
                };
                _ = win32.TrackMouseEvent(&track);
            }
            bar.pointer = pointAt(lparam);
            bar.rehover(window);
            // A button that came up unseen ends the drag where it is.
            if (wparam & win32.MK_LBUTTON != 0) {
                bar.dragTo(window, hwnd, pointAt(lparam));
            } else {
                bar.endDrag(window);
            }
            return 0;
        },

        win32.WM_TIMER => {
            if (wparam == drag_timer) bar.autoScroll(window, hwnd);
            return 0;
        },

        win32.WM_MOUSELEAVE => {
            bar.pointer = null;
            bar.rehover(window);
            return 0;
        },

        // With CS_DBLCLKS the second press of a double click comes as
        // WM_LBUTTONDBLCLK. On a close glyph and on "+" it is a press like
        // any other, so that closing tabs one after another at one place,
        // or a quick second "+", takes every click. With both of its
        // presses on the bar's empty part it opens a tab, as a double
        // click there does on GTK's tab bar and in Windows Terminal; with
        // both on one tab (outside its close glyph) it edits that tab's
        // title in place.
        win32.WM_LBUTTONDOWN, win32.WM_LBUTTONDBLCLK => {
            const at = hitAt(window, hwnd, lparam);
            const on_empty = at == .none;
            const first_on_empty = bar.down_on_empty;
            bar.down_on_empty = msg == win32.WM_LBUTTONDOWN and on_empty;
            const label: ?*const Window.Tab = switch (at) {
                .tab => |index| window.tabs.items[index],
                else => null,
            };
            const first_on_label = bar.down_on_label;
            bar.down_on_label = if (msg == win32.WM_LBUTTONDOWN) label else null;
            if (msg == win32.WM_LBUTTONDBLCLK and on_empty and first_on_empty) {
                window.clickNewTab();
                return 0;
            }
            // As macOS's double click on a tab's title edits it. The first
            // press showed the tab, and its press, which no drag followed,
            // has come up.
            if (msg == win32.WM_LBUTTONDBLCLK and label != null and label == first_on_label) {
                const index = tabAt(at).?;
                bar.pressed = .none;
                bar.endDrag(window);
                const l = layoutOf(window, hwnd);
                TabTitleEditor.begin(window, index, labelIn(l.m, l.tabRect(index), window.tabs.items[index].color != null));
                return 0;
            }
            // Captured first: SetCapture sends WM_CAPTURECHANGED to the
            // window that loses it, which cancels a press.
            if (at != .none and win32.GetCapture() != hwnd) _ = win32.SetCapture(hwnd);
            bar.pressed = at;
            switch (at) {
                .tab => |index| {
                    window.clickTab(index);
                    bar.pressTab(window, hwnd, index, pointAt(lparam));
                },
                else => bar.endDrag(window),
            }
            return 0;
        },

        win32.WM_LBUTTONUP => {
            const at = hitAt(window, hwnd, lparam);
            // Its last place is where the button came up.
            if (bar.drag) |d| if (d.active) bar.dragTo(window, hwnd, pointAt(lparam));
            // Read before ReleaseCapture, whose WM_CAPTURECHANGED cancels them.
            const pressed = bar.pressed;
            const drag = bar.drag;
            bar.pressed = .none;
            bar.endDrag(window);
            if (win32.GetCapture() == hwnd and bar.middle == null and bar.right == null) _ = win32.ReleaseCapture();
            // A drag is no click: its press already showed the tab.
            if (drag) |d| if (d.active) {
                Bar.drop(window, hwnd, d, pointAt(lparam));
                return 0;
            };
            if (!std.meta.eql(at, pressed)) return 0;
            switch (at) {
                .close => |index| _ = window.closeTabs(index, .this),
                .plus => window.clickNewTab(),
                .none, .tab => {},
            }
            return 0;
        },

        // A middle click closes a tab, as in a browser: pressed and
        // released on the same tab, its close glyph included. A quick
        // second press comes as WM_MBUTTONDBLCLK (CS_DBLCLKS) and is a
        // press like any other, so that closing tabs one after another at
        // one place takes every click.
        win32.WM_MBUTTONDOWN, win32.WM_MBUTTONDBLCLK => {
            const index = tabAt(hitAt(window, hwnd, lparam)) orelse return 0;
            if (win32.GetCapture() != hwnd) _ = win32.SetCapture(hwnd);
            bar.middle = index;
            return 0;
        },

        win32.WM_MBUTTONUP => {
            const pressed = bar.middle;
            bar.middle = null;
            if (win32.GetCapture() == hwnd and bar.pressed == .none and bar.right == null) _ = win32.ReleaseCapture();
            const index = tabAt(hitAt(window, hwnd, lparam)) orelse return 0;
            if (pressed == null or pressed.? != index) return 0;
            _ = window.closeTabs(index, .this);
            return 0;
        },

        // A right click on a tab opens its menu (`ContextMenu.showTab`):
        // pressed and released on the same tab, its close glyph included,
        // the menu opening on the release, as a terminal's does, so that
        // its loop never takes the capture in the middle of a click. The
        // bar's empty part and its "+" have none.
        win32.WM_RBUTTONDOWN, win32.WM_RBUTTONDBLCLK => {
            const index = tabAt(hitAt(window, hwnd, lparam)) orelse return 0;
            if (win32.GetCapture() != hwnd) _ = win32.SetCapture(hwnd);
            bar.right = index;
            return 0;
        },

        // Handled, not passed on: DefWindowProcW would answer it with a
        // WM_CONTEXTMENU for the frame.
        win32.WM_RBUTTONUP => {
            const pressed = bar.right;
            bar.right = null;
            if (win32.GetCapture() == hwnd and bar.pressed == .none and bar.middle == null) _ = win32.ReleaseCapture();
            const index = tabAt(hitAt(window, hwnd, lparam)) orelse return 0;
            if (pressed == null or pressed.? != index) return 0;
            var at = pointAt(lparam);
            _ = win32.ClientToScreen(hwnd, &at);
            ContextMenu.showTab(window, index, at);
            return 0;
        },

        // A message box, or another window, took the capture: the button
        // will come up elsewhere, unseen.
        win32.WM_CAPTURECHANGED => {
            bar.pressed = .none;
            bar.middle = null;
            bar.right = null;
            bar.cancelDrag(window);
            return 0;
        },

        // The wheel scrolls tabs that do not fit, a notch a tab, and a
        // high-resolution wheel's fractions of a notch in proportion.
        win32.WM_MOUSEWHEEL => {
            const l = layoutOf(window, hwnd);
            const delta: i32 = win32.wheelDelta(wparam);
            // A turn the other way drops what was left of the last.
            if (bar.wheel_rem != 0 and (delta < 0) != (bar.wheel_rem < 0)) bar.wheel_rem = 0;
            bar.wheel_rem += delta * l.tab;
            const pixels = @divTrunc(bar.wheel_rem, win32.WHEEL_DELTA);
            bar.wheel_rem -= pixels * win32.WHEEL_DELTA;
            const scroll = std.math.clamp(l.scroll - pixels, 0, l.max_scroll);
            // At either end nothing is kept for the way on.
            if (pixels != 0 and scroll == l.scroll) bar.wheel_rem = 0;
            if (scroll != bar.scroll) {
                bar.scroll = scroll;
                bar.rehover(window);
                bar.invalidate();
            }
            return 0;
        },

        // The title field in the shown tab's colours, as its label is drawn.
        win32.WM_CTLCOLOREDIT => {
            const colors = Colors.of(window);
            const hdc: win32.HDC = @ptrFromInt(wparam);
            _ = win32.SetTextColor(hdc, colors.text);
            _ = win32.SetBkColor(hdc, colors.shown);
            const brush = bar.editor.brushOf(colors.shown) orelse return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
            return @bitCast(@intFromPtr(brush));
        },

        win32.WM_DESTROY => {
            bar.endDrag(window);
            bar.release(window.app.core_app.alloc);
            // Nothing draws into, or places, a destroyed window.
            bar.hwnd = null;
            return 0;
        },

        else => {},
    }
    return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
}

/// The layout of `window`'s tabs in its bar, whose window is `hwnd`.
pub fn layoutOf(window: *Window, hwnd: win32.HWND) Layout {
    var client: RECT = undefined;
    const width = if (win32.GetClientRect(hwnd, &client).toBool()) client.right else 0;
    const m: Metrics = .init(Window.dpiOf(window.app, hwnd));
    return .init(m, window.tabs.items.len, @max(0, width - TitleBar.grip(window, m)), window.bar.scroll);
}

/// What a mouse message's `lparam` points at in the bar.
fn hitAt(window: *Window, hwnd: win32.HWND, lparam: win32.LPARAM) Hit {
    return layoutOf(window, hwnd).hit(win32.xLparam(lparam), win32.yLparam(lparam));
}

/// A mouse message's point, in the bar's client coordinates.
fn pointAt(lparam: win32.LPARAM) win32.POINT {
    return .{ .x = win32.xLparam(lparam), .y = win32.yLparam(lparam) };
}

/// The tab a hit is on, its close glyph included.
fn tabAt(at: Hit) ?usize {
    return switch (at) {
        .tab, .close => |index| index,
        .none, .plus => null,
    };
}

fn paint(window: *Window, hwnd: win32.HWND) void {
    // Before painting: the font, which the field's height follows, then
    // the field's place, whose move invalidates what it uncovers.
    const dpi = Window.dpiOf(window.app, hwnd);
    const font = window.bar.fontFor(dpi, window.app.config.@"window-title-font-family");
    window.bar.placeEditor(window);
    var ps: win32.PAINTSTRUCT = undefined;
    const hdc = win32.BeginPaint(hwnd, &ps) orelse return;
    defer _ = win32.EndPaint(hwnd, &ps);

    var client: RECT = undefined;
    if (!win32.GetClientRect(hwnd, &client).toBool()) return;
    if (client.right <= 0 or client.bottom <= 0) return;

    const colors = Colors.of(window);
    if (paintLayer(window, hwnd, hdc, client, colors)) return;
    if (Mica.barHasAlpha(window) and paintReached(window, hwnd, hdc, client, colors, font)) return;

    // Drawn off the screen, then copied at once, so that it never flickers.
    const mem = win32.CreateCompatibleDC(hdc) orelse return;
    defer _ = win32.DeleteDC(mem);
    const bitmap = win32.CreateCompatibleBitmap(hdc, client.right, client.bottom) orelse return;
    defer _ = win32.DeleteObject(bitmap);
    const old_bitmap = win32.SelectObject(mem, bitmap);
    defer if (old_bitmap) |b| {
        _ = win32.SelectObject(mem, b);
    };
    drawGdi(window, hwnd, mem, client, colors, font);
    _ = win32.BitBlt(hdc, 0, 0, client.right, client.bottom, mem, 0, 0, win32.SRCCOPY);
}

/// Paint the bar on its layer, if the device it takes is there: asked for
/// here, it takes the bar over with the paint it brings
/// (`App.chromeChanged`). False if the bar is GDI's to paint.
fn paintLayer(window: *Window, hwnd: win32.HWND, hdc: win32.HDC, client: RECT, colors: Colors) bool {
    const app = window.app;
    const alloc = app.core_app.alloc;
    const bar = &window.bar;
    app.chrome.want(alloc, app.msg_hwnd);
    const device = app.chrome.take(alloc) orelse return false;
    if (bar.layer.refused) return false;
    const formats = bar.formatsFor(device) orelse {
        bar.layer.refuse(alloc, device);
        return false;
    };

    // Not clear in a transparent frame, whose bar is layered (`paint`).
    const clear = window.over_mica and !window.transparent;
    const made = bar.layer.bound == null;
    const painter = bar.layer.begin(
        alloc,
        device,
        hwnd,
        @intCast(client.right),
        @intCast(client.bottom),
        if (clear) .clear else .{ .color = colors.bar },
    ) catch |err| return refused(app, err);
    // The title field shows over a layer only if it is layered.
    if (made) if (bar.editor.edit) |edit| {
        _ = Transparency.layer(edit);
    };
    draw(window, hwnd, .{ .layer = painter }, colors, .{
        .title = .{ .font = null, .format = formats.title, .across = .left },
        .glyph = .{ .font = null, .format = formats.glyph, .across = .center },
    });
    painter.end() catch |err| return refused(app, err);

    // What the window paints itself shows where the layer is clear, and
    // before the layer has the window's new size: over Mica black, which
    // GDI writes with alpha 0, else the bar's colour, opaque where the
    // frame reaches over it.
    if (clear or !Mica.barHasAlpha(window)) {
        fillGdi(hdc, client, if (clear) 0 else colors.bar);
    } else if (win32.CreateSolidBrush(colors.bar)) |brush| {
        defer _ = win32.DeleteObject(brush);
        Transparency.fillOpaque(hdc, &client, brush);
    }
    return true;
}

/// GDI paints a control after a failed `Chrome.Layer` call, logged there.
pub fn refused(app: *App, err: Chrome.Error) bool {
    switch (err) {
        error.ChromeLost => app.chromeLost(),
        error.ChromeFailed => {},
    }
    return false;
}

/// Whether `paintReached` has said once that it could not buffer a paint.
var buffer_failed_logged = false;

/// Paint the bar where the frame reaches over it (`Mica.barHasAlpha`):
/// drawn into a 32-bit buffer, and copied with the alpha its pixels are
/// then given. Those in the bar's colour are transparent and the rest
/// opaque where Mica is to show behind them (`Mica.keyOut`); all are opaque
/// without it, as the caption behind the bar can have another colour. The
/// buffer is the whole bar (BPPF_NOCLIP), not the update region a partial
/// repaint would clip it to, and the pixels made over are the ones it
/// covers (`GetBufferedPaintTargetRect`). False, said once, if no buffer
/// can be had: the bar is then painted as in any frame, its pixels added to
/// what is behind them.
fn paintReached(
    window: *Window,
    hwnd: win32.HWND,
    hdc: win32.HDC,
    client: RECT,
    colors: Colors,
    font: ?win32.HGDIOBJ,
) bool {
    var mem: ?win32.HDC = null;
    const params: win32.BP_PAINTPARAMS = .{ .dwFlags = win32.BPPF_NOCLIP };
    const buffer = win32.BeginBufferedPaint(hdc, &client, win32.BPBF_TOPDOWNDIB, &params, &mem) orelse {
        if (!buffer_failed_logged) {
            buffer_failed_logged = true;
            log.warn("the tab bar shows added to what is behind it: BeginBufferedPaint failed err={}", .{win32.GetLastError()});
        }
        return false;
    };
    // The buffer's DC, set whenever the buffer is (Learn), takes the
    // target's coordinates, the bar's client area's.
    drawGdi(window, hwnd, mem.?, client, colors, font);
    if (window.over_mica) {
        keyBuffer(buffer, colors.bar);
    } else {
        _ = win32.BufferedPaintSetAlpha(buffer, null, 255);
    }
    _ = win32.EndBufferedPaint(buffer, .TRUE);
    return true;
}

/// Make `buffer`'s pixels ready to show over Mica (`Mica.keyOut`), those
/// in `key` transparent: as many rows of as many pixels as the rect it
/// covers, whatever size it was asked for. Left as GDI drew them, added to
/// the Mica, if its pixels cannot be had.
fn keyBuffer(buffer: win32.HPAINTBUFFER, key: win32.COLORREF) void {
    var rect: RECT = undefined;
    if (win32.GetBufferedPaintTargetRect(buffer, &rect) < 0) return;
    var bits: ?[*]u32 = null;
    var row: c_int = 0;
    if (win32.GetBufferedPaintBits(buffer, &bits, &row) < 0) return;
    const b = bits orelse return;
    const width = rect.right - rect.left;
    const height = rect.bottom - rect.top;
    if (width <= 0 or height <= 0 or row < width) return;
    const r: usize = @intCast(row);
    Mica.keyOut(b[0 .. r * @as(usize, @intCast(height))], r, @intCast(width), key);
}

/// `draw` into `mem`, a DC the size of the bar's client area, `client`.
fn drawGdi(window: *Window, hwnd: win32.HWND, mem: win32.HDC, client: RECT, colors: Colors, font: ?win32.HGDIOBJ) void {
    fillGdi(mem, client, colors.bar);
    draw(window, hwnd, .{ .gdi = mem }, colors, .{
        .title = .{ .font = font, .format = null, .across = .left },
        .glyph = .{ .font = window.bar.glyphFont(), .format = null, .across = .center },
    });
}

/// The bar's fonts: its titles', and its glyphs' (`Bar.glyphFont`).
const Faces = struct {
    title: Canvas.Face,
    glyph: Canvas.Face,
};

/// Draw the bar on `canvas`, which has nothing but its background yet: the
/// tabs, the dragged one last, and the "+" button.
fn draw(window: *Window, hwnd: win32.HWND, canvas: Canvas, colors: Colors, faces: Faces) void {
    const l = layoutOf(window, hwnd);
    // The bar's own right edge, which the layout stops short of.
    const right = l.width + TitleBar.grip(window, l.m);

    // A dragged tab is drawn last, over the others, under the pointer;
    // nothing is highlighted meanwhile.
    const drag: ?Drag = if (window.bar.drag) |d| (if (d.active) d else null) else null;
    if (colors.line) |c| canvas.fill(underIn(.{ .left = 0, .top = 0, .right = right, .bottom = l.m.height }, l.m), c);
    for (window.tabs.items, 0..) |t, index| {
        if (drag) |d| if (d.index == index) continue;
        const hover: Hover = if (drag != null)
            .none
        else if (std.meta.eql(window.bar.hover, Hit{ .close = index }))
            .close
        else if (std.meta.eql(window.bar.hover, Hit{ .tab = index }))
            .tab
        else
            .none;
        drawTab(window, canvas, l, t, l.tabRect(index), index == window.selected, hover, colors, faces);
    }
    if (drag) |d| {
        const left = l.dragLeft(d.grab.x, d.pointer.x);
        const r: RECT = .{ .left = left, .top = 0, .right = left + l.tab, .bottom = l.m.height };
        drawTab(window, canvas, l, window.tabs.items[d.index], r, d.index == window.selected, .tab, colors, faces);
    }

    // Where a tab held over this bar from another window's would go.
    if (window.bar.drop_mark) |index| canvas.fill(l.markRect(index), SystemColors.on(colors.bar, colors.text));

    // Over any tab scrolled under it, and past it, where a title bar has a
    // place left to be dragged by (`TitleBar.grip`).
    const plus = l.plusRect();
    var past = plus;
    past.right = right;
    canvas.erase(past, colors.bar);
    if (colors.line) |c| canvas.fill(underIn(past, l.m), c);
    const hovered = window.bar.hover == .plus;
    if (hovered) canvas.round(plus, l.m.box_round, colors.hover);
    canvas.text(L("+")[0..1], plus, faces.glyph, SystemColors.on(if (hovered) colors.hover else colors.bar, colors.text));
}

/// Where the line under `r`, on the bar's bottom edge, goes
/// (`Colors.line`).
fn underIn(r: RECT, m: Metrics) RECT {
    return .{ .left = r.left, .top = r.bottom - m.line, .right = r.right, .bottom = r.bottom };
}

/// What of a tab the pointer is over, for its highlight.
const Hover = enum { none, tab, close };

/// Draw tab `t` in `r`: the shown one or one under the pointer filled, its
/// title, and its close glyph.
fn drawTab(
    window: *Window,
    canvas: Canvas,
    l: Layout,
    t: *const Window.Tab,
    r: RECT,
    shown: bool,
    hover: Hover,
    colors: Colors,
    faces: Faces,
) void {
    if (r.right <= 0 or r.left >= l.width) return;
    const back = if (shown) colors.shown else if (hover != .none) colors.hover else colors.bar;
    if (shown or hover != .none) {
        // It stands on the bar's bottom edge: only its upper corners are
        // round, the lower ones drawn below the edge.
        var whole = r;
        if (canvas == .layer) whole.bottom += l.m.tab_round;
        const line = if (shown) colors.line else null;
        canvas.round(whole, l.m.tab_round, line orelse back);
        // Open below, onto the terminal.
        if (line != null) {
            whole.left += l.m.line;
            whole.top += l.m.line;
            whole.right -= l.m.line;
            canvas.round(whole, l.m.tab_round - l.m.line, back);
        }
    }
    if (t.color) |color| drawMark(canvas, markIn(l.m, r), color, back);

    const close = closeIn(l.m, r);
    const alloc = window.app.core_app.alloc;
    const title = window.shownTitle(alloc, t) catch null;
    defer if (title) |w| alloc.free(w);
    if (title) |w| {
        Chrome.oneLine(w);
        canvas.text(w, labelIn(l.m, r, t.color != null), faces.title, SystemColors.on(back, if (shown) colors.text else colors.dim));
    }

    // The one of the two the tab itself is not.
    const box = if (hover != .close) back else if (shown) colors.hover else colors.shown;
    if (hover == .close) canvas.round(close, l.m.box_round, box);
    canvas.text(L("\u{00D7}")[0..1], close, faces.glyph, SystemColors.on(box, colors.dim));
}

/// The most pixels across a tab's colour mark is drawn: past any scale
/// Windows has (`Metrics.mark_size` at 500% is 50).
const mark_max = 64;

/// Draw a tab's colour mark, here and in the tab overview
/// (`TabOverview`): a circle of `color` that fills `r`, a square. A layer
/// draws it over what is there. GDI's is over `back`, the colour already
/// there: each pixel the two mixed by how much of it the circle covers
/// (`Dib.discIn`), so that its edge is smooth, and whole pixels of `back`
/// at the corners, which over Mica are then made transparent with the rest
/// of the bar (`keyBuffer`) when `back` is the bar's colour.
pub fn drawMark(canvas: Canvas, r: RECT, color: TabColor, back: win32.COLORREF) void {
    const rgb = color.rgb();
    const fore = win32.rgb(rgb[0], rgb[1], rgb[2]);
    const hdc = switch (canvas) {
        .gdi => |hdc| hdc,
        .layer => |painter| return painter.disc(r, fore),
    };
    const size: u32 = @intCast(std.math.clamp(r.right - r.left, 0, mark_max));
    if (size == 0) return;
    const radius = @as(f32, @floatFromInt(size)) / 2;
    // Rows from the top down, a pixel blue, green, red and unused.
    var pixels: [mark_max * mark_max][4]u8 = undefined;
    for (0..size) |y| for (0..size) |x| {
        const cover = Dib.discIn(size, @intCast(x), @intCast(y), radius);
        const c = win32.lerp(back, fore, @intFromFloat(@round(cover * 1000)));
        pixels[y * size + x] = .{ @truncate(c >> 16), @truncate(c >> 8), @truncate(c), 0 };
    };
    const side: i32 = @intCast(size);
    const header = Dib.headerOf(side, side);
    _ = win32.StretchDIBits(hdc, r.left, r.top, side, side, 0, 0, side, side, &pixels, &header, win32.DIB_RGB_COLORS, win32.SRCCOPY);
}

/// The bar's sizes at a DPI, from their values at 96 DPI.
pub const Metrics = struct {
    height: i32,
    tab_min: i32,
    tab_max: i32,
    /// The "+" button, square.
    plus: i32,
    /// The close glyph's box, square, inset `pad` from a tab's right edge.
    close: i32,
    pad: i32,
    /// How near either end of the tabs a dragged tab's pointer scrolls
    /// them (`Layout.autoScrollStep`).
    edge: i32,
    /// How wide the mark is that shows where a tab from another window
    /// would go (`Layout.markRect`).
    mark: i32,
    /// How wide and high a tab's colour mark is (`markIn`): GTK's, a
    /// circle 10 across in its 16 pixel indicator icon
    /// (`tab_color_swatch.zig` in src/apprt/gtk/class).
    mark_size: i32,
    /// The radius of a tab's upper corners, Windows 11's for what lies on
    /// a window's top level. Its lower ones, on the bar's edge, are square.
    /// https://learn.microsoft.com/en-us/windows/apps/design/signature-experiences/geometry
    tab_round: i32,
    /// The radius of a button's corners under the pointer, Windows 11's for
    /// a control.
    box_round: i32,
    /// How wide `Colors.line` is.
    line: i32,

    pub fn init(dpi: u32) Metrics {
        return .{
            .height = scale(34, dpi),
            .tab_min = scale(72, dpi),
            .tab_max = scale(220, dpi),
            .plus = scale(34, dpi),
            .close = scale(16, dpi),
            .pad = scale(8, dpi),
            .edge = scale(32, dpi),
            .mark = scale(2, dpi),
            .mark_size = scale(10, dpi),
            .tab_round = scale(8, dpi),
            .box_round = scale(4, dpi),
            .line = @max(1, scale(1, dpi)),
        };
    }

    fn scale(v: i32, dpi: u32) i32 {
        const base: i32 = win32.USER_DEFAULT_SCREEN_DPI;
        return @divTrunc(v * @as(i32, @intCast(dpi)) + @divTrunc(base, 2), base);
    }
};

/// Where `count` tabs go, scrolled by `scroll`, in the `width` of a bar
/// that they and "+" share: all of it but the place it is dragged by
/// (`TitleBar.grip`).
pub const Layout = struct {
    m: Metrics,
    count: usize,
    width: i32,
    /// Each tab's width.
    tab: i32,
    /// How far the tabs can scroll: 0 when they fit.
    max_scroll: i32,
    scroll: i32,

    pub fn init(m: Metrics, count: usize, width: i32, scroll: i32) Layout {
        const room = @max(0, width - m.plus);
        const n: i32 = @intCast(@max(count, 1));
        const tab = std.math.clamp(@divTrunc(room, n), m.tab_min, m.tab_max);
        const max_scroll = @max(0, tab * n - room);
        return .{
            .m = m,
            .count = count,
            .width = width,
            .tab = tab,
            .max_scroll = max_scroll,
            .scroll = std.math.clamp(scroll, 0, max_scroll),
        };
    }

    /// Tab `index`'s rect, which may lie partly or wholly outside the bar
    /// when the tabs scroll.
    pub fn tabRect(self: Layout, index: usize) RECT {
        const left = @as(i32, @intCast(index)) * self.tab - self.scroll;
        return .{ .left = left, .top = 0, .right = left + self.tab, .bottom = self.m.height };
    }

    /// The close glyph's box in tab `index`.
    pub fn closeRect(self: Layout, index: usize) RECT {
        return closeIn(self.m, self.tabRect(index));
    }

    /// The "+" button: after the last tab, or at the right end once the
    /// tabs scroll.
    pub fn plusRect(self: Layout) RECT {
        const after = @as(i32, @intCast(self.count)) * self.tab - self.scroll;
        const left = @min(after, self.width - self.m.plus);
        return .{ .left = left, .top = 0, .right = left + self.m.plus, .bottom = self.m.height };
    }

    /// Where the tabs end: the "+" button's left edge.
    fn tabsEnd(self: Layout) i32 {
        return self.plusRect().left;
    }

    /// What is at `x`, `y` in the bar.
    pub fn hit(self: Layout, x: i32, y: i32) Hit {
        if (y < 0 or y >= self.m.height or x < 0 or x >= self.width) return .none;
        if (contains(self.plusRect(), x, y)) return .plus;
        if (x >= self.tabsEnd()) return .none;
        const index: usize = @intCast(@divTrunc(x + self.scroll, self.tab));
        if (index >= self.count) return .none;
        if (contains(self.closeRect(index), x, y)) return .{ .close = index };
        return .{ .tab = index };
    }

    /// The scroll that shows all of tab `index`, as near as can be to the
    /// one there is.
    pub fn scrollToShow(self: Layout, index: usize) i32 {
        const t = self.tabRect(index);
        const end = self.width - self.m.plus;
        var scroll = self.scroll;
        if (t.left < 0) scroll += t.left;
        if (t.right > end) scroll += t.right - end;
        return std.math.clamp(scroll, 0, self.max_scroll);
    }

    /// Where the left edge of a tab dragged with the pointer at `x`,
    /// grabbed `grab` pixels from its left edge, is drawn: under the
    /// pointer, kept within the part of the bar the tabs show in, from its
    /// left end to the "+" button.
    pub fn dragLeft(self: Layout, grab: i32, x: i32) i32 {
        return @max(0, @min(x - grab, self.tabsEnd() - self.tab));
    }

    /// The index a tab dragged so goes to among the `count` tabs, itself
    /// counted (`dragLeft`): the place it covers the most of, scroll
    /// included. A neighbour makes room once the dragged tab's leading
    /// edge passes the neighbour's centre, the dragged tab's centre then
    /// in the neighbour's place; it can go no further than the first or
    /// last place.
    pub fn dropIndex(self: Layout, grab: i32, x: i32) usize {
        if (self.count == 0) return 0;
        const tab = @max(1, self.tab);
        const left = self.dragLeft(grab, x) + self.scroll;
        const place: i64 = @divFloor(left + @divTrunc(tab, 2), tab);
        return @intCast(std.math.clamp(place, 0, @as(i64, @intCast(self.count - 1))));
    }

    /// The index a tab from another window, dropped with the pointer at
    /// `x`, takes among the `count` tabs here, from 0 to `count`, the
    /// end: before the tab whose left half the pointer is over, after the
    /// one whose right half it is over, and at the end from the "+"
    /// button on. By the pointer alone: where the tab was grabbed is a
    /// distance in its own bar, whose tabs may be wider or narrower than
    /// these, so that it would put the tab to one side of the pointer,
    /// and out of reach of an end of this bar.
    pub fn insertIndex(self: Layout, x: i32) usize {
        if (x >= self.tabsEnd()) return self.count;
        const tab = @max(1, self.tab);
        const at: i64 = @as(i64, x) + self.scroll;
        const place = @divFloor(at + @divTrunc(tab, 2), tab);
        return @intCast(std.math.clamp(place, 0, @as(i64, @intCast(self.count))));
    }

    /// The mark for a tab from another window held over the bar, to go
    /// in at `index` (`insertIndex`): a line the bar's height, centred on
    /// the left edge of the tab now there, or on the end of the last, and
    /// kept whole within the part of the bar the tabs show in.
    pub fn markRect(self: Layout, index: usize) RECT {
        const at = @as(i32, @intCast(@min(index, self.count))) * self.tab - self.scroll;
        const last = @max(0, self.tabsEnd() - self.m.mark);
        const left = std.math.clamp(at - @divTrunc(self.m.mark, 2), 0, last);
        return .{ .left = left, .top = 0, .right = left + self.m.mark, .bottom = self.m.height };
    }

    /// How far, at each tick of a drag's timer, the tabs scroll with the
    /// dragged tab's pointer at `x`, `y`: toward the end of the tabs it is
    /// held within `Metrics.edge` of, or past, the faster the nearer, up to
    /// a quarter of that edge a tick; 0 when the tabs all fit, when there
    /// is no more to scroll that way, and with the pointer more than the
    /// bar's height above or below it, as when it takes a tab out of it.
    pub fn autoScrollStep(self: Layout, x: i32, y: i32) i32 {
        if (self.max_scroll == 0) return 0;
        if (y < -self.m.height or y >= 2 * self.m.height) return 0;
        const edge = self.m.edge;
        if (x < edge) return if (self.scroll > 0) -scrollSpeed(edge - x, edge) else 0;
        const end = self.tabsEnd();
        if (x >= end - edge) return if (self.scroll < self.max_scroll) scrollSpeed(x - (end - edge) + 1, edge) else 0;
        return 0;
    }

    fn scrollSpeed(depth: i32, edge: i32) i32 {
        return @max(1, @divTrunc(@min(depth, edge), 4));
    }
};

/// The close glyph's box in a tab at `r`: `m.close` square, inset `m.pad`
/// from its right edge, centred down the bar.
fn closeIn(m: Metrics, r: RECT) RECT {
    const top = @divTrunc(m.height - m.close, 2);
    return .{
        .left = r.right - m.pad - m.close,
        .top = top,
        .right = r.right - m.pad,
        .bottom = top + m.close,
    };
}

/// Where a row that begins with a colour mark has it, and where what
/// follows it begins.
pub const MarkPlace = struct {
    mark: RECT,
    text_left: i32,
};

/// A colour mark `size` wide and high from `left` in `row`, half way
/// down it, and `gap` between it and what follows. The bar's tabs and
/// the overview's cards (`TabOverview`) both place theirs with it.
pub fn markBefore(row: RECT, left: i32, size: i32, gap: i32) MarkPlace {
    const top = row.top + @divTrunc(row.bottom - row.top - size, 2);
    return .{
        .mark = .{ .left = left, .top = top, .right = left + size, .bottom = top + size },
        .text_left = left + size + gap,
    };
}

/// Where a tab at `r` has its colour mark, if it has a colour, at its
/// padding, and its title after it.
fn markPlace(m: Metrics, r: RECT) MarkPlace {
    return markBefore(r, r.left + m.pad, m.mark_size, @divTrunc(m.pad, 2));
}

/// Where a tab at `r` draws its colour mark, if it has a colour: a
/// square at its padding, half way down it.
pub fn markIn(m: Metrics, r: RECT) RECT {
    return markPlace(m, r).mark;
}

/// Where a tab at `r` draws its title: from its padding, or with a
/// colour (`colored`) from half a padding after its mark, to its close
/// glyph, all of its height. Its title field goes there
/// (`TabTitleEditor`). The close glyph is where it is either way.
fn labelIn(m: Metrics, r: RECT, colored: bool) RECT {
    return .{
        .left = if (colored) markPlace(m, r).text_left else r.left + m.pad,
        .top = r.top,
        .right = closeIn(m, r).left - @divTrunc(m.pad, 2),
        .bottom = r.bottom,
    };
}

pub const Hit = union(enum) {
    none,
    tab: usize,
    close: usize,
    plus,
};

fn contains(r: RECT, x: i32, y: i32) bool {
    return x >= r.left and x < r.right and y >= r.top and y < r.bottom;
}

test "win32: a tab's colour mark takes room from its title only" {
    for ([_]u32{ 96, 120, 144, 168, 192, 240, 288, 480 }) |dpi| {
        const m: Metrics = .init(dpi);
        // The narrowest tab and the widest, and one away from the origin.
        for ([_]RECT{
            .{ .left = 0, .top = 0, .right = m.tab_min, .bottom = m.height },
            .{ .left = 0, .top = 0, .right = m.tab_max, .bottom = m.height },
            .{ .left = -37, .top = 0, .right = -37 + m.tab_max, .bottom = m.height },
        }) |r| {
            const plain = labelIn(m, r, false);
            const colored = labelIn(m, r, true);
            const mark = markIn(m, r);
            // The title ends where it did, and starts after the mark.
            try std.testing.expectEqual(plain.right, colored.right);
            try std.testing.expectEqual(plain.top, colored.top);
            try std.testing.expectEqual(plain.bottom, colored.bottom);
            try std.testing.expect(colored.left > mark.right);
            try std.testing.expect(colored.left < colored.right);
            // The mark is a square where the title began, inside the
            // tab, as far from its top as from its bottom to a pixel.
            try std.testing.expectEqual(plain.left, mark.left);
            try std.testing.expectEqual(m.mark_size, mark.right - mark.left);
            try std.testing.expectEqual(m.mark_size, mark.bottom - mark.top);
            try std.testing.expect(mark.top > r.top and mark.bottom < r.bottom);
            try std.testing.expect(@abs((mark.top - r.top) - (r.bottom - mark.bottom)) <= 1);
            try std.testing.expect(m.mark_size <= mark_max);
        }
    }
}

test "win32: the tab bar's tabs share its width, then scroll" {
    const testing = std.testing;
    const m = Metrics.init(96);
    try testing.expectEqual(34, m.height);
    try testing.expectEqual(51, Metrics.init(144).height);

    // Few tabs: each as wide as it may be, the "+" button after them.
    const few = Layout.init(m, 2, 1000, 0);
    try testing.expectEqual(220, few.tab);
    try testing.expectEqual(0, few.max_scroll);
    try testing.expectEqual(RECT{ .left = 220, .top = 0, .right = 440, .bottom = 34 }, few.tabRect(1));
    try testing.expectEqual(RECT{ .left = 440, .top = 0, .right = 474, .bottom = 34 }, few.plusRect());

    // More: they share the room left of the "+" button.
    const many = Layout.init(m, 6, 1000, 0);
    try testing.expectEqual(161, many.tab);
    try testing.expectEqual(0, many.max_scroll);

    // Too many for the least width: they scroll, the "+" button at the
    // right end, and a scroll past either end stops there.
    const over = Layout.init(m, 20, 1000, 5000);
    try testing.expectEqual(72, over.tab);
    try testing.expectEqual(20 * 72 - (1000 - 34), over.max_scroll);
    try testing.expectEqual(over.max_scroll, over.scroll);
    try testing.expectEqual(RECT{ .left = 966, .top = 0, .right = 1000, .bottom = 34 }, over.plusRect());
    try testing.expectEqual(0, Layout.init(m, 20, 1000, -10).scroll);

    // No room at all, and no tabs: nothing divides by zero.
    _ = Layout.init(m, 3, 0, 0).tabRect(2);
    _ = Layout.init(m, 0, 500, 0).plusRect();
}

test "win32: a point in the tab bar hits a tab, its close glyph or the + button" {
    const testing = std.testing;
    const m = Metrics.init(96);
    const l = Layout.init(m, 3, 1000, 0);

    try testing.expectEqual(Hit{ .tab = 0 }, l.hit(10, 10));
    try testing.expectEqual(Hit{ .tab = 2 }, l.hit(2 * 220 + 5, 20));
    // The close glyph: 16 px, 8 px in from the tab's right edge, centred.
    try testing.expectEqual(Hit{ .close = 1 }, l.hit(2 * 220 - 8 - 8, 17));
    try testing.expectEqual(Hit{ .tab = 1 }, l.hit(2 * 220 - 8 - 8, 2));
    try testing.expectEqual(Hit.plus, l.hit(3 * 220 + 10, 10));
    // Past the "+" button, below the bar, left of it: nothing.
    try testing.expectEqual(Hit.none, l.hit(900, 10));
    try testing.expectEqual(Hit.none, l.hit(10, 34));
    try testing.expectEqual(Hit.none, l.hit(-1, 10));

    // Scrolled: the scroll counts, and a tab under the "+" button is not hit.
    const s = Layout.init(m, 20, 1000, 100);
    try testing.expectEqual(Hit{ .tab = 1 }, s.hit(0, 10));
    try testing.expectEqual(Hit.plus, s.hit(980, 10));
}

test "win32: the tab bar's font is the system's message font" {
    // Whatever font the user set for the UI, scaled from the system DPI
    // to the bar's, as MulDiv rounds.
    const testing = std.testing;
    try testing.expectEqual(-24, scaleDpi(-12, 192, 96));
    try testing.expectEqual(-18, scaleDpi(-12, 144, 96));
    try testing.expectEqual(14, scaleDpi(9, 144, 96));
    try testing.expectEqual(-14, scaleDpi(-9, 144, 96));
    // A program can set a font of any height for the session.
    const min = std.math.minInt(i32);
    const max = std.math.maxInt(i32);
    try testing.expectEqual(min, scaleDpi(min, 96, 96));
    try testing.expectEqual(min, scaleDpi(min, 144, 96));
    try testing.expectEqual(max, scaleDpi(max, 144, 96));

    var ncm = std.mem.zeroes(win32.NONCLIENTMETRICSW);
    ncm.cbSize = @sizeOf(win32.NONCLIENTMETRICSW);
    try testing.expect(win32.SystemParametersInfoW(win32.SPI_GETNONCLIENTMETRICS, ncm.cbSize, &ncm, 0).toBool());
    const dpi = 2 * systemDpi();
    const font = messageFont(dpi) orelse return error.TestUnexpectedResult;
    defer _ = win32.DeleteObject(font);
    var made: win32.LOGFONTW = undefined;
    try testing.expectEqual(@sizeOf(win32.LOGFONTW), win32.GetObjectW(font, @sizeOf(win32.LOGFONTW), &made));
    try testing.expectEqualSlices(u16, &ncm.lfMessageFont.lfFaceName, &made.lfFaceName);
    try testing.expectEqual(2 * ncm.lfMessageFont.lfHeight, made.lfHeight);
}

test "win32: window-title-font-family names the tab titles' face" {
    // The message font's size and weight with the family's face, which GDI
    // finds without regard to case; none for a family not installed, a
    // name longer than LOGFONT's 31 characters, or one not UTF-8, so that
    // the bar keeps the message font (`titleFont`). Consolas ships with
    // Windows.
    const testing = std.testing;
    const dpi = 2 * systemDpi();
    const message = messageLogFont(dpi) orelse fallbackLogFont(dpi);
    const W = std.unicode.utf8ToUtf16LeStringLiteral;

    const lf = titleLogFont(dpi, "Consolas") orelse return error.TestUnexpectedResult;
    try testing.expectEqualSlices(u16, W("Consolas"), std.mem.sliceTo(&lf.lfFaceName, 0));
    try testing.expectEqual(message.lfHeight, lf.lfHeight);
    try testing.expectEqual(message.lfWeight, lf.lfWeight);
    try testing.expect(titleLogFont(dpi, "consolas") != null);

    try testing.expect(titleLogFont(dpi, "No Such Family Anywhere") == null);
    // A vertical face, though installed: Yu Gothic ships with Windows 11,
    // and GDI lists "@Yu Gothic" beside it.
    try testing.expect(titleLogFont(dpi, "Yu Gothic") != null);
    try testing.expect(titleLogFont(dpi, "@Yu Gothic") == null);
    try testing.expect(titleLogFont(dpi, "") == null);
    try testing.expect(titleLogFont(dpi, "Consolas\xff") == null);
    // Ending partway through a character, of three bytes and of four.
    try testing.expect(titleLogFont(dpi, "Consolas\xe2\x80") == null);
    try testing.expect(titleLogFont(dpi, "Consolas\xf0\x9f") == null);
    // 31 characters fit with the NUL, 32 do not; neither is installed, so
    // the length is seen through `setFaceName`.
    const a31: [31]u8 = @splat('a');
    const a32: [32]u8 = @splat('a');
    var face = std.mem.zeroes(win32.LOGFONTW);
    try testing.expect(setFaceName(&face, &a31));
    try testing.expectEqual(0, face.lfFaceName[31]);
    try testing.expect(!setFaceName(&face, &a32));
    // A shorter name after a longer one leaves none of it behind.
    try testing.expect(setFaceName(&face, "Consolas"));
    try testing.expectEqualSlices(u16, W("Consolas"), std.mem.sliceTo(&face.lfFaceName, 0));
    try testing.expectEqual(0, face.lfFaceName[9]);

    // From a message font of Japanese's character set, GDI still makes
    // the family, not a Japanese face (MS PGothic, without the reset).
    // GetObjectW gives back what was asked for; GetTextFaceW what GDI
    // made.
    var japanese = message;
    japanese.lfCharSet = win32.SHIFTJIS_CHARSET;
    const jlf = titleLogFontFrom(japanese, "Consolas") orelse return error.TestUnexpectedResult;
    const jfont = win32.CreateFontIndirectW(&jlf) orelse return error.TestUnexpectedResult;
    defer _ = win32.DeleteObject(jfont);
    const screen = win32.GetDC(null) orelse return error.TestUnexpectedResult;
    defer _ = win32.ReleaseDC(null, screen);
    const old_font = win32.SelectObject(screen, jfont);
    defer if (old_font) |f| {
        _ = win32.SelectObject(screen, f);
    };
    var realized: [32]u16 = undefined;
    const n = win32.GetTextFaceW(screen, realized.len, &realized);
    try testing.expect(n > 0);
    try testing.expectEqualSlices(u16, W("Consolas"), std.mem.sliceTo(realized[0..@intCast(n)], 0));

    const font = titleFont(dpi, "Consolas") orelse return error.TestUnexpectedResult;
    defer _ = win32.DeleteObject(font);
    var made: win32.LOGFONTW = undefined;
    try testing.expectEqual(@sizeOf(win32.LOGFONTW), win32.GetObjectW(font, @sizeOf(win32.LOGFONTW), &made));
    try testing.expectEqualSlices(u16, W("Consolas"), std.mem.sliceTo(&made.lfFaceName, 0));
    const none = titleFont(dpi, "No Such Family Anywhere") orelse return error.TestUnexpectedResult;
    defer _ = win32.DeleteObject(none);
    try testing.expectEqual(@sizeOf(win32.LOGFONTW), win32.GetObjectW(none, @sizeOf(win32.LOGFONTW), &made));
    try testing.expectEqualSlices(u16, &message.lfFaceName, &made.lfFaceName);
}

test "win32: a press on a tab drags it only past the system's threshold" {
    const testing = std.testing;
    const press: win32.POINT = .{ .x = 100, .y = 10 };
    const four: win32.POINT = .{ .x = 4, .y = 4 };
    // As far as the threshold on either side, across or down: a click.
    try testing.expect(!pastDragThreshold(press, .{ .x = 104, .y = 10 }, four));
    try testing.expect(!pastDragThreshold(press, .{ .x = 96, .y = 14 }, four));
    try testing.expect(!pastDragThreshold(press, .{ .x = 100, .y = 6 }, four));
    // One pixel more, either way: a drag.
    try testing.expect(pastDragThreshold(press, .{ .x = 105, .y = 10 }, four));
    try testing.expect(pastDragThreshold(press, .{ .x = 95, .y = 10 }, four));
    try testing.expect(pastDragThreshold(press, .{ .x = 100, .y = 15 }, four));
    try testing.expect(pastDragThreshold(press, .{ .x = 100, .y = 5 }, four));
    // A negative metric counts as its size.
    try testing.expect(!pastDragThreshold(press, .{ .x = 104, .y = 10 }, .{ .x = -4, .y = -4 }));
    try testing.expect(pastDragThreshold(press, .{ .x = 105, .y = 10 }, .{ .x = -4, .y = -4 }));

    // Windows gives one at any DPI.
    for ([_]u32{ 96, 144, 192 }) |dpi| {
        const t = dragThreshold(dpi);
        try testing.expect(t.x > 0 and t.y > 0);
    }
}

test "win32: a dragged tab goes to the place it covers the most of" {
    const testing = std.testing;
    const m = Metrics.init(96);

    // Three tabs 220 wide at 0, 220 and 440, grabbed 20 px in: the first
    // stays first until it has moved half a tab, then makes the second
    // room; it goes no further than the last place, nor before the first,
    // and is drawn no further than the "+" or the bar's left end.
    const l = Layout.init(m, 3, 1000, 0);
    try testing.expectEqual(0, l.dropIndex(20, 20));
    try testing.expectEqual(0, l.dropIndex(20, 20 + 109));
    try testing.expectEqual(1, l.dropIndex(20, 20 + 110));
    try testing.expectEqual(1, l.dropIndex(20, 20 + 329));
    try testing.expectEqual(2, l.dropIndex(20, 20 + 330));
    try testing.expectEqual(2, l.dropIndex(20, 5000));
    try testing.expectEqual(0, l.dropIndex(20, -5000));
    try testing.expectEqual(440, l.dragLeft(20, 5000));
    try testing.expectEqual(0, l.dragLeft(20, -5000));
    try testing.expectEqual(123, l.dragLeft(20, 143));
    // The last, dragged left, likewise.
    try testing.expectEqual(2, l.dropIndex(20, 460 - 110));
    try testing.expectEqual(1, l.dropIndex(20, 460 - 111));

    // Scrolled tabs: the scroll counts, and at either end of it the
    // dragged tab reaches the first or the last place.
    const s = Layout.init(m, 20, 1000, 100);
    try testing.expectEqual(1, s.dropIndex(10, 10));
    try testing.expectEqual(966 - 72, s.dragLeft(10, 5000));
    try testing.expectEqual(14, s.dropIndex(10, 5000));
    try testing.expectEqual(19, Layout.init(m, 20, 1000, 10_000).dropIndex(10, 5000));
    try testing.expectEqual(0, Layout.init(m, 20, 1000, 0).dropIndex(10, -5));

    // No room, and no tabs: the first place, nothing divides by zero.
    try testing.expectEqual(0, Layout.init(m, 3, 0, 0).dropIndex(10, 500));
    try testing.expectEqual(0, Layout.init(m, 3, 0, 0).dragLeft(10, 500));
    try testing.expectEqual(0, Layout.init(m, 0, 500, 0).dropIndex(10, 500));
}

test "win32: a tab from another window goes in where the pointer is dropped" {
    // Among tabs it is not one of: any place from the first to after the
    // last, before a tab from over its left half and after it from over
    // its right half, whatever the width of the tabs it came from.
    const testing = std.testing;
    const l: Layout = .init(.init(96), 3, 800, 0);
    try testing.expectEqual(220, l.tab);
    try testing.expectEqual(0, l.insertIndex(0));
    try testing.expectEqual(0, l.insertIndex(109));
    try testing.expectEqual(1, l.insertIndex(110));
    try testing.expectEqual(1, l.insertIndex(220 + 109));
    try testing.expectEqual(2, l.insertIndex(220 + 110));
    try testing.expectEqual(2, l.insertIndex(440 + 109));
    try testing.expectEqual(3, l.insertIndex(440 + 110));
    // No further than the end, nor before the first.
    try testing.expectEqual(3, l.insertIndex(5000));
    try testing.expectEqual(0, l.insertIndex(-3000));
    // Narrow tabs, as in a window with many: the end is reached from
    // the "+" button on, and the first place at the left edge.
    const narrow: Layout = .init(.init(96), 10, 800, 0);
    try testing.expectEqual(76, narrow.tab);
    try testing.expectEqual(10, narrow.insertIndex(799));
    try testing.expectEqual(10, narrow.insertIndex(760));
    try testing.expectEqual(0, narrow.insertIndex(37));
    try testing.expectEqual(1, narrow.insertIndex(38));
    // Tabs that fill the bar: the last one's left half is still before
    // it, and the "+" after it.
    const full: Layout = .init(.init(96), 12, 800, 0);
    try testing.expectEqual(72, full.tab);
    try testing.expectEqual(766, full.plusRect().left);
    try testing.expectEqual(11, full.insertIndex(765));
    try testing.expectEqual(12, full.insertIndex(766));
    // Scrolled tabs count from where they are.
    const scrolled: Layout = .init(.init(96), 12, 800, 90);
    try testing.expectEqual(72, scrolled.tab);
    try testing.expectEqual(90, scrolled.scroll);
    try testing.expectEqual(1, scrolled.insertIndex(0));
    try testing.expectEqual(2, scrolled.insertIndex(30));
    try testing.expectEqual(12, scrolled.insertIndex(5000));
    // No tab yet, as in a bar with nothing to measure: the first place.
    const none: Layout = .init(.init(96), 0, 800, 0);
    try testing.expectEqual(0, none.insertIndex(400));

    // The mark for a place: 2 px at 96 DPI, centred on that tab's left
    // edge, and whole inside the tabs' part of the bar at either end.
    try testing.expectEqual(RECT{ .left = 0, .top = 0, .right = 2, .bottom = 34 }, l.markRect(0));
    try testing.expectEqual(RECT{ .left = 219, .top = 0, .right = 221, .bottom = 34 }, l.markRect(1));
    try testing.expectEqual(RECT{ .left = 658, .top = 0, .right = 660, .bottom = 34 }, l.markRect(3));
    try testing.expectEqual(l.markRect(3), l.markRect(9));
    // Scrolled: where that tab is now; and at the end, short of the "+".
    try testing.expectEqual(RECT{ .left = 53, .top = 0, .right = 55, .bottom = 34 }, scrolled.markRect(2));
    try testing.expectEqual(RECT{ .left = 764, .top = 0, .right = 766, .bottom = 34 }, scrolled.markRect(12));
    try testing.expectEqual(3, Metrics.init(144).mark);
}

test "win32: a dragged tab held near an end of the bar scrolls the tabs" {
    const testing = std.testing;
    const m = Metrics.init(96);
    try testing.expectEqual(32, m.edge);

    // Twenty tabs in 1000 px, scrolled 100 of 474: the tabs end at the
    // "+", 966. Within 32 px of either end, or past it, they scroll that
    // way, by 1 px a tick at the edge's inner side up to 8 at the end.
    const s = Layout.init(m, 20, 1000, 100);
    try testing.expectEqual(0, s.autoScrollStep(500, 10));
    try testing.expectEqual(-8, s.autoScrollStep(0, 10));
    try testing.expectEqual(-1, s.autoScrollStep(31, 10));
    try testing.expectEqual(0, s.autoScrollStep(32, 10));
    try testing.expectEqual(-8, s.autoScrollStep(-300, 10));
    try testing.expectEqual(0, s.autoScrollStep(933, 10));
    try testing.expectEqual(1, s.autoScrollStep(934, 10));
    try testing.expectEqual(8, s.autoScrollStep(965, 10));
    try testing.expectEqual(8, s.autoScrollStep(2000, 10));
    // Not with the pointer more than the bar's height above or below it.
    try testing.expectEqual(-8, s.autoScrollStep(0, -34));
    try testing.expectEqual(0, s.autoScrollStep(0, -35));
    try testing.expectEqual(-8, s.autoScrollStep(0, 67));
    try testing.expectEqual(0, s.autoScrollStep(0, 68));

    // At the first and the last scroll, only the other way.
    const first = Layout.init(m, 20, 1000, 0);
    try testing.expectEqual(0, first.autoScrollStep(0, 10));
    try testing.expectEqual(8, first.autoScrollStep(965, 10));
    const last = Layout.init(m, 20, 1000, 10_000);
    try testing.expectEqual(0, last.autoScrollStep(965, 10));
    try testing.expectEqual(-8, last.autoScrollStep(0, 10));

    // Tabs that all fit never scroll; nor does a bar with no room, but
    // back to its start.
    const fit = Layout.init(m, 3, 1000, 0);
    try testing.expectEqual(0, fit.autoScrollStep(0, 10));
    try testing.expectEqual(0, fit.autoScrollStep(999, 10));
    try testing.expectEqual(0, Layout.init(m, 3, 0, 0).autoScrollStep(0, 10));
    try testing.expectEqual(-8, Layout.init(m, 3, 0, 500).autoScrollStep(0, 10));
}

test "win32: the tab bar scrolls to show a tab" {
    const testing = std.testing;
    const m = Metrics.init(96);
    const l = Layout.init(m, 20, 1000, 0);
    // Already shown: unchanged.
    try testing.expectEqual(0, l.scrollToShow(3));
    // Past the right: its right edge at the "+" button's left.
    try testing.expectEqual(15 * 72 - 966, l.scrollToShow(14));
    // Before the left, scrolled to the end: its left edge at 0.
    const end = Layout.init(m, 20, 1000, 10_000);
    try testing.expectEqual(2 * 72, end.scrollToShow(2));
}

test "win32: a tab bar's release frees its font and its title field's brush" {
    // Released, the bar holds neither: freed, not left for a later paint.
    // GDI keeps freed solid brushes in a cache that its object count
    // still counts, so what is held is checked, not that count.
    var bar: Bar = .{};
    _ = bar.editor.brushOf(0x00332211) orelse return error.TestUnexpectedResult;
    _ = bar.fontFor(96, null) orelse return error.TestUnexpectedResult;
    bar.release(std.testing.allocator);
    try std.testing.expect(bar.editor.brush == null);
    try std.testing.expect(bar.font == null);
    // Twice is nothing.
    bar.release(std.testing.allocator);
}

test "win32: the tab bar takes the frame's colours under window-theme = ghostty" {
    var window: Window = undefined;
    window.dark_frame = true;
    window.frame_colors = null;
    window.caption_active = true;
    try std.testing.expectEqual(win32.rgb(0x1f, 0x1f, 0x1f), Colors.of(&window).bar);

    window.frame_colors = .{ .background = .{ .r = 0x10, .g = 0x20, .b = 0x30 }, .foreground = .{ .r = 0xF0, .g = 0xE0, .b = 0xD0 } };
    const c = Colors.of(&window);
    try std.testing.expectEqual(win32.rgb(0x10, 0x20, 0x30), c.bar);
    try std.testing.expectEqual(win32.rgb(0xF0, 0xE0, 0xD0), c.text);
    try std.testing.expect(c.shown != c.bar and c.hover != c.bar and c.shown != c.hover);

    // Inactive: the darker bar of an unfocused frame.
    window.caption_active = false;
    const u = window.frame_colors.?.unfocused().background;
    try std.testing.expectEqual(win32.rgb(u.r, u.g, u.b), Colors.of(&window).bar);
    try std.testing.expect(Colors.of(&window).bar != c.bar);
}

/// For tests: whether the pixel at `at` may differ between the bar drawn
/// with GDI and on its layer: text's, a mark's, or a round corner's. The
/// "+" button is over the tabs.
pub fn testSmooth(l: Layout, tabs: []const *Window.Tab, at: win32.POINT) bool {
    const plus = l.plusRect();
    if (contains(plus, at.x, at.y)) return !cornerless(plus, l.m.box_round, l.m.box_round, at) or inMiddle(plus, l.m.close, at);
    for (tabs, 0..) |t, index| {
        const r = l.tabRect(index);
        if (!contains(r, at.x, at.y)) continue;
        // Its upper corners, its text, its glyph's button and its mark.
        if (!cornerless(r, l.m.tab_round, 0, at)) return true;
        const close = closeIn(l.m, r);
        if (contains(close, at.x, at.y)) {
            const glyph = @divTrunc(3 * l.m.close, 4);
            return !cornerless(close, l.m.box_round, l.m.box_round, at) or inMiddle(close, glyph, at);
        }
        if (contains(labelIn(l.m, r, t.color != null), at.x, at.y)) return true;
        if (t.color != null) {
            const mark = markIn(l.m, r);
            if (contains(mark, at.x, at.y)) return true;
        }
    }
    return false;
}

/// For tests: whether `at` is in none of `r`'s corners, squares of
/// `upper` and `lower` pixels.
fn cornerless(r: RECT, upper: i32, lower: i32, at: win32.POINT) bool {
    const x = @min(at.x - r.left, r.right - 1 - at.x);
    return !(x < upper and at.y - r.top < upper) and !(x < lower and r.bottom - 1 - at.y < lower);
}

/// For tests: whether `at` is in the square of `size` in `r`'s middle.
fn inMiddle(r: RECT, size: i32, at: win32.POINT) bool {
    const dx = 2 * at.x - r.left - r.right;
    const dy = 2 * at.y - r.top - r.bottom;
    return @abs(dx) <= size and @abs(dy) <= size;
}
