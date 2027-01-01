const std = @import("std");
const builtin = @import("builtin");

const apprt = @import("../../apprt.zig");
const configpkg = @import("../../config.zig");
const global = @import("../../global.zig");
const input = @import("../../input.zig");
const renderer = @import("../../renderer.zig");
const terminal = @import("../../terminal/main.zig");
const CoreSurface = @import("../../Surface.zig");

const win32 = @import("win32.zig");
const L = win32.L;
const surface_class_name = @import("App.zig").surface_class_name;
const WM_GHOSTTY_DESTROY = @import("App.zig").WM_GHOSTTY_DESTROY;
const WM_GHOSTTY_DROP = @import("App.zig").WM_GHOSTTY_DROP;
const WM_GHOSTTY_LINK_REFUSED = @import("App.zig").WM_GHOSTTY_LINK_REFUSED;
const WM_GHOSTTY_RENDER_LEFT = @import("App.zig").WM_GHOSTTY_RENDER_LEFT;
const App = @import("App.zig").App;
const postTeardown = @import("App.zig").postTeardown;
const Window = @import("Window.zig");
const taskbar = @import("taskbar.zig");
const DesktopNotifications = @import("desktop_notifications.zig");
const SearchBar = @import("SearchBar.zig");
const LinkPreview = @import("LinkPreview.zig");
const DragHandle = @import("DragHandle.zig");
const Overlays = @import("Overlays.zig");
const ResizeOverlay = @import("ResizeOverlay.zig");
const AppNotice = @import("AppNotice.zig");
const BellBorder = @import("BellBorder.zig");
const ProgressBar = @import("ProgressBar.zig");
const BellBadge = @import("BellBadge.zig");
const Boost = @import("Boost.zig");
const ConsoleWindow = @import("ConsoleWindow.zig");
const Dividers = @import("Dividers.zig");
const ContextMenu = @import("ContextMenu.zig");
const input_pane = @import("input_pane.zig");
const ScrollBar = @import("ScrollBar.zig");
const FloatingBar = @import("FloatingBar.zig");
const RenderWindow = @import("RenderWindow.zig");
const Inspector = @import("Inspector.zig");
const Transparency = @import("Transparency.zig");
const IpcClient = @import("IpcClient.zig");
const Overrides = @import("Overrides.zig");
const currentMods = @import("key.zig").currentMods;
const isAltGrFakeCtrl = @import("key.zig").isAltGrFakeCtrl;
const enhanced_key = @import("key.zig").enhanced_key;
const fake_message = @import("key.zig").fake_message;
const isFakeMessage = @import("key.zig").isFakeMessage;
const keyAction = @import("key.zig").keyAction;
const scanCode = @import("key.zig").scanCode;
const keyFromScan = @import("key.zig").keyFromScan;
const numpadKey = @import("key.zig").numpadKey;
const isWindowMenuKey = @import("key.zig").isWindowMenuKey;
const isAltNumpad = @import("key.zig").isAltNumpad;
const unshiftedCodepoint = @import("key.zig").unshiftedCodepoint;
const shiftlessCodepoint = @import("key.zig").shiftlessCodepoint;
const layoutCodepoint = @import("key.zig").layoutCodepoint;
const typedUnits = @import("key.zig").typedUnits;
const TypedUnits = @import("key.zig").TypedUnits;
const chordState = @import("key.zig").chordState;
const keyRecord = @import("key.zig").keyRecord;
const scanCodeSlot = @import("key.zig").scanCodeSlot;
const inputLanguage = @import("key.zig").inputLanguage;
const text_mime = @import("clipboard.zig").text_mime;
const readClipboardText = @import("clipboard.zig").readClipboardText;
const readClipboard = @import("clipboard.zig").readClipboard;
const clipboardWrite = @import("clipboard.zig").writeReps;
const ClipboardReps = @import("clipboard.zig").Reps;
const ClipboardSelection = @import("clipboard.zig").Selection;
const utf8FromWide = @import("clipboard.zig").utf8FromWide;
const clipboardPrompt = @import("clipboard.zig").clipboardPrompt;
const ClipboardDialog = @import("ClipboardDialog.zig");
const confirm = @import("dialog.zig").confirm;
const Question = @import("dialog.zig").Question;
const i18n = @import("../../os/main.zig").i18n;
const drop = @import("drop.zig");
const DropTarget = @import("DropTarget.zig");
const Shell = @import("../../termio/shell_integration.zig").Shell;
const termio = @import("../../termio.zig");
const ptypkg = @import("../../pty.zig");
const notice = @import("dialog.zig").notice;

const assert = std.debug.assert;
const log = std.log.scoped(.win32);

/// The WM_TIMER that removes a progress report no newer one followed
/// (`reportProgress`).
pub const progress_timer_id: win32.UINT_PTR = 1;

/// The WM_TIMER of a finger held still on the terminal (`touchHeld`),
/// beside `progress_timer_id` and the others its WM_TIMER tells apart.
pub const touch_hold_timer_id: win32.UINT_PTR = 5;

/// The WM_TIMER that shows the progress reports held back since the
/// last one shown (`reportProgress`), beside the others.
pub const progress_show_timer_id: win32.UINT_PTR = 6;

/// The least time between two progress reports shown, in milliseconds:
/// the time between two of a program's title changes shown
/// (`Window.title_interval_ms`).
pub const progress_interval_ms = Window.title_interval_ms;

/// How long a finger stays still before it opens the context menu:
/// picked by hand, not read from the system's press and hold setting.
const touch_hold_ms: win32.UINT = 700;

/// How long a progress report shows with no newer one: GTK's 15 seconds.
const progress_timeout_ms: u32 = 15 * std.time.ms_per_s;

pub const Surface = struct {
    app: *App,

    /// The core surface, embedded by value because the core requires
    /// `core()` to return `&self.core_surface` and because
    /// `apprt.Target.cval` round-trips through `rt_surface`.
    ///
    /// Initialized only while `core_state != .none`; see `CoreState`. Use
    /// `liveCore` from message handlers rather than this field directly.
    core_surface: CoreSurface,

    core_state: CoreState,

    /// The window this terminal is in. It outlives the surface: the
    /// frame's child windows are destroyed before its WM_NCDESTROY frees it.
    window: *Window,

    /// The terminal's own window, a child filling the frame's client area.
    /// Written from WM_NCCREATE, which is the first message this window
    /// receives, so it is valid in every other handler.
    hwnd: win32.HWND,

    /// The window the renderer presents to (RenderWindow.zig), filling
    /// `hwnd`'s client area; null if it could not be made, when the
    /// renderer presents to `hwnd` itself (`renderTarget`).
    render_hwnd: ?win32.HWND,

    /// Whether the renderer is to present with alpha there: true only
    /// for a render window made while the frame was transparent, as a
    /// window that has presented opaque cannot show alpha after
    /// (RenderWindow.zig). Written with `render_hwnd` on this thread,
    /// read with it on the render thread (`renderTarget`), both under
    /// `render_lock`.
    render_alpha: bool,
    render_lock: std.Io.Mutex = .init,

    /// The window the renderer last took to present to (`takeRenderTarget`),
    /// under `render_lock`: one replaced before the renderer took it never
    /// had a chain, and is destroyed by `setRenderTarget` itself, since no
    /// renderer will hand it back (`renderLeft`).
    render_taken: ?win32.HWND = null,

    /// Counts the changes of `setRenderTarget`, written under
    /// `render_lock`. The renderer compares it with the count it last
    /// took at the start of every frame, so it follows a change even when
    /// no config reaches it (`renderer.D3D11.drawFrameStart`).
    render_changes: std.atomic.Value(u32) = .init(0),

    /// The current window title, owned by this struct. `getTitle` reads it
    /// back to answer CSI 21 t; a native runtime has to store it itself.
    title: ?[:0]u8,

    /// The title the user gave the terminal in its title prompt
    /// (`TitleDialog`), shown in place of `title` wherever the terminal's
    /// title shows (`effectiveTitle`), as GTK's `title_override`; null for
    /// none. Owned by this struct. A title the program sets meanwhile
    /// changes `title` only, and shows once this is cleared.
    title_override: ?[:0]u8,

    /// The working directory the terminal's shell last reported (`.pwd`,
    /// from OSC 7 or 9;9), or null when it reported none. Owned by this
    /// struct. Kept here because the core's own copy is read under the
    /// renderer's lock (`CoreSurface.pwd`), which this thread may already
    /// hold where the windows are described to be saved.
    pwd: ?[]u8,

    /// Whether the terminal was started with a command of its own, from
    /// `-e` or `--command` (`Overrides`) or as the first terminal under
    /// `initial-command`, or shows a console handed off, in place of the
    /// configured shell. Its tab is then not one `window-save-state` can
    /// bring back (`Session`).
    ran_command: bool,

    /// The client size the core asked for through `.initial_size`, in
    /// 96-DPI units, or null when `window-width`/`window-height` are unset.
    /// `Window.show` applies it.
    initial_size: ?apprt.action.InitialSize,

    /// The least client size the core asked for this terminal's window
    /// through `.size_limit`, once, from CoreSurface.init: ten cells by
    /// four of the font it started with (`min_window_width_cells` in
    /// src/Surface.zig), in pixels at that font's DPI; null before then.
    /// `Window.leastClient` scales it to the window's DPI.
    min_size: ?MinSize,

    /// A close of this terminal alone has been requested and
    /// WM_GHOSTTY_DESTROY posted (or its confirmation is on screen): a
    /// close_surface binding, its shell exiting, or a WM_CLOSE sent to its
    /// own window. Stops a second one from prompting or posting twice.
    /// Cleared when the user declines the confirmation, the post fails, or
    /// it cannot leave its window (`destroy`). Closing the whole window
    /// does not use it (`Window.closing`).
    closing: bool,

    /// The confirmation of that close is on screen, and the user has
    /// not answered: `closing` is set, and the terminal is still one
    /// the user has (`Session.snapshot`).
    asking: bool = false,

    /// Whether the window's layout shows this terminal, as it was last
    /// told (`occlusionChanged`): not in a hidden tab, behind a zoom, in a
    /// minimized or hidden frame, or parked. One of the two things it
    /// takes to be seen (`reportOcclusion`).
    shown: bool = true,

    /// Closed, and kept for `undo` to bring back (`Undo`): hidden, in no
    /// tab's tree, its core running. `closing` stays set meanwhile, so
    /// that nothing closes it twice or jumps to it. Cleared when it is
    /// put back, and when its time runs out, as its teardown is posted.
    parked: bool,

    /// WM_GHOSTTY_DESTROY arrived while teardown was not allowed
    /// (`App.canTearDown` was false: `App.canReenterCore` was, another
    /// surface's teardown was running, `App.teardown_depth`, or a
    /// terminal's modal loop was open, `App.terminal_loops`). It is
    /// re-posted by `App.repostDeferredDestroys`.
    destroy_deferred: bool,

    /// Who put the text that is in the core's preedit slot: a dead key
    /// (`keyEvent`) or an IME composition. The core has one slot, keeps no
    /// owner and never clears it itself (`Surface.preeditCallback`), so each
    /// source must only clear what it set. Written by `setPreedit` alone.
    preedit: Ime.Preedit,

    ime: Ime,

    /// A high surrogate that ended the last character text, kept for the
    /// low surrogate the next one starts with. SendInput with
    /// KEYEVENTF_UNICODE sends a character outside the BMP as one
    /// VK_PACKET keystroke per UTF-16 unit, and TranslateMessage posts one
    /// WM_CHAR for each, so the halves arrive with separate keystrokes.
    /// See `Text.finish`.
    high_surrogate: ?u16,

    /// Keys whose last press was AltGr's, by `Ime.scanSlot`. See
    /// `altGrKey`.
    alt_gr: std.bit_set.Static(512),

    /// See `ShiftKeys`.
    shift: ShiftKeys,

    /// See `KeyRecords`.
    key_records: KeyRecords,

    /// Keyboard focus, from WM_SETFOCUS / WM_KILLFOCUS. See `mouseMods`.
    focused: bool,

    /// Mouse state, and what the core is still owed. See `Mouse`.
    mouse: Mouse,

    /// The progress the terminal's program last reported (OSC 9;4), shown
    /// on its window's taskbar button while it has the window's focus
    /// (`reportProgress`, `Window.showProgress`).
    progress: taskbar.Progress,

    /// When `progress` lapses with no newer report, in GetTickCount64's
    /// milliseconds (`progressTimer`).
    progress_expires: u64,

    /// What of `progress` is shown, and when (`reportProgress`).
    progress_shown: ProgressShown,

    /// The terminal's toasts (`notify`).
    notifications: DesktopNotifications,

    /// The context menu's "Notify on Next Command Finish" is checked: the
    /// next command to finish notifies whatever `notify-on-command-finish`
    /// says, if it took longer than `notify-on-command-finish-after`, and
    /// clears it either way (`commandFinished`).
    notify_next_command: bool,

    /// Its bell rang while it did not have the focus, and it has not had
    /// it since, nor been typed in or clicked (`ringBell`): its tab's
    /// label and its window's caption show "🔔 " while it is its tab's
    /// focused terminal, and the border shows around it, as `bell-features`
    /// asks (`showBell`).
    bell_ringing: bool,

    /// The terminal's search bar (`SearchBar`), a window of the frame's
    /// over this one's top-right corner once `start_search` opened it.
    search_bar: SearchBar.Bar,

    /// The terminal's overlays (`Overlays`), windows of the frame's just
    /// above this one that show something about it and take no input but
    /// on the child-exited banner's button: its link preview, made, hidden,
    /// with this one, and its key-state indicator, read-only badge and
    /// child-exited banner, made the first time they have something to
    /// show.
    overlays: Overlays,

    /// The terminal's scroll bar (`ScrollBar`), this window's own, with
    /// `scrollbar = system`.
    scroll_bar: ScrollBar.State,

    /// The shell the terminal starts (`drop.shellOf`); null for one
    /// Ghostty does not know. What a drop of files pastes is quoted for it
    /// (`dropFiles`).
    shell: ?Shell,

    /// The processes behind the terminal's output, once its program has
    /// started, which its window names to Windows (`Boost`).
    processes: ?ptypkg.Processes,

    /// The console's window, where Windows handed the console off: what
    /// its program does to that one, the terminal's window follows.
    console_window: ?*ConsoleWindow = null,

    /// The window's OLE drop target (`DropTarget`), which takes the files
    /// and the text dragged onto the terminal; null where it could not be
    /// registered, and files then come as WM_DROPFILES.
    drop_target: ?*DropTarget.Target,

    /// What was dropped on the terminal and is not pasted yet
    /// (`queueDrop`), oldest first, in the app's allocator.
    dropped: std.ArrayList(DropTarget.Dropped),

    /// The terminal's inspector window while it is open
    /// (`controlInspector`). Only while the core is live: `stopCore`
    /// closes it first.
    inspector: ?*Inspector,

    /// While `create` runs, the slot of a console Windows handed off for
    /// the terminal to show (`Overrides.handoff`), which the core empties
    /// through `takeHandoff`; null otherwise.
    handoff: ?*?termio.Exec.Handoff,

    /// The lifecycle of `core_surface`.
    ///
    /// An enum rather than a single `initialized` flag because
    /// teardown pumps messages (`App.waitForThread`): between
    /// `deleteSurface` and `CoreSurface.deinit` the core surface is still
    /// initialized memory, but its threads are stopping and the app no longer
    /// knows it, so message handlers must not call into it. `.stopping` and
    /// `.signalled` make that distinct instead of an implied combination
    /// of flags.
    pub const CoreState = enum {
        /// `core_surface` is undefined memory: before `CoreSurface.init` in
        /// `create`, or after `CoreSurface.deinit` in `finishStop`.
        none,
        /// Initialized and registered with the core app. Callbacks allowed.
        live,
        /// A half of the stop is running (`beginStop`, `finishStop`).
        /// Initialized, not registered, no callbacks.
        stopping,
        /// `beginStop` has returned and `finishStop` has not begun: the
        /// IO thread has been told to stop and nothing waits for it yet.
        /// Initialized, not registered, no callbacks, as `.stopping`.
        signalled,
    };

    /// What a stop does to the core's threads, each one statement of the
    /// stop so that a test can see their order (`test_stop`).
    pub const StopStep = enum {
        /// Stop the search thread, if any, and wait for it.
        search,
        notify_io,
        wait_io,
        notify_renderer,
        wait_renderer,
        /// `CoreSurface.deinit`.
        deinit,
    };

    /// For tests: called in place of each step of a stop, so that a
    /// terminal with no core can be stopped and the steps seen.
    pub var test_stop: if (builtin.is_test) ?*const fn (*Surface, StopStep) void else void =
        if (builtin.is_test) null else {};

    /// IME composition state and the decisions that need no window.
    ///
    /// The composition string is drawn by the core as preedit, so the
    /// runtime consumes WM_IME_COMPOSITION instead of letting DefWindowProcW
    /// translate it: the result string is then read exactly once here, and
    /// no WM_IME_CHAR or WM_CHAR is ever generated from it.
    const Ime = struct {
        /// Between WM_IME_STARTCOMPOSITION (or the first composition
        /// string) and WM_IME_ENDCOMPOSITION. It decides whether a
        /// composition has to be ended on focus loss and whether an `.ime`
        /// preedit is stale. It never decides whether a result is
        /// delivered: Korean IMEs can send the last result after the end.
        composing: bool = false,

        /// The forms last given to the IME, or null to issue them again.
        /// Each Imm call sends WM_IME_NOTIFY back into the window
        /// procedure, so unchanged forms are not sent again.
        form: ?Form = null,

        /// Result text, as UTF-8, that arrived while the core could not be
        /// entered (`imeCore`). `flushIme` delivers it before any later
        /// input. Owned; freed in `stopCore` and `deinit`.
        pending: std.ArrayList(u8) = .empty,

        /// Keys whose key-down the core never saw, by `scanSlot`: the IME
        /// claimed it (VK_PROCESSKEY), it was a digit of Alt+numpad entry
        /// (`isAltNumpad`), it opened the window menu
        /// (`isWindowMenuKey`), it arrived while a prompt was open
        /// (`App.canReenterCore`), or it went to a title prompt that it
        /// closed (`withholdKeyUp`). Their key-up is kept from the core as
        /// well.
        swallow_up: std.bit_set.Static(512) = .empty,

        const Preedit = enum {
            none,
            dead_key,
            ime,

            /// Whether committed text replaces this preedit. Any preedit
            /// does, as in GTK (src/apprt/gtk/class/surface.zig imCommit):
            /// a dead key's accent is not left drawn after the IME's text.
            fn clearedByCommit(self: Preedit) bool {
                return self != .none;
            }
        };

        const Action = enum {
            /// preeditCallback(null).
            clear_preedit,
            /// Read GCS_RESULTSTR and send it to the core as text.
            commit_result,
            /// Read GCS_RESULTSTR and keep it in `pending`.
            defer_result,
            /// Read GCS_COMPSTR: show it as the preedit, or clear the
            /// preedit if it is empty.
            update_preedit,
        };

        const Plan = struct {
            buf: [3]Action = undefined,
            len: usize = 0,

            fn add(self: *Plan, action: Action) void {
                self.buf[self.len] = action;
                self.len += 1;
            }

            fn actions(self: *const Plan) []const Action {
                return self.buf[0..self.len];
            }
        };

        /// What a WM_IME_COMPOSITION asks for, in order. `bits` is its
        /// lParam, `owner` the current preedit owner, and `core_safe`
        /// whether the core may be entered (`imeCore`).
        ///
        /// `composing` is deliberately not an input: a result is delivered
        /// whether or not a composition is thought to be open.
        ///
        /// Only a message with no GCS flag at all is a cancellation. One
        /// with other flags but neither string flag (a caret or clause
        /// change) is a live update, and IMEs are known to misreport
        /// GCS_COMPSTR, so the string is read again for every message that
        /// is not a bare result, as Firefox and WezTerm do.
        fn plan(bits: u32, owner: Preedit, core_safe: bool) Plan {
            var p: Plan = .{};
            const gcs = bits & win32.GCS_ALL;
            if (gcs == 0) {
                if (core_safe and owner == .ime) p.add(.clear_preedit);
                return p;
            }

            // The result first: it precedes the composition string that
            // may follow it in the same message (Korean commits a syllable
            // and starts the next one at once).
            const result = gcs & win32.GCS_RESULTSTR != 0;
            if (result) {
                if (core_safe) {
                    if (owner.clearedByCommit()) p.add(.clear_preedit);
                    p.add(.commit_result);
                } else {
                    p.add(.defer_result);
                }
            }

            // Without the core the composition string is dropped: the
            // window has lost the focus to a prompt, and the next update
            // after it shows the string again.
            const bare_result = result and gcs & win32.GCS_COMPSTR == 0;
            if (!bare_result and core_safe) p.add(.update_preedit);
            return p;
        }

        const Form = struct {
            /// Bottom-left of the cursor cell, for the composition form: an
            /// IME that anchors its candidate list there opens it below the
            /// row (winit does the same).
            pt: win32.POINT,
            /// The cells of the preedit, for the candidate form: the list
            /// must not cover them.
            rc: win32.RECT,
        };

        /// The forms for the core's IME position. `pos` is in 96-DPI
        /// pixels except for its width, which the core leaves in physical
        /// pixels (`Surface.imePoint`); `scale` is `getContentScale` and
        /// `client` the client rectangle, in physical pixels like the
        /// result. Clamping guards against rounding and against a client
        /// size the core has not caught up with yet.
        fn formFor(pos: apprt.IMEPos, scale: f64, cell_w: u32, client: win32.RECT) Form {
            const cw: f64 = @floatFromInt(cell_w);
            // The core reports the middle of the cursor cell and its bottom.
            const left = @round(pos.x * scale - cw / 2);
            const bottom = @round(pos.y * scale);
            const top = bottom - @round(pos.height * scale);
            const right = left + @max(@round(pos.width), cw);
            // Never inverted, whatever the core reports.
            const l = clampLong(left, client.left, client.right);
            const b = clampLong(bottom, client.top, client.bottom);
            const rc: win32.RECT = .{
                .left = l,
                .top = @min(b, clampLong(top, client.top, client.bottom)),
                .right = @max(l, clampLong(right, client.left, client.right)),
                .bottom = b,
            };
            return .{ .pt = .{ .x = rc.left, .y = rc.bottom }, .rc = rc };
        }

        fn clampLong(v: f64, lo: win32.LONG, hi: win32.LONG) win32.LONG {
            // Written so that NaN takes the first branch.
            if (!(v > @as(f64, @floatFromInt(lo)))) return lo;
            if (v >= @as(f64, @floatFromInt(hi))) return hi;
            return @intFromFloat(v);
        }

        /// A key message's scan code and extended-key flag (lParam bits
        /// 16-24), which identify the physical key on both its messages.
        fn scanSlot(lparam: win32.LPARAM) usize {
            return (@as(usize, @bitCast(lparam)) >> 16) & 0x1FF;
        }

        /// WM_IME_SETCONTEXT's lParam without the request to show the
        /// IME's composition window. The flag is bit 31 of a value that
        /// arrives sign-extended.
        fn setContextLparam(lparam: win32.LPARAM) win32.LPARAM {
            return @bitCast(@as(usize, @bitCast(lparam)) & ~win32.ISC_SHOWUICOMPOSITIONWINDOW);
        }

        const KeyFilter = enum {
            /// Not for the core: an IME-owned keystroke (VK_PROCESSKEY), or
            /// the release of a press the core never saw. A release
            /// without a press would be reported to programs that ask for
            /// key releases.
            withhold,
            /// For the core.
            deliver,
            /// For the core, but the key's previous press was withheld
            /// (`isAltNumpad` decides a repeat from that).
            deliver_withheld,
        };

        /// Whether a key message reaches the core, given `swallow_up`.
        /// The IME claims a keystroke by sending its key-down as
        /// VK_PROCESSKEY; the key-up may come with the real virtual key, so
        /// it is matched by `scanSlot`. A VK_PROCESSKEY key-up leaves the
        /// slot set, and the key's next key-down clears it.
        fn filterKey(
            self: *Ime,
            msg: win32.UINT,
            wparam: win32.WPARAM,
            lparam: win32.LPARAM,
        ) KeyFilter {
            const slot = scanSlot(lparam);
            if (wparam == win32.VK_PROCESSKEY) {
                if (msg == win32.WM_KEYDOWN or msg == win32.WM_SYSKEYDOWN) self.swallow_up.set(slot);
                return .withhold;
            }
            if (!self.swallow_up.isSet(slot)) return .deliver;
            self.swallow_up.unset(slot);
            return if (msg == win32.WM_KEYUP or msg == win32.WM_SYSKEYUP)
                .withhold
            else
                .deliver_withheld;
        }

        /// How a composition still open when the window loses the focus
        /// is ended (`syncIme`), for input language `lang`. Korean is
        /// completed, because a Hangul composition string is text the
        /// user already sees as typed, with no conversion step to confirm;
        /// other languages are cancelled, so that half-converted text does
        /// not reach a shell the user is no longer looking at.
        fn focusLossAction(lang: u16) win32.DWORD {
            return if (win32.primaryLangId(lang) == win32.LANG_KOREAN)
                win32.CPS_COMPLETE
            else
                win32.CPS_CANCEL;
        }
    };

    /// `min_size`: a `.size_limit` minimum, `dpi` its pixels' DPI.
    pub const MinSize = struct {
        width: u32,
        height: u32,
        dpi: u16,
    };

    /// What the core has been told about the mouse.
    ///
    /// Invariants:
    ///   * `held`: buttons the core has seen pressed and not released. Only
    ///     non-empty after this window asked for the capture (`mouseButton`).
    ///   * `owed`: disjoint from `held`. Buttons that are no longer down, or
    ///     whose release may not come here, while the core still has them
    ///     pressed. Only `syncMouse` delivers it; `stopCore` discards it with
    ///     the core.
    ///   * `pos`: the last position given to cursorPosCallback, or
    ///     `outside`. `getCursorPos` returns it.
    pub const Mouse = struct {
        pos: apprt.CursorPos,
        held: Button.Set,
        owed: Button.Set,
        /// A WM_MOUSELEAVE the core has not been told about.
        leave_owed: bool,
        /// TrackMouseEvent(TME_LEAVE) is armed.
        tracking: bool,
        /// Where the left button last went down. `syncMouse` places a
        /// release it has to invent away from it.
        left_press_pos: apprt.CursorPos,
        wheel_x: Wheel,
        wheel_y: Wheel,
        /// The finger on the terminal, from its press to its release.
        pan: ?Pan,
        /// The last `.mouse_shape` and its stock cursor, applied in
        /// WM_SETCURSOR. `cursor` is null only if LoadCursorW failed; the
        /// class arrow shows then.
        shape: terminal.MouseShape,
        cursor: ?win32.HCURSOR,
        /// `.mouse_visibility`: hidden while typing.
        hidden: bool,
        /// The core left the last right press to the context menu (its
        /// `mouseButtonCallback` returned false, "show your context
        /// menu"), and its release, which shows the menu, has not come
        /// (`ContextMenu`). Set by such a press and cleared by any other
        /// right press while there is a core; cleared by the next right
        /// release, whatever it does (`takeMenu`), and when the capture
        /// goes (WM_CAPTURECHANGED).
        menu: bool,

        /// "Not over the surface" to cursorPosCallback and link hover, which
        /// treat any negative coordinate that way
        /// (`Surface.cursorPosCallback`, `Surface.mouseRefreshLinks`). Paths
        /// that map a position to a cell clamp it to the nearest cell
        /// instead (the `.grid` arm of `renderer.size.Coordinate.convert`).
        const outside: apprt.CursorPos = .{ .x = -1, .y = -1 };

        pub fn init() Mouse {
            return .{
                .pos = outside,
                .held = .empty,
                .owed = .empty,
                .leave_owed = false,
                .tracking = false,
                .left_press_pos = outside,
                .wheel_x = .horizontal,
                .wheel_y = .{},
                .pan = null,
                // The core starts at `.text` and never sends that first
                // shape (`Terminal.mouse_shape`); the GTK runtime
                // starts there too.
                .shape = .text,
                .cursor = win32.LoadCursorW(null, cursorId(.text)),
                .hidden = false,
                .menu = false,
            };
        }

        /// Whether a right press waits for this release to show the
        /// context menu (`menu`), which it then no longer does.
        fn takeMenu(self: *Mouse) bool {
            defer self.menu = false;
            return self.menu;
        }

        /// What `syncMouse` sends the core, from `sync`.
        const Sync = struct {
            /// Releases to send at `releasePoint`.
            release: Button.Set = .empty,
            /// The last held button is now owed while this window still has
            /// the capture, so the capture is released.
            release_capture: bool = false,
            /// A leave, after the releases.
            leave: bool = false,
        };

        /// Take what the core is owed (`syncMouse`). `captured` is whether
        /// this window has the mouse capture, and `down` the buttons the
        /// current message reports down, or null without a message.
        ///
        /// A held button is owed its release once the capture is gone or
        /// `down` says it is up. A leave follows the releases only when no
        /// button is still held, since a position outside would drag to an
        /// edge cell; with no release to send, only an owed leave is sent.
        fn sync(self: *Mouse, captured: bool, down: ?Button.Set) Sync {
            var result: Sync = .{};
            if (self.held.count() != 0) {
                const gone = if (!captured)
                    self.held
                else if (down) |d|
                    self.held.differenceWith(d)
                else
                    Button.Set.empty;
                if (gone.count() != 0) {
                    self.owed.setUnion(gone);
                    self.held = self.held.differenceWith(gone);
                    result.release_capture = captured and self.held.count() == 0;
                }
            }

            result.release = self.owed;
            self.owed = .empty;
            result.leave = if (result.release.count() != 0)
                self.held.count() == 0
            else
                self.leave_owed;
            if (result.leave) self.leave_owed = false;
            return result;
        }

        /// The buttons this runtime reports: a separate enum from
        /// input.MouseButton, so nothing else can be sent.
        ///   * `.unknown` would mask motion reports;
        ///   * `.four`-`.seven` are the wheel, which scrollCallback reports;
        ///   * `.eleven` indexes past the end of the core's click_state
        ///     (`CoreSurface.Mouse.click_state`, indexed in
        ///     `Surface.mouseButtonCallback`).
        /// The last point is checked at comptime at the end of the file.
        pub const Button = enum {
            left,
            right,
            middle,
            x1,
            x2,

            const Set = std.EnumSet(Button);

            fn fromMessage(msg: win32.UINT, wparam: win32.WPARAM) ?Button {
                return switch (msg) {
                    win32.WM_LBUTTONDOWN, win32.WM_LBUTTONUP => .left,
                    win32.WM_RBUTTONDOWN, win32.WM_RBUTTONUP => .right,
                    win32.WM_MBUTTONDOWN, win32.WM_MBUTTONUP => .middle,
                    // GET_XBUTTON_WPARAM. Any other value is left to
                    // DefWindowProcW.
                    win32.WM_XBUTTONDOWN, win32.WM_XBUTTONUP => switch (win32.hiword(wparam)) {
                        win32.XBUTTON1 => .x1,
                        win32.XBUTTON2 => .x2,
                        else => null,
                    },
                    else => null,
                };
            }

            /// The buttons a mouse message's wParam reports as down.
            fn downIn(wparam: win32.WPARAM) Set {
                var set: Set = .empty;
                if (wparam & win32.MK_LBUTTON != 0) set.insert(.left);
                if (wparam & win32.MK_RBUTTON != 0) set.insert(.right);
                if (wparam & win32.MK_MBUTTON != 0) set.insert(.middle);
                if (wparam & win32.MK_XBUTTON1 != 0) set.insert(.x1);
                if (wparam & win32.MK_XBUTTON2 != 0) set.insert(.x2);
                return set;
            }

            /// Back and forward are X11 buttons 8 and 9, as GTK and macOS
            /// map them.
            pub fn core(self: Button) input.MouseButton {
                return switch (self) {
                    .left => .left,
                    .right => .right,
                    .middle => .middle,
                    .x1 => .eight,
                    .x2 => .nine,
                };
            }
        };

        /// A finger dragged over the terminal, which scrolls it as in
        /// Windows Terminal (`TouchMoved` in its ControlInteractivity.cpp):
        /// the content follows the finger, from half a row's move on.
        const Pan = struct {
            /// The finger's pointer id.
            id: u16,
            /// Where the rows scrolled so far have brought the finger, in
            /// pixels down the screen.
            anchor: i32,
            /// Where the finger came down, on the screen.
            start: win32.POINT,
            /// It has gone half a row from `start`, so it is no tap and
            /// no press and hold.
            moved: bool = false,

            /// The finger is at `at`: note whether it has left its place.
            fn track(self: *Pan, at: win32.POINT, cell: u32) void {
                const reach: i32 = @intCast(cell / 2);
                if (@abs(at.x - self.start.x) >= reach or @abs(at.y - self.start.y) >= reach) self.moved = true;
            }

            /// The finger is at `y`: the rows it has moved down since the
            /// anchor, to the nearest row, negative for up. What is left
            /// of a row stays for the next move.
            fn add(self: *Pan, y: i32, cell: u32) i32 {
                if (cell == 0) return 0;
                const size: i32 = @intCast(cell);
                const dy = y - self.anchor;
                const half = if (dy < 0) -@divTrunc(size, 2) else @divTrunc(size, 2);
                const rows = @divTrunc(dy + half, size);
                self.anchor += rows * size;
                return rows;
            }
        };

        /// Whole core scroll ticks out of wheel deltas.
        ///
        /// A notch (WHEEL_DELTA) scrolls the system's lines per notch, or
        /// characters per notch for the horizontal wheel (`wheelSetting`).
        /// Windows' default of 3 is one tick, which the default
        /// mouse-scroll-multiplier also scrolls as 3 rows
        /// (`Surface.scrollCallback`), and other settings scale the ticks:
        /// 6 is two ticks a notch, 1 is one tick every third notch.
        ///
        /// Only whole ticks are passed on. For x the core rounds each
        /// event's ticks and keeps no remainder (`Surface.scrollCallback`),
        /// so a setting that is not a multiple of 3 would lose columns
        /// there. For y it keeps the fraction of a row for the next event
        /// and lets the opposite direction undo it; here a change of
        /// direction drops the remainder, so a reversal counts from its
        /// own first delta.
        const Notches = struct {
            /// In 1/WHEEL_DELTA of a line (or character).
            rem: i64 = 0,

            /// Windows' default lines and characters per notch.
            const per_tick = 3;

            fn add(self: *Notches, delta: i32, per_notch: u32) ?i64 {
                return wholeOf(&self.rem, delta, per_notch, win32.WHEEL_DELTA * per_tick);
            }
        };

        /// Whole lines (characters, for the horizontal wheel) out of the
        /// deltas of a wheel that turns by less than a notch: a precision
        /// touchpad's pan, which Windows sends as wheel messages, and a
        /// high-resolution wheel. As whole ticks (`Notches`) these would
        /// wait for a notch's worth and then scroll its lines at once;
        /// counted in lines they scroll line by line, as a touchpad does
        /// on GTK and macOS. A notch's worth of them scrolls what a notch
        /// does with the default multipliers: on the vertical wheel as
        /// many lines as a notch is, and on the horizontal one, whose
        /// ticks the core takes as a column each with no multiplier, a
        /// column for each of a tick's characters (`unit`). Only whole
        /// lines are passed on, and a change of direction drops the
        /// remainder, as with ticks.
        const Lines = struct {
            /// In 1/WHEEL_DELTA of a line (or character).
            rem: i64 = 0,

            fn add(self: *Lines, delta: i32, per_notch: u32, unit: i32) ?i64 {
                return wholeOf(&self.rem, delta, per_notch, unit);
            }
        };

        /// `delta`, at `per_notch` lines a notch, added to `rem`: the whole
        /// `unit`s of 1/WHEEL_DELTA of a line there are then, taken out of
        /// it, or null if there is none.
        fn wholeOf(rem: *i64, delta: i32, per_notch: u32, unit: i32) ?i64 {
            if (delta == 0 or per_notch == 0) return null;
            if (rem.* != 0 and (rem.* < 0) != (delta < 0)) rem.* = 0;
            rem.* += @as(i64, delta) * per_notch;
            const whole = @divTrunc(rem.*, unit);
            if (whole == 0) return null;
            rem.* -= whole * unit;
            return whole;
        }

        /// One wheel's turns as the core takes them. Windows does not say
        /// what turned the wheel, so a delta of whole notches is taken for
        /// a wheel that turns by notches and counts in ticks (`Notches`),
        /// and any other for one that does not and counts in lines
        /// (`Lines`). Each kind drops what the other left, as a change of
        /// direction does: less than a tick, or than a line.
        const Wheel = struct {
            notches: Notches = .{},
            lines: Lines = .{},
            /// What one of `Lines`' lines is, in 1/WHEEL_DELTA of a line.
            line_unit: i32 = win32.WHEEL_DELTA,

            /// The horizontal wheel: the core scrolls a column for a
            /// tick, which is `Notches.per_tick` characters, so a line
            /// here is as many, and a notch's worth of small turns
            /// scrolls what a notch does.
            const horizontal: Wheel = .{ .line_unit = win32.WHEEL_DELTA * Notches.per_tick };

            const Turn = union(enum) {
                /// Ticks, for `Surface.scrollCallback` as they are.
                ticks: i64,
                /// Lines, or characters, which it takes in pixels with
                /// `precision` (`scrollBy`).
                lines: i64,
            };

            fn add(self: *Wheel, delta: i32, per_notch: u32) ?Turn {
                if (delta == 0) return null;
                if (@rem(delta, win32.WHEEL_DELTA) == 0) {
                    self.lines.rem = 0;
                    return .{ .ticks = self.notches.add(delta, per_notch) orelse return null };
                }
                self.notches.rem = 0;
                return .{ .lines = self.lines.add(delta, per_notch, self.line_unit) orelse return null };
            }

            /// What the core is given for `turn` along an axis whose cells
            /// are `cell` pixels: the ticks, or the lines' pixels with
            /// `precision`, of which the core scrolls a row or a column
            /// for each cell's worth, the rows times
            /// `mouse-scroll-multiplier`'s precision value. A whole
            /// number of cells, so that with a whole precision value, as
            /// the default of 1 is, the core scrolls them all and keeps
            /// nothing; with any other it keeps the fraction of a row for
            /// the next event, as it does for every runtime.
            fn scrollBy(turn: Turn, cell: u32) struct { f64, input.ScrollMods } {
                return switch (turn) {
                    .ticks => |n| .{ @floatFromInt(n), .{} },
                    .lines => |n| .{
                        @as(f64, @floatFromInt(n)) * @as(f64, @floatFromInt(cell)),
                        .{ .precision = true },
                    },
                };
            }
        };
    };

    /// What a new window takes from the window it was asked from.
    /// Both are taken from the asking window, as on macOS
    /// (`newSurfaceOptions` in src/apprt/embedded.zig), rather than from
    /// whichever surface had the focus when `run` created the window.
    pub const Options = struct {
        /// The font size in points to use instead of the configured one,
        /// with `window-inherit-font-size`, for a window and a split alike
        /// (`App.inheritedOptions`). Null for the configured size.
        font_size: ?f32 = null,

        /// The working directory to use instead of the one
        /// `apprt.surface.newConfig` chose, with
        /// `window-inherit-working-directory` or
        /// `split-inherit-working-directory` as `context` says; see
        /// `inheritWorkingDirectory`. Borrowed for the duration of
        /// `create`. Null keeps newConfig's, once checked.
        working_directory: ?[]const u8 = null,

        /// What `ghostty +new-window` or `+new-tab` asked of the terminal
        /// (`Overrides`): its command, shell integration and working
        /// directory, in place of the configured ones and of what it
        /// inherits. Borrowed for the duration of `create`.
        overrides: ?*const Overrides = null,

        /// What the terminal is opened as, for `apprt.surface.newConfig`.
        context: apprt.surface.NewSurfaceContext = .window,

        /// The terminal is one of a saved window's (`Session.apply`): it
        /// starts in `working_directory`, or with none in the configured
        /// one, and never in the directory of the terminal made before
        /// it, which `apprt.surface.newConfig` may have chosen.
        restored: bool = false,
    };

    /// Heap-allocate and initialize, including the core surface, as a child
    /// window of `window` at `rect` in its client area, the size the core
    /// starts at. The address must be stable: the core stores raw
    /// `*apprt.Surface` pointers (see `CoreSurface.init`), and the wndproc
    /// recovers this pointer from GWLP_USERDATA. The terminal's window is
    /// created hidden; `Window.create`, `Window.showPane` and, for a new
    /// tab, `Window.selectTab` show it. `rect` should not be empty: a minimized
    /// frame's client area is, so a split or a tab made then takes the
    /// place its tab's terminals keep (`Window.layoutArea`).
    pub fn create(app: *App, window: *Window, rect: win32.RECT, opts: Options) !*Surface {
        const alloc = app.core_app.alloc;
        const self = try alloc.create(Surface);
        errdefer alloc.destroy(self);

        self.* = .{
            .app = app,
            .window = window,
            .core_surface = undefined,
            .core_state = .none,
            // `hwnd` is written from WM_NCCREATE, the first message this
            // window receives, so it is set before anything can read it.
            .hwnd = undefined,
            .render_hwnd = null,
            .render_alpha = window.transparent,
            .title = null,
            .title_override = null,
            .pwd = null,
            .ran_command = false,
            .initial_size = null,
            .min_size = null,
            .closing = false,
            .parked = false,
            .destroy_deferred = false,
            .preedit = .none,
            .ime = .{},
            .high_surrogate = null,
            .alt_gr = .empty,
            .shift = .{},
            .key_records = .{},
            .focused = false,
            .mouse = .init(),
            .progress = .{},
            .progress_expires = 0,
            .progress_shown = .{},
            .notifications = .{},
            .notify_next_command = false,
            .bell_ringing = false,
            .search_bar = .{},
            .overlays = .{},
            .scroll_bar = .{},
            .shell = null,
            .drop_target = null,
            .dropped = .empty,
            .inspector = null,
            .processes = null,
            .handoff = if (opts.overrides) |o| o.handoff else null,
        };
        // The slot is the caller's beyond `create`.
        defer self.handoff = null;

        const hwnd = win32.CreateWindowExW(
            // Files dropped on it come as WM_DROPFILES (`dropFiles`) where
            // it has no drop target (`DropTarget.register`, below).
            win32.WS_EX_ACCEPTFILES,
            L(surface_class_name),
            null,
            win32.WS_CHILD | win32.WS_CLIPSIBLINGS | ScrollBar.style(app),
            rect.left,
            rect.top,
            rect.right - rect.left,
            rect.bottom - rect.top,
            window.hwnd,
            null,
            app.hinstance,
            self,
        ) orelse {
            log.err("CreateWindowExW failed for a surface window", .{});
            return App.Error.Win32WindowCreationFailed;
        };
        // Safe alongside the errdefer above only because of the ownership
        // invariant on App.surfaceDestroyed: WM_DESTROY reenters the app but
        // will not free a surface that is not yet in App.surfaces.
        errdefer _ = win32.DestroyWindow(hwnd);
        ScrollBar.made(self);
        // Let go of in WM_DESTROY (`dropTeardown`).
        self.drop_target = DropTarget.register(self);
        // Before the core, whose renderer presents to it.
        self.render_hwnd = RenderWindow.create(self);

        // Its link preview, hidden, so that no window is made as the
        // pointer reaches a link (`LinkPreview`).
        Overlays.create(self);
        errdefer self.overlays.destroy();

        // Registration comes before init: every surface message the core
        // routes is checked with `CoreApp.hasSurface`, so a
        // message queued before registration would be dropped. addSurface
        // also cancels the startup quit timer.
        try app.core_app.addSurface(self);
        errdefer app.core_app.deleteSurface(self);

        // Preconditions CoreSurface.init relies on, both true here: the HWND
        // exists at its place in the frame, the client area of a frame
        // created at CW_USEDEFAULT size for a window's first terminal, and
        // at least a cell across for a split (`Window.split`), so getSize
        // is non-zero (`CoreSurface.init` reads it), and getContentScale
        // works on it.
        var base = try apprt.surface.newConfig(app.core_app, &app.config, opts.context);
        defer base.deinit();
        // The overrides before the shell is read for drops, below, as GTK
        // applies them before its terminal starts.
        var config = try startConfig(
            app.core_app.alloc,
            &base,
            app.core_app.config_conditional_state,
            opts.overrides,
            app.background_opaque,
        );
        defer config.deinit();
        // A path asked for is checked as an inherited one is.
        const wd = if (opts.overrides) |o| o.workingDirectory(opts.working_directory) else opts.working_directory;
        if (opts.restored and wd == null) {
            config.@"working-directory" = app.config.@"working-directory";
        } else {
            inheritWorkingDirectory(&config, app.config.@"working-directory", wd);
        }
        // Before init, which clears `first`.
        self.ran_command = app.command_launch or
            (if (opts.overrides) |o| o.replacesShell() else false) or
            (app.core_app.first and config.@"initial-command" != null);
        // Before init as well. Without it a drop takes the
        // quoting for a shell Ghostty does not know, the most careful,
        // as for a handed-off console, whose program is not the
        // configured command.
        self.shell = if (self.handoff != null) null else drop.shellOf(alloc, &config, app.core_app.first) catch |err| shell: {
            log.warn("unable to tell the shell a file drop is quoted for err={}", .{err});
            break :shell null;
        };
        // A failing CoreSurface.init joins any thread it started (unpumped,
        // as CoreSurface.deinit does), so the errdefers above run with no
        // core thread left using this surface or its window.
        try self.core_surface.init(alloc, &config, app.core_app, app, self);

        // Nothing below can fail, so the core surface needs no errdefer.
        errdefer comptime unreachable;
        self.core_state = .live;
        self.notifications.id = self.core_surface.id;

        // The core starts every terminal as focused and leaves it to the
        // runtime to say otherwise, and WM_SETFOCUS and WM_KILLFOCUS only
        // report a change. A terminal that never has the focus, as a
        // restored tab or split until it is visited, would otherwise keep
        // the focused cursor and its blink timer, and a visible one would
        // draw a frame for every tick.
        self.core_surface.focusCallback(self.focused) catch |err|
            log.warn("unable to report the initial focus err={}", .{err});

        // An inherited font size is applied after init, as the macOS
        // runtime does, so that `reset_font_size` still goes back to the
        // configured size (`original_font_size`). Before the window is
        // sized (`Window.show`): the cell size it changes makes the core
        // send `.initial_size` again (`CoreSurface.setCellSize`). A failure
        // leaves the configured size.
        if (opts.font_size) |points| {
            var size = self.core_surface.font_size;
            size.points = points;
            self.core_surface.setFontSize(size) catch |err|
                log.warn("unable to apply the inherited font size err={}", .{err});
        }

        // The sizes its window takes as it is laid out and shown show no
        // resize overlay.
        ResizeOverlay.start(self);

        return self;
    }

    /// The configuration a terminal starts with, made from `base`, the
    /// app's for it (`apprt.surface.newConfig`): at the core's conditional
    /// state `state`, as CoreSurface.init would put it, keeping `base`'s
    /// working directory as init does; then `overrides`, and an opacity of
    /// 1 while the background is toggled opaque (`toggled`,
    /// `App.giveSurface`). In that order: init applies the state by
    /// replaying the configuration's steps, which would undo what is set
    /// here directly, and to one at it already does nothing
    /// (`Config.changeConditionalState`). The app's configuration can be
    /// off the core's state, when applying it failed (`App.updateOpaque`,
    /// CoreApp.updateConfig), so it is not relied on to be at it. A
    /// failure here is logged and the state left to init, as init does.
    /// `base` outlives the result, which can share its memory.
    fn startConfig(
        alloc: std.mem.Allocator,
        base: *const configpkg.Config,
        state: configpkg.ConditionalState,
        overrides: ?*const Overrides,
        toggled: bool,
    ) std.mem.Allocator.Error!configpkg.Config {
        const at_state: ?configpkg.Config = base.changeConditionalState(state) catch |err| err: {
            log.warn("failed to apply conditional state to config err={}", .{err});
            break :err null;
        };
        var config = at_state orelse base.shallowClone(alloc);
        errdefer config.deinit();
        config.@"working-directory" = base.@"working-directory";
        if (overrides) |o| try o.apply(&config);
        if (toggled) config.@"background-opacity" = 1;
        return config;
    }

    /// Settle a new terminal's working directory in `config`, which
    /// `apprt.surface.newConfig` made: `wd`, the asking terminal's
    /// (`App.inheritedOptions`), or else the focused terminal's, which
    /// newConfig may have put in. Either is taken only as an absolute path
    /// to an existing directory, as the macOS runtime takes `wd`
    /// (`Surface.init` in src/apprt/embedded.zig); otherwise `configured`,
    /// the app's `working-directory`, goes back in.
    ///
    /// A terminal's working directory is the last one its shell reported
    /// (OSC 7 or 9;9, src/termio/windows_pwd.zig), or else where it started
    /// (src/termio/Exec.zig, `term.setPwd(cwd)`), which comes from
    /// `working-directory` and may be relative. Unchecked, a file's path
    /// would reach CreateProcessW as the shell's current directory, which
    /// fails, leaving the terminal without a shell: Exec drops only a path
    /// it cannot access. A relative path is not resolved here, since this
    /// process's cwd is not the shell's, and `openDirAbsolute` asserts an
    /// absolute path.
    fn inheritWorkingDirectory(
        config: *configpkg.Config,
        configured: ?configpkg.WorkingDirectory,
        wd: ?[]const u8,
    ) void {
        const proposed = wd orelse inherited: {
            const chosen = config.@"working-directory" orelse return;
            if (chosen != .path) return;
            if (configured) |c| if (c == .path and std.mem.eql(u8, c.path, chosen.path)) return;
            break :inherited chosen.path;
        };
        if (proposed.len == 0) return;
        if (!isDirectory(proposed)) {
            config.@"working-directory" = configured;
            return;
        }
        var value: configpkg.WorkingDirectory = .{ .path = proposed };
        value.finalize(config.arenaAlloc()) catch |err| {
            log.warn("cannot finalize the inherited working directory err={}", .{err});
            config.@"working-directory" = configured;
            return;
        };
        config.@"working-directory" = value;
    }

    /// Whether `path` is an absolute path to an existing directory, for
    /// `inheritWorkingDirectory`, logging why not.
    fn isDirectory(path: []const u8) bool {
        if (!std.fs.path.isAbsolute(path)) {
            log.warn("the inherited working directory is not absolute dir={s}", .{path});
            return false;
        }
        var dir = std.Io.Dir.openDirAbsolute(global.io(), path, .{}) catch |err| {
            log.warn("cannot open the inherited working directory dir={s} err={}", .{ path, err });
            return false;
        };
        defer dir.close(global.io());
        const stat = dir.stat(global.io()) catch |err| {
            log.warn("cannot stat the inherited working directory dir={s} err={}", .{ path, err });
            return false;
        };
        if (stat.kind != .directory) {
            log.warn("the inherited working directory is not a directory dir={s}", .{path});
            return false;
        }
        return true;
    }

    /// Release everything except the window and the allocation itself.
    ///
    /// Public because `CoreApp.deinit` calls it on every surface the core
    /// still tracks -- an apprt contract method the rt_surface list does not
    /// name. Like the embedded runtime's deinit, this removes the surface
    /// from that list while the core iterates it (stopCore's
    /// `deleteSurface`). In this runtime the list is empty by then, since
    /// `App.terminate` destroys every surface first.
    pub fn deinit(self: *Surface) void {
        self.stopCore();
        if (self.title) |v| self.app.core_app.alloc.free(v);
        self.title = null;
        if (self.title_override) |v| self.app.core_app.alloc.free(v);
        self.title_override = null;
        if (self.pwd) |v| self.app.core_app.alloc.free(v);
        self.pwd = null;
        self.ime.pending.clearAndFree(self.app.core_app.alloc);
        self.notifications.deinit(self.app.core_app.alloc);
        self.search_bar.deinit(self.app.core_app.alloc);
        self.overlays.deinit(self.app.core_app.alloc);
        if (self.processes) |v| v.deinit();
        self.processes = null;
        if (self.console_window) |v| v.unwatch(self.app.core_app.alloc);
        self.console_window = null;
    }

    /// Stop the core surface and destroy its window. The last terminal in a
    /// window takes the window with it (`Window.destroy`); any other leaves
    /// the window first (`Window.takePane`). Returns whether it was
    /// destroyed; **when it was, `self` has been freed** (WM_DESTROY ->
    /// App.surfaceDestroyed), and so has a window that went with it
    /// (WM_NCDESTROY -> App.windowDestroyed), and nothing may touch either.
    ///
    /// Where `undo` can take the close back (`Undo.parks`), the terminal,
    /// or its whole tab, is parked instead (`park`, `Window.parkTab`):
    /// `false` is returned with `self` alive, its core running, and
    /// `closing` and `parked` set.
    ///
    /// When it cannot leave its tab (`Window.takePane`, out of memory),
    /// nothing is done and the close can be asked for again.
    pub fn destroy(self: *Surface) bool {
        const window = self.window;
        if (window.find(self)) |at| {
            const t = window.tabs.items[at.index];
            const app = self.app;
            // Its tab goes with it: it is the tab's last terminal, or the
            // tab is closing whole and this is the first of its teardowns
            // to run. With another tab to show, the tab is kept for
            // `undo`; the teardowns of its other terminals then find
            // them parked.
            const tab_closing = t.closingWhole();
            const whole = at.handle == .root or tab_closing;
            if (whole and window.tabs.items.len > 1 and !t.unkept and app.undo.parks(app, window, self)) {
                window.parkTab(t);
                return false;
            }
            if (at.handle != .root) {
                // Asked first: it makes room for the entry, so that
                // nothing can fail once the terminal has left its tab.
                // Not one by one for a tab closing whole.
                const parks = !tab_closing and app.undo.parks(app, window, self);
                var left = window.takePane(t, at.handle) catch |err| {
                    log.err("unable to take a closing terminal out of its window err={}", .{err});
                    self.closing = false;
                    t.giveUpClose();
                    return false;
                };
                if (parks) {
                    self.park();
                    app.undo.pushPane(app, window, t, left, self);
                    return false;
                }
                left.deinit();
            } else if (window.tabs.items.len == 1) {
                // The window's last terminal takes it with it, kept for
                // `undo` while another window stays, as the window's own
                // close keeps it (`Window.destroyPosted`); as there, it is
                // closing until `undo` shows it again. Not when the window
                // is closing already: its own teardown is under way.
                if (!window.closing and app.undo.parksWindow(app, window)) {
                    window.closing = true;
                    window.park();
                    return false;
                }
                return window.destroy();
            } else {
                // A tab's last terminal takes the tab with it.
                window.removeTab(t);
            }
        }
        // Its search bar and overlays, windows of the frame's, go with it,
        // before its core stops: nothing shows them, nor is clicked,
        // meanwhile.
        self.search_bar.destroy();
        self.overlays.destroy();
        self.stopCore();
        return win32.DestroyWindow(self.hwnd).toBool();
    }

    /// Settle a terminal that has left its tab to wait for `undo`
    /// (`Undo`): what a teardown ends before the core stops ends here too,
    /// and what waits on the terminal forgets it, but the core runs on,
    /// and its search bar and overlays are only hidden, to show again with
    /// it. Nothing here pumps messages.
    pub fn park(self: *Surface) void {
        self.closeInspector();
        self.settleCoreInput();
        self.releaseInput();
        _ = win32.ShowWindow(self.hwnd, win32.SW_HIDE);
        self.search_bar.hideWindow();
        self.overlays.hideWindows();
        self.occlusionChanged(false);
        self.windowHidden();
        self.destroy_deferred = false;
        self.parked = true;
        self.app.forgetClosing(&self.core_surface);
    }

    /// Tell the core, which runs on, that the buttons it holds are
    /// released and its preedit is gone, before `releaseInput` forgets
    /// them here: a terminal parked in the middle of a drag would
    /// otherwise come back still selecting, or with a mouse report's
    /// button down, and one parked in the middle of a composition with
    /// its preedit drawn. The release is sent as for a drag that lost its
    /// capture (`syncMouse`). Called where the core may be entered
    /// (`App.canReenterCore`): from a teardown and from `App.run`.
    fn settleCoreInput(self: *Surface) void {
        const core_surface = self.liveCore() orelse return;
        if (self.mouse.held.count() != 0) {
            if (self.hasCapture()) _ = win32.ReleaseCapture();
            _ = self.syncMouse(core_surface, null);
        }
        if (self.preedit != .none) self.setPreedit(core_surface, null, .none) catch |err|
            log.warn("cannot clear the preedit of a parked terminal err={}", .{err});
    }

    /// Undo a `create` that succeeded, for a terminal no window holds yet:
    /// stop its core, destroy its window and its overlays', and free it.
    /// Its window's WM_DESTROY frees nothing, as it is not in
    /// `App.surfaces`.
    pub fn discard(self: *Surface) void {
        const alloc = self.app.core_app.alloc;
        self.overlays.destroy();
        self.stopCore();
        _ = win32.DestroyWindow(self.hwnd);
        self.deinit();
        alloc.destroy(self);
    }

    /// `Window.Tree` holds its terminals by pointer and counts no
    /// references: a terminal is owned by `App.surfaces`, and leaves the
    /// tree before it is freed (see Window.zig).
    pub fn ref(self: *Surface) *Surface {
        return self;
    }

    /// See `ref`.
    pub fn unref(self: *Surface) void {
        _ = self;
    }

    /// The key whose key-down message had `lparam` was pressed in another
    /// window, which closed and left the keyboard focus here
    /// (`TitleDialog.closedByKey`): its key-up is withheld from the core,
    /// as one whose press the IME took (`Ime.swallow_up`).
    pub fn withholdKeyUp(self: *Surface, lparam: win32.LPARAM) void {
        self.ime.swallow_up.set(Ime.scanSlot(lparam));
    }

    /// The `inspector` action: open the terminal's inspector window, close
    /// it, or toggle it, as GTK does; `show` leaves an open one as it is.
    /// False only when one would open and cannot, as for a terminal whose
    /// core is not live.
    pub fn controlInspector(self: *Surface, mode: apprt.action.Inspector) bool {
        if (self.inspector != null) switch (mode) {
            .show => {},
            .toggle, .hide => self.closeInspector(),
        } else switch (mode) {
            .toggle, .show => self.inspector = Inspector.create(self) catch |err| {
                log.warn("failed to open the inspector err={}", .{err});
                return false;
            },
            .hide => {},
        }
        return true;
    }

    /// Close this terminal's inspector, if it has one open. Also called
    /// by `App.stopCores`, which closes the inspectors of all the
    /// terminals it stops before it stops any.
    pub fn closeInspector(self: *Surface) void {
        const inspector = self.inspector orelse return;
        self.inspector = null;
        inspector.destroy();
    }

    /// The core surface, if message handlers may call into it.
    pub fn liveCore(self: *Surface) ?*CoreSurface {
        return switch (self.core_state) {
            .live => &self.core_surface,
            .none, .stopping, .signalled => null,
        };
    }

    /// Stop and deinitialize the core surface, keeping the main thread
    /// responsive while its threads wind down. A no-op unless `.live`.
    ///
    /// The order is load-bearing:
    ///
    ///   1. `detachCore` first: `deleteSurface`, so the ticks in steps 2-4
    ///      drop any message still addressed to this surface instead of
    ///      calling into it (`CoreApp.hasSurface`), which also starts the quit
    ///      timer when this was the last surface; and what still waits on it
    ///      forgets it (`App.forgetClosing`).
    ///   2. Stop the search thread, if any, and wait for it as in step 3,
    ///      while the render thread is still draining its mailbox.
    ///      `CoreSurface.deinit` would do this first too, but with an
    ///      unpumped join, and by then the render thread is gone. The search
    ///      thread pushes with `.forever` into both the renderer mailbox and
    ///      the app mailbox (`Surface.searchCallback_`, including the `.quit`
    ///      event it sends on exit), and only a tick on this thread drains the
    ///      app mailbox, which the still running IO thread can keep full.
    ///      Clearing `search` makes deinit skip it.
    ///   3. Stop the IO thread and wait for it (`App.waitForThread`, which
    ///      pumps messages and ticks), still before the renderer. Its reader
    ///      can also block on a `.forever` renderer mailbox push
    ///      (`StreamHandler.rendererMessageWriter`), and `Exec.threadExit`
    ///      cannot cancel a thread that is not in I/O. Upstream
    ///      `CoreSurface.deinit` stops the renderer first; this order is
    ///      deliberately the reverse. Nothing the render thread does waits on
    ///      the IO thread (it only pushes to the app mailbox, which the ticks
    ///      drain), and the terminal state both share is freed only in step 5.
    ///   4. Stop the render thread and wait for it the same way. Its exit
    ///      marks the display unrealized and releases the shaders and the
    ///      swap chain (`threadExit` in src/renderer/generic.zig), so no
    ///      unrealize is needed first.
    ///   5. `CoreSurface.deinit`. Its notifications repeat harmlessly (an
    ///      xev Async notify on a stopped loop only posts an unread
    ///      completion) and its joins return at once.
    ///
    /// Steps 2-4 reach into CoreSurface fields rather than adding a core
    /// API. That duplicates a few statements of `CoreSurface.deinit`, which
    /// is the least invasive option: the alternative, joining inside deinit
    /// on the main thread, is exactly the unpumped wait steps 2-4 exist to
    /// avoid. If those fields are renamed this stops compiling, which is the
    /// desired failure.
    ///
    /// In two halves, so that several terminals can be told to stop
    /// before any is waited for: `beginStop` is everything up to the IO
    /// thread's notification in step 3, `finishStop` the rest. Nothing
    /// between them here pumps messages, so one terminal's stop is the
    /// statements above in that order. A terminal whose stop has begun
    /// (`.signalled`) is finished here.
    pub fn stopCore(self: *Surface) void {
        self.beginStop();
        self.finishStop();
    }

    /// The first half of `stopCore`: the core no longer knows the
    /// terminal, its search thread has ended and its IO thread has been
    /// told to stop. A no-op unless `.live`; `.signalled` after it.
    pub fn beginStop(self: *Surface) void {
        if (self.core_state != .live) return;

        // The inspector goes while the core can still take its end
        // (`CoreSurface.deactivateInspector` reaches the core's threads).
        self.closeInspector();

        self.core_state = .stopping;

        // Counted while this half runs: the search thread's wait pumps
        // messages, and destroyPosted defers any other teardown dispatched
        // meanwhile. Not between the halves, where nothing of this stop
        // pumps; `finishStop` counts its own waits.
        self.app.teardown_depth += 1;
        defer self.app.teardown_depth -= 1;

        self.releaseInput();
        self.detachCore();
        self.stopStep(.search);
        self.stopStep(.notify_io);

        self.core_state = .signalled;
    }

    /// The second half of `stopCore`: wait for the IO thread, stop the
    /// render thread and free the core. A no-op unless `.signalled`;
    /// `.none` after it.
    pub fn finishStop(self: *Surface) void {
        if (self.core_state != .signalled) return;
        self.core_state = .stopping;

        // As in `beginStop`: the waits pump messages.
        self.app.teardown_depth += 1;
        defer self.app.teardown_depth -= 1;

        self.stopStep(.wait_io);
        self.stopStep(.notify_renderer);
        self.stopStep(.wait_renderer);
        self.stopStep(.deinit);

        self.core_state = .none;
    }

    /// One step of a stop (`stopCore` says why in this order).
    fn stopStep(self: *Surface, step: StopStep) void {
        if (builtin.is_test) if (test_stop) |f| return f(self, step);

        const app = self.app;
        const cs = &self.core_surface;
        switch (step) {
            .search => if (cs.search) |*s| {
                s.state.stop.notify() catch |err|
                    log.err("error notifying search thread to stop err={}", .{err});
                app.waitForThread(s.thread.getHandle());

                // The thread has exited, so the join in deinit returns at
                // once and its repeated notify only posts an unread
                // completion.
                s.deinit();
                cs.search = null;
            },
            .notify_io => cs.io_thread.stop.notify() catch |err|
                log.err("error notifying io thread to stop err={}", .{err}),
            .wait_io => app.waitForThread(cs.io_thr.getHandle()),
            .notify_renderer => cs.renderer_thread.stop.notify() catch |err|
                log.err("error notifying renderer thread to stop err={}", .{err}),
            .wait_renderer => app.waitForThread(cs.renderer_thr.getHandle()),
            .deinit => cs.deinit(),
        }
    }

    /// End what the mouse and the IME have under way in this terminal, as
    /// it stops taking input: its core stops (`stopCore`), or it is hidden
    /// away for `undo` (`park`).
    fn releaseInput(self: *Surface) void {
        // A drag in progress ends. Button messages for a `.stopping`
        // surface are not handled, so nothing else would release the
        // capture while a teardown pumps messages (App.waitForThread).
        if (self.mouse.held.count() != 0) {
            self.mouse.held = .empty;
            if (self.hasCapture()) _ = win32.ReleaseCapture();
        }
        self.mouse.owed = .empty;
        self.mouse.leave_owed = false;
        // A finger's too, and its hold timer with it, which would open
        // the menu inside the teardown's wait.
        self.endPan();

        // No mouse event reaches the core from here on, so the core cannot
        // show a pointer it hid while typing; WM_SETCURSOR would keep it
        // hidden over the window for the rest of a teardown.
        self.mouse.hidden = false;
        self.applyCursor();

        // A composition ends too: nothing is left to draw its preedit or
        // to take its result. The IME is not told; in a teardown the window
        // is about to be destroyed, and ImmNotifyIME would send its
        // messages back into it.
        self.ime.pending.clearAndFree(self.app.core_app.alloc);
        self.ime.composing = false;
        self.ime.form = null;
        self.preedit = .none;
    }

    /// The first step of `stopCore`, apart so that it can be tested: the
    /// core stops routing to this surface (`deleteSurface`, which also
    /// starts the quit timer when it was the last one), and whatever still
    /// waits on it forgets it while the address is still this surface's
    /// (`App.forgetClosing`).
    fn detachCore(self: *Surface) void {
        self.app.core_app.deleteSurface(self);
        self.app.forgetClosing(&self.core_surface);
    }

    /// Ask for this window to be torn down from a message loop.
    pub fn postDestroy(self: *Surface) void {
        postTeardown(self.hwnd, &self.closing);
    }

    /// WM_GHOSTTY_DESTROY: the one place a live surface is torn down.
    ///
    /// Runs from a message loop -- `run`'s, a system modal loop's, or
    /// `App.waitForThread` -- never directly inside a core frame, because
    /// the message is only ever posted. When a core frame or prompt is
    /// nonetheless beneath that loop (`App.canReenterCore`), the teardown is
    /// deferred instead (`destroy_deferred`): its pump would tick, and
    /// waiting there could wait on threads blocked behind the undrained
    /// mailbox. So is a teardown dispatched by another surface's teardown
    /// (`App.teardown_depth`), from the pump in its wait: it would nest a
    /// second wait inside the first, and with several windows closing at
    /// once each would nest inside the last. So is one dispatched by a
    /// modal loop a terminal's handler runs, as its context menu's
    /// (`App.terminal_loops`): it would free that terminal, or its window,
    /// while the handler is still on the stack.
    ///
    /// **`self` is freed by `destroy`**: only `app`, read beforehand, is
    /// used after it. A deferred teardown is re-posted by
    /// `App.repostDeferredDestroys`.
    fn destroyPosted(self: *Surface) void {
        const app = self.app;

        // terminate drives teardown itself; see App.terminate.
        if (app.terminating) return;

        // Every close sets `closing` before it posts, so a teardown that
        // finds it clear is a stale one: the close it was posted for has
        // been taken back since, and this terminal is to stay. One that
        // finds the terminal parked is stale too: its close was carried
        // out with the tab's (`Window.requestCloseTabs` posts to each of a
        // tab's terminals), and the terminal's time is not up.
        if (!self.closing or self.parked) return;

        if (!app.canTearDown()) {
            self.destroy_deferred = true;
            return;
        }

        _ = self.destroy();

        // `self` is freed. A teardown deferred while this one ran is posted
        // again now rather than when `run` comes round, which during another
        // window's size/move loop is only once the user lets go.
        if (app.canTearDown()) app.repostDeferredDestroys();
    }

    // ---------------------------------------------------------------------
    // The rt_surface contract
    // ---------------------------------------------------------------------

    pub fn core(self: *Surface) *CoreSurface {
        return &self.core_surface;
    }

    pub fn rtApp(self: *const Surface) *App {
        return self.app;
    }

    /// Whether something new can open for this terminal, a tab beside it or
    /// what goes over its window: not once it or its window is closing, nor
    /// in a window its console's program hid (`Window.hideForConsole`).
    pub fn takesNew(self: *const Surface) bool {
        return !self.closing and !self.window.closing and !self.window.console_hidden;
    }

    /// The core asks the runtime to close this surface. `process_alive` means
    /// a child process is still running and the user should be asked.
    ///
    /// This is called from inside core frames (`Surface.childExited`,
    /// `Surface.keyCallback`) and so must never destroy
    /// anything itself: it posts WM_GHOSTTY_DESTROY and returns. That is also
    /// why a `.closed` InputEffect leaves `self` valid in `keyEvent`.
    ///
    /// `*Surface` rather than `*const`: the core calls this through a mutable
    /// `rt_surface` (`CoreSurface.close`).
    pub fn close(self: *Surface, process_alive: bool) void {
        if (self.app.terminating) return;

        // A second WM_CLOSE while the prompt below is up, or a close_window
        // binding after the teardown was already posted.
        if (self.closing) return;
        self.closing = true;

        var question: Question = .{};
        self.asking = true;
        defer self.asking = false;
        if (process_alive and !confirm(self.app, self.hwnd, self.closePrompt(&question), .ok)) {
            // `self` is still valid: `confirm` raises `prompt_depth`, so no
            // teardown can run inside its modal loop: destroyPosted defers,
            // and so does the session's end (`App.endSession`), the only
            // other that destroys a surface window.
            self.closing = false;
            return;
        }

        self.postDestroy();
    }

    /// What the prompt before this terminal closes says. The core asks for
    /// a read-only terminal before it looks at its command
    /// (`CoreSurface.needsConfirmQuit`), so once the command has exited
    /// that is the only reason, and the prompt says the terminal is
    /// read-only; otherwise it says a process is still running in it. The
    /// core's actions tell this runtime both (`readonly`,
    /// `show_child_exited`).
    fn closePrompt(self: *const Surface, question: *Question) win32.LPCWSTR {
        // GTK has no prompt of this kind to take the words from, so it is
        // in the source's only.
        if (self.overlays.readonly.on and self.overlays.child_exited.exited)
            return L("This terminal is read-only. Close it anyway?");
        return question.text("Close Split?", "The currently running process in this split will be terminated.");
    }

    pub const RenderTarget = struct {
        /// The render window, or this terminal's own if there is none.
        hwnd: win32.HWND,
        /// Whether with alpha (`render_alpha`).
        alpha: bool,
        /// `render_changes` as it was read with them.
        changes: u32,
    };

    /// Where the renderer is to present, and whether with alpha, through
    /// a swap chain DWM composes with what is behind the window, rather
    /// than opaque: true while its render window was made for a
    /// transparent frame. A renderer that cannot make the swap chain
    /// asked for presents opaque all the same (`renderer.D3D11`), and says
    /// so itself. From any thread; the renderer takes it instead
    /// (`takeRenderTarget`).
    pub fn renderTarget(self: *Surface) RenderTarget {
        self.render_lock.lockUncancelable(global.io());
        defer self.render_lock.unlock(global.io());
        return self.renderTargetLocked();
    }

    /// `renderTarget`, for the renderer that is to present there from
    /// now on (`render_taken`). Render thread.
    pub fn takeRenderTarget(self: *Surface) RenderTarget {
        self.render_lock.lockUncancelable(global.io());
        defer self.render_lock.unlock(global.io());
        const target = self.renderTargetLocked();
        self.render_taken = target.hwnd;
        return target;
    }

    fn renderTargetLocked(self: *const Surface) RenderTarget {
        return .{
            .hwnd = self.render_hwnd orelse self.hwnd,
            .alpha = self.render_alpha,
            .changes = self.render_changes.load(.monotonic),
        };
    }

    /// Set where the renderer is to present (`renderTarget`), and wake
    /// it to follow (`render_changes`), whether or not a config reaches
    /// it. A render window replaced before the renderer took it is
    /// destroyed here. This thread only.
    pub fn setRenderTarget(self: *Surface, hwnd: ?win32.HWND, alpha: bool) void {
        const unused: ?win32.HWND = unused: {
            self.render_lock.lockUncancelable(global.io());
            defer self.render_lock.unlock(global.io());
            const old = self.render_hwnd;
            self.render_hwnd = hwnd;
            self.render_alpha = alpha;
            _ = self.render_changes.fetchAdd(1, .release);
            const o = old orelse break :unused null;
            break :unused if (o != hwnd and o != self.render_taken) o else null;
        };
        // After the lock: the renderer can no longer take it, as it takes
        // only `render_hwnd`.
        if (unused) |o| _ = win32.DestroyWindow(o);
        const cs = self.liveCore() orelse return;
        // The tests' live cores have no renderer thread.
        if (builtin.is_test) {
            test_render_wakes += 1;
            return;
        }
        cs.renderer_thread.wakeup.notify() catch |err|
            log.warn("error waking the renderer to follow its window err={}", .{err});
    }

    /// For tests: the wakes `setRenderTarget` gave a live core.
    pub var test_render_wakes: if (builtin.is_test) usize else void =
        if (builtin.is_test) 0 else {};

    /// From the render thread, once it presents elsewhere: `old`, the
    /// render window it left, is to be destroyed on this thread
    /// (WM_GHOSTTY_RENDER_LEFT). Until then nothing presents to it.
    /// Whether it was posted; the renderer keeps it to post again if not.
    pub fn renderLeft(self: *const Surface, old: win32.HWND) bool {
        if (win32.PostMessageW(self.hwnd, WM_GHOSTTY_RENDER_LEFT, 0, @bitCast(@intFromPtr(old))).toBool()) return true;
        log.warn("cannot hand a render window back hwnd={x} err={}", .{ @intFromPtr(old), win32.GetLastError() });
        return false;
    }

    /// The Direct3D 11 device has no options: each renderer creates its
    /// own device for this window.
    pub fn renderDeviceOptions(self: *const Surface) !renderer.Device.Options {
        _ = self;
        return .{};
    }

    /// The ratio of this window's DPI to the Windows reference DPI of 96.
    pub fn getContentScale(self: *const Surface) !apprt.ContentScale {
        const scale: f32 = @as(f32, @floatFromInt(self.dpi())) /
            @as(f32, @floatFromInt(win32.USER_DEFAULT_SCREEN_DPI));
        return .{ .x = scale, .y = scale };
    }

    /// This window's DPI (`Window.dpiOf`).
    fn dpi(self: *const Surface) u32 {
        return Window.dpiOf(self.app, self.hwnd);
    }

    /// Client area in physical pixels.
    pub fn getSize(self: *const Surface) !apprt.SurfaceSize {
        var rect: win32.RECT = undefined;
        if (!win32.GetClientRect(self.hwnd, &rect).toBool()) {
            return App.Error.Win32CallFailed;
        }

        return .{
            .width = @intCast(@max(0, rect.right - rect.left)),
            .height = @intCast(@max(0, rect.bottom - rect.top)),
        };
    }

    /// The pointer position of the mouse event being delivered, in client
    /// device pixels: the last position given to cursorPosCallback, or
    /// `Mouse.outside`. Negative values mean "outside the viewport" to
    /// `Surface.cursorPosCallback` and are passed through unclamped.
    ///
    /// Cached rather than read live, because the core reads a button or
    /// wheel event's position back through here (`Surface.scrollCallback`,
    /// `Surface.mouseButtonCallback`) after the live pointer may have moved
    /// on. After a leave, a live read would also give a point beyond the
    /// window, which the core clamps to an edge cell instead of treating as
    /// outside. The embedded runtime caches it the same way.
    pub fn getCursorPos(self: *const Surface) !apprt.CursorPos {
        return self.mouse.pos;
    }

    /// The program's title, for the core (CSI 21 t): never the user's
    /// override, as GTK's `getTitle` is not.
    pub fn getTitle(self: *Surface) ?[:0]const u8 {
        return self.title;
    }

    /// The title shown for the terminal: the user's from its title prompt,
    /// else the program's, as GTK's `getEffectiveTitle`.
    pub fn effectiveTitle(self: *const Surface) ?[:0]const u8 {
        return self.title_override orelse self.title;
    }

    /// Windows has exactly one system clipboard, and no X11-style primary
    /// selection. The selection clipboard is the app's own, held in memory
    /// (`clipboard.Selection`), as the macOS app has one private to it.
    pub fn supportsClipboard(
        self: *const Surface,
        clipboard_type: apprt.Clipboard,
    ) bool {
        _ = self;
        return switch (clipboard_type) {
            .standard, .selection => true,
            .primary => false,
        };
    }

    pub fn clipboardRequest(
        self: *Surface,
        clipboard_type: apprt.Clipboard,
        state: apprt.ClipboardRequest,
    ) !apprt.ClipboardReadResult {
        // The core routes OSC 52 writes straight to setClipboard; they
        // never reach this function (`Surface.startClipboardRequest`).
        if (state == .osc_52_write) return .unsupported;

        // Parked for `undo`, it shows nowhere: nothing could own a prompt,
        // and nobody sees what would read the clipboard. A Kitty request
        // is denied, which answers it once, as a prompt refused does;
        // `.unsupported` would tell the program that Windows has no
        // clipboard. The others have no answer to give, and a paste
        // binding is then passed on as not performed.
        if (self.parked) switch (state) {
            .kitty_read, .kitty_write => {
                self.denyClipboard(state);
                return .started;
            },
            else => return .unsupported,
        };

        // A clipboard Windows has not. The core answers a Kitty request
        // for it with ENOSYS, as the protocol lists for a clipboard the
        // terminal does not have, so this comes before one is handed over.
        if (!self.supportsClipboard(clipboard_type)) return .unsupported;

        switch (state) {
            .kitty_read => |kitty| return self.kittyRead(clipboard_type, state, kitty),

            // A write carries what it writes, which the core gives to
            // `setClipboard` once it is allowed, as GTK's
            // `completeKittyWrite` does.
            .kitty_write => {
                self.completeKitty(state, .{});
                return .started;
            },

            .paste, .osc_52_read, .list => {},
            .osc_52_write => unreachable, // Returned above.
        }

        const alloc = self.app.core_app.alloc;

        // A paste event lists each type a program could read
        // (`readClipboard`), as GTK and macOS list theirs.
        if (state == .list) {
            var arena: std.heap.ArenaAllocator = .init(alloc);
            defer arena.deinit();
            // Nothing to read is no paste event, so a performable paste
            // binding passes its key on, as when there is no text to paste;
            // so is a clipboard another program holds open (logged), as for
            // a paste (`readClipboardText`).
            const found = if (clipboard_type == .selection)
                try self.app.selection.read(arena.allocator(), &.{}, true)
            else
                readClipboard(arena.allocator(), self.hwnd, &.{}, true) catch |err| switch (err) {
                    error.Win32CallFailed => return .unavailable,
                    else => |e| return e,
                };
            if (found.available().len == 0) return .unavailable;
            try self.completeClipboard(state, .{ .available = found.available() });
            return .started;
        }

        // A copy of the selection's text: `completePaste` may ask first,
        // and a selection in another window would replace it meanwhile.
        const text = if (clipboard_type == .selection)
            try alloc.dupe(u8, self.app.selection.text() orelse return .unavailable)
        else
            (try readClipboardText(alloc, self.hwnd)) orelse return .unavailable;
        defer alloc.free(text);

        try self.completePaste(state, text, false);
        return .started;
    }

    /// A Kitty clipboard read (OSC 5522): read the types it asks for, and
    /// the listing if it asks, then complete it with them (`completeKitty`).
    ///
    /// Until this answers `.started` the core owns the request, and answers
    /// and destroys it for any other answer: EIO for an error, which is
    /// what a clipboard another program holds open gives (logged), and an
    /// empty success, asked of nobody, for `.unavailable`, which is what
    /// nothing read and nothing listed gives, since that discloses nothing
    /// (`Surface.kittyClipboardRead`). The clipboard is closed before
    /// `completeKitty` can ask (`readClipboard`); what was read is in an
    /// arena on this frame, which the modal prompt keeps alive.
    fn kittyRead(
        self: *Surface,
        clipboard_type: apprt.Clipboard,
        state: apprt.ClipboardRequest,
        kitty: *apprt.ClipboardRequest.KittyRead,
    ) !apprt.ClipboardReadResult {
        var arena: std.heap.ArenaAllocator = .init(self.app.core_app.alloc);
        defer arena.deinit();
        const alloc = arena.allocator();

        const mimes = try alloc.alloc([]const u8, kitty.mimes.len);
        for (kitty.mimes, mimes) |mime, *m| m.* = mime;
        const found = if (clipboard_type == .selection)
            try self.app.selection.read(alloc, mimes, kitty.list)
        else
            try readClipboard(alloc, self.hwnd, mimes, kitty.list);
        if (found.contents().len == 0 and found.available().len == 0) return .unavailable;
        self.completeKitty(state, .{
            .contents = found.contents(),
            .available = found.available(),
        });
        return .started;
    }

    /// Complete a Kitty clipboard request handed over to this runtime
    /// (`.started`), asking first when the core will not complete it
    /// unasked, as GTK's `kittyReadFinish` and `completeKittyWrite` do,
    /// with a prompt that shows what it would read or write
    /// (`ClipboardDialog`). Allow with its box checked keeps a session
    /// grant for the request's password (`CompleteClipboard.remember`).
    ///
    /// The core consumes the request, destroying it and the arena it lives
    /// in, for every outcome but `error.UnauthorizedPaste`, its errors
    /// included (`Surface.completeClipboardRequest`), and so does
    /// `denyClipboardRequest`. So this answers the request exactly once and
    /// returns no error: its caller answers `.started` whatever happens, and
    /// an error would have the core destroy and answer it a second time.
    ///
    /// After Allow it sends `complete` as it was shown, not what the
    /// clipboard holds by then, as macOS does.
    fn completeKitty(self: *Surface, state: apprt.ClipboardRequest, complete: CoreSurface.CompleteClipboard) void {
        self.completeClipboard(state, complete) catch |err| switch (err) {
            error.UnauthorizedPaste => switch (if (self.canAsk()) ClipboardDialog.ask(
                self.app,
                self.hwnd,
                self.window,
                state,
                complete.contents,
            ) else .deny) {
                .deny => self.denyClipboard(state),
                .allow, .allow_and_remember => |answer| {
                    var allowed = complete;
                    allowed.confirmed = true;
                    allowed.remember = answer == .allow_and_remember;
                    self.completeClipboard(state, allowed) catch |e|
                        log.warn("unable to complete an allowed Kitty clipboard request err={}", .{e});
                },
            },
            else => log.warn("unable to complete a Kitty clipboard request err={}", .{err}),
        };
    }

    /// For tests: the errors `test_clipboard_core` may return, which the
    /// core's `completeClipboardRequest` can.
    pub const TestClipboardError = std.mem.Allocator.Error || error{ UnsafePaste, UnauthorizedPaste };

    /// For tests: what stands in for the core's `completeClipboardRequest`
    /// in `completeClipboard`, where a test's terminal has no core.
    pub var test_clipboard_core: if (builtin.is_test) ?*const fn (
        *Surface,
        apprt.ClipboardRequest,
        CoreSurface.CompleteClipboard,
    ) TestClipboardError!void else void = if (builtin.is_test) null else {};

    /// Complete `state` with `complete` in the core.
    fn completeClipboard(self: *Surface, state: apprt.ClipboardRequest, complete: CoreSurface.CompleteClipboard) !void {
        if (builtin.is_test) if (test_clipboard_core) |stand_in| return stand_in(self, state, complete);
        return self.core_surface.completeClipboardRequest(state, complete);
    }

    /// For tests: what stands in for the core's `denyClipboardRequest` in
    /// `denyClipboard`.
    pub var test_clipboard_deny: if (builtin.is_test) ?*const fn (*Surface, apprt.ClipboardRequest) void else void =
        if (builtin.is_test) null else {};

    /// Deny `state` in the core, which answers and consumes it.
    fn denyClipboard(self: *Surface, state: apprt.ClipboardRequest) void {
        if (builtin.is_test) if (test_clipboard_deny) |stand_in| return stand_in(self, state);
        self.core_surface.denyClipboardRequest(state);
    }

    /// Hand `text` to the core for `state`, a clipboard request or a drop
    /// (`dropFiles`), asking first when the core finds it unsafe or
    /// unauthorized, as GTK's `paste` does, or when `ask` (a drop the core
    /// cannot tell is unsafe, `drop.asks`).
    fn completePaste(self: *Surface, state: apprt.ClipboardRequest, text: []const u8, ask: bool) !void {
        const contents: []const terminal.clipboard.Content = &.{.{
            .mime = text_mime,
            .data = text,
        }};

        if (ask) return self.confirmPaste(state, contents);
        self.completeClipboard(state, .{
            .contents = contents,
        }) catch |err| switch (err) {
            // The request is still alive in this case and the apprt owns the
            // confirmation flow.
            error.UnsafePaste, error.UnauthorizedPaste => try self.confirmPaste(state, contents),
            else => return err,
        };
    }

    /// Whether the user can be asked about a clipboard request of this
    /// terminal's. Not while its console's program has the window hidden
    /// (`Window.console_hidden`): the question would come over another
    /// window, about one that nobody sees, so what needs an answer is
    /// refused, logged. What the configuration allows is not asked about,
    /// and is done.
    fn canAsk(self: *const Surface) bool {
        if (!self.window.console_hidden) return true;
        log.info("refused a clipboard request that asks: its window is hidden by its program", .{});
        return false;
    }

    /// Paste `contents` for `state` if the user says so, else deny it
    /// (`completePaste`).
    fn confirmPaste(
        self: *Surface,
        state: apprt.ClipboardRequest,
        contents: []const terminal.clipboard.Content,
    ) !void {
        if (!self.canAsk()) return self.denyClipboard(state);
        var question: Question = .{};
        // MessageBoxW runs a nested modal loop. Win32 messages keep
        // pumping, but `core_app.tick` does not (`confirm` raises
        // App.prompt_depth), so the mailbox goes undrained for as long as
        // the prompt is up and renderer and IO output stalls behind it.
        // That is deliberate: a clipboard request runs inside a tick, and
        // the prompt defers any surface teardown dispatched meanwhile
        // (`App.canTearDown`), for a drop too, so `self` is still valid
        // for `completeClipboard` and `denyClipboard` below. The stall goes
        // away when this becomes an in-window prompt driven from the
        // core's own confirmation UI.
        if (confirm(
            self.app,
            self.hwnd,
            clipboardPrompt(state, &question),
            .cancel,
        )) {
            try self.completeClipboard(state, .{
                .contents = contents,
                .confirmed = true,
            });
        } else {
            self.denyClipboard(state);
        }
    }

    /// Told the text a drop pastes and whether it asks first, in tests
    /// only, where a terminal has no core to paste it.
    pub var test_dropped: if (builtin.is_test) ?*const fn (*Surface, []const u8, bool) void else void =
        if (builtin.is_test) null else {};

    /// How many drops have been freed (DragFinish), in tests only.
    pub var test_drops_freed: if (builtin.is_test) usize else void =
        if (builtin.is_test) 0 else {};

    /// WM_DROPFILES: paste the paths of the files dropped on the terminal,
    /// quoted for its shell (`drop.text`), through the paste protection,
    /// as macOS and GTK paste a drop, asking first where that quoting
    /// leaves an unknown shell something to expand (`drop.asks`), unless
    /// `clipboard-paste-protection` is off. Dropped while a prompt is
    /// open, as key and mouse input are (`syncMouse`): its message loop
    /// may have a core frame beneath it, and dispatches a drop posted
    /// before it opened.
    fn dropFiles(self: *Surface, hdrop: win32.HDROP) void {
        const alloc = self.app.core_app.alloc;
        const text = text: {
            // The block comes with the message, to be freed whatever
            // becomes of the drop.
            defer {
                win32.DragFinish(hdrop);
                if (builtin.is_test) test_drops_freed += 1;
            }
            if (!self.app.canReenterCore()) {
                log.info("file drop dropped while a prompt is open", .{});
                return;
            }
            const text = drop.text(alloc, self.shell, hdrop) catch |err| {
                log.warn("unable to read a file drop err={}", .{err});
                return;
            };
            break :text text orelse return;
        };
        defer alloc.free(text);
        self.pasteDrop(text, drop.asks(self.shell, text));
    }

    /// Paste `text`, which was dropped on the terminal, asking first when
    /// the core finds it unsafe, as for any paste, or when `ask` (files
    /// whose quoting leaves an unknown shell something to expand,
    /// `drop.asks`), unless `clipboard-paste-protection` is off.
    fn pasteDrop(self: *Surface, text: []const u8, ask: bool) void {
        if (builtin.is_test) if (test_dropped) |seen| seen(self, text, ask);
        const live = self.liveCore() orelse return;
        self.completePaste(.{ .paste = .standard }, text, ask and live.config.clipboard_paste_protection) catch |err|
            log.warn("unable to paste a drop err={}", .{err});
    }

    /// Keep `dropped`, which the drop target read from a drop
    /// (`DropTarget.Target`), and paste it once the drop has returned to
    /// the program it came from (WM_GHOSTTY_DROP, `pasteDropped`): that
    /// program waits for the drop to return, and a paste may ask first.
    /// On success the text is the terminal's to free.
    pub fn queueDrop(self: *Surface, dropped: DropTarget.Dropped) error{ OutOfMemory, PostFailed }!void {
        try self.dropped.append(self.app.core_app.alloc, dropped);
        if (!win32.PostMessageW(self.hwnd, WM_GHOSTTY_DROP, 0, 0).toBool()) {
            _ = self.dropped.pop();
            return error.PostFailed;
        }
    }

    /// WM_GHOSTTY_DROP, of which `queueDrop` posts one for each drop:
    /// paste the oldest drop kept. Dropped while a prompt is open, as
    /// `dropFiles` drops its own: one may have opened since the drop was
    /// taken.
    fn pasteDropped(self: *Surface) void {
        if (self.dropped.items.len == 0) return;
        const alloc = self.app.core_app.alloc;
        const next = self.dropped.orderedRemove(0);
        defer alloc.free(next.text);
        if (!self.app.canReenterCore()) {
            log.info("drop dropped while a prompt is open", .{});
            return;
        }
        self.pasteDrop(next.text, next.ask);
    }

    /// The terminal is going, with its window (WM_DESTROY) or without
    /// (`App.surfaceDestroyed`, for a frame that could not be destroyed):
    /// its drop target goes, and what was dropped and not pasted. Doing
    /// it twice does nothing more.
    pub fn dropTeardown(self: *Surface) void {
        DropTarget.revoke(self);
        const alloc = self.app.core_app.alloc;
        for (self.dropped.items) |d| alloc.free(d.text);
        self.dropped.clearAndFree(alloc);
    }

    /// Write `contents` to the clipboard, the first of each type Windows has
    /// a format for, as `writeClipboard` (clipboard.zig) puts them: a copy
    /// gives the HTML with `copy_to_clipboard:html`, and with `:mixed`, the
    /// default, the text too; a Kitty clipboard write gives whatever types
    /// the program sends. A write that asks first (`confirm_write`) writes
    /// the text alone, as GTK and macOS do after their prompts. A write with
    /// no type to write fails without asking and leaves the clipboard as it
    /// was, so a Kitty write is answered with EIO rather than DONE. GTK and
    /// macOS write every type they are given; the types Windows has no format
    /// for are logged and left out.
    ///
    /// `confirm` means the configuration asked for the write to be approved by
    /// the user. This runtime has no in-window prompt, so it uses a modal
    /// MessageBoxW rather than writing unasked -- crude, but it does not
    /// quietly drop the user's configured safeguard.
    pub fn setClipboard(
        self: *Surface,
        clipboard_type: apprt.Clipboard,
        contents: []const apprt.ClipboardContent,
        confirm_write: bool,
    ) !void {
        if (!self.supportsClipboard(clipboard_type)) return;
        // As for a read (`clipboardRequest`).
        if (self.parked) return;

        // The app's own (`clipboard.Selection`), under the same rules: a
        // write with nothing to hold fails without asking, and after a
        // prompt the text alone is held.
        if (clipboard_type == .selection) {
            if (!ClipboardSelection.holds(contents, confirm_write)) {
                log.info("selection clipboard write had nothing to hold", .{});
                return error.NothingWritable;
            }
            if (confirm_write and !self.confirmWrite()) return;
            return self.app.selection.set(contents, confirm_write);
        }

        // After a prompt, the text alone, as GTK and macOS write it.
        const reps: ClipboardReps = .of(contents, confirm_write);
        if (reps.len == 0) {
            log.info("clipboard write had no type Windows has a format for", .{});
            return error.NothingWritable;
        }

        if (confirm_write and !self.confirmWrite()) return;

        // An error when nothing could be written: the core must not believe
        // a copy landed when it did not.
        const written = try clipboardWrite(self.app.core_app.alloc, self.hwnd, reps);
        // As GTK's window, which is told of the write its surface made.
        if (AppNotice.Message.ofWrite(&self.app.config, clipboard_type, written)) |message| {
            AppNotice.show(self.window.noticeTarget(self), message);
        }
    }

    /// Ask whether the program may write to the clipboard (`setClipboard`).
    fn confirmWrite(self: *Surface) bool {
        if (!self.canAsk()) return false;
        var question: Question = .{};
        return confirm(self.app, self.hwnd, clipboardPrompt(.osc_52_write, &question), .cancel);
    }

    /// The console handed off for this terminal, if any: the core shows
    /// it in place of starting the command (`termio.Exec.Config.handoff`),
    /// and owns it from here.
    pub fn takeHandoff(self: *Surface) ?termio.Exec.Handoff {
        const slot = self.handoff orelse return null;
        defer slot.* = null;
        return slot.*;
    }

    /// The frame, for the core to give the console host as the owner of
    /// its console's window (`termio.Exec.Config.owner`). A terminal that
    /// changes frames says so with `CoreSurface.ownerCallback`
    /// (`Window.setFrame`).
    pub fn consoleOwner(self: *const Surface) win32.HWND {
        return self.window.hwnd;
    }

    /// The core started the terminal's program, which it does once: its
    /// processes are this terminal's from here.
    pub fn consoleProcesses(self: *Surface, processes: ptypkg.Processes) void {
        assert(self.processes == null);
        self.processes = processes;
        Boost.sync(self.window);
    }

    /// The environment the child process starts from. The caller takes
    /// ownership and then mutates it (`CoreSurface.init`). A terminal made
    /// in the quick terminal has `GHOSTTY_QUICK_TERMINAL=1`, as on GTK and
    /// macOS; `window` is set before the core starts (`create`). Each names
    /// this instance, and its class, while it serves IPC of its own, so
    /// that `ghostty +new-tab` in it reaches this instance
    /// (`IpcClient.instance_env`).
    pub fn defaultTermioEnv(self: *const Surface) !std.process.Environ.Map {
        var env = try global.environMap();
        errdefer env.deinit();
        if (self.window.quick) try env.put("GHOSTTY_QUICK_TERMINAL", "1");
        const instance: ?IpcClient.Instance = if (self.app.ipc_instance != null) .{
            .pid = std.os.windows.GetCurrentProcessId(),
            .class = self.app.ipc_class,
        } else null;
        try IpcClient.nameInstance(&env, instance);
        return env;
    }

    // ---------------------------------------------------------------------
    // Win32 message handling
    // ---------------------------------------------------------------------

    /// What `showProgress` has to know beside `progress`.
    pub const ProgressShown = struct {
        /// Whether the report that left `progress` gave a value.
        valued: bool = false,

        /// When a report was last shown, in `progressNow`'s milliseconds,
        /// or null for none yet.
        at: ?u64 = null,

        /// Whether reports wait for `progress_show_timer_id`.
        pending: bool = false,
    };

    /// For tests: the time progress reports are paced with
    /// (`progressNow`), in place of GetTickCount64's. While it is null a
    /// test's reports are not paced at all, so that the tests of where
    /// progress shows need no clock.
    pub var test_progress_now: if (builtin.is_test) ?u64 else void = if (builtin.is_test) null else {};

    /// For tests: the timer a held-back report waits for cannot be set.
    pub var test_progress_timer_fails: if (builtin.is_test) bool else void = if (builtin.is_test) false else {};

    /// For tests: how often `showProgress` ran.
    pub var test_progress_shows: if (builtin.is_test) usize else void = if (builtin.is_test) 0 else {};

    /// For tests: the time the lapse timer was last set for
    /// (`setLapseTimer`), in milliseconds.
    pub var test_progress_lapse_ms: if (builtin.is_test) ?u32 else void = if (builtin.is_test) null else {};

    /// `.progress_report`: take the program's report, and show it on the
    /// terminal's progress bar (`ProgressBar`), and on the window's taskbar
    /// button if this terminal has the window's focus. As on GTK, a report
    /// with no newer one lapses after 15 seconds, for a program that
    /// stalls or exits without removing it, and with
    /// `progress-style = false` a report removes what was shown instead.
    ///
    /// The report shows now if none has shown for `progress_interval_ms`,
    /// and otherwise when that time is up, as the latest of those that
    /// followed. A program can report as fast as it can print, and
    /// showing a report places the terminal's overlays, sets a timer and
    /// calls the taskbar, a quarter of a millisecond in all: 2 MiB of
    /// reports took 46 seconds to get through. A single report still
    /// shows at once.
    pub fn reportProgress(self: *Surface, report: terminal.osc.Command.ProgressReport) void {
        const style = self.app.config.@"progress-style";
        self.progress.update(if (style) report else .{ .state = .remove });
        self.progress_shown.valued = style and report.progress != null;

        const now = progressNow();
        if (self.progress.state != .none) {
            self.progress_expires = (now orelse win32.GetTickCount64()) + progress_timeout_ms;
        }
        if (self.progress_shown.pending) return;
        if (now) |t| {
            if (self.progress_shown.at) |at| {
                const since = t -| at;
                // Without a timer the report shows now, rather than
                // never.
                const fails = if (builtin.is_test) test_progress_timer_fails else false;
                if (since < progress_interval_ms and !fails and win32.SetTimer(
                    self.hwnd,
                    progress_show_timer_id,
                    @intCast(progress_interval_ms - since),
                    null,
                ) != 0) {
                    self.progress_shown.pending = true;
                    return;
                }
            }
        }
        self.showProgress(now);
    }

    /// The time progress reports are paced with, in milliseconds, or null
    /// for no pacing (`test_progress_now`).
    fn progressNow() ?u64 {
        if (builtin.is_test) return test_progress_now;
        return win32.GetTickCount64();
    }

    /// `progress_show_timer_id` fired: show the progress as the reports
    /// since the last one shown left it.
    fn progressShowTimer(self: *Surface) void {
        _ = win32.KillTimer(self.hwnd, progress_show_timer_id);
        if (!self.progress_shown.pending) return;
        self.progress_shown.pending = false;
        self.showProgress(progressNow());
    }

    /// Show `progress` where it shows, and set the timer it lapses at.
    fn showProgress(self: *Surface, now: ?u64) void {
        if (builtin.is_test) test_progress_shows += 1;
        self.progress_shown.at = now;
        if (self.progress.state == .none) {
            _ = win32.KillTimer(self.hwnd, progress_timer_id);
        } else {
            // Replaces the timer a previous report set. Reports held
            // back since moved `progress_expires` on, which
            // `progressTimer` then waits out.
            self.setLapseTimer(now orelse win32.GetTickCount64());
        }
        ProgressBar.set(self, self.progress_shown.valued);
        if (self.window.tab().focused == self) self.window.showProgress();
    }

    /// The progress timer's WM_TIMER. One already queued can arrive after
    /// a newer report set the timer again, and reports held back do not
    /// set it, so only progress that has lapsed is removed, and the
    /// timer otherwise waits for the time that is left.
    fn progressTimer(self: *Surface) void {
        const now = progressNow() orelse win32.GetTickCount64();
        if (now < self.progress_expires) return self.setLapseTimer(now);
        self.reportProgress(.{ .state = .remove });
    }

    /// Set the progress timer for what is left at `now` until
    /// `progress_expires`, in place of what it was set for.
    fn setLapseTimer(self: *Surface, now: u64) void {
        const left: u32 = @intCast(@max(self.progress_expires -| now, 1));
        if (builtin.is_test) test_progress_lapse_ms = left;
        if (win32.SetTimer(self.hwnd, progress_timer_id, left, null) == 0) {
            log.warn("SetTimer failed, progress will not lapse err={}", .{win32.GetLastError()});
        }
    }

    /// `.desktop_notification`: a toast for this terminal, with its title in
    /// a smaller line, as macOS shows it, which a click brings forward
    /// (`App.notificationClicked`), and which goes as macOS and GTK remove
    /// it (`DesktopNotifications`). False if it could not be shown.
    pub fn notify(self: *Surface, title: []const u8, body: []const u8) bool {
        const notifier = self.app.notifierFor() orelse return false;
        return self.notifications.send(
            self.app.core_app.alloc,
            notifier,
            self.hwnd,
            .{ .title = title, .body = body, .attribution = self.effectiveTitle() },
            self.app.nextToastTag(),
            self.focused,
            win32.GetTickCount64(),
        );
    }

    /// `.command_finished`: the bell, a toast, or both, for a command the
    /// shell marked, as GTK's rule decides (`commandFinishedReply`). The
    /// bell is the one BEL rings (`ringBell`), and the toast says how
    /// the command ended and how long it took. The next command to finish
    /// clears `notify_next_command`, whether it then notifies or not, as
    /// GTK's does. False only if a toast was asked for and could not be
    /// shown.
    pub fn commandFinished(self: *Surface, value: apprt.action.CommandFinished) bool {
        const next = self.notify_next_command;
        self.notify_next_command = false;
        const reply = commandFinishedReply(&self.app.config, value.duration, self.focused, next);
        if (reply.bell) self.ringBell();
        if (!reply.notify) return true;
        var buf: [command_body_max]u8 = undefined;
        const text = commandFinishedText(&buf, value);
        return self.notify(text.title, text.body);
    }

    /// The terminal's bell: BEL (`.ring_bell`) or a finished command
    /// (`commandFinished`), as GTK's `setBellRinging(true)`. What
    /// `bell-features` does for every bell happens each time (`App.bell`);
    /// then, if the terminal does not have the focus, it rings
    /// (`bell_ringing`) until it gets it or any mouse button is pressed
    /// over it. With the focus it does not ring, as there is nothing to
    /// draw the user to. GTK also stops it on a key the core takes; here
    /// the core takes keys only from a terminal with the focus, which
    /// stopped it already. A binding typed into its search bar or the
    /// command palette is performed as an action (overlay_keys.zig), as
    /// GTK's accelerators are, which does not stop it there either.
    pub fn ringBell(self: *Surface) void {
        self.app.bell(self.window);
        if (!self.focused) self.setBellRinging(true);
    }

    /// A click on this terminal, or on its drag handle, that only moves
    /// the focus here: MA_ACTIVATEANDEAT, its WM_MOUSEACTIVATE answer,
    /// with the focus given; null when the focus is here already and the
    /// click is the terminal's (or the handle's).
    pub fn clickFocus(self: *Surface) ?win32.LRESULT {
        // A click on an inactive window only activates it, as on macOS:
        // it must not clear the selection, move the prompt cursor, or
        // reach a program that reads the mouse. The button-up that may
        // follow is dropped by mouseButton, because the press was never
        // recorded. The terminal clicked is the one the activation gives
        // the focus (the frame's WM_SETFOCUS).
        if (win32.GetActiveWindow() != self.window.hwnd) {
            // The terminal itself, not its search field.
            self.search_bar.field_focus = false;
            self.window.setFocused(self);
            return win32.MA_ACTIVATEANDEAT;
        }

        // In an active window with the focus elsewhere in it, the click
        // only moves the focus here, and is consumed as macOS consumes a
        // click that moves the focus between splits
        // (`localEventLeftMouseDown` in SurfaceView_AppKit.swift).
        if (win32.GetFocus() != self.hwnd) {
            _ = win32.SetFocus(self.hwnd);
            return win32.MA_ACTIVATEANDEAT;
        }
        return null;
    }

    /// Set `bell_ringing`, and show it where it changed.
    fn setBellRinging(self: *Surface, ringing: bool) void {
        if (self.bell_ringing == ringing) return;
        self.bell_ringing = ringing;
        self.showBell();
    }

    /// Show `bell_ringing` as `bell-features` asks, which may have changed
    /// (`App.configChange`): in its tab's label and its window's caption,
    /// if it is its tab's focused terminal, which GTK's tab takes its
    /// title from (`Window.shownTitle`); its border; and on its window's
    /// taskbar button (BellBadge.zig).
    pub fn showBell(self: *Surface) void {
        if (self.window.tabOf(self)) |t| {
            if (t.focused == self) {
                self.window.bar.invalidate();
                if (t == self.window.tab()) _ = self.window.showTitle();
            }
        }
        BellBorder.set(self, self.bell_ringing and self.app.config.@"bell-features".border);
        BellBadge.sync(self.window);
    }

    /// Remove the terminal's toasts, shown or kept in the notification
    /// center: when it gains the focus or closes, as macOS and GTK do.
    pub fn clearNotifications(self: *Surface) void {
        self.notifications.clear(self.app.notifier, self.hwnd);
    }

    /// Remember the title for `getTitle`, and show it as the window's
    /// caption if this is its focused terminal: a window is titled after
    /// its focused terminal (`Window.setFocused`), so another terminal's
    /// shows once it gets the focus. Returns false if the title could not
    /// be stored or shown, which is what `.set_title` reports. While the
    /// user's title is set (`title_override`), it is what stays shown.
    ///
    /// The core validates only OSC titles; one from the `title` config, a
    /// keybinding or a command's argv[0] can be any bytes. Invalid UTF-8 is
    /// shown as U+FFFD, as macOS does, and the title is stored as given.
    pub fn setTitle(self: *Surface, title: [:0]const u8) bool {
        const alloc = self.app.core_app.alloc;
        const copy = alloc.dupeSentinel(u8, title, 0) catch |err| {
            log.warn("failed to store the window title err={}", .{err});
            return false;
        };
        if (self.title) |old| alloc.free(old);
        self.title = copy;
        return self.showTitleChange(.program);
    }

    /// `.pwd`: the working directory the shell reported, copied since the
    /// core frees `path` when this returns; empty for none. Returns false
    /// if it could not be stored, and the one before is then kept.
    pub fn setPwd(self: *Surface, path: []const u8) bool {
        const alloc = self.app.core_app.alloc;
        // The same one again changes nothing: zsh's integration reports
        // its directory at every prompt, moved or not, and each would
        // set the caption again for nothing.
        if (std.mem.eql(u8, self.pwd orelse "", path)) return true;
        const copy: ?[]u8 = if (path.len == 0) null else alloc.dupe(u8, path) catch |err| {
            log.warn("failed to store the working directory err={}", .{err});
            return false;
        };
        if (self.pwd) |old| alloc.free(old);
        self.pwd = copy;
        // The tab overview filters by it.
        if (self.window.overview.hwnd) |hwnd| _ = win32.InvalidateRect(hwnd, null, .FALSE);
        // The caption shows it under `window-subtitle`, for the focused
        // terminal of the tab shown, paced as a program's title is but
        // apart from it (`Window.directoryChanged`). With the option off
        // the caption is left alone, since setting it again is a message
        // to the taskbar for nothing.
        if (self.app.config.@"window-subtitle" != .false and self.window.tab().focused == self) {
            _ = self.window.directoryChanged();
        }
        return true;
    }

    /// The title from the terminal's title prompt (`TitleDialog.commit`):
    /// shown in place of the program's wherever the terminal's title shows,
    /// or, when empty, the program's again, as GTK's `titleDialogSet`.
    /// Returns false if it could not be stored or shown.
    pub fn setTitleOverride(self: *Surface, title: []const u8) bool {
        const alloc = self.app.core_app.alloc;
        const copy: ?[:0]u8 = if (title.len == 0) null else alloc.dupeSentinel(u8, title, 0) catch |err| {
            log.warn("failed to store the terminal's title err={}", .{err});
            return false;
        };
        if (self.title_override) |old| alloc.free(old);
        self.title_override = copy;
        return self.showTitleChange(.user);
    }

    /// Show the terminal's title (`effectiveTitle`) where it changed: its
    /// tab's label, if it is the focused terminal of its tab, and its
    /// window's caption, if it is the focused terminal of the tab shown.
    /// The user's own change shows at once; a program's no more often
    /// than `Window.titleChanged` allows.
    fn showTitleChange(self: *Surface, from: enum { program, user }) bool {
        const change: Window.TitleChange = .{
            // A tab's label shows its focused terminal's title, unless
            // the tab has one of its own; any other title changes no
            // label, as on GTK, whose tab binds only its active
            // surface's title.
            .label = if (self.window.tabOf(self)) |t|
                t.focused == self and t.title_override == null
            else
                false,
            .caption = self.window.tab().focused == self,
        };
        return switch (from) {
            .program => self.window.titleChanged(change),
            .user => self.window.showTitleChange(change),
        };
    }

    /// WM_CLOSE sent to this window: it closes alone. Windows sends the
    /// title bar button's, Alt+F4's and the window menu's to the frame
    /// (`Window.requestClose`).
    pub fn requestClose(self: *Surface) void {
        if (self.app.terminating) return;
        switch (self.core_state) {
            // CoreSurface.close -> Surface.close applies needsConfirmQuit
            // and posts the teardown.
            .live => self.core_surface.close(),
            // Already going away.
            .stopping, .signalled => {},
            // No core surface, so nothing to confirm or stop: torn down as
            // any close is (`destroyPosted`), which a teardown already
            // running defers.
            .none => if (!self.closing) {
                self.closing = true;
                self.postDestroy();
            },
        }
    }

    /// The frame's WM_SIZE reports whether the window is minimized: a
    /// child window is not resized when its frame is minimized, or restored
    /// at the same size, so it never sees either. The core ignores repeats
    /// (`Surface.occlusionCallback`).
    pub fn occlusionChanged(self: *Surface, visible: bool) void {
        self.shown = visible;
        self.reportOcclusion();
    }

    /// Tell the core and the progress bar whether this terminal can be
    /// seen: its window's layout shows it (`shown`), and the frame
    /// is on the screen (`Window.unseen`). Worked out from both each
    /// time, as GTK does from its two (`updateOcclusion`), and never
    /// passed on from one: a layout of a frame on another virtual
    /// desktop would start its terminals drawing, and the frame's
    /// return would start a hidden tab's.
    pub fn reportOcclusion(self: *Surface) void {
        const visible = self.shown and !self.window.unseen();
        if (builtin.is_test) if (test_occlusion) |seen| seen(self, visible);
        ProgressBar.occlusionChanged(self, visible);
        const core_surface = self.liveCore() orelse return;
        core_surface.occlusionCallback(visible) catch |err|
            log.warn("occlusion callback failed err={}", .{err});
    }

    /// This terminal's window has just been hidden, or its frame has:
    /// ask the renderer to release for it again, as it frees a hidden
    /// window's swap chain buffers. It looks at the window when the
    /// core passes on that the terminal cannot be seen, and that can be
    /// too early or never: a zoom tells its covered terminals before
    /// its batch hides their windows, and the core ignores the report
    /// for a terminal it already has as unseen, as those of a minimized
    /// or cloaked frame are, and all of them while the session is
    /// locked. So call this after the window is hidden and after
    /// `occlusionChanged(false)`, as a tab's hide, a zoom's layout, a
    /// park for `undo` and the quick terminal's hide do.
    pub fn windowHidden(self: *Surface) void {
        if (builtin.is_test) if (test_window_hidden) |seen| seen(self);
        const cs = self.liveCore() orelse return;
        // The tests' live cores have no renderer thread.
        if (builtin.is_test) return;
        _ = cs.renderer_thread.mailbox.push(
            global.io(),
            .{ .release_gpu_resources = {} },
            .{ .forever = {} },
        );
        cs.renderer_thread.wakeup.notify() catch |err|
            log.warn("error waking the renderer for a hidden window err={}", .{err});
    }

    /// Ask the renderer for a copy of a frame, `scale` of this terminal's
    /// size, for the tab overview: `App.render` takes it.
    /// The terminal may be hidden, and is not told that it shows.
    pub fn exportFrame(self: *Surface, scale: f32) void {
        if (builtin.is_test) if (test_export_frame) |seen| seen(self, scale);
        const cs = self.liveCore() orelse return;
        // The tests' live cores have no renderer thread.
        if (!builtin.is_test) cs.exportFrame(scale);
    }

    /// Told each terminal `exportFrame` is called for, in tests only,
    /// where a terminal has no renderer to ask.
    pub var test_export_frame: if (builtin.is_test) ?*const fn (*Surface, f32) void else void =
        if (builtin.is_test) null else {};

    /// Told each terminal `windowHidden` is called for, in tests only,
    /// where a terminal has no renderer to ask.
    pub var test_window_hidden: if (builtin.is_test) ?*const fn (*Surface) void else void =
        if (builtin.is_test) null else {};

    /// Told what `reportOcclusion` reports for each terminal, in tests
    /// only, where a terminal has no core to see it.
    pub var test_occlusion: if (builtin.is_test) ?*const fn (*Surface, bool) void else void =
        if (builtin.is_test) null else {};

    /// Told the DPI `scaleChanged` gives each terminal, in tests only,
    /// where a terminal has no core to see it.
    pub var test_scale_changed: if (builtin.is_test) ?*const fn (*Surface, u16) void else void =
        if (builtin.is_test) null else {};

    /// The frame's WM_DPICHANGED, with the new DPI: a child window gets
    /// none of its own. The frame applies the suggested window rect after
    /// this, which resizes this window synchronously, so the core sees the
    /// scale before the size computed for it.
    pub fn scaleChanged(self: *Surface, new_dpi: u16) void {
        if (builtin.is_test) if (test_scale_changed) |seen| seen(self, new_dpi);
        self.ime.form = null;
        const core_surface = self.liveCore() orelse return;
        const scale = @as(f32, @floatFromInt(new_dpi)) /
            @as(f32, @floatFromInt(win32.USER_DEFAULT_SCREEN_DPI));
        core_surface.contentScaleCallback(.{ .x = scale, .y = scale }) catch |err|
            log.warn("content scale callback failed err={}", .{err});
    }

    /// For tests: the core `coreResize` gives a terminal's sizes to, in
    /// place of a live one, which a test's terminal does not have.
    pub var test_core: if (builtin.is_test) ?*const fn (*Surface) *TestCore else void =
        if (builtin.is_test) null else {};

    /// For tests: what stands in for a terminal's core in `coreResize`:
    /// its size, which `sizeCallback` sets as the core's does.
    pub const TestCore = struct {
        size: renderer.Size,
        /// How many sizes it was given.
        callbacks: usize = 0,

        pub fn sizeCallback(self: *TestCore, size: apprt.SurfaceSize) !void {
            self.callbacks += 1;
            self.size.screen = .{ .width = size.width, .height = size.height };
        }
    };

    /// The terminal's WM_SIZE, at `size`: the core takes it, and the resize
    /// overlay shows the grid it makes if it is new to the core
    /// (`ResizeOverlay.resized`), as GTK's surface schedules its overlay
    /// for each size that changed.
    fn resize(self: *Surface, size: apprt.SurfaceSize) void {
        const grid = self.coreResize(size) orelse return;
        ResizeOverlay.resized(self, grid);
    }

    /// `size` given to the core (`sizeCore`), or null with no live core.
    fn coreResize(self: *Surface, size: apprt.SurfaceSize) ?renderer.GridSize {
        if (builtin.is_test) if (test_core) |stand_in| return sizeCore(stand_in(self), size);
        return sizeCore(self.liveCore() orelse return null, size);
    }

    /// `size` given to `to`, the core (`CoreSurface.sizeCallback`) or its
    /// stand-in in tests: the grid it makes of it, or null for a size it
    /// has already, which it ignores. A failed callback is logged, and the
    /// grid is the core's still, as GTK shows it either way.
    fn sizeCore(to: anytype, size: apprt.SurfaceSize) ?renderer.GridSize {
        if (to.size.screen.equals(.{ .width = size.width, .height = size.height })) return null;
        to.sizeCallback(size) catch |err|
            log.warn("size callback failed err={}", .{err});
        return to.size.grid();
    }

    /// WM_PAINT. The render thread draws and presents on its own; all the
    /// main thread does is clear the update region and ask the core for a
    /// frame.
    fn paint(self: *Surface) void {
        // The update region has to be cleared, or Windows sends WM_PAINT
        // again at once, forever, though nothing here draws. In a
        // transparent frame the region is painted black, under the chain,
        // which clears it too.
        if (self.window.transparent) {
            Transparency.paintTerminal(self.hwnd);
        } else {
            RenderWindow.endPaint(self.hwnd);
        }

        // A paint can arrive from inside CreateWindowExW, before the core
        // surface exists; `Window.show` shows the window only after it does.
        const core_surface = self.liveCore() orelse return;

        // refreshCallback, not CoreSurface.draw: WM_PAINT only needs the
        // render thread woken, as embedded's `ghostty_surface_refresh` does.
        // A synchronous draw from this thread is still allowed, since every
        // renderer must permit `CoreSurface.draw` from the apprt's thread,
        // and is what a live-resize path would use.
        core_surface.refreshCallback() catch |err| {
            log.warn("refresh on paint failed id={x} err={}", .{ core_surface.id, err });
            return;
        };
    }

    fn handleMessage(
        self: *Surface,
        hwnd: win32.HWND,
        msg: win32.UINT,
        wparam: win32.WPARAM,
        lparam: win32.LPARAM,
    ) win32.LRESULT {
        // Until `core_state` is `.live` every handler below keeps the
        // pre-core behaviour. That matters: messages arrive inside
        // CreateWindowExW, long before CoreSurface.init. Callback errors are
        // logged and never propagated; there is no caller to take them.
        switch (msg) {
            win32.WM_CLOSE => {
                self.requestClose();
                return 0;
            },

            WM_GHOSTTY_LINK_REFUSED => {
                // Dropped once the surface is going away: the notice would
                // only hold up the teardown that pumps this message.
                if (self.core_state == .live) {
                    notice(self.app, hwnd, L(
                        "Ghostty did not open this link.\n\n" ++
                            "A link printed by a program is only opened when it is an http, https or mailto link.",
                    ));
                }
                return 0;
            },

            WM_GHOSTTY_RENDER_LEFT => {
                // Only a render window of this terminal's that the
                // renderer left: a handle posted before a teardown may
                // name a window gone since, or one made after. Any
                // process can post it, with no window at all.
                const old: win32.HWND = @as(?win32.HWND, @ptrFromInt(@as(usize, @bitCast(lparam)))) orelse return 0;
                if (old != self.render_hwnd and win32.IsWindow(old).toBool() and win32.GetAncestor(old, win32.GA_PARENT) == self.hwnd)
                    _ = win32.DestroyWindow(old);
                return 0;
            },

            WM_GHOSTTY_DESTROY => {
                // Frees `self` unless deferred; nothing may follow it.
                self.destroyPosted();
                return 0;
            },

            win32.WM_DESTROY => {
                // Every path that destroys a live surface stops the core
                // first (Surface.destroy), so this is only
                // defensive: tear down now, late but in the right order,
                // rather than delete a context the render thread still has
                // current. `.stopping` cannot be seen here: nothing destroys
                // the window while a stop is pumping. Nor can `.signalled`:
                // a terminal is `.signalled` only inside `App.stopCores`,
                // which finishes every one before it returns, and every
                // pump there runs inside a half of a stop, where
                // `teardown_depth` defers any teardown (`destroyPosted`).
                // It is finished here all the same.
                switch (self.core_state) {
                    .live, .signalled => {
                        log.warn("surface window destroyed before its core surface stopped state={t}", .{self.core_state});
                        self.stopCore();
                    },
                    .none, .stopping => {},
                }

                self.dropTeardown();
                self.app.surfaceDestroyed(self);
                return 0;
            },

            win32.WM_SIZE => {
                self.ime.form = null;
                // The render window first, at any size, the core's before
                // it: the renderer's swap chain is sized by it, and a pane
                // laid out at no width or height has a renderer that
                // skips its frames only if the render window is empty too
                // (`renderer.D3D11.surfaceSize`).
                if (self.render_hwnd) |r| RenderWindow.place(r, win32.loword(lparam), win32.hiword(lparam));
                // Visibility is the frame's to report (`occlusionChanged`):
                // this window is never minimized itself.
                switch (SizeChange.init(lparam)) {
                    .empty => {},
                    .resize => |size| self.resize(size),
                }
                return 0;
            },

            win32.WM_TIMER => switch (wparam) {
                progress_timer_id => {
                    self.progressTimer();
                    return 0;
                },
                DesktopNotifications.timer_id => {
                    self.notifications.expire(self.app.notifier, self.hwnd, win32.GetTickCount64());
                    return 0;
                },
                ResizeOverlay.timer_id => {
                    ResizeOverlay.timer(self);
                    return 0;
                },
                AppNotice.timer_id => {
                    AppNotice.timer(self);
                    return 0;
                },
                ProgressBar.timer_id => {
                    ProgressBar.timer(self);
                    return 0;
                },
                FloatingBar.timer_id => {
                    FloatingBar.fired(self);
                    return 0;
                },
                progress_show_timer_id => {
                    self.progressShowTimer();
                    return 0;
                },
                touch_hold_timer_id => {
                    self.touchHeld();
                    return 0;
                },
                else => {},
            },

            win32.WM_SETFOCUS, win32.WM_KILLFOCUS => {
                self.focused = msg == win32.WM_SETFOCUS;
                if (self.focused) {
                    // The terminal, not its search field, has the focus
                    // now, and gets it back (`SearchBar.Bar.focusTarget`).
                    self.search_bar.field_focus = false;
                    self.window.setFocused(self);
                    self.clearNotifications();
                    self.setBellRinging(false);
                }

                if (!self.focused) {
                    // A drag does not survive losing focus (Alt+Tab, a
                    // dialog, the Start menu). The capture may outlive the
                    // focus change, and the button-up then goes to another
                    // window. Releasing it lets syncMouse send the core that
                    // release. Only a Win32 call here: this message is sent,
                    // possibly from inside a core frame (a paste
                    // confirmation taking focus).
                    const dragging = self.mouse.held.count() != 0;
                    if (dragging and self.hasCapture()) _ = win32.ReleaseCapture();

                    // An open composition does not survive it either, but
                    // ending one makes the IME send its messages straight
                    // back into this window procedure.
                    const composing = self.ime.composing or self.preedit == .ime;

                    // Both wait for `App.run` (syncDeferredMouse,
                    // syncDeferredIme). The wakeup makes `run` come round
                    // now, since a sent message does not; otherwise the
                    // release waits for some later message to this thread.
                    if (dragging or composing) self.app.wakeup();
                }
                self.ime.form = null;

                if (self.liveCore()) |core_surface| {
                    core_surface.focusCallback(msg == win32.WM_SETFOCUS) catch |err|
                        log.warn("focus callback failed err={}", .{err});
                }
                return 0;
            },

            win32.WM_IME_SETCONTEXT => {
                // The composition string is drawn as the core's preedit, so
                // the IME must not show its own composition window. The
                // message is still forwarded: the default IME window needs
                // it to activate the context, and keeps the candidate list.
                if (comptime std.log.logEnabled(.debug, .win32)) {
                    log.debug("ime setcontext active={} lang=0x{x}", .{ wparam != 0, inputLanguage() });
                }
                return win32.DefWindowProcW(hwnd, msg, wparam, Ime.setContextLparam(lparam));
            },

            // Not forwarded: DefWindowProcW would open the composition
            // window (start) and turn the result into WM_IME_CHARs and
            // then WM_CHARs (composition), delivering the text twice.
            win32.WM_IME_STARTCOMPOSITION => {
                self.imeStart();
                return 0;
            },
            win32.WM_IME_COMPOSITION => {
                self.imeComposition(lparam);
                return 0;
            },

            // Forwarded, so the default IME window releases what it holds.
            // A change of input language ends a composition too, and the
            // outgoing IME is not required to say so.
            win32.WM_IME_ENDCOMPOSITION, win32.WM_INPUTLANGCHANGE => {
                self.imeEnd();
            },

            // Neither is answered: WM_IME_CHAR only comes from a forwarded
            // WM_IME_COMPOSITION, which never happens here, and the
            // Microsoft IMEs work without WM_IME_REQUEST answers even though
            // they send one (IMR_* in wParam) on nearly every keystroke.
            win32.WM_IME_CHAR, win32.WM_IME_REQUEST => {
                // log.debug("ime message=0x{x} wparam=0x{x}", .{ msg, wparam });
            },

            win32.WM_KEYDOWN,
            win32.WM_SYSKEYDOWN,
            win32.WM_KEYUP,
            win32.WM_SYSKEYUP,
            => {
                // The record of AltGr's Left Ctrl is for the key message
                // that follows it and no other, wherever this one ends.
                const alt_gr_ctrl = self.key_records.takeAltGrCtrl();

                // First, so that a terminal with no core clears it too.
                if (self.app.hotkeyRelease(msg, wparam)) {
                    return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
                }

                // Whatever the key does: a scroll bar that is whole covers
                // what is typed.
                if (msg == win32.WM_KEYDOWN or msg == win32.WM_SYSKEYDOWN) FloatingBar.pressed(self, wparam);

                const core_surface = self.liveCore() orelse
                    return win32.DefWindowProcW(hwnd, msg, wparam, lparam);

                const slot = Ime.scanSlot(lparam);
                const withheld = switch (self.ime.filterKey(msg, wparam, lparam)) {
                    .withhold => return win32.DefWindowProcW(hwnd, msg, wparam, lparam),
                    .deliver => false,
                    .deliver_withheld => true,
                };

                // Dropped while a prompt is open, as mouse input is
                // (`syncMouse`): its message loop may have a core frame
                // beneath it. The prompt disables its owner, which stops
                // the user's keystrokes but not key messages another
                // program posts or sends. Not given their system meaning
                // either, or Alt+F4 would close a window under the prompt.
                // The core never sees the press, so its key-up is withheld.
                if (!self.app.canReenterCore()) {
                    if (keyAction(msg, lparam) == .press) self.ime.swallow_up.set(slot);
                    return 0;
                }

                // The synthetic Left Ctrl of AltGr. The core still sees Ctrl
                // held (GetKeyState) and keyEvent's AltGr rule handles that.
                // Its key record is kept for the Right Alt behind it.
                if (isAltGrFakeCtrl(wparam, lparam)) {
                    var keys: [256]win32.BYTE = undefined;
                    self.key_records.altGrCtrl(
                        @truncate(wparam),
                        lparam,
                        keyAction(msg, lparam),
                        if (win32.GetKeyboardState(&keys).toBool()) &keys else null,
                    );
                    return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
                }

                const mods = currentMods();

                // Alt+Space (Alt alone) opens the window menu, as in every
                // Windows app, unless a binding claims it. The menu must
                // bypass the core entirely: DefWindowProcW opens it from the
                // WM_SYSCHAR ' ' that TranslateMessage posted, so keyEvent
                // must not remove that message either. This has to be
                // decided before keyEvent, not from an `.ignored` result.
                // The key-up is withheld like an IME key's.
                menu: {
                    const vk: win32.UINT = @truncate(wparam);
                    const action = keyAction(msg, lparam);
                    if (!isWindowMenuKey(action, vk, mods)) break :menu;

                    const scan = scanCode(vk, lparam);
                    const bound = core_surface.keyEventIsBinding(.{
                        .action = action,
                        .key = keyFromScan(scan),
                        .mods = mods,
                        .unshifted_codepoint = unshiftedCodepoint(vk, scan),
                    });
                    if (bound != null) break :menu;

                    self.ime.swallow_up.set(slot);
                    return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
                }

                // Alt+numpad entry: TranslateMessage collects the digits and
                // posts the character as WM_CHAR when Alt is released, which
                // reaches strayChar. The digits themselves must not reach the
                // core, or the encoder would send them ahead of the
                // character. The key-up is withheld like an IME key's.
                if (isAltNumpad(keyAction(msg, lparam), @truncate(wparam), mods, withheld)) {
                    self.ime.swallow_up.set(slot);
                    return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
                }

                const result = self.keyEvent(core_surface, msg, wparam, lparam, mods, alt_gr_ctrl);
                // A focus move a binding chose (goto_split), now that the
                // core's key callback has returned and before the next key
                // is read (`Tab.pending_focus`).
                self.app.applyPendingFocus();
                const effect = result catch |err| {
                    log.warn("key callback failed err={}", .{err});
                    return 0;
                };
                return switch (effect) {
                    // `.closed` only posted WM_GHOSTTY_DESTROY (Surface.close),
                    // so `self` is still valid -- but nothing here needs it.
                    .consumed, .closed => 0,
                    // Unhandled keys keep their system meaning: Alt and F10
                    // reach the frame's WM_SYSCOMMAND (suppressed there),
                    // Alt+F4 becomes SC_CLOSE if no binding took it. In
                    // win32-input-mode a key that no binding took is sent
                    // as its record and so is consumed, these included.
                    .ignored => win32.DefWindowProcW(hwnd, msg, wparam, lparam),
                };
            },

            win32.WM_CHAR,
            win32.WM_DEADCHAR,
            win32.WM_SYSCHAR,
            win32.WM_SYSDEADCHAR,
            => {
                // Normally never seen: keyEvent removes the characters its
                // keydown produced. What arrives here came without a keydown
                // to attach it to: a character produced on a key-up (Alt+
                // numpad entry posts its WM_CHAR when Alt is released, and
                // keyEvent collects text only for presses), a character
                // another program posted, or a keydown the core surface did
                // not exist for yet.

                // Alt+Space's WM_SYSCHAR, deliberately left in the queue by
                // the keydown handler: DefWindowProcW passes it to the
                // frame, whose DefWindowProcW turns it into SC_KEYMENU with
                // lParam ' ', which opens the window menu.
                if (msg == win32.WM_SYSCHAR and wparam == ' ') {
                    return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
                }

                // Dropped while a prompt is open, as key messages are.
                if (self.app.canReenterCore()) {
                    if (self.liveCore()) |core_surface| {
                        self.strayChar(core_surface, msg, wparam);
                    }
                }

                // Always handled. For WM_SYSCHAR this is also what stops
                // DefWindowProcW from beeping about a missing menu mnemonic.
                return 0;
            },

            win32.WM_MOUSEMOVE => {
                // Before the core, which may show a link preview: whether
                // the pointer is over its place, which the preview passes
                // through to here (`LinkPreview.pointerAt`).
                LinkPreview.pointerAt(self, .{ .x = win32.xLparam(lparam), .y = win32.yLparam(lparam) });
                // Over the top of the terminal, its drag handle shows and
                // takes the pointer from here.
                DragHandle.pointerAt(self, .{ .x = win32.xLparam(lparam), .y = win32.yLparam(lparam) }, Mouse.Button.downIn(wparam).count() != 0);
                // And at its right edge its scroll bar, which floats there.
                FloatingBar.pointerAt(self, .{ .x = win32.xLparam(lparam), .y = win32.yLparam(lparam) }, Mouse.Button.downIn(wparam).count() != 0);
                self.followMouse(wparam, lparam);
                const core_surface = self.liveCore() orelse
                    return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
                if (!self.syncMouse(core_surface, Mouse.Button.downIn(wparam))) return 0;
                self.armLeave();
                self.movePointer(core_surface, clientPos(lparam), self.mouseMods(wparam));
                return 0;
            },

            win32.WM_MOUSELEAVE => {
                // Win32 has cancelled the tracking.
                self.mouse.tracking = false;
                LinkPreview.pointerAt(self, null);
                if (self.liveCore()) |core_surface| {
                    // During a drag the captured moves keep the core
                    // informed, negative positions included, which drag
                    // autoscroll needs. The release re-arms tracking to learn
                    // where the drag ended.
                    if (self.mouse.held.count() == 0) self.mouse.leave_owed = true;
                    _ = self.syncMouse(core_surface, null);
                }
                return 0;
            },

            win32.WM_LBUTTONDOWN,
            win32.WM_LBUTTONUP,
            win32.WM_RBUTTONDOWN,
            win32.WM_RBUTTONUP,
            win32.WM_MBUTTONDOWN,
            win32.WM_MBUTTONUP,
            win32.WM_XBUTTONDOWN,
            win32.WM_XBUTTONUP,
            => {
                const button = Mouse.Button.fromMessage(msg, wparam) orelse
                    return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
                const state: input.MouseButtonState = switch (msg) {
                    win32.WM_LBUTTONDOWN,
                    win32.WM_RBUTTONDOWN,
                    win32.WM_MBUTTONDOWN,
                    win32.WM_XBUTTONDOWN,
                    => .press,
                    else => .release,
                };
                // Any button pressed stops the bell, as on GTK, whatever
                // the core then does with it.
                if (state == .press) self.setBellRinging(false);
                // Taken before the release lets go of the capture, whose
                // WM_CAPTURECHANGED clears it.
                const menu = button == .right and state == .release and self.mouse.takeMenu();
                const consumed: ?bool = if (self.liveCore()) |core_surface|
                    self.mouseButton(
                        core_surface,
                        button,
                        state,
                        wparam,
                        clientPos(lparam),
                        self.mouseMods(wparam),
                    )
                else if (testMouseButton(self, button, state)) |answer|
                    answer
                else
                    return win32.DefWindowProcW(hwnd, msg, wparam, lparam);

                // The context menu: the core's answer to a right press waits
                // for that button's release, which shows the menu once the
                // core has had it and the capture is gone, if it came up in
                // the client area (`ContextMenu`).
                if (button == .right) switch (state) {
                    .press => self.mouse.menu = if (consumed) |c| !c else false,
                    .release => if (menu and consumed != null and self.mouse.held.count() == 0) {
                        const at: win32.POINT = .{ .x = win32.xLparam(lparam), .y = win32.yLparam(lparam) };
                        var client: win32.RECT = undefined;
                        if (win32.GetClientRect(hwnd, &client).toBool() and
                            at.x >= client.left and at.x < client.right and
                            at.y >= client.top and at.y < client.bottom)
                        {
                            ContextMenu.show(self, at);
                        }
                    },
                };

                // Never DefWindowProcW once a button is handled: for X
                // buttons it sends WM_APPCOMMAND (browser back/forward), and
                // a handled X button must return TRUE; for WM_RBUTTONUP its
                // only default is WM_CONTEXTMENU, and the menu opens above
                // instead, only for a press the core left to it. The class
                // has no CS_DBLCLKS, so no *BUTTONDBLCLK arrives: the core
                // counts clicks itself, within click-repeat-interval, which
                // defaults to the system double-click time
                // (`internal_os.clickInterval`).
                const is_x = msg == win32.WM_XBUTTONDOWN or msg == win32.WM_XBUTTONUP;
                return @intFromBool(is_x);
            },

            // The capture went to another window, a prompt's for one, or
            // this one let it go: a right press waiting for its release
            // shows no menu (`Mouse.menu`), as the release may come up
            // elsewhere, or after a click there.
            win32.WM_CAPTURECHANGED => {
                self.mouse.menu = false;
                return 0;
            },

            win32.WM_POINTERDOWN,
            win32.WM_POINTERUPDATE,
            win32.WM_POINTERUP,
            win32.WM_POINTERCAPTURECHANGED,
            => if (self.touchPointer(msg, wparam, lparam)) return 0,

            win32.WM_MOUSEWHEEL, win32.WM_MOUSEHWHEEL => {
                const core_surface = self.liveCore() orelse
                    return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
                if (!self.syncMouse(core_surface, Mouse.Button.downIn(wparam))) return 0;

                // Programs with mouse reporting get the wheel at the
                // position getCursorPos returns, and drop a report at
                // `outside` (`mouse_encode.encode`), while without reporting
                // the same wheel scrolls the viewport. When the pointer is
                // over this client area the message is a move like any
                // other: after a capture loss the cache says `outside` until
                // the next move. Otherwise (the pointer is over the frame, or
                // elsewhere and the wheel came by focus) the report goes to
                // the nearest client cell for this message only. That is not
                // a move, so link hover and the leave stand.
                var kept: ?apprt.CursorPos = null;
                defer if (kept) |pos| {
                    self.mouse.pos = pos;
                };
                if (self.wheelPoint(lparam)) |point| {
                    if (point.over) {
                        self.armLeave();
                        self.movePointer(core_surface, point.pos, self.mouseMods(wparam));
                    } else {
                        kept = self.mouse.pos;
                        self.mouse.pos = point.pos;
                    }
                }

                const delta: i32 = win32.wheelDelta(wparam);
                if (msg == win32.WM_MOUSEWHEEL) {
                    // "One screen at a time" is as many lines as the screen
                    // has rows.
                    const lines = wheelSetting(win32.SPI_GETWHEELSCROLLLINES);
                    const per_notch: u32 = if (lines == win32.WHEEL_PAGESCROLL)
                        core_surface.size.grid().rows
                    else
                        lines;

                    // Positive is away from the user: the core's "up"
                    // (`Surface.scrollCallback`'s doc comment).
                    if (self.mouse.wheel_y.add(delta, per_notch)) |turn| {
                        const yoff, const mods = Mouse.Wheel.scrollBy(turn, core_surface.size.cell.height);
                        core_surface.scrollCallback(0, yoff, mods) catch |err|
                            log.warn("scroll callback failed err={}", .{err});
                    }
                } else if (self.mouse.wheel_x.add(
                    delta,
                    wheelSetting(win32.SPI_GETWHEELSCROLLCHARS),
                )) |turn| {
                    // Positive is to the right here. The core's positive x
                    // is reported as button 6, X11's scroll-left
                    // (`Surface.scrollCallback`), and GTK negates its
                    // rightward delta to match; so does this.
                    const xoff, const mods = Mouse.Wheel.scrollBy(turn, core_surface.size.cell.width);
                    core_surface.scrollCallback(-xoff, 0, mods) catch |err|
                        log.warn("scroll callback failed err={}", .{err});
                }
                return 0;
            },

            // Beside a divider the pointer is the frame's (`Dividers`).
            win32.WM_NCHITTEST => return Dividers.hitTest(self.window, hwnd, wparam, lparam),

            // A press on the scroll bar, and a right click on it: the
            // loops DefWindowProcW runs for it, counted (`ScrollBar.loop`).
            // Elsewhere DefWindowProcW below, as before: a WM_CONTEXTMENU
            // goes on to the frame, which shows no menu for it.
            win32.WM_SYSCOMMAND, win32.WM_CONTEXTMENU => if (ScrollBar.runsLoop(hwnd, msg, wparam, lparam)) {
                return ScrollBar.loop(self, hwnd, msg, wparam, lparam);
            },

            // From the window's own scroll bar, whose lParam is null.
            win32.WM_VSCROLL => if (lparam == 0) {
                ScrollBar.scrolled(self, wparam);
                return 0;
            },

            win32.WM_SETCURSOR => {
                // Client area only. Elsewhere DefWindowProcW sets the arrow
                // or a resize arrow, which also keeps a pointer hidden while
                // typing visible over the frame. Over the client area it
                // would restore the class arrow on every move.
                if (win32.loword(lparam) == win32.HTCLIENT and
                    (self.mouse.hidden or self.mouse.cursor != null))
                {
                    _ = win32.SetCursor(self.clientCursor());
                    return 1;
                }
            },

            win32.WM_MOUSEACTIVATE => {
                // Sent for every click on a child window, not only for one
                // that activates its frame. Client area only; the caption is
                // the frame's, so a click there never comes here.
                if (win32.loword(lparam) == win32.HTCLIENT)
                    return self.clickFocus() orelse win32.MA_ACTIVATE;
            },

            win32.WM_PAINT => {
                self.paint();
                return 0;
            },

            // The render thread presents every pixel of the client area, so
            // letting GDI erase first would only produce a flash of the class
            // background. The first real frame follows the first WM_PAINT's
            // refresh.
            win32.WM_ERASEBKGND => return 1,

            win32.WM_DROPFILES => {
                const hdrop: ?win32.HDROP = @ptrFromInt(wparam);
                if (hdrop) |files| self.dropFiles(files);
                return 0;
            },

            WM_GHOSTTY_DROP => {
                self.pasteDropped();
                return 0;
            },

            else => {},
        }

        return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
    }

    /// Translate a key message into a core KeyEvent and deliver it.
    ///
    /// Win32 splits one keystroke across two messages: the WM_(SYS)KEYDOWN
    /// being handled, and the WM_(SYS)CHAR / WM_(SYS)DEADCHAR that
    /// TranslateMessage posted *before* that keydown was dispatched
    /// (App.run, waitForThread). The core wants both in one event, so the
    /// characters are pulled out of the queue here.
    ///
    /// `alt_gr_ctrl` is the record kept from the key message before this
    /// one, if that was AltGr's Left Ctrl (`KeyRecords.altGrCtrl`).
    fn keyEvent(
        self: *Surface,
        core_surface: *CoreSurface,
        msg: win32.UINT,
        wparam: win32.WPARAM,
        lparam: win32.LPARAM,
        mods_in: input.Mods,
        alt_gr_ctrl: ?input.KeyEvent.Win32Record,
    ) !CoreSurface.InputEffect {
        const vk: win32.UINT = @truncate(wparam);
        const scan = scanCode(vk, lparam);
        const action = keyAction(msg, lparam);

        // VK_PACKET is injected text (SendInput with KEYEVENTF_UNICODE: on-
        // screen keyboards, some remote-desktop clients). It is not a
        // physical key, and its lParam scan field is not guaranteed to be
        // zero, so it must not be matched against the keycode table, where
        // it could alias a real key and fire that key's bindings. Its text
        // still arrives through the WM_CHAR collected below.
        const is_packet = wparam == win32.VK_PACKET;

        const key: input.Key = if (is_packet) .unidentified else numpadKey(keyFromScan(scan), vk);

        // The key state as of this message, like currentMods.
        var state_buf: [256]win32.BYTE = undefined;
        const state: ?*const [256]win32.BYTE =
            if (win32.GetKeyboardState(&state_buf).toBool()) &state_buf else null;

        // Collected before `keyText` flushes the IME's text, so that
        // nothing the flush triggers can dispatch the queued WM_CHAR out of
        // turn.
        var text: Text = .{};

        // The accent of a dead key that was waiting and did not combine
        // with this key. Windows posts it in front of the key's own
        // character, and it is not this key's text: sent with Enter,
        // Escape or Backspace it would be taken for an input method's
        // commit by the encoder, which then sends the text and not the
        // key, and Tab's encoding has no place for it. It goes first
        // as text of no key, as an input method's text does, and as
        // GTK's dead keys do, whose accent is committed before the key
        // is handled.
        var accent: Text = .{};
        if (action != .release) {
            text.collect(self.hwnd);
            if (state) |held| {
                // The layout is asked only for a text that can have
                // such an accent, which nearly none has.
                if (!is_packet and text.mayHaveFlushed()) {
                    accent = text.takeFlushed(typedUnits(vk, scan, held, win32.GetKeyboardLayout(0)).slice());
                }
            }
            accent.finish(&self.high_surrogate);
            text.finish(&self.high_surrogate);
        }
        if (accent.units_len > 0) {
            // Its records are the ones it has in the key's press: this
            // key's, with no scan code.
            const effect = try self.keyText(core_surface, .{
                .action = .press,
                .key = .unidentified,
                .mods = .{},
                .win32_records = if (state) |held|
                    KeyRecords.pressed(&accent, keyRecord(vk, lparam, held))
                else
                    .{},
            }, &accent, 0, false);
            if (effect == .closed) return effect;
        }

        const unshifted: u21 = if (is_packet) 0 else unshiftedCodepoint(vk, scan);

        const alt_gr = altGrKey(&self.alt_gr, Ime.scanSlot(lparam), action, mods_in, &text);

        // The state Shift's effect on the text is judged in: the one the
        // text is from.
        var text_state = state;

        // A Ctrl chord has no text of its own: Windows posts a control
        // character for it, which `Text.finish` drops, or nothing. The
        // encoder derives Ctrl+letter from the key, but the chords it
        // encodes as CSI u (Ctrl+I, Ctrl+M, Ctrl+[, Ctrl+Shift+letter,
        // Ctrl+punctuation) it reads from the text, and without one it
        // sends nothing. macOS reports the chord's character and GTK
        // fills it from the keyval; this is the same for Windows. It is
        // after the AltGr verdict, which judges the text Windows produced.
        var chordless: [256]win32.BYTE = undefined;
        if (!is_packet and text.wantsChord(action, mods_in, self.preedit == .dead_key)) {
            if (state) |held| {
                chordless = chordState(held);
                text.set(layoutCodepoint(vk, scan, &chordless));
                if (text.len > 0) text_state = &chordless;
            }
        }

        // Without the key state the unshifted codepoint is the best
        // guess left.
        const shiftless: u21 = if (is_packet or !mods_in.shift)
            unshifted
        else if (text_state) |held|
            shiftlessCodepoint(vk, scan, held)
        else
            unshifted;

        // The key records win32-input-mode sends.
        const records: input.KeyEvent.Win32Records = if (state) |held|
            KeyRecords.afterAltGrCtrl(alt_gr_ctrl, vk, lparam, self.key_records.forMessage(
                msg,
                vk,
                lparam,
                scan,
                action,
                &text,
                held,
            ))
        else
            .{};

        const effect = try self.keyText(core_surface, .{
            .action = action,
            .key = key,
            .mods = mods_in,
            .unshifted_codepoint = unshifted,
            .win32_records = records,
        }, &text, shiftless, alt_gr);
        self.shift.sent(key, action);

        // With both Shift keys held, Windows sends no key-up for the first
        // one released, only for the last (GLFW's win32_window.c releases
        // both Shift keys on any Shift key-up for this reason). The core is
        // owed the missing release, or a program that asks for modifier key
        // events holds that Shift down forever.
        if (vk == win32.VK_SHIFT and action == .release and effect != .closed) {
            const owed = self.shift.owed(
                win32.GetKeyState(win32.VK_LSHIFT) < 0,
                win32.GetKeyState(win32.VK_RSHIFT) < 0,
            );
            if (owed) |other| {
                _ = try core_surface.keyCallback(.{
                    .action = .release,
                    .key = other,
                    .mods = currentMods(),
                });
                self.shift.sent(other, .release);
            }
        }

        return effect;
    }

    /// Send the core a key event carrying `text`, for `keyEvent` and
    /// `strayChar`. `event.mods` is the state the key was read with; the
    /// mods reported are `keyMods`'s, given the key's codepoint with Shift
    /// released (`shiftless`) and whether the keystroke is AltGr's.
    fn keyText(
        self: *Surface,
        core_surface: *CoreSurface,
        event: input.KeyEvent,
        text: *const Text,
        shiftless: u21,
        alt_gr: bool,
    ) !CoreSurface.InputEffect {
        // Text the IME committed earlier comes first. Both callers'
        // handlers only get here when `App.canReenterCore` holds.
        self.flushIme(core_surface);

        // A dead key shows its accent as preedit until the next committed
        // text replaces it. The core does not track this itself
        // (`Surface.preeditCallback`).
        if (text.composing) {
            try self.setPreedit(core_surface, text.utf8(), .dead_key);
        } else if (self.preedit == .dead_key and text.len > 0) {
            try self.setPreedit(core_surface, null, .none);
        }

        const mods = keyMods(event.mods, text, shiftless, alt_gr);
        var ev = event;
        ev.mods = mods.mods;
        ev.consumed_mods = mods.consumed;
        ev.composing = text.composing;
        ev.utf8 = text.utf8();
        return try core_surface.keyCallback(ev);
    }

    const KeyMods = struct {
        mods: input.Mods,
        consumed: input.Mods = .{},
    };

    /// The modifiers to report for a keystroke that produced `text`, given
    /// the state the key message was read with, the key's codepoint in
    /// that state with Shift released (shiftlessCodepoint), and whether the
    /// keystroke is AltGr's (`isAltGr`, `altGrKey`).
    fn keyMods(mods_in: input.Mods, text: *const Text, shiftless: u21, alt_gr: bool) KeyMods {
        var result: KeyMods = .{ .mods = mods_in };

        // AltGr's Ctrl+Alt is taken out of mods. Marking it consumed, as
        // macOS does for Option, would not work: the legacy encoding gives
        // `ctrlSeq` the full mods and modifyOtherKeys 2 encodes
        // `event.mods`, so German AltGr+Q ('@') would still be sent as NUL
        // or CSI 27;7;64~. GTK reaches the same mods because XKB reports
        // AltGr as a level shift, which `translateMods` does not map.
        if (alt_gr) {
            result.mods.ctrl = false;
            result.mods.alt = false;
        }

        // Win32 has no consumed-modifiers report. Shift is the only one that
        // can be inferred: it was consumed if it changed the character. The
        // comparison is with the rest of the state kept: with Caps Lock on,
        // Shift+A gives "a", the same as with no modifiers at all, but
        // Shift still changed it from "A".
        if (result.mods.shift and text.len > 0) {
            var buf: [4]u8 = undefined;
            const n = if (shiftless != 0)
                std.unicode.utf8Encode(shiftless, &buf) catch 0
            else
                0;
            result.consumed.shift = !std.mem.eql(u8, buf[0..n], text.utf8());
        }

        return result;
    }

    /// Whether a keystroke read with `mods` that produced `text` is AltGr.
    ///
    /// Windows reports AltGr as LCtrl+RAlt, and a Ctrl+Alt chord that
    /// produces a character is AltGr by definition on Windows (it is the
    /// documented substitute on keyboards without the key). Only characters
    /// that came through WM_CHAR count: Alt without Ctrl produces
    /// WM_SYSCHAR, and Alt+letter must keep its Alt so the encoder prefixes
    /// ESC.
    fn isAltGr(mods: input.Mods, text: *const Text) bool {
        return text.from_char and mods.ctrl and mods.alt and text.len > 0;
    }

    /// Whether a key event is AltGr's, recording the verdict in `held`
    /// under the key's `Ime.scanSlot`. A release produces no text to judge,
    /// so it takes the verdict of the key's press: Ctrl+Alt is still down,
    /// and reported on the release alone it would pair a plain '@' with the
    /// release of Ctrl+Alt+Q.
    fn altGrKey(
        held: *std.bit_set.Static(512),
        slot: usize,
        action: input.Action,
        mods: input.Mods,
        text: *const Text,
    ) bool {
        const alt_gr = switch (action) {
            .press, .repeat => isAltGr(mods, text),
            .release => held.isSet(slot),
        };
        held.setValue(slot, action != .release and alt_gr);
        return alt_gr;
    }

    /// The keys whose press was given key records (`input.KeyEvent.win32_records`,
    /// what win32-input-mode sends), by `scanCodeSlot`.
    ///
    /// A release gets records only if its press had some, so that the
    /// program is not told of the release of a key it never saw pressed.
    ///
    /// These are all the events without one. Each keeps the encoding it
    /// has without the mode:
    ///
    ///   - a key injected with neither a scan code nor a character,
    ///     whose key code the layout has no scan code for.
    ///   - injected text whose press brought no character.
    ///   - a key message with `fake_message` that brought no character
    ///     (`ownRecord`).
    ///   - the release of each of those.
    ///   - any key while the key state cannot be read (`keyEvent`).
    ///   - what is not from a key message of its own: a character that
    ///     came without one (`strayChar`), an input method's text
    ///     (`imeCommit`), and the Shift release Windows left out
    ///     (`keyEvent`).
    const KeyRecords = struct {
        down: std.bit_set.Static(512) = .empty,

        /// Injected text is the one key VK_PACKET however many
        /// characters are held at once, so nothing says which press a
        /// release ends, nor how many releases there will be: characters
        /// that overlap have one each, and a character that repeats by
        /// itself has one for all its presses. This is the character of
        /// the last press, or null if that press had no record.
        packet_unit: ?u16 = null,

        /// The record of AltGr's Left Ctrl, from `altGrCtrl` until the
        /// next key message takes it (`takeAltGrCtrl`).
        ///
        /// Windows puts a Left Ctrl in front of the Right Alt of a
        /// layout that has AltGr, pressed and released. It is not sent
        /// to the core, where it would be a Ctrl key the user never
        /// touched. A console window of Windows' own has a record for
        /// it all the same, and a program there sees Ctrl go down and
        /// up around every AltGr. So the record goes with the Right
        /// Alt's event, in front of its own (`afterAltGrCtrl`).
        alt_gr_ctrl: ?input.KeyEvent.Win32Record = null,

        /// Whether that Ctrl's press had a record, which its release
        /// then has. Not in `down`, where the Left Ctrl key itself is:
        /// pressed while AltGr is held, it is released by itself, and
        /// AltGr's is released as well.
        alt_gr_ctrl_down: bool = false,

        const Records = input.KeyEvent.Win32Records;

        comptime {
            // A key message's records all fit: one for each unit of its
            // text (`pressed`), and AltGr's Left Ctrl in front
            // (`afterAltGrCtrl`). A release has fewer (`TypedUnits`).
            std.debug.assert(Text.max_units + 1 <= Records.max);
            std.debug.assert(@typeInfo(@FieldType(TypedUnits, "units")).array.len <= Text.max_units);
        }

        /// Keep the record of the key message `vk` and `lparam` are
        /// of, which is AltGr's Left Ctrl (`isAltGrFakeCtrl`), for the
        /// Right Alt message behind it. `state` is the key state as of
        /// the message, or null if it cannot be read.
        fn altGrCtrl(
            self: *KeyRecords,
            vk: win32.UINT,
            lparam: win32.LPARAM,
            action: input.Action,
            state: ?*const [256]win32.BYTE,
        ) void {
            self.alt_gr_ctrl = null;
            if (action == .release and !self.alt_gr_ctrl_down) return;
            self.alt_gr_ctrl_down = false;
            const held = state orelse return;
            self.alt_gr_ctrl = ownRecord(vk, lparam, action, keyRecord(vk, lparam, held)) orelse return;
            self.alt_gr_ctrl_down = action != .release;
        }

        /// The record `altGrCtrl` kept, which is then kept no longer.
        fn takeAltGrCtrl(self: *KeyRecords) ?input.KeyEvent.Win32Record {
            defer self.alt_gr_ctrl = null;
            return self.alt_gr_ctrl;
        }

        /// `own`, the records of the key message `vk` and `lparam` are
        /// of, with `ctrl` in front if there is one and the message is
        /// a Right Alt's.
        fn afterAltGrCtrl(
            ctrl: ?input.KeyEvent.Win32Record,
            vk: win32.UINT,
            lparam: win32.LPARAM,
            own: Records,
        ) Records {
            const first = ctrl orelse return own;
            // lParam bit 24: an extended key, which Right Alt is.
            if (vk != win32.VK_MENU or (@as(usize, @bitCast(lparam)) >> 24) & 1 == 0) return own;
            var result: Records = .one(first);
            for (own.slice()) |record| result.append(record);
            return result;
        }

        /// The record of a key message that brought no character, which
        /// is `fields` (`keyRecord`), or null if it has none.
        ///
        /// A key message can come without a scan code: a program that
        /// injects keys may give only the key code. Such a key gets
        /// the scan code the layout has for the key code in a console
        /// window of Windows' own (F5 is 0x3F), and no record when the
        /// layout has none: a record with neither a scan code nor a
        /// character is one no keyboard produces, and programs have
        /// taken it for a NUL typed. A release keeps its record then,
        /// since `forMessage` only asks for the release of a key whose
        /// press had one: it types nothing, and the program was told of
        /// the press.
        ///
        /// A key message with `fake_message` has none there either.
        /// Its source says that is AltGr's Left Ctrl; the one of an
        /// injected Right Alt is not marked, and has a record.
        fn ownRecord(
            vk: win32.UINT,
            lparam: win32.LPARAM,
            action: input.Action,
            fields: input.KeyEvent.Win32Record,
        ) ?input.KeyEvent.Win32Record {
            if (isFakeMessage(lparam)) return null;
            var own = fields;
            if (own.scan_code == 0) {
                // The layout is asked here, and `scanCode`'s answer is
                // not used though it is from the same question: it
                // rewrites three scan codes for the key table, and the
                // record has the layout's own.
                const mapped = win32.MapVirtualKeyW(vk, win32.MAPVK_VK_TO_VSC_EX);
                if (mapped & 0xFF != 0) {
                    own.scan_code = @intCast(mapped & 0xFF);
                    if (mapped >> 8 == 0xE0) own.control_key_state |= enhanced_key;
                } else if (action != .release) {
                    return null;
                }
            }
            return own;
        }

        /// The records of the key message `msg`, `vk` and `lparam` are
        /// of, which collected `text`, in their order: none if it has
        /// none. `scan` is `scanCode`'s and `state` is the key state as
        /// of the message.
        ///
        /// They are the ones a console window of Windows' own makes for
        /// the message. It makes them from the character messages
        /// Windows posts for a key message, one from each, and from the
        /// key message itself only when there is none. So a key that
        /// types two characters has two, and so has a key pressed after
        /// a dead key it does not combine with, whose accent comes
        /// first.
        ///
        /// A Windows key and a key pressed with one have records like
        /// any other there. A record has no bit for that key, so the
        /// chord's record is the key's alone, after the Windows key's
        /// own.
        fn forMessage(
            self: *KeyRecords,
            msg: win32.UINT,
            vk: win32.UINT,
            lparam: win32.LPARAM,
            scan: u32,
            action: input.Action,
            text: *const Text,
            state: *const [256]win32.BYTE,
        ) Records {
            const fields = keyRecord(vk, lparam, state);
            if (vk == win32.VK_PACKET) {
                const own = self.packet(action, text, fields) orelse return .{};
                return .one(own);
            }

            const slot = scanCodeSlot(scan);
            var result: Records = switch (action) {
                .press, .repeat => pressed(text, fields),
                .release => result: {
                    if (!self.down.isSet(slot)) return .{};
                    self.down.unset(slot);

                    // A key released as a system key (Alt held without
                    // Ctrl) has no character there, though its press
                    // had one: Alt+F is 'f' down and nothing up. AltGr
                    // is Ctrl and Alt, so its keys are not system keys
                    // and their releases have theirs.
                    if (msg == win32.WM_SYSKEYUP) break :result .{};
                    break :result released(typedUnits(vk, scan, state, win32.GetKeyboardLayout(0)), fields);
                },
            };

            // No character: the record is the key message's own
            // (`ownRecord`). A key that types a character keeps the
            // scan code its message has, 0 too.
            //
            // Whether the key has a record is settled at its press. A
            // press without one leaves no mark in `down`, so that its
            // release has none whatever character the key has by then.
            if (result.len == 0) {
                result.append(ownRecord(vk, lparam, action, fields) orelse {
                    if (action != .release) self.down.unset(slot);
                    return .{};
                });
            }

            if (action != .release) self.down.set(slot);
            return result;
        }

        /// The records of a press that collected `text`: one for each
        /// character message, which are `fields` with the message's
        /// character. None if it brought no message.
        ///
        /// A dead character's has no character: the accent is not typed
        /// yet. One of a message that is not the key's last (`Text.more`)
        /// has no scan code.
        fn pressed(text: *const Text, fields: input.KeyEvent.Win32Record) Records {
            var result: Records = .{};
            for (text.units[0..text.units_len], 0..) |unit, i| {
                var record = fields;
                if (text.more.isSet(i)) record.scan_code = 0;
                record.unit = if (text.dead.isSet(i)) 0 else unit;
                result.append(record);
            }
            return result;
        }

        /// The records of a release of a key that types `typed` then
        /// (`typedUnits` in the key state at the release): one for each
        /// unit, which are `fields` with the unit. None if it types
        /// nothing.
        ///
        /// A release has no character message here. A console window of
        /// Windows' own is sent some, and its records are of those as a
        /// press's are (`pressed`): all but the last have no scan code,
        /// and a dead key with nothing waiting has one record with no
        /// character. While its accent waits, the dead key types it
        /// twice, and its release has two.
        fn released(typed: TypedUnits, fields: input.KeyEvent.Win32Record) Records {
            var result: Records = .{};
            if (typed.dead) {
                result.append(fields);
                return result;
            }
            const units = typed.slice();
            for (units, 0..) |unit, i| {
                var record = fields;
                if (i + 1 < units.len) record.scan_code = 0;
                record.unit = unit;
                result.append(record);
            }
            return result;
        }

        /// The record of injected text (SendInput with
        /// KEYEVENTF_UNICODE), which comes one UTF-16 unit to a key
        /// message, each half of a surrogate pair by itself. A console
        /// window of Windows' own gives each unit a press and a release
        /// of VK_PACKET with no scan code, and every release the
        /// character of the last press, whichever press it ends and
        /// whether or not another release came before it.
        ///
        /// Sent as text instead, the console host makes up the key that
        /// would type it on its own layout, which is a different key or
        /// none.
        fn packet(
            self: *KeyRecords,
            action: input.Action,
            text: *const Text,
            fields: input.KeyEvent.Win32Record,
        ) ?input.KeyEvent.Win32Record {
            switch (action) {
                .press, .repeat => self.packet_unit = if (text.units_len == 1)
                    text.units[0]
                else
                    null,
                .release => {},
            }

            var result = fields;
            // The message's scan code field is part of the character.
            result.scan_code = 0;
            result.unit = self.packet_unit orelse return null;
            return result;
        }
    };

    /// The Shift keys the core was sent a press for and no release since.
    /// See `keyEvent`, which owes the core the release Windows drops.
    const ShiftKeys = struct {
        left: bool = false,
        right: bool = false,

        /// Record that the core was sent `action` for `key`.
        fn sent(self: *ShiftKeys, key: input.Key, action: input.Action) void {
            const down = action != .release;
            switch (key) {
                .shift_left => self.left = down,
                .shift_right => self.right = down,
                else => {},
            }
        }

        /// The Shift key whose release the core is owed, given whether
        /// each one is down as of the message being handled.
        fn owed(self: ShiftKeys, left_down: bool, right_down: bool) ?input.Key {
            if (self.left and !left_down) return .shift_left;
            if (self.right and !right_down) return .shift_right;
            return null;
        }
    };

    /// Set or clear the core's preedit and record its owner, together.
    fn setPreedit(
        self: *Surface,
        core_surface: *CoreSurface,
        text: ?[]const u8,
        owner: Ime.Preedit,
    ) !void {
        std.debug.assert((text == null) == (owner == .none));

        // The core drops the old preedit before anything in it can fail
        // (`Surface.preeditCallback`), so a failure leaves none.
        self.preedit = .none;
        try core_surface.preeditCallback(text);
        self.preedit = owner;
    }

    /// The core, if an IME handler may call into it.
    ///
    /// IME messages are mostly *sent*, so they also arrive inside a
    /// prompt's message loop with a core frame beneath it: the composition
    /// ends because the prompt took the focus. The key and character
    /// handlers apply the same rule: the prompt disables its owner, which
    /// stops the user's input but not messages posted or sent to it.
    fn imeCore(self: *Surface) ?*CoreSurface {
        if (!self.app.canReenterCore()) return null;
        return self.liveCore();
    }

    fn imeStart(self: *Surface) void {
        if (comptime std.log.logEnabled(.debug, .win32)) {
            log.debug("ime start lang=0x{x}", .{inputLanguage()});
        }
        self.ime.composing = true;
        self.ime.form = null;

        const core_surface = self.imeCore() orelse return;
        self.flushIme(core_surface);

        // The IME takes the preedit slot from a pending dead key. The
        // system's own dead-key state cannot be reset from here; the next
        // key the IME declines still combines with it.
        if (self.preedit == .dead_key) {
            self.setPreedit(core_surface, null, .none) catch |err|
                log.warn("preedit callback failed err={}", .{err});
        }

        const himc = win32.ImmGetContext(self.hwnd) orelse return;
        defer _ = win32.ImmReleaseContext(self.hwnd, himc);
        self.imePlace(core_surface, himc);
    }

    fn imeComposition(self: *Surface, lparam: win32.LPARAM) void {
        // Without a core there is no pty to write a result to.
        const core_surface = self.liveCore() orelse return;
        const core_safe = self.app.canReenterCore();
        const bits: u32 = @truncate(@as(usize, @bitCast(lparam)));
        // log.debug("ime composition gcs=0x{x} core_safe={}", .{ bits, core_safe });

        // The context's strings are gone once it is released, so it is held
        // for the whole plan. Setting the forms below sends WM_IME_NOTIFY
        // back into the window procedure; nothing here is borrowed then.
        const hwnd = self.hwnd;
        const himc = win32.ImmGetContext(hwnd) orelse return;
        defer _ = win32.ImmReleaseContext(hwnd, himc);
        const alloc = self.app.core_app.alloc;

        // The result is read before the core is entered: it is this
        // message's, whatever the flush below causes the context to report.
        const result: ?[]u8 = if (bits & win32.GCS_RESULTSTR != 0)
            self.imeString(himc, win32.GCS_RESULTSTR)
        else
            null;
        defer if (result) |v| alloc.free(v);

        // Results keep their order: earlier deferred text goes first.
        if (core_safe) self.flushIme(core_surface);

        for (Ime.plan(bits, self.preedit, core_safe).actions()) |action| switch (action) {
            .clear_preedit => self.setPreedit(core_surface, null, .none) catch |err|
                log.warn("preedit callback failed err={}", .{err}),

            .commit_result => if (result) |v| imeCommit(core_surface, v),

            .defer_result => if (result) |v| self.ime.pending.appendSlice(alloc, v) catch |err|
                log.warn("ime result dropped err={}", .{err}),

            .update_preedit => {
                const text = self.imeString(himc, win32.GCS_COMPSTR);
                defer if (text) |v| alloc.free(v);
                if (text) |v| {
                    self.setPreedit(core_surface, v, .ime) catch |err|
                        log.warn("preedit callback failed err={}", .{err});
                    // Not every input service announces a composition.
                    self.ime.composing = true;
                    self.imePlace(core_surface, himc);
                } else if (self.preedit == .ime) {
                    // Backspaced to nothing. Never the empty string: the
                    // core would keep an empty preedit and hide the cursor.
                    self.setPreedit(core_surface, null, .none) catch |err|
                        log.warn("preedit callback failed err={}", .{err});
                }
            },
        };
    }

    /// WM_IME_ENDCOMPOSITION, or anything else that ends a composition.
    /// The preedit is cleared by `flushIme`, here or as soon as the core
    /// can be entered again.
    fn imeEnd(self: *Surface) void {
        log.debug("ime end", .{});
        self.ime.composing = false;
        self.ime.form = null;
        if (self.imeCore()) |core_surface| self.flushIme(core_surface);
    }

    /// Deliver deferred result text and clear a preedit whose composition
    /// has ended. Requires `imeCore`'s conditions. Called before every
    /// input that reaches the core, so text keeps its order, and from
    /// `syncIme`.
    fn flushIme(self: *Surface, core_surface: *CoreSurface) void {
        if (self.ime.pending.items.len != 0) {
            const alloc = self.app.core_app.alloc;
            if (self.preedit.clearedByCommit()) {
                self.setPreedit(core_surface, null, .none) catch |err|
                    log.warn("preedit callback failed err={}", .{err});
            }
            // Taken out first: the commit can reach a prompt, whose
            // message loop may bring the next result here.
            var pending = self.ime.pending;
            self.ime.pending = .empty;
            defer pending.deinit(alloc);
            imeCommit(core_surface, pending.items);
        }

        if (self.preedit == .ime and !self.ime.composing) {
            self.setPreedit(core_surface, null, .none) catch |err|
                log.warn("preedit callback failed err={}", .{err});
        }
    }

    /// Send committed text to the core the way the other runtimes do: a
    /// text-only key press with no physical key. `textCallback` is the
    /// paste path and is not for this (it would bracket and confirm).
    fn imeCommit(core_surface: *CoreSurface, utf8: []const u8) void {
        // log.debug("ime commit bytes={d}", .{utf8.len});
        // `.closed` only posted WM_GHOSTTY_DESTROY (Surface.close), so the
        // surface stays valid for the caller.
        _ = core_surface.keyCallback(.{
            .action = .press,
            .key = .unidentified,
            .mods = .{},
            .consumed_mods = .{},
            .composing = false,
            .utf8 = utf8,
        }) catch |err| log.warn("key callback failed err={}", .{err});
    }

    /// One of the input context's strings as UTF-8, or null if it is empty
    /// or cannot be read. The caller frees it.
    fn imeString(self: *Surface, himc: win32.HIMC, index: win32.DWORD) ?[]u8 {
        const alloc = self.app.core_app.alloc;

        // Sizes are in bytes, and the string is not terminated.
        const size = win32.ImmGetCompositionStringW(himc, index, null, 0);
        if (size <= 0 or @rem(size, 2) != 0) return null;
        var stack_buf: [512]u8 = undefined;
        var stack: std.heap.BufferFirstAllocator = .init(&stack_buf, alloc);
        const units_alloc = stack.allocator();
        const units = units_alloc.alloc(u16, @intCast(@divExact(size, 2))) catch |err| {
            log.warn("ime string dropped err={}", .{err});
            return null;
        };
        defer units_alloc.free(units);

        const got = win32.ImmGetCompositionStringW(himc, index, units.ptr, @intCast(size));
        if (got <= 0) return null;
        const len: usize = @intCast(@divTrunc(@min(got, size), 2));

        const utf8 = utf8FromWide(alloc, units[0..len]) catch |err| {
            log.warn("ime string dropped err={}", .{err});
            return null;
        };
        if (utf8.len == 0) {
            alloc.free(utf8);
            return null;
        }
        return utf8;
    }

    /// Put the IME's candidate window at the cursor cell. `imePoint` takes
    /// the renderer lock, so this needs `imeCore`'s conditions.
    ///
    /// Two forms, as in winit: the candidate form keeps the list off the
    /// preedit, and the composition form is what some IMEs anchor the list
    /// to instead. Which one a given IME honours is not documented.
    fn imePlace(self: *Surface, core_surface: *CoreSurface, himc: win32.HIMC) void {
        if (win32.GetFocus() != self.hwnd) return;

        var client: win32.RECT = undefined;
        if (!win32.GetClientRect(self.hwnd, &client).toBool()) return;
        const pos = core_surface.imePoint();
        // The scale imePoint divided by, so that this undoes it exactly.
        const scale = (self.getContentScale() catch unreachable).x;
        const form = Ime.formFor(pos, scale, core_surface.size.cell.width, client);
        if (self.ime.form) |last| if (std.meta.eql(last, form)) return;
        self.ime.form = form;
        log.debug("ime place scale={d} pos={d:.1},{d:.1} {d:.1}x{d:.1} rc={d},{d},{d},{d}", .{
            scale,        pos.x,       pos.y,         pos.width,      pos.height,
            form.rc.left, form.rc.top, form.rc.right, form.rc.bottom,
        });

        var candidate: win32.CANDIDATEFORM = .{
            .dwIndex = 0,
            .dwStyle = win32.CFS_EXCLUDE,
            .ptCurrentPos = .{ .x = form.rc.left, .y = form.rc.top },
            .rcArea = form.rc,
        };
        _ = win32.ImmSetCandidateWindow(himc, &candidate);

        var composition: win32.COMPOSITIONFORM = .{
            .dwStyle = win32.CFS_POINT,
            .ptCurrentPos = form.pt,
            .rcArea = std.mem.zeroes(win32.RECT),
        };
        _ = win32.ImmSetCompositionWindow(himc, &composition);
    }

    /// Finish what the IME handlers could not do where they ran. Called
    /// from `App.run`, never inside a core frame or a prompt.
    ///
    /// A composition does not outlive the focus: its preedit would stay
    /// drawn over the cursor of a window the user has left. How it ends
    /// depends on the language (`Ime.focusLossAction`).
    pub fn syncIme(self: *Surface, core_surface: *CoreSurface) void {
        self.flushIme(core_surface);

        // The fields first: this runs for every surface on every pass of
        // `App.run`, and almost never has anything to do.
        if (self.focused) return;
        if (!self.ime.composing and self.preedit != .ime) return;

        // Another of this thread's windows has the focus. No prompt is
        // open here (`canReenterCore` holds), so it is another surface.
        // Every window of the thread shares the default input context,
        // which is that window's now: ending the composition through it
        // could end one the user is typing there. Only this window's own
        // state is dropped.
        if (win32.GetFocus() != null) {
            self.ime.composing = false;
            self.flushIme(core_surface);
            return;
        }

        if (win32.ImmGetContext(self.hwnd)) |himc| {
            const how = Ime.focusLossAction(inputLanguage());
            log.debug("ime ends with the focus how={d}", .{how});
            // Sends the IME's messages to this window before it returns.
            _ = win32.ImmNotifyIME(himc, win32.NI_COMPOSITIONSTR, how, 0);
            _ = win32.ImmReleaseContext(self.hwnd, himc);
        }

        // No document promises an end message on this path. A completion
        // above may also have closed the surface.
        const core_now = self.liveCore() orelse return;
        self.ime.composing = false;
        self.flushIme(core_now);
    }

    /// A character message with no keydown in this process to attach it to.
    /// Delivered as a text-only key event with no physical key.
    fn strayChar(
        self: *Surface,
        core_surface: *CoreSurface,
        msg: win32.UINT,
        wparam: win32.WPARAM,
    ) void {
        var text: Text = .{};
        text.add(msg, @truncate(wparam), 0);
        text.finish(&self.high_surrogate);
        if (text.len == 0) return;

        // With no key there is no Shift-less character to compare the
        // text with (0), so a held Shift counts as consumed: the text is
        // final, as an IME commit's is.
        const mods = currentMods();
        _ = self.keyText(core_surface, .{
            .action = .press,
            .key = .unidentified,
            .mods = mods,
        }, &text, 0, isAltGr(mods, &text)) catch |err| log.warn("key callback failed err={}", .{err});
    }

    /// Bring the core up to date with what Win32 could not tell it in time,
    /// and report whether a mouse event may reach the core now.
    ///
    /// Owed events are:
    ///   * a release for each held button that is no longer down according
    ///     to the current message (`down`), or whose capture is gone: its
    ///     WM_*BUTTONUP may then go to another window, and if it does come
    ///     here, mouseButton drops it;
    ///   * a WM_MOUSELEAVE that arrived while a prompt was open.
    ///
    /// Capture ends without a button-up when a message box takes it
    /// (WM_CANCELMODE -> DefWindowProcW), for instance the paste
    /// confirmation inside mouseButtonCallback, or when focus moves away
    /// (WM_KILLFOCUS). `down` covers a capture that survives while the
    /// button was released elsewhere. `null` when there is no message to
    /// read it from.
    ///
    /// Nothing reaches the core unless App.canReenterCore: while a prompt is
    /// open, a core frame may be beneath us. Returns false when the caller
    /// must drop its own event for that reason.
    pub fn syncMouse(self: *Surface, core_surface: *CoreSurface, down: ?Mouse.Button.Set) bool {
        if (!self.app.canReenterCore()) return false;
        const m = &self.mouse;

        // The capture only matters while a button is held, and this runs
        // for every move.
        const sync = m.sync(m.held.count() != 0 and self.hasCapture(), down);
        if (sync.release_capture) _ = win32.ReleaseCapture();

        if (sync.release.count() != 0) {
            // Where the user let go is unknown, and the click must not
            // complete. The core treats a release on another cell than the
            // press as the end of a drag (SelectionGesture.release), so no
            // link opens and the prompt cursor does not move. The release is
            // therefore placed beyond the client corner farthest from the
            // left press, which the core clamps to that corner's cell: a
            // different cell unless the grid is one row or one column.
            // Programs with mouse reporting receive the release at that
            // edge cell.
            const last = m.pos;
            m.pos = releasePoint(core_surface.size.screen, m.left_press_pos);

            // The mods the core already has, so the release is judged like
            // the events before it: a Shift drag in a program with mouse
            // reporting stays a Ghostty selection
            // (`Surface.mouseButtonCallback`).
            const mods = core_surface.mouse.mods;
            var it = sync.release.iterator();
            while (it.next()) |button| {
                _ = core_surface.mouseButtonCallback(.release, button.core(), mods) catch |err|
                    log.warn("mouse button callback failed err={}", .{err});
            }

            // No leave (`Mouse.sync`): the next captured move supplies the
            // real position.
            if (!sync.leave) m.pos = last;
        }

        // Then the leave. If the pointer is in fact over the window, the
        // next WM_MOUSEMOVE re-enters and re-arms tracking.
        if (sync.leave) {
            m.pos = Mouse.outside;
            m.tracking = false;
            core_surface.cursorPosCallback(Mouse.outside, null) catch |err|
                log.warn("cursor pos callback failed err={}", .{err});
        }
        return true;
    }

    /// A wheel message's screen point as a client position, clamped into
    /// the client area, and whether the pointer is over this window's
    /// client area with nothing covering it there. Null only if Win32
    /// cannot say.
    fn wheelPoint(self: *const Surface, lparam: win32.LPARAM) ?struct {
        pos: apprt.CursorPos,
        over: bool,
    } {
        const screen: win32.POINT = .{ .x = win32.xLparam(lparam), .y = win32.yLparam(lparam) };
        var pt = screen;
        if (!win32.ScreenToClient(self.hwnd, &pt).toBool()) return null;
        var rect: win32.RECT = undefined;
        if (!win32.GetClientRect(self.hwnd, &rect).toBool()) return null;
        const in = clampToRect(pt, rect);
        const under = win32.WindowFromPoint(screen);
        return .{
            .pos = .{ .x = @floatFromInt(in.x), .y = @floatFromInt(in.y) },
            .over = in.x == pt.x and in.y == pt.y and under == self.hwnd,
        };
    }

    /// `focus-follows-mouse`: the pointer moved over this terminal gives it
    /// the focus, as GTK's motion handler and macOS's `mouseMoved` give it,
    /// but only in the active window (the option's own rule), never while
    /// the command palette or a dialog is (macOS skips an open palette), and
    /// not during a drag, whose moves Win32 sends to the terminal where it
    /// began anyway.
    ///
    /// Only a move of the pointer counts. Win32 also sends WM_MOUSEMOVE when
    /// a window appears, goes or moves under a still pointer, as a new split
    /// or a layout change does, and that must not take the focus from the
    /// terminal a binding just gave it, as GTK guards against (its motion
    /// handler drops a still cursor). So the screen position is compared
    /// with `App.pointer`: where the last terminal move was, whatever the
    /// option is (as GTK records its cursor), or where the pointer was when
    /// the terminals were last laid out (`Window.relayout`), wherever it
    /// rested then, over a divider or the tab bar included. With neither
    /// yet, as when a window is first shown, the pointer counts as still.
    fn followMouse(self: *Surface, wparam: win32.WPARAM, lparam: win32.LPARAM) void {
        const window = self.window;
        const app = window.app;
        var pt: win32.POINT = .{ .x = win32.xLparam(lparam), .y = win32.yLparam(lparam) };
        if (!win32.ClientToScreen(self.hwnd, &pt).toBool()) return;
        const last = app.pointer;
        app.pointer = pt;
        if (!app.config.@"focus-follows-mouse") return;
        const l = last orelse return;
        if (l.x == pt.x and l.y == pt.y) return;
        if (Mouse.Button.downIn(wparam).count() != 0) return;
        if (Window.activeWindow() != window.hwnd) return;
        const t = window.tabOf(self) orelse return;
        if (t != window.tab() or t.focused == self) return;
        window.giveFocus(self);
    }

    /// Give the core a real pointer position, unless it already has it.
    ///
    /// Repeats are dropped, as GTK drops sub-pixel moves: Win32 sends
    /// WM_MOUSEMOVE without movement when windows appear, disappear or move,
    /// and every cursorPosCallback shows a mouse hidden while typing
    /// (`Surface.cursorPosCallback`).
    fn movePointer(
        self: *Surface,
        core_surface: *CoreSurface,
        pos: apprt.CursorPos,
        mods: input.Mods,
    ) void {
        const m = &self.mouse;
        // A real position replaces a leave that could not be delivered.
        m.leave_owed = false;
        if (pos.x == m.pos.x and pos.y == m.pos.y) return;
        m.pos = pos;
        core_surface.cursorPosCallback(pos, mods) catch |err|
            log.warn("cursor pos callback failed err={}", .{err});
    }

    /// A client-area button message, after handleMessage has mapped it:
    /// whether the core consumed it, as `mouseButtonCallback` answers
    /// (false for a right press it leaves to the context menu), true when
    /// the callback failed; null when the event did not reach the core.
    fn mouseButton(
        self: *Surface,
        core_surface: *CoreSurface,
        button: Mouse.Button,
        state: input.MouseButtonState,
        wparam: win32.WPARAM,
        pos: apprt.CursorPos,
        mods: input.Mods,
    ) ?bool {
        const m = &self.mouse;
        const down = Mouse.Button.downIn(wparam);
        switch (state) {
            .press => {
                // Dropped entirely, capture included, so its release is
                // dropped too (below).
                if (!self.syncMouse(core_surface, down)) return null;

                // Capture on the first button, so the release comes here
                // even when it happens outside the window. Without it the
                // core would keep the button pressed and report every later
                // move as a drag.
                if (m.held.count() == 0) _ = win32.SetCapture(self.hwnd);
                m.held.insert(button);
                if (button == .left) m.left_press_pos = pos;
            },
            .release => {
                // The core never saw this press: an activation click eaten
                // by WM_MOUSEACTIVATE, a press dropped above, one from before
                // the core existed, or one whose release syncMouse already
                // sent. A lone release is not harmless: a left one can open
                // a link (`Surface.mouseButtonCallback`).
                if (!m.held.contains(button)) return null;
                m.held.remove(button);
                if (m.held.count() == 0) _ = win32.ReleaseCapture();

                if (!self.syncMouse(core_surface, down)) {
                    m.owed.insert(button);
                    return null;
                }
            },
        }

        // The core reads the event position back through getCursorPos, so it
        // must be current first. Link hover and the drag state also change
        // only in cursorPosCallback.
        self.movePointer(core_surface, pos, mods);

        // False for a right press is "show your context menu": with the
        // default right-click-action the core has selected the word or link
        // under the pointer, unless the selection held it, and the release
        // shows the menu (`handleMessage`). A failure shows none.
        const consumed = core_surface.mouseButtonCallback(state, button.core(), mods) catch |err| consumed: {
            log.warn("mouse button callback failed err={}", .{err});
            break :consumed true;
        };

        // `self` and `core_surface` are still valid here. A press can open a
        // paste confirmation (clipboardRequest -> confirm), but a prompt only
        // defers teardown (destroyPosted), and no mouse callback closes the
        // surface. If that prompt took the capture, `held` still names the
        // button and the next syncMouse releases it.

        if (state == .release and m.held.count() == 0) {
            // Released outside the window: arming now posts WM_MOUSELEAVE at
            // once, and its handler reports the leave. Released inside: this
            // is the tracking the drag skipped.
            self.trackLeave();
        }
        return consumed;
    }

    /// A pointer message: whether it was a finger's, which is then handled
    /// here and Windows makes no mouse messages of it. A pen's is left to
    /// DefWindowProcW, whose mouse messages select text as a mouse does,
    /// as a pen does in Windows Terminal.
    ///
    /// A finger on the terminal gives it the focus, and dragged scrolls
    /// its viewport (`Mouse.Pan`). As in Windows Terminal that is so
    /// whatever the program in it reads: a finger is never reported as a
    /// mouse. A tap asks for the touch keyboard, as there, and a finger
    /// held still opens the context menu, the right click Windows would
    /// have made of it. Only the first finger counts; the others do
    /// nothing.
    pub fn touchPointer(self: *Surface, msg: win32.UINT, wparam: win32.WPARAM, lparam: win32.LPARAM) bool {
        // The finger's own contact is over, and its message is taken, as
        // the rest of its messages were. Another pointer's is left to
        // Windows: its id is not one to ask GetPointerType about.
        const id: u16 = @truncate(wparam);
        if (msg == win32.WM_POINTERCAPTURECHANGED) {
            const ours = if (self.mouse.pan) |pan| pan.id == id else false;
            if (ours) self.endPan();
            return ours;
        }
        if (!isTouch(id)) return false;
        // Not under a prompt, as no other input reaches the core then
        // (`syncMouse`): a prompt's loop dispatches the finger's messages
        // with a core frame beneath it. Taken all the same, so that
        // Windows makes no mouse of the finger either.
        if (!self.app.canReenterCore()) {
            self.endPan();
            return true;
        }
        const flags = win32.hiword(wparam);
        if (flags & win32.POINTER_MESSAGE_FLAG_PRIMARY == 0) return true;
        const at: win32.POINT = .{ .x = win32.xLparam(lparam), .y = win32.yLparam(lparam) };
        switch (msg) {
            win32.WM_POINTERDOWN => {
                _ = self.clickFocus();
                self.mouse.pan = .{ .id = id, .anchor = at.y, .start = at };
                if (win32.SetTimer(self.hwnd, touch_hold_timer_id, touch_hold_ms, null) == 0) {
                    log.warn("SetTimer failed, a held finger shows no menu err={}", .{win32.GetLastError()});
                }
            },
            win32.WM_POINTERUPDATE => {
                if (flags & win32.POINTER_MESSAGE_FLAG_CANCELED != 0) {
                    self.endPan();
                } else if (self.mouse.pan) |*pan| {
                    // The hold timer stops once, as the finger leaves.
                    const was_moved = pan.moved;
                    pan.track(at, self.touchCell());
                    if (pan.moved and !was_moved) _ = win32.KillTimer(self.hwnd, touch_hold_timer_id);
                    self.touchScroll(pan, at.y);
                }
            },
            else => {
                const tapped = if (self.mouse.pan) |pan| !pan.moved else false;
                self.endPan();
                if (tapped and flags & win32.POINTER_MESSAGE_FLAG_CANCELED == 0) {
                    _ = input_pane.tryShow(self.window.hwnd) catch false;
                }
            },
        }
        return true;
    }

    /// The finger is gone, or no longer counts.
    fn endPan(self: *Surface) void {
        if (self.mouse.pan == null) return;
        self.mouse.pan = null;
        _ = win32.KillTimer(self.hwnd, touch_hold_timer_id);
    }

    /// The hold timer's WM_TIMER: a finger still where it came down opens
    /// the context menu there. It is over then: its release is no tap.
    fn touchHeld(self: *Surface) void {
        _ = win32.KillTimer(self.hwnd, touch_hold_timer_id);
        const pan = self.mouse.pan orelse return;
        self.mouse.pan = null;
        // Not in a teardown's wait either (`App.canTearDown`): a finger
        // that comes down during one starts the timer again, and a window
        // stopping its terminals does not mark them as closing.
        if (pan.moved or self.closing or self.window.closing or !self.app.canTearDown()) return;
        // Nor in the middle of a mouse's click or drag, whose capture the
        // menu's loop would take, as the right button's menu waits for no
        // button to be held (`handleMessage`).
        if (self.mouse.held.count() != 0) return;
        // Nor for a terminal hidden since the finger came down, by a tab
        // switch, a zoom or the quick terminal: its window or one of its
        // parents is hidden, and the menu would give it the focus.
        if (!win32.IsWindowVisible(self.hwnd).toBool()) return;
        var at = pan.start;
        if (!win32.ScreenToClient(self.hwnd, &at).toBool()) return;
        // The right click Windows made of it before: the core answers it
        // as `right-click-action` says, selecting the word under it by
        // default, and the menu opens only for a press it left to the
        // menu, as on the right button's release (`handleMessage`). A
        // program that reads the mouse is not told of a finger, though:
        // there the menu opens at once, as touch has no other way to it.
        const consumed: ?bool = if (self.liveCore()) |core_surface|
            (if (core_surface.mouseReportingActive()) false else self.heldClick(core_surface, at))
        else if (testMouseButton(self, .right, .press)) |answer|
            answer
        else
            false;
        if (consumed orelse true) return;
        ContextMenu.show(self, at);
    }

    /// A right press and release at `at`, in the client area, for a finger
    /// held still: the press's answer, as `mouseButton` gives it.
    fn heldClick(self: *Surface, core_surface: *CoreSurface, at: win32.POINT) ?bool {
        const pos: apprt.CursorPos = .{ .x = @floatFromInt(at.x), .y = @floatFromInt(at.y) };
        const mods: input.Mods = if (self.focused) currentMods().binding() else .{};
        const consumed = self.mouseButton(core_surface, .right, .press, win32.MK_RBUTTON, pos, mods) orelse
            return null;
        _ = self.mouseButton(core_surface, .right, .release, 0, pos, mods);
        return consumed;
    }

    /// The height of the terminal's rows, in pixels.
    fn touchCell(self: *Surface) u32 {
        if (builtin.is_test) if (test_touch_scroll != null) return test_touch_cell;
        const core_surface = self.liveCore() orelse return 0;
        return core_surface.size.cell.height;
    }

    /// Scroll the viewport by what the finger at `y` has moved: down the
    /// screen is back through the scrollback, the core's negative lines.
    fn touchScroll(self: *Surface, pan: *Mouse.Pan, y: i32) void {
        const rows = pan.add(y, self.touchCell());
        if (rows == 0) return;
        const lines: i16 = @intCast(std.math.clamp(-rows, std.math.minInt(i16), std.math.maxInt(i16)));
        if (builtin.is_test) if (test_touch_scroll) |scrolled| return scrolled(self, lines);
        const core_surface = self.liveCore() orelse return;
        _ = core_surface.performBindingAction(.{ .scroll_page_lines = lines }) catch |err|
            log.warn("touch scroll failed err={}", .{err});
    }

    /// Whether the pointer `id` is a finger.
    fn isTouch(id: u16) bool {
        if (builtin.is_test) if (test_pointer_type) |kind| return kind(id) == win32.PT_TOUCH;
        var kind: win32.DWORD = 0;
        return win32.GetPointerType(id, &kind).toBool() and kind == win32.PT_TOUCH;
    }

    /// For tests: what GetPointerType answers for a pointer id.
    pub var test_pointer_type: if (builtin.is_test) ?*const fn (u16) win32.DWORD else void =
        if (builtin.is_test) null else {};

    /// For tests: the lines a finger scrolls a terminal with no core by,
    /// whose rows are `test_touch_cell` pixels tall.
    pub var test_touch_scroll: if (builtin.is_test) ?*const fn (*Surface, i16) void else void =
        if (builtin.is_test) null else {};
    pub const test_touch_cell: u32 = 20;

    /// For tests: answers for the core of a terminal with no core, which
    /// then takes its button messages as `mouseButton` would answer them,
    /// whether the core consumed the event or null for one it did not
    /// get, though without the capture or the core's own state. Unset, a
    /// terminal with no core leaves its buttons to DefWindowProcW.
    pub var test_mouse_button: if (builtin.is_test) ?*const fn (*Surface, Mouse.Button, input.MouseButtonState) ?bool else void =
        if (builtin.is_test) null else {};

    /// `test_mouse_button`'s answer, or null when it is unset.
    fn testMouseButton(self: *Surface, button: Mouse.Button, state: input.MouseButtonState) ??bool {
        if (!builtin.is_test) return null;
        const answer = test_mouse_button orelse return null;
        return answer(self, button, state);
    }

    /// Arm leave tracking when the pointer comes over the client area, but
    /// not during a drag: the pointer may be outside then, and arming there
    /// posts a WM_MOUSELEAVE at once, on every move. The final release arms
    /// it instead (mouseButton).
    fn armLeave(self: *Surface) void {
        if (self.mouse.tracking or self.mouse.held.count() != 0) return;
        self.trackLeave();
    }

    /// Ask for WM_MOUSELEAVE when the pointer leaves the client area.
    /// One-shot: Win32 cancels tracking when it posts the leave, and posts it
    /// at once if the pointer is not over the window now.
    fn trackLeave(self: *Surface) void {
        var tme: win32.TRACKMOUSEEVENT = .{
            .cbSize = @sizeOf(win32.TRACKMOUSEEVENT),
            .dwFlags = win32.TME_LEAVE,
            .hwndTrack = self.hwnd,
            .dwHoverTime = 0,
        };
        if (!win32.TrackMouseEvent(&tme).toBool()) {
            log.warn("TrackMouseEvent failed err={}", .{win32.GetLastError()});
        }
        // Set even on failure: retrying on every move cannot help, and a
        // missed leave only leaves hover state stale until the next one.
        self.mouse.tracking = true;
    }

    fn hasCapture(self: *const Surface) bool {
        const capture = win32.GetCapture() orelse return false;
        return capture == self.hwnd;
    }

    /// `.mouse_shape`. Called while the core may hold the renderer mutex
    /// (from `Surface.mouseRefreshLinks`), so this must not call
    /// back into the core or run a message loop, and must not fail: an error
    /// would abort cursorPosCallback. It does neither.
    pub fn setMouseShape(self: *Surface, shape: terminal.MouseShape) bool {
        const m = &self.mouse;
        // Modifier keys resend the current shape on every key event
        // (`Surface.keyCallback`).
        if (shape == m.shape and m.cursor != null) return true;
        const cursor = win32.LoadCursorW(null, cursorId(shape)) orelse {
            log.warn("LoadCursorW failed shape={}", .{shape});
            return false;
        };
        m.shape = shape;
        m.cursor = cursor;
        self.applyCursor();
        return true;
    }

    /// `.mouse_visibility`. Same constraints as `setMouseShape`.
    pub fn setMouseVisibility(self: *Surface, value: apprt.action.MouseVisibility) bool {
        const hidden = value == .hidden;
        if (hidden == self.mouse.hidden) return true;
        self.mouse.hidden = hidden;
        self.applyCursor();
        return true;
    }

    /// The pointer this window wants over its client area: none while
    /// hidden, otherwise the current shape.
    fn clientCursor(self: *const Surface) ?win32.HCURSOR {
        return if (self.mouse.hidden) null else self.mouse.cursor;
    }

    /// Apply `clientCursor` now if the pointer is this window's: over its
    /// client area (leave tracking is armed) or captured for its own drag.
    /// WM_SETCURSOR would otherwise apply it only on the next move, and is
    /// not sent at all while the mouse is captured. SetCursor is documented
    /// for exactly these two cases.
    ///
    /// Not during a system size/move or menu loop: that loop holds the
    /// capture on the frame and sets its own cursor, which nothing would
    /// restore while captured.
    fn applyCursor(self: *Surface) void {
        if (self.window.modal_loops.inLoop()) return;
        const own_drag = self.mouse.held.count() != 0 and self.hasCapture();
        if (!self.mouse.tracking and !own_drag) return;
        if (self.mouse.hidden or self.mouse.cursor != null) {
            _ = win32.SetCursor(self.clientCursor());
        }
    }

    /// Modifiers for a mouse message, binding modifiers only.
    ///
    /// Shift and Ctrl come from the message's own MK_ flags, which describe
    /// the state at the time of the event. Alt and the Windows key have no
    /// flag and come from GetKeyState, which only follows key messages this
    /// thread has read: with the keyboard focus elsewhere it can report a
    /// key as still down (an Alt+Tab whose Alt-up went to another window),
    /// so they are left out then.
    ///
    /// binding() because the core compares its stored mods with each event's
    /// (`Surface.modsChanged`): lock and side bits would make every mouse
    /// event a mods change, which redraws every row.
    fn mouseMods(self: *const Surface, wparam: win32.WPARAM) input.Mods {
        var mods: input.Mods = if (self.focused) currentMods().binding() else .{};
        mods.shift = wparam & win32.MK_SHIFT != 0;
        mods.ctrl = wparam & win32.MK_CONTROL != 0;
        return mods;
    }

    /// The text a keystroke produced, collected from WM_(SYS)(DEAD)CHAR.
    const Text = struct {
        /// How many UTF-16 code units are kept. One keystroke yields at
        /// most a few (a surrogate pair, or a layout's ligature); extra
        /// units past these are still removed from the queue, just not
        /// kept.
        const max_units = 16;

        /// UTF-16 code units as received.
        units: [max_units]u16 = undefined,
        units_len: usize = 0,

        /// The units whose message has `fake_message`, which every
        /// character message of a key message but the last has: an
        /// accent that was waiting and did not combine with the key,
        /// the first of two letters one key types, the first half of a
        /// surrogate pair.
        more: std.bit_set.Static(max_units) = .empty,

        /// The units that came as a dead character.
        dead: std.bit_set.Static(max_units) = .empty,

        /// The UTF-8 result, valid after `finish`.
        bytes: [64]u8 = undefined,
        len: usize = 0,

        /// A WM_DEADCHAR / WM_SYSDEADCHAR was seen: this is preedit.
        composing: bool = false,

        /// At least one unit came from WM_CHAR / WM_DEADCHAR (as opposed to
        /// the WM_SYS* variants, which mean Alt without Ctrl).
        from_char: bool = false,

        fn utf8(self: *const Text) []const u8 {
            return self.bytes[0..self.len];
        }

        /// Whether a key event with `mods` that collected this text is a
        /// Ctrl chord to give its character with `set`: it produced no
        /// text. A dead key did (its accent).
        ///
        /// Not while a dead key is pending: asking the layout for a
        /// character then gives the pending accent first, and setting
        /// text would end the preedit while the layout still holds the
        /// accent. The chord is left as Windows gave it.
        fn wantsChord(
            self: *const Text,
            action: input.Action,
            mods: input.Mods,
            dead_key_pending: bool,
        ) bool {
            return action != .release and mods.ctrl and self.len == 0 and
                !dead_key_pending;
        }

        /// Make `cp` the text. C0 controls and DEL are dropped, as in
        /// `finish`: 0 is a key with no character, and Enter, Tab, Esc and
        /// Backspace keep their own encodings.
        fn set(self: *Text, cp: u21) void {
            if (cp < 0x20 or cp == 0x7F) return;
            self.len = std.unicode.utf8Encode(cp, &self.bytes) catch 0;
        }

        /// Remove every pending character message for `hwnd`. `finish`
        /// converts them.
        ///
        /// Two separate peeks, never one over 0x0102-0x0107: that range
        /// also contains WM_SYSKEYDOWN (0x0104) and WM_SYSKEYUP (0x0105),
        /// which a single peek would swallow.
        fn collect(self: *Text, hwnd: win32.HWND) void {
            const ranges = [_][2]win32.UINT{
                .{ win32.WM_CHAR, win32.WM_DEADCHAR },
                .{ win32.WM_SYSCHAR, win32.WM_SYSDEADCHAR },
            };
            var m: win32.MSG = undefined;
            for (ranges) |r| {
                while (win32.PeekMessageW(&m, hwnd, r[0], r[1], win32.PM_REMOVE).toBool()) {
                    self.add(m.message, @truncate(m.wParam), m.lParam);
                }
            }
        }

        /// Take out the units in front of the key's own, which are
        /// `own` (what the key types now, `typedUnits`), and return
        /// them: the accent of a dead key that was waiting and did not
        /// combine with the key. Windows has used the dead key up by
        /// the time the key message is handled, so what the key types
        /// now is without it.
        ///
        /// Nothing is taken unless the units end with `own` and each
        /// one in front came as a character with another to follow
        /// (`more`), as such an accent does. A key that types two
        /// letters has them both in `own`, and an accent that did
        /// combine left one character that is not the key's own.
        /// Nor is anything taken from a text with a dead character:
        /// measured, that is the one character message of its key,
        /// also where one dead key follows another.
        /// Before `finish`, which each of the two then needs.
        fn takeFlushed(self: *Text, own: []const u16) Text {
            var flushed: Text = .{};
            if (!self.mayHaveFlushed()) return flushed;
            const len = self.units_len;
            if (own.len == 0 or own.len >= len) return flushed;
            const n = len - own.len;
            if (!std.mem.eql(u16, self.units[n..len], own)) return flushed;
            for (0..n) |i| {
                if (!self.more.isSet(i)) return flushed;
            }

            // The messages of one key message are all system characters
            // or none is.
            var rest: Text = .{ .from_char = self.from_char };
            flushed.from_char = self.from_char;
            for (0..len) |i| {
                const to = if (i < n) &flushed else &rest;
                to.units[to.units_len] = self.units[i];
                to.more.setValue(to.units_len, self.more.isSet(i));
                to.units_len += 1;
            }
            self.* = rest;
            return flushed;
        }

        /// Whether `takeFlushed` can take anything, whatever the key
        /// types now: there is a unit in front of another, it came as
        /// an accent that did not combine does, and none is a dead
        /// character.
        fn mayHaveFlushed(self: *const Text) bool {
            return self.units_len >= 2 and self.more.isSet(0) and !self.composing;
        }

        /// Add the character message `msg`, whose wParam is `unit`.
        fn add(self: *Text, msg: win32.UINT, unit: u16, lparam: win32.LPARAM) void {
            const dead = msg == win32.WM_DEADCHAR or msg == win32.WM_SYSDEADCHAR;
            if (dead) self.composing = true;
            if (msg == win32.WM_CHAR or msg == win32.WM_DEADCHAR) {
                self.from_char = true;
            }
            if (self.units_len == self.units.len) return;
            self.units[self.units_len] = unit;
            self.dead.setValue(self.units_len, dead);
            self.more.setValue(self.units_len, isFakeMessage(lparam));
            self.units_len += 1;
        }

        /// Decode the units, dropping C0 controls and DEL as GTK does
        /// (the GTK `Surface.keyEvent` IM filter): the encoder derives
        /// Ctrl+letter, Enter, Tab, Backspace and Esc from the physical key
        /// and the unshifted codepoint, and would double them otherwise.
        ///
        /// `carry` holds a surrogate pair split between two texts (see
        /// `Surface.high_surrogate`): a high surrogate the previous text
        /// ended with is decoded ahead of these units, and one these units
        /// end with is left in `carry` for the next text instead. Other
        /// unpaired surrogates are dropped rather than failing the
        /// keystroke; a carried one that no low surrogate follows is too.
        fn finish(self: *Text, carry: *?u16) void {
            var units: [self.units.len + 1]u16 = undefined;
            var end: usize = 0;
            if (carry.*) |unit| {
                units[0] = unit;
                end = 1;
            }
            @memcpy(units[end..][0..self.units_len], self.units[0..self.units_len]);
            end += self.units_len;

            carry.* = null;
            if (end > 0 and std.unicode.utf16IsHighSurrogate(units[end - 1])) {
                end -= 1;
                carry.* = units[end];
            }

            self.len = 0;
            var it = std.unicode.Utf16LeIterator.init(units[0..end]);
            while (true) {
                const cp = it.nextCodepoint() catch continue orelse break;
                if (cp < 0x20 or cp == 0x7F) continue;
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &buf) catch continue;
                if (self.len + n > self.bytes.len) break;
                @memcpy(self.bytes[self.len..][0..n], buf[0..n]);
                self.len += n;
            }
        }
    };

    pub fn wndProc(
        hwnd: win32.HWND,
        msg: win32.UINT,
        wparam: win32.WPARAM,
        lparam: win32.LPARAM,
    ) callconv(.winapi) win32.LRESULT {
        App.handler_depth += 1;
        defer App.handler_depth -= 1;
        // WM_NCCREATE is the first message that carries the CREATESTRUCTW, so
        // it is the earliest point at which the Surface pointer can be
        // attached. Messages that arrive before it (WM_GETMINMAXINFO does)
        // find a zero GWLP_USERDATA and fall through to DefWindowProcW, which
        // is why the null check below is not optional.
        if (msg == win32.WM_NCCREATE) {
            const cs: *const win32.CREATESTRUCTW = @ptrFromInt(@as(usize, @bitCast(lparam)));
            if (cs.lpCreateParams) |param| {
                const self: *Surface = @ptrCast(@alignCast(param));
                self.hwnd = hwnd;
                _ = win32.SetWindowLongPtrW(
                    hwnd,
                    win32.GWLP_USERDATA,
                    @bitCast(@intFromPtr(self)),
                );
            }

            return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
        }

        const self: *Surface = ptr: {
            const v = win32.GetWindowLongPtrW(hwnd, win32.GWLP_USERDATA);
            if (v == 0) return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
            break :ptr @ptrFromInt(@as(usize, @bitCast(v)));
        };

        return self.handleMessage(hwnd, msg, wparam, lparam);
    }
};

// -------------------------------------------------------------------------
// Win32 helpers
// -------------------------------------------------------------------------

/// A point beyond the client area, past the corner farthest from `press`
/// on each axis. The core clamps it to that corner's cell
/// (the `.grid` arm of `renderer.size.Coordinate.convert`).
fn releasePoint(screen: renderer.ScreenSize, press: apprt.CursorPos) apprt.CursorPos {
    const w: f32 = @floatFromInt(screen.width);
    const h: f32 = @floatFromInt(screen.height);
    return .{
        .x = if (press.x < w / 2) w + 1 else -1,
        .y = if (press.y < h / 2) h + 1 else -1,
    };
}

/// The client-area position in a mouse message's lParam. These are already
/// device pixels, because the process is per-monitor-v2 DPI aware
/// (dist/windows/ghostty.manifest), and that is the unit the core expects
/// (the GTK runtime scales to it).
fn clientPos(lparam: win32.LPARAM) apprt.CursorPos {
    return .{
        .x = @floatFromInt(win32.xLparam(lparam)),
        .y = @floatFromInt(win32.yLparam(lparam)),
    };
}

/// What a terminal window's WM_SIZE tells the core. The window is a child
/// of its frame, which is the one minimized (`Window.handleMessage`).
const SizeChange = union(enum) {
    /// Not resized: the grid is clamped to at least 1x1
    /// (`renderer.size.GridSize.update`), so a zero dimension (a window
    /// dragged to zero height) would reflow every line to one column and
    /// back.
    empty,

    /// At this client size in physical pixels (PerMonitorV2).
    resize: apprt.SurfaceSize,

    fn init(lparam: win32.LPARAM) SizeChange {
        const width = win32.loword(lparam);
        const height = win32.hiword(lparam);
        if (width == 0 or height == 0) return .empty;
        return .{ .resize = .{ .width = width, .height = height } };
    }
};

/// The point of `rect` nearest to `pt`. A RECT excludes its right and bottom
/// edges; an empty one gives its top-left corner.
fn clampToRect(pt: win32.POINT, rect: win32.RECT) win32.POINT {
    return .{
        .x = @max(rect.left, @min(pt.x, rect.right - 1)),
        .y = @max(rect.top, @min(pt.y, rect.bottom - 1)),
    };
}

/// SPI_GETWHEELSCROLLLINES or SPI_GETWHEELSCROLLCHARS, read for every wheel
/// message so a change in Settings applies at once without tracking
/// WM_SETTINGCHANGE. Windows' default if the call fails.
fn wheelSetting(action: win32.UINT) u32 {
    var value: win32.UINT = Surface.Mouse.Notches.per_tick;
    if (!win32.SystemParametersInfoW(action, 0, &value, 0).toBool()) {
        log.warn("SystemParametersInfoW failed action=0x{x} err={}", .{
            action,
            win32.GetLastError(),
        });
        return Surface.Mouse.Notches.per_tick;
    }
    return value;
}

/// The stock cursor for a W3C cursor shape. Win32 has no cell,
/// vertical-text, alias, copy, grab, zoom or context-menu cursor; those use
/// the nearest stock cursor or the arrow. An exhaustive switch, so a new
/// shape does not compile until it is mapped.
fn cursorId(shape: terminal.MouseShape) win32.ResourceW {
    return switch (shape) {
        .default, .context_menu, .alias, .copy, .zoom_in, .zoom_out => win32.IDC_ARROW,
        .text, .vertical_text => win32.IDC_IBEAM,
        .pointer, .grab, .grabbing => win32.IDC_HAND,
        .help => win32.IDC_HELP,
        .progress => win32.IDC_APPSTARTING,
        .wait => win32.IDC_WAIT,
        .crosshair, .cell => win32.IDC_CROSS,
        .move, .all_scroll => win32.IDC_SIZEALL,
        .no_drop, .not_allowed => win32.IDC_NO,
        .col_resize, .ew_resize, .e_resize, .w_resize => win32.IDC_SIZEWE,
        .row_resize, .ns_resize, .n_resize, .s_resize => win32.IDC_SIZENS,
        .ne_resize, .sw_resize, .nesw_resize => win32.IDC_SIZENESW,
        .nw_resize, .se_resize, .nwse_resize => win32.IDC_SIZENWSE,
    };
}

/// What a finished command asks of its terminal (`commandFinishedReply`).
pub const CommandReply = struct {
    bell: bool = false,
    notify: bool = false,
};

/// GTK's rule for a command that took `duration` to finish in a terminal
/// with the focus or not (`commandFinished` in
/// src/apprt/gtk/class/surface.zig): nothing with
/// `notify-on-command-finish` at `never`, or at `unfocused` while the
/// terminal has the focus, unless `next` (the context menu's "Notify on
/// Next Command Finish") asks for this command; then nothing for one that
/// took no longer than `notify-on-command-finish-after`; else what
/// `notify-on-command-finish-action` lists.
pub fn commandFinishedReply(
    config: *const configpkg.Config,
    duration: configpkg.Config.Duration,
    focused: bool,
    next: bool,
) CommandReply {
    if (!next) switch (config.@"notify-on-command-finish") {
        .never => return .{},
        .unfocused => if (focused) return .{},
        .always => {},
    };
    if (duration.lte(config.@"notify-on-command-finish-after")) return .{};
    const action = config.@"notify-on-command-finish-action";
    return .{ .bell = action.bell, .notify = action.notify };
}

/// The bytes `commandFinishedText`'s body may take: the longest, which
/// took 583y 51w 6d 23h 59m 59s 999ms and exited with code 255, takes 68.
/// Config's `Duration.format` treats a full buffer as unreachable; the
/// toast text test fails if it grows.
const command_body_max = 128;

/// GTK's toast for a finished command, its body in `buf`: whether it
/// succeeded, by its exit code if the shell gave one, how long it took to
/// the millisecond, and the code.
pub fn commandFinishedText(
    buf: *[command_body_max]u8,
    value: apprt.action.CommandFinished,
) struct { title: []const u8, body: []const u8 } {
    const took = value.duration.round(std.time.ns_per_ms);
    const code = value.exit_code orelse return .{
        .title = std.mem.span(i18n._("Command Finished")),
        .body = std.fmt.bufPrint(buf, "Command took {f}.", .{took}) catch unreachable,
    };
    return .{
        .title = std.mem.span(if (code == 0) i18n._("Command Succeeded") else i18n._("Command Failed")),
        .body = std.fmt.bufPrint(buf, "Command took {f} and exited with code {d}.", .{ took, code }) catch unreachable,
    };
}

test "win32: a terminal starts at the core's conditional state, keeping what is set on it" {
    // CoreSurface.init applies the core's conditional state to the
    // configuration it is given by replaying the steps, which drops what
    // was set on it directly. `startConfig` applies it first, so init's
    // step changes nothing: a toggled background's opacity of 1, the
    // overrides and the inherited working directory stay, at the state
    // the app's configuration is at (light, the default) and at another
    // (dark). A theme for each mode, so that the dark state replays.
    const cli_args = @import("../../cli.zig").args;
    const alloc = std.testing.allocator;
    var base: configpkg.Config = try .default(alloc);
    defer base.deinit();
    var args = cli_args.sliceIterator(&.{ "--theme=light:foo,dark:bar", "--background-opacity=0.5" });
    try base.loadIter(alloc, &args);
    try base.finalize();
    base.@"working-directory" = .{ .path = "C:\\inherited" };
    const overrides: Overrides = .{ .command = .{ .shell = "cmd.exe" } };

    for ([_]configpkg.ConditionalState{ .{ .theme = .light }, .{ .theme = .dark } }) |state| {
        for ([_]bool{ true, false }) |toggled| {
            var started = try Surface.startConfig(alloc, &base, state, &overrides, toggled);
            defer started.deinit();
            // What CoreSurface.init then does.
            var applied_ = try started.changeConditionalState(state);
            defer if (applied_) |*c| c.deinit();
            try std.testing.expect(applied_ == null);
            try std.testing.expectEqual(@as(f64, if (toggled) 1 else 0.5), started.@"background-opacity");
            try std.testing.expectEqualStrings("cmd.exe", started.command.?.shell);
            try std.testing.expectEqualStrings("C:\\inherited", started.@"working-directory".?.path);
        }
    }
}

test "win32: mouse lParam coordinates are signed" {
    // (-5, -7) as the system packs it: MAKELPARAM of two shorts.
    const pos = clientPos(@bitCast(@as(usize, 0xFFF9_FFFB)));
    try std.testing.expectEqual(@as(f32, -5), pos.x);
    try std.testing.expectEqual(@as(f32, -7), pos.y);
}

test "win32: wheel deltas add up to whole notches" {
    const thirds: [9]i32 = @splat(40);
    const ones: [360]i32 = @splat(1);
    const cases = [_][]const i32{ &.{ 120, 120, 120 }, &thirds, &.{ 90, 90, 90, 90 }, &ones };
    for (cases) |deltas| {
        for ([_]i32{ 1, -1 }) |sign| {
            var n: Surface.Mouse.Notches = .{};
            var total: i64 = 0;
            for (deltas) |d| total += n.add(sign * d, 3) orelse 0;
            try std.testing.expectEqual(3 * sign, total);
            try std.testing.expectEqual(0, n.rem);
        }
    }

    // A reversal is not absorbed by the other direction's remainder.
    var n: Surface.Mouse.Notches = .{};
    try std.testing.expectEqual(null, n.add(60, 3));
    try std.testing.expectEqual(-1, n.add(-120, 3));
}

test "win32: wheel ticks follow the lines to scroll per notch" {
    const Case = struct { per_notch: u32, ticks: []const ?i64 };
    const cases = [_]Case{
        // A tick is three lines, so these scroll 1, 6 and 10 per notch.
        .{ .per_notch = 1, .ticks = &.{ null, null, 1 } },
        .{ .per_notch = 6, .ticks = &.{ 2, 2 } },
        .{ .per_notch = 10, .ticks = &.{ 3, 3, 4 } },
        // Zero turns the wheel off.
        .{ .per_notch = 0, .ticks = &.{ null, null, null } },
    };
    for (cases) |c| {
        var n: Surface.Mouse.Notches = .{};
        for (c.ticks) |ticks| try std.testing.expectEqual(ticks, n.add(120, c.per_notch));
        try std.testing.expectEqual(0, n.rem);
    }

    // A screen's worth of lines, or any other UINT, does not overflow.
    var n: Surface.Mouse.Notches = .{};
    try std.testing.expectEqual(1_431_655_764, n.add(120, std.math.maxInt(u32) - 1).?);
}

test "win32: a wheel that turns by less than a notch scrolls line by line" {
    const Wheel = Surface.Mouse.Wheel;
    const Turn = Wheel.Turn;

    // A third of a notch at 3 lines a notch is a line, each time; a notch
    // is a tick, which the core scrolls as its lines.
    var w: Wheel = .{};
    for (0..3) |_| try std.testing.expectEqual(Turn{ .lines = 1 }, w.add(40, 3).?);
    try std.testing.expectEqual(Turn{ .ticks = 1 }, w.add(120, 3).?);
    try std.testing.expectEqual(Turn{ .lines = -1 }, w.add(-40, 3).?);
    try std.testing.expectEqual(Turn{ .ticks = -2 }, w.add(-240, 3).?);
    try std.testing.expectEqual(null, w.add(0, 3));

    // Less than a line waits for the rest of it, and what is over a line
    // is kept: 18 turns of 7 are a notch and 6, so 3 lines and 18 of the
    // 120 parts of the next.
    w = .{};
    var lines: i64 = 0;
    for (0..18) |i| {
        if (w.add(7, 3)) |turn| lines += turn.lines;
        try std.testing.expectEqual(@divTrunc(@as(i64, @intCast(i + 1)) * 7 * 3, 120), lines);
    }
    try std.testing.expectEqual(3, lines);
    // No turn at all is neither kind, and drops nothing.
    try std.testing.expectEqual(null, w.add(0, 3));
    try std.testing.expectEqual(18, w.lines.rem);

    // As many lines as the notch has, whatever it is set to, and none
    // with the wheel turned off.
    w = .{};
    try std.testing.expectEqual(null, w.add(30, 1));
    try std.testing.expectEqual(Turn{ .lines = 1 }, w.add(90, 1).?);
    try std.testing.expectEqual(Turn{ .lines = 10 }, w.add(100, 12).?);
    try std.testing.expectEqual(null, w.add(100, 0));
    try std.testing.expectEqual(0, w.lines.rem);

    // A reversal counts from its own first delta.
    w = .{};
    try std.testing.expectEqual(null, w.add(30, 3));
    try std.testing.expectEqual(Turn{ .lines = -1 }, w.add(-50, 3).?);
    try std.testing.expectEqual(-30, w.lines.rem);

    // So does a turn of the other kind: a notch drops the part of a line,
    // and a smaller turn the part of a tick.
    w = .{};
    try std.testing.expectEqual(null, w.add(30, 3));
    try std.testing.expectEqual(Turn{ .ticks = 1 }, w.add(120, 3).?);
    try std.testing.expectEqual(0, w.lines.rem);
    try std.testing.expectEqual(null, w.add(30, 3));
    w = .{};
    try std.testing.expectEqual(null, w.add(120, 1));
    try std.testing.expectEqual(120, w.notches.rem);
    try std.testing.expectEqual(null, w.add(119, 1));
    try std.testing.expectEqual(0, w.notches.rem);
    try std.testing.expectEqual(119, w.lines.rem);

    // The ends of a delta and of the setting do not overflow.
    w = .{};
    try std.testing.expectEqual(
        Turn{ .lines = @divTrunc(@as(i64, std.math.maxInt(i16)) * std.math.maxInt(u32), 120) },
        w.add(std.math.maxInt(i16), std.math.maxInt(u32)).?,
    );
}

test "win32: a wheel's sum of small turns is the lines of their sum" {
    // Any run of turns one way, none of them whole notches: the lines
    // passed on are those of the deltas' sum, and what is kept is the
    // rest of it, less than a line.
    var prng: std.Random.DefaultPrng = .init(0x77_68_65_65_6c);
    const random = prng.random();
    for (0..2000) |_| {
        const per_notch = random.intRangeAtMost(u32, 1, 40);
        const sign: i32 = if (random.boolean()) 1 else -1;
        var w: Surface.Mouse.Wheel = .{};
        var sum: i64 = 0;
        var lines: i64 = 0;
        for (0..random.intRangeAtMost(usize, 1, 60)) |_| {
            var delta = random.intRangeAtMost(i32, 1, 600);
            if (@rem(delta, 120) == 0) delta += 1;
            sum += @as(i64, sign * delta) * per_notch;
            if (w.add(sign * delta, per_notch)) |turn| {
                try std.testing.expect(turn.lines != 0);
                lines += turn.lines;
            }
        }
        try std.testing.expectEqual(@divTrunc(sum, 120), lines);
        try std.testing.expectEqual(@rem(sum, 120), w.lines.rem);
        try std.testing.expectEqual(0, w.notches.rem);
    }
}

test "win32: a horizontal wheel's small turns scroll what its notch does" {
    // A notch is a tick, which the core scrolls a column for; a notch's
    // worth of small turns is one line, a column's pixels.
    const Wheel = Surface.Mouse.Wheel;
    const Turn = Wheel.Turn;
    var notch = Surface.Mouse.init().wheel_x;
    try std.testing.expectEqual(Turn{ .ticks = 1 }, notch.add(120, 3).?);
    var small = Surface.Mouse.init().wheel_x;
    try std.testing.expect(small.add(40, 3) == null);
    try std.testing.expect(small.add(40, 3) == null);
    try std.testing.expectEqual(Turn{ .lines = 1 }, small.add(40, 3).?);
    try std.testing.expectEqual(0, small.lines.rem);
}

test "win32: a wheel's ticks go to the core as they are, its lines in pixels" {
    const Wheel = Surface.Mouse.Wheel;
    const ticks = Wheel.scrollBy(.{ .ticks = -2 }, 17);
    try std.testing.expectEqual(-2.0, ticks[0]);
    try std.testing.expectEqual(input.ScrollMods{}, ticks[1]);
    const lines = Wheel.scrollBy(.{ .lines = -3 }, 17);
    try std.testing.expectEqual(-51.0, lines[0]);
    try std.testing.expectEqual(input.ScrollMods{ .precision = true }, lines[1]);
}

test "win32: a finger's move scrolls from half a row on, and keeps what is left of one" {
    var pan: Surface.Mouse.Pan = .{ .id = 1, .anchor = 100, .start = .{ .x = 0, .y = 100 } };
    try std.testing.expectEqual(0, pan.add(109, 20));
    try std.testing.expectEqual(0, pan.add(91, 20));
    try std.testing.expectEqual(1, pan.add(110, 20));
    try std.testing.expectEqual(120, pan.anchor);
    // Three rows at once, and the eight pixels past them stay.
    try std.testing.expectEqual(3, pan.add(188, 20));
    try std.testing.expectEqual(180, pan.anchor);
    try std.testing.expectEqual(1, pan.add(190, 20));
    // Back up.
    try std.testing.expectEqual(-2, pan.add(160, 20));
    try std.testing.expectEqual(160, pan.anchor);
    // Rows of no height scroll nothing.
    try std.testing.expectEqual(0, pan.add(500, 0));
}

test "win32: a finger has left its place at half a row, across or down" {
    const at: win32.POINT = .{ .x = 50, .y = 100 };
    var pan: Surface.Mouse.Pan = .{ .id = 1, .anchor = at.y, .start = at };
    pan.track(.{ .x = 59, .y = 91 }, 20);
    try std.testing.expect(!pan.moved);
    pan.track(.{ .x = 40, .y = 100 }, 20);
    try std.testing.expect(pan.moved);
    pan = .{ .id = 1, .anchor = at.y, .start = at };
    pan.track(.{ .x = 50, .y = 110 }, 20);
    try std.testing.expect(pan.moved);
    // Having left, it has left, wherever it comes back to.
    pan.track(at, 20);
    try std.testing.expect(pan.moved);
}

test "win32: wheel points off the client area clamp to its edge" {
    const rect: win32.RECT = .{ .left = 0, .top = 0, .right = 800, .bottom = 600 };
    const Case = struct { pt: win32.POINT, in: win32.POINT };
    const cases = [_]Case{
        .{ .pt = .{ .x = 10, .y = 20 }, .in = .{ .x = 10, .y = 20 } },
        // The caption and the left border: above and left of the client.
        .{ .pt = .{ .x = 300, .y = -15 }, .in = .{ .x = 300, .y = 0 } },
        .{ .pt = .{ .x = -4, .y = 200 }, .in = .{ .x = 0, .y = 200 } },
        // Right and bottom are outside the RECT.
        .{ .pt = .{ .x = 800, .y = 600 }, .in = .{ .x = 799, .y = 599 } },
        .{ .pt = .{ .x = 5000, .y = -5000 }, .in = .{ .x = 799, .y = 0 } },
    };
    for (cases) |c| try std.testing.expectEqual(c.in, clampToRect(c.pt, rect));

    // A minimized window's empty client area.
    const empty: win32.RECT = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
    try std.testing.expectEqual(win32.POINT{ .x = 0, .y = 0 }, clampToRect(.{ .x = 9, .y = -9 }, empty));
}

test "win32: mouse message button bits" {
    // Raw wParams as the system packs them, so a wrong MK_ or XBUTTON
    // constant fails here: MK_LBUTTON 0x01, MK_RBUTTON 0x02, MK_SHIFT 0x04,
    // MK_CONTROL 0x08, MK_MBUTTON 0x10, MK_XBUTTON1 0x20, MK_XBUTTON2 0x40.
    const Button = Surface.Mouse.Button;
    try std.testing.expect(Button.downIn(0).eql(.empty));
    try std.testing.expect(Button.downIn(0x0045).eql(.initMany(&.{ .left, .x2 })));
    try std.testing.expect(Button.downIn(0x003A).eql(.initMany(&.{ .right, .middle, .x1 })));

    // GET_XBUTTON_WPARAM: XBUTTON1 is 1 and XBUTTON2 is 2 in the high
    // word; the low word holds the MK_ bits.
    try std.testing.expectEqual(Button.x2, Button.fromMessage(win32.WM_XBUTTONUP, 0x0002_0000).?);
    try std.testing.expectEqual(Button.x1, Button.fromMessage(win32.WM_XBUTTONDOWN, 0x0001_0020).?);
    try std.testing.expectEqual(null, Button.fromMessage(win32.WM_XBUTTONDOWN, 0x0003_0000));
}

test "win32: mouse sync owes a release for each button no longer down" {
    const Mouse = Surface.Mouse;
    const Set = Mouse.Button.Set;
    const Case = struct {
        held: Set,
        owed: Set = .empty,
        leave_owed: bool = false,
        captured: bool,
        down: ?Set,
        want: Mouse.Sync,
        held_after: Set,
    };
    const cases = [_]Case{
        // The capture was taken away (a prompt, the focus) with two
        // buttons held: both are released, then the pointer leaves.
        .{
            .held = .initMany(&.{ .left, .right }),
            .captured = false,
            .down = null,
            .want = .{ .release = .initMany(&.{ .left, .right }), .leave = true },
            .held_after = .empty,
        },
        // One of two buttons let go elsewhere: no leave, since the other
        // button is still dragging.
        .{
            .held = .initMany(&.{ .left, .right }),
            .captured = true,
            .down = .initOne(.right),
            .want = .{ .release = .initOne(.left) },
            .held_after = .initOne(.right),
        },
        // The last button let go elsewhere while captured.
        .{
            .held = .initOne(.left),
            .captured = true,
            .down = .empty,
            .want = .{ .release = .initOne(.left), .release_capture = true, .leave = true },
            .held_after = .empty,
        },
        // Captured, and no message to say otherwise: still held.
        .{
            .held = .initOne(.left),
            .captured = true,
            .down = null,
            .want = .{},
            .held_after = .initOne(.left),
        },
        // A button the core never saw pressed is not released.
        .{
            .held = .initOne(.left),
            .captured = true,
            .down = .initMany(&.{ .left, .right }),
            .want = .{},
            .held_after = .initOne(.left),
        },
        // A release and a leave that came while a prompt was open.
        .{
            .held = .empty,
            .owed = .initOne(.middle),
            .captured = false,
            .down = .empty,
            .want = .{ .release = .initOne(.middle), .leave = true },
            .held_after = .empty,
        },
        .{
            .held = .empty,
            .leave_owed = true,
            .captured = false,
            .down = null,
            .want = .{ .leave = true },
            .held_after = .empty,
        },
    };
    for (cases) |c| {
        var m: Mouse = .init();
        m.held = c.held;
        m.owed = c.owed;
        m.leave_owed = c.leave_owed;
        const got = m.sync(c.captured, c.down);
        try std.testing.expect(got.release.eql(c.want.release));
        try std.testing.expectEqual(c.want.release_capture, got.release_capture);
        try std.testing.expectEqual(c.want.leave, got.leave);
        try std.testing.expect(m.held.eql(c.held_after));
        try std.testing.expect(m.owed.eql(.empty));
        try std.testing.expectEqual(c.leave_owed and !got.leave, m.leave_owed);
    }

    // For every held set, every `down` and either capture state: a button
    // ends up still held or released, never both, never lost, and never
    // one that was not held.
    const buttons = comptime std.enums.values(Mouse.Button);
    const all = 1 << buttons.len;
    const setOf = struct {
        fn f(bits: usize) Set {
            var set: Set = .empty;
            for (buttons, 0..) |b, i| {
                if (bits & (@as(usize, 1) << @intCast(i)) != 0) set.insert(b);
            }
            return set;
        }
    }.f;
    for (0..all) |held_bits| {
        // One past the last set stands for no message (`down == null`).
        for (0..all + 1) |down_bits| {
            for ([_]bool{ false, true }) |captured| {
                var m: Mouse = .init();
                m.held = setOf(held_bits);
                const down: ?Set = if (down_bits == all) null else setOf(down_bits);
                const got = m.sync(captured, down);
                try std.testing.expect(got.release.intersectWith(m.held).eql(.empty));
                try std.testing.expect(got.release.unionWith(m.held).eql(setOf(held_bits)));
            }
        }
    }
}

test "win32: an invented release lands on another cell than the press" {
    // An 80x24 grid of 10x20 cells with 2 px of padding, and the leftover
    // pixels at the right and bottom, as without padding balance.
    const size: renderer.Size = .{
        .screen = .{ .width = 805, .height = 489 },
        .cell = .{ .width = 10, .height = 20 },
        .padding = .{ .top = 2, .bottom = 2, .left = 2, .right = 2 },
    };
    const grid = size.grid();
    try std.testing.expectEqual(80, grid.columns);
    try std.testing.expectEqual(24, grid.rows);

    const cell = struct {
        fn at(pos: apprt.CursorPos, s: renderer.Size) renderer.Coordinate.Grid {
            const surface: renderer.Coordinate = .{ .surface = .{ .x = pos.x, .y = pos.y } };
            return surface.convert(.grid, s).grid;
        }
    }.at;

    var y: u32 = 0;
    while (y < size.screen.height) : (y += 1) {
        var x: u32 = 0;
        while (x < size.screen.width) : (x += 1) {
            const press: apprt.CursorPos = .{ .x = @floatFromInt(x), .y = @floatFromInt(y) };
            const release = releasePoint(size.screen, press);

            // Outside the client area on both axes.
            try std.testing.expect(release.x < 0 or release.x >= 805);
            try std.testing.expect(release.y < 0 or release.y >= 489);

            // A corner cell, in another column and another row than the
            // press: the corner farthest from it.
            const p = cell(press, size);
            const r = cell(release, size);
            try std.testing.expect(r.x == 0 or r.x == grid.columns - 1);
            try std.testing.expect(r.y == 0 or r.y == grid.rows - 1);
            try std.testing.expect(p.x != r.x);
            try std.testing.expect(p.y != r.y);
        }
    }
}

test "win32: an empty window is not resized" {
    // lParam MAKELPARAM(width, height).
    try std.testing.expectEqual(SizeChange.empty, SizeChange.init(0));
    try std.testing.expectEqual(SizeChange.empty, SizeChange.init(0x0190_0000));
    try std.testing.expectEqual(SizeChange.empty, SizeChange.init(0x0000_0280));
    try std.testing.expectEqual(
        SizeChange{ .resize = .{ .width = 1920, .height = 1080 } },
        SizeChange.init(0x0438_0780),
    );

    // Unsigned: a client size is never negative, unlike a mouse position.
    try std.testing.expectEqual(
        SizeChange{ .resize = .{ .width = 0x9000, .height = 0x8000 } },
        SizeChange.init(0x8000_9000),
    );
}

test "win32: key text drops controls and decodes surrogate pairs" {
    const Text = Surface.Text;
    const Case = struct { msg: win32.UINT, units: []const u16, want: []const u8 };
    const twenty_a: [20]u16 = @splat('a');
    const sixteen_a: [16]u8 = @splat('a');
    const cases = [_]Case{
        .{ .msg = win32.WM_CHAR, .units = &.{'a'}, .want = "a" },
        .{ .msg = win32.WM_CHAR, .units = &.{ 0xD83D, 0xDE00 }, .want = "\u{1F600}" },
        // Backspace, Enter, Esc, Ctrl+A and Ctrl+Backspace's DEL: the
        // encoder derives these from the key.
        .{ .msg = win32.WM_CHAR, .units = &.{ 0x08, 0x0D, 0x1B, 0x01, 0x7F }, .want = "" },
        // An unpaired surrogate is dropped, not the rest of the keystroke.
        .{ .msg = win32.WM_CHAR, .units = &.{ 0xD800, 'a' }, .want = "a" },
        .{ .msg = win32.WM_CHAR, .units = &.{ 0xDE00, 'a' }, .want = "a" },
        .{ .msg = win32.WM_SYSCHAR, .units = &.{'x'}, .want = "x" },
        .{ .msg = win32.WM_CHAR, .units = &twenty_a, .want = &sixteen_a },
    };
    for (cases) |c| {
        var text: Text = .{};
        var carry: ?u16 = null;
        for (c.units) |u| text.add(c.msg, u, 0);
        text.finish(&carry);
        try std.testing.expectEqualStrings(c.want, text.utf8());
        try std.testing.expectEqual(null, carry);
    }

    // Dead keys are preedit; only the non-SYS messages mean "not Alt alone".
    const Flags = struct { msg: win32.UINT, composing: bool, from_char: bool };
    const flags = [_]Flags{
        .{ .msg = win32.WM_CHAR, .composing = false, .from_char = true },
        .{ .msg = win32.WM_DEADCHAR, .composing = true, .from_char = true },
        .{ .msg = win32.WM_SYSCHAR, .composing = false, .from_char = false },
        .{ .msg = win32.WM_SYSDEADCHAR, .composing = true, .from_char = false },
    };
    for (flags) |f| {
        var text: Text = .{};
        var carry: ?u16 = null;
        text.add(f.msg, '^', 0);
        text.finish(&carry);
        try std.testing.expectEqualStrings("^", text.utf8());
        try std.testing.expectEqual(f.composing, text.composing);
        try std.testing.expectEqual(f.from_char, text.from_char);
    }
}

test "win32: an accent that did not combine is taken out of the key's text" {
    const testing = std.testing;
    const Text = Surface.Text;
    const more: win32.LPARAM = fake_message;
    const Unit = struct { win32.UINT, u16, win32.LPARAM };
    const make = struct {
        fn text(units: []const Unit) Text {
            var result: Text = .{};
            for (units) |u| result.add(u[0], u[1], u[2]);
            return result;
        }
    }.text;

    // Enter after a dead key: the accent, then Enter's own character.
    var carry: ?u16 = null;
    var enter = make(&.{ .{ win32.WM_CHAR, '^', more }, .{ win32.WM_CHAR, 0x0D, 0 } });
    try testing.expect(enter.mayHaveFlushed());
    var accent = enter.takeFlushed(&.{0x0D});
    accent.finish(&carry);
    enter.finish(&carry);
    try testing.expectEqualStrings("^", accent.utf8());
    try testing.expect(!accent.composing);
    try testing.expect(accent.from_char);
    try testing.expect(enter.from_char);
    try testing.expectEqual(1, accent.units_len);
    try testing.expect(accent.more.isSet(0));
    // Enter is left with its control character, which is no text.
    try testing.expectEqualStrings("", enter.utf8());
    try testing.expectEqualSlices(u16, &.{0x0D}, enter.units[0..enter.units_len]);
    try testing.expect(!enter.more.isSet(0));

    // A letter it does not combine with, and the dead key again, which
    // types the accent itself then.
    for ([_]u16{ 'x', '^' }) |own| {
        var key = make(&.{ .{ win32.WM_CHAR, '^', more }, .{ win32.WM_CHAR, own, 0 } });
        var front = key.takeFlushed(&.{own});
        front.finish(&carry);
        key.finish(&carry);
        try testing.expectEqualStrings("^", front.utf8());
        try testing.expectEqual(1, key.units_len);
        try testing.expectEqual(own, key.units[0]);
    }

    // With Alt held they are system characters, both.
    var sys = make(&.{ .{ win32.WM_SYSCHAR, '^', more }, .{ win32.WM_SYSCHAR, 'x', 0 } });
    const sys_front = sys.takeFlushed(&.{'x'});
    try testing.expectEqual(1, sys_front.units_len);
    try testing.expect(!sys_front.from_char);
    try testing.expect(!sys.from_char);

    // Nothing is taken from these, which stay whole:
    const whole = [_]struct { []const Unit, []const u16 }{
        // an accent that combined: one character, not the key's own.
        .{ &.{.{ win32.WM_CHAR, 0xEA, 0 }}, &.{'e'} },
        // a key that types two letters, and one that types a letter
        // outside the Basic Multilingual Plane.
        .{ &.{ .{ win32.WM_CHAR, 0x0644, more }, .{ win32.WM_CHAR, 0x0627, 0 } }, &.{ 0x0644, 0x0627 } },
        .{ &.{ .{ win32.WM_CHAR, 0xD83A, more }, .{ win32.WM_CHAR, 0xDD3B, 0 } }, &.{ 0xD83A, 0xDD3B } },
        // a key alone, a dead key alone, and no text.
        .{ &.{.{ win32.WM_CHAR, 'a', 0 }}, &.{'a'} },
        .{ &.{.{ win32.WM_DEADCHAR, '^', 0 }}, &.{'^'} },
        .{ &.{}, &.{'a'} },
        // a key that types nothing now, whatever marks its text has.
        .{ &.{ .{ win32.WM_CHAR, '^', more }, .{ win32.WM_CHAR, 'x', 0 } }, &.{} },
        .{ &.{ .{ win32.WM_CHAR, '^', more }, .{ win32.WM_CHAR, 'x', more } }, &.{} },
        .{ &.{.{ win32.WM_CHAR, '^', more }}, &.{} },
        // text that does not end with what the key types.
        .{ &.{ .{ win32.WM_CHAR, '^', more }, .{ win32.WM_CHAR, 'x', 0 } }, &.{'y'} },
        // a character in front that Windows did not mark as one of
        // several, and a text with a dead character, in front or
        // behind.
        .{ &.{ .{ win32.WM_CHAR, '^', 0 }, .{ win32.WM_CHAR, 'x', 0 } }, &.{'x'} },
        .{ &.{ .{ win32.WM_DEADCHAR, '^', more }, .{ win32.WM_CHAR, 'x', 0 } }, &.{'x'} },
        .{ &.{ .{ win32.WM_CHAR, '^', more }, .{ win32.WM_DEADCHAR, 0xB4, 0 } }, &.{0xB4} },
        // a second character in front that is not marked.
        .{ &.{ .{ win32.WM_CHAR, '^', more }, .{ win32.WM_CHAR, 'x', 0 }, .{ win32.WM_CHAR, 'y', 0 } }, &.{'y'} },
    };
    for (whole) |case| {
        var text = make(case[0]);
        const before = text;
        // Only a text with a marked character in front of another can
        // have such an accent, and the layout is asked for no other.
        const can = case[0].len >= 2 and case[0][0][2] == more and !before.composing;
        try testing.expectEqual(can, text.mayHaveFlushed());
        try testing.expectEqual(0, text.takeFlushed(case[1]).units_len);
        try testing.expectEqual(before.units_len, text.units_len);
        try testing.expectEqualSlices(u16, before.units[0..before.units_len], text.units[0..text.units_len]);
        try testing.expectEqual(before.composing, text.composing);
    }

    // An accent in front of a key that types two letters.
    var both = make(&.{
        .{ win32.WM_CHAR, '^', more },
        .{ win32.WM_CHAR, 0x0644, more },
        .{ win32.WM_CHAR, 0x0627, 0 },
    });
    const lone = both.takeFlushed(&.{ 0x0644, 0x0627 });
    try testing.expectEqualSlices(u16, &.{'^'}, lone.units[0..lone.units_len]);
    try testing.expectEqualSlices(u16, &.{ 0x0644, 0x0627 }, both.units[0..both.units_len]);
    try testing.expect(both.more.isSet(0));
    try testing.expect(!both.more.isSet(1));
}

test "win32: a Ctrl chord with no text takes its key's character" {
    const testing = std.testing;
    const Text = Surface.Text;
    const ctrl: input.Mods = .{ .ctrl = true };

    // Ctrl+I: Windows posts a tab, which is dropped, so the chord has no
    // text and takes the key's.
    var text: Text = .{};
    text.add(win32.WM_CHAR, 0x09, 0);
    var carry: ?u16 = null;
    text.finish(&carry);
    try testing.expectEqualStrings("", text.utf8());
    try testing.expect(text.wantsChord(.press, ctrl, false));
    try testing.expect(text.wantsChord(.repeat, ctrl, false));
    // With a dead key pending the layout would give its accent.
    try testing.expect(!text.wantsChord(.press, ctrl, true));
    text.set('i');
    try testing.expectEqualStrings("i", text.utf8());

    // Not a release, not without Ctrl, not a key that produced text
    // (AltGr), and so not a dead key.
    try testing.expect(!(Text{}).wantsChord(.release, ctrl, false));
    try testing.expect(!(Text{}).wantsChord(.press, .{ .shift = true, .alt = true }, false));
    try testing.expect(!text.wantsChord(.press, ctrl, false));
    var dead: Text = .{};
    dead.add(win32.WM_DEADCHAR, '^', 0);
    dead.finish(&carry);
    try testing.expect(!dead.wantsChord(.press, ctrl, false));

    // A key with no character, and the keys whose character is a
    // control, stay without text.
    for ([_]u21{ 0, '\r', '\t', 0x1B, 0x08, 0x7F }) |cp| {
        var none: Text = .{};
        none.set(cp);
        try testing.expectEqualStrings("", none.utf8());
    }
    var wide: Text = .{};
    wide.set(0x00E9);
    try testing.expectEqualStrings("\u{E9}", wide.utf8());
}

test "win32: a key message's record" {
    // The characters of the releases are the US layout's.
    if (inputLanguage() != 0x0409) return error.SkipZigTest;

    const testing = std.testing;
    const Text = Surface.Text;
    var records: Surface.KeyRecords = .{};
    var carry: ?u16 = null;
    const none: Text = .{};
    const up: win32.LPARAM = @bitCast(@as(usize, 0xC0000000));
    const idle = std.mem.zeroes([256]win32.BYTE);
    var shift = idle;
    shift[@intCast(win32.VK_SHIFT)] = 0x80;

    // Shift+A, the second repeat, and its release: the message's own
    // fields and the character it collected.
    var a: Text = .{};
    a.add(win32.WM_CHAR, 'A', 0);
    a.finish(&carry);
    const a_down: win32.LPARAM = 0x001E0002;
    const down = records.forMessage(win32.WM_KEYDOWN, 'A', a_down, 0x1E, .press, &a, &shift).own().?;
    try testing.expectEqual(0x41, down.virtual_key);
    try testing.expectEqual(0x1E, down.scan_code);
    try testing.expectEqual('A', down.unit);
    try testing.expectEqual(0x10, down.control_key_state);
    try testing.expectEqual(2, down.repeat_count);
    // Held, it repeats, and each repeat has the character like the
    // press.
    const held_down: win32.LPARAM = 0x40000000;
    const repeated = records.forMessage(win32.WM_KEYDOWN, 'A', a_down | held_down, 0x1E, .repeat, &a, &shift).own().?;
    try testing.expectEqual('A', repeated.unit);
    try testing.expectEqual(0x1E, repeated.scan_code);
    try testing.expectEqual(2, repeated.repeat_count);
    try testing.expectEqual('A', records.forMessage(win32.WM_KEYUP, 'A', a_down | up, 0x1E, .release, &none, &shift).own().?.unit);

    // Alt+F: the press has the character and the release has none.
    // Released as another key it has one, with Alt held or not.
    var f: Text = .{};
    f.add(win32.WM_SYSCHAR, 'f', 0);
    f.finish(&carry);
    var alt = idle;
    alt[@intCast(win32.VK_MENU)] = 0x80;
    alt[@intCast(win32.VK_LMENU)] = 0x80;
    const f_down: win32.LPARAM = 0x20210001;
    for ([_]struct { win32.UINT, *const [256]win32.BYTE, u16 }{
        .{ win32.WM_SYSKEYUP, &alt, 0 },
        .{ win32.WM_KEYUP, &alt, 'f' },
        .{ win32.WM_KEYUP, &idle, 'f' },
    }) |case| {
        const f_press = records.forMessage(win32.WM_SYSKEYDOWN, 'F', f_down, 0x21, .press, &f, &alt).own().?;
        try testing.expectEqual('f', f_press.unit);
        try testing.expectEqual(0x02, f_press.control_key_state);
        const f_up = records.forMessage(case[0], 'F', f_down | up, 0x21, .release, &none, case[1]).own().?;
        try testing.expectEqual(case[2], f_up.unit);
        try testing.expectEqual(0x46, f_up.virtual_key);
        try testing.expectEqual(0x21, f_up.scan_code);
    }

    // A release has the character of the state it is released in:
    // Shift+A let go after Shift, A let go after Shift went down, and I
    // with Ctrl likewise.
    var lower_a: Text = .{};
    lower_a.add(win32.WM_CHAR, 'a', 0);
    lower_a.finish(&carry);
    var tab: Text = .{};
    tab.add(win32.WM_CHAR, 0x09, 0);
    tab.finish(&carry);
    var lower_i: Text = .{};
    lower_i.add(win32.WM_CHAR, 'i', 0);
    lower_i.finish(&carry);
    var ctrl = idle;
    ctrl[@intCast(win32.VK_CONTROL)] = 0x80;
    ctrl[@intCast(win32.VK_LCONTROL)] = 0x80;
    const i_down: win32.LPARAM = 0x00170001;
    for ([_]struct { win32.UINT, win32.LPARAM, u32, *const Text, *const [256]win32.BYTE, *const [256]win32.BYTE, u16 }{
        .{ 'A', a_down, 0x1E, &a, &shift, &idle, 'a' },
        .{ 'A', a_down, 0x1E, &lower_a, &idle, &shift, 'A' },
        .{ 'I', i_down, 0x17, &tab, &ctrl, &idle, 'i' },
        .{ 'I', i_down, 0x17, &lower_i, &idle, &ctrl, 0x09 },
    }) |case| {
        const pressed = records.forMessage(win32.WM_KEYDOWN, case[0], case[1], case[2], .press, case[3], case[4]).own().?;
        try testing.expectEqual(case[3].units[0], pressed.unit);
        const released = records.forMessage(win32.WM_KEYUP, case[0], case[1] | up, case[2], .release, &none, case[5]).own().?;
        try testing.expectEqual(case[6], released.unit);
    }

    // Two keys held together each have their own, in either order of
    // release.
    var b: Text = .{};
    b.add(win32.WM_CHAR, 'b', 0);
    b.finish(&carry);
    var c: Text = .{};
    c.add(win32.WM_CHAR, 'c', 0);
    c.finish(&carry);
    try testing.expectEqual('b', records.forMessage(win32.WM_KEYDOWN, 'B', 0x00300001, 0x30, .press, &b, &idle).own().?.unit);
    try testing.expectEqual('c', records.forMessage(win32.WM_KEYDOWN, 'C', 0x002E0001, 0x2E, .press, &c, &idle).own().?.unit);
    try testing.expectEqual('b', records.forMessage(win32.WM_KEYUP, 'B', 0x00300001 | up, 0x30, .release, &none, &idle).own().?.unit);
    try testing.expectEqual('c', records.forMessage(win32.WM_KEYUP, 'C', 0x002E0001 | up, 0x2E, .release, &none, &idle).own().?.unit);

    // Keys injected without a scan code. One that types nothing gets
    // the scan code the layout has for it, and keeps what its message
    // said of being an extended key. The last, Media Stop, is one whose
    // scan code has the extended prefix in the layout, and is marked.
    for ([_]struct { win32.UINT, win32.LPARAM, u16, u16 }{
        .{ 0x74, 0x00000001, 0x3F, 0 },
        .{ 0x25, 0x00000001, 0x4B, 0 },
        .{ 0x25, 0x01000001, 0x4B, 0x100 },
        .{ 0xB2, 0x00000001, 0x24, 0x100 },
    }) |case| {
        const scan = scanCode(case[0], case[1]);
        for ([_]struct { win32.UINT, input.Action, win32.LPARAM }{
            .{ win32.WM_KEYDOWN, .press, case[1] },
            .{ win32.WM_KEYUP, .release, case[1] | up },
        }) |half| {
            const mapped = records.forMessage(half[0], case[0], half[2], scan, half[1], &none, &idle).own().?;
            try testing.expectEqual(case[0], mapped.virtual_key);
            try testing.expectEqual(case[2], mapped.scan_code);
            try testing.expectEqual(case[3], mapped.control_key_state);
        }
    }

    // One that types a character keeps scan code 0.
    var lower: Text = .{};
    lower.add(win32.WM_CHAR, 'a', 0);
    lower.finish(&carry);
    const a_scan = scanCode('A', 1);
    try testing.expectEqual(0, records.forMessage(win32.WM_KEYDOWN, 'A', 1, a_scan, .press, &lower, &idle).own().?.scan_code);
    try testing.expectEqual(0, records.forMessage(win32.WM_KEYUP, 'A', 1 | up, a_scan, .release, &none, &idle).own().?.scan_code);
    // Released as a system key it has no character, and gets one.
    try testing.expectEqual('a', records.forMessage(win32.WM_KEYDOWN, 'A', 1, a_scan, .press, &lower, &idle).own().?.unit);
    try testing.expectEqual(0x1E, records.forMessage(win32.WM_SYSKEYUP, 'A', 1 | up, a_scan, .release, &none, &alt).own().?.scan_code);

    // A key code the layout has no key for has no record, pressed or
    // released.
    const no_scan = scanCode(0xFF, 1);
    try testing.expectEqual(null, records.forMessage(win32.WM_KEYDOWN, 0xFF, 1, no_scan, .press, &none, &idle).own());
    try testing.expectEqual(null, records.forMessage(win32.WM_KEYUP, 0xFF, 1 | up, no_scan, .release, &none, &idle).own());
    // Had its press brought a character, it would have one, and then
    // so has its release, though that has neither a character nor a
    // scan code: the press settles it.
    try testing.expectEqual('a', records.forMessage(win32.WM_KEYDOWN, 0xFF, 1, no_scan, .press, &lower, &idle).own().?.unit);
    const settled = records.forMessage(win32.WM_SYSKEYUP, 0xFF, 1 | up, no_scan, .release, &none, &alt).own().?;
    try testing.expectEqual(0, settled.unit);
    try testing.expectEqual(0, settled.scan_code);
    // And a release that comes again has none.
    try testing.expectEqual(null, records.forMessage(win32.WM_SYSKEYUP, 0xFF, 1 | up, no_scan, .release, &none, &alt).own());
    // Pressed with a record and then, with no release between, without
    // one: the last press settles it, and the release has none.
    try testing.expectEqual('a', records.forMessage(win32.WM_KEYDOWN, 0xFF, 1, no_scan, .press, &lower, &idle).own().?.unit);
    try testing.expectEqual(null, records.forMessage(win32.WM_KEYDOWN, 0xFF, 1, no_scan, .press, &none, &idle).own());
    try testing.expectEqual(null, records.forMessage(win32.WM_KEYUP, 0xFF, 1 | up, no_scan, .release, &none, &idle).own());
    // A repeat settles it as a press does: pressed without a record
    // and repeated with one, it is released with one.
    try testing.expectEqual(null, records.forMessage(win32.WM_KEYDOWN, 0xFF, 1, no_scan, .press, &none, &idle).own());
    try testing.expectEqual('a', records.forMessage(win32.WM_KEYDOWN, 0xFF, 1 | held_down, no_scan, .repeat, &lower, &idle).own().?.unit);
    try testing.expect(records.forMessage(win32.WM_KEYUP, 0xFF, 1 | up, no_scan, .release, &none, &idle).own() != null);
    try testing.expectEqual(null, records.forMessage(win32.WM_KEYUP, 0xFF, 1 | up, no_scan, .release, &none, &idle).own());

    // Injected text is VK_PACKET with no scan code, a press and a
    // release for each UTF-16 unit, half a surrogate pair included, and
    // with the modifiers held.
    const packet_down: win32.LPARAM = 0x00710001;
    for ([_]struct { u16, *const [256]win32.BYTE, u16 }{
        .{ 'q', &idle, 0 },
        .{ 0xE9, &shift, 0x10 },
        .{ 0xD83D, &idle, 0 },
        .{ 0xDE00, &idle, 0 },
    }) |case| {
        var unit: Text = .{};
        unit.add(win32.WM_CHAR, case[0], 0);
        unit.finish(&carry);
        for ([_]struct { win32.UINT, input.Action, *const Text, win32.LPARAM }{
            .{ win32.WM_KEYDOWN, .press, &unit, packet_down },
            .{ win32.WM_KEYUP, .release, &none, packet_down | up },
        }) |half| {
            const packet = records.forMessage(half[0], win32.VK_PACKET, half[3], 0, half[1], half[2], case[1]).own().?;
            try testing.expectEqual(0xE7, packet.virtual_key);
            try testing.expectEqual(0, packet.scan_code);
            try testing.expectEqual(case[0], packet.unit);
            try testing.expectEqual(case[2], packet.control_key_state);
            try testing.expectEqual(1, packet.repeat_count);
        }
    }
    carry = null;

    // Two held together are each released with the last one's
    // character, and so is a release that follows them.
    var x: Text = .{};
    x.add(win32.WM_CHAR, 'x', 0);
    x.finish(&carry);
    var y: Text = .{};
    y.add(win32.WM_CHAR, 'y', 0);
    y.finish(&carry);
    // The second comes as a repeat: the key was down already.
    const again: win32.LPARAM = 0x40000001;
    try testing.expectEqual('x', records.forMessage(win32.WM_KEYDOWN, win32.VK_PACKET, 1, 0, .press, &x, &idle).own().?.unit);
    try testing.expectEqual('y', records.forMessage(win32.WM_KEYDOWN, win32.VK_PACKET, again, 0, .repeat, &y, &idle).own().?.unit);
    for (0..3) |_| {
        try testing.expectEqual('y', records.forMessage(win32.WM_KEYUP, win32.VK_PACKET, 1 | up, 0, .release, &none, &idle).own().?.unit);
    }

    // Three that overlap, as typed fast through a remote client: x, y,
    // x let go, z, y let go, z let go. The first release ends the key
    // for Windows, so z comes as a press, and each of the three
    // releases has a record.
    var z: Text = .{};
    z.add(win32.WM_CHAR, 'z', 0);
    z.finish(&carry);
    for ([_]struct { input.Action, *const Text, win32.LPARAM, u16 }{
        .{ .press, &x, 1, 'x' },
        .{ .repeat, &y, again, 'y' },
        .{ .release, &none, 1 | up, 'y' },
        .{ .press, &z, 1, 'z' },
        .{ .release, &none, 1 | up, 'z' },
        .{ .release, &none, 1 | up, 'z' },
    }) |case| {
        const msg: win32.UINT = if (case[0] == .release) win32.WM_KEYUP else win32.WM_KEYDOWN;
        try testing.expectEqual(case[3], records.forMessage(msg, win32.VK_PACKET, case[2], 0, case[0], case[1], &idle).own().?.unit);
    }

    // One that repeats by itself has one release for its presses.
    for ([_]input.Action{ .press, .repeat, .repeat }) |action| {
        try testing.expectEqual('x', records.forMessage(win32.WM_KEYDOWN, win32.VK_PACKET, 1, 0, action, &x, &idle).own().?.unit);
    }
    try testing.expectEqual('x', records.forMessage(win32.WM_KEYUP, win32.VK_PACKET, 1 | up, 0, .release, &none, &idle).own().?.unit);

    // One that brought no character has no record, nor has a release
    // after it, until the next that brings one.
    try testing.expectEqual(null, records.forMessage(win32.WM_KEYDOWN, win32.VK_PACKET, 1, 0, .press, &none, &idle).own());
    try testing.expectEqual(null, records.forMessage(win32.WM_KEYUP, win32.VK_PACKET, 1 | up, 0, .release, &none, &idle).own());
    try testing.expectEqual('y', records.forMessage(win32.WM_KEYDOWN, win32.VK_PACKET, 1, 0, .press, &y, &idle).own().?.unit);
    try testing.expectEqual('y', records.forMessage(win32.WM_KEYUP, win32.VK_PACKET, 1 | up, 0, .release, &none, &idle).own().?.unit);

    // And none before the first press.
    var fresh: Surface.KeyRecords = .{};
    try testing.expectEqual(null, fresh.forMessage(win32.WM_KEYUP, win32.VK_PACKET, 1 | up, 0, .release, &none, &idle).own());

    // Left Windows+F13: the Windows key has its record and F13 has its
    // own, with nothing in it for the Windows key.
    var win = idle;
    win[@intCast(win32.VK_LWIN)] = 0x80;
    const win_down: win32.LPARAM = 0x015B0001;
    const lwin = records.forMessage(win32.WM_KEYDOWN, win32.VK_LWIN, win_down, 0xE05B, .press, &none, &win).own().?;
    try testing.expectEqual(0x5B, lwin.virtual_key);
    try testing.expectEqual(0x5B, lwin.scan_code);
    try testing.expectEqual(0x100, lwin.control_key_state);
    const f13 = records.forMessage(win32.WM_KEYDOWN, 0x7C, 0x00640001, 0x64, .press, &none, &win).own().?;
    try testing.expectEqual(0x7C, f13.virtual_key);
    try testing.expectEqual(0x64, f13.scan_code);
    try testing.expectEqual(0, f13.control_key_state);
    try testing.expectEqual(0x7C, records.forMessage(win32.WM_KEYUP, 0x7C, 0x00640001 | up, 0x64, .release, &none, &win).own().?.virtual_key);
    try testing.expectEqual(0x100, records.forMessage(win32.WM_KEYUP, win32.VK_LWIN, win_down | up, 0xE05B, .release, &none, &idle).own().?.control_key_state);

    // A dead key's press has a record, the key with no character, and
    // so its release has one. The key code and scan code are the
    // German layout's; the US one has no such key, and none is needed
    // for the press.
    var dead: Text = .{};
    dead.add(win32.WM_DEADCHAR, '^', 0x00290001);
    dead.finish(&carry);
    const dead_down = records.forMessage(win32.WM_KEYDOWN, 0xDC, 0x00290001, 0x29, .press, &dead, &idle);
    try testing.expectEqual(1, dead_down.len);
    try testing.expectEqual(0, dead_down.own().?.unit);
    try testing.expectEqual(0x29, dead_down.own().?.scan_code);
    // Let go on the US layout these cases are for, where the key
    // types a backslash.
    const dead_up = records.forMessage(win32.WM_KEYUP, 0xDC, 0x00290001 | up, 0x29, .release, &none, &idle);
    try testing.expectEqual(1, dead_up.len);
    try testing.expectEqual('\\', dead_up.own().?.unit);
    try testing.expectEqual(0x29, dead_up.own().?.scan_code);

    // Enter after it has two, the accent's first, and is released.
    var flushed: Text = .{};
    flushed.add(win32.WM_CHAR, '^', 0x021C0001);
    flushed.add(win32.WM_CHAR, 0x0D, 0x001C0001);
    flushed.finish(&carry);
    const enter = records.forMessage(win32.WM_KEYDOWN, 0x0D, 0x001C0001, 0x1C, .press, &flushed, &idle).slice();
    try testing.expectEqual(2, enter.len);
    try testing.expectEqual('^', enter[0].unit);
    try testing.expectEqual(0, enter[0].scan_code);
    try testing.expectEqual(0x0D, enter[0].virtual_key);
    try testing.expectEqual(0x0D, enter[1].unit);
    try testing.expectEqual(0x1C, enter[1].scan_code);
    const enter_up = records.forMessage(win32.WM_KEYUP, 0x0D, 0x001C0001 | up, 0x1C, .release, &none, &idle).slice();
    try testing.expectEqual(1, enter_up.len);
    try testing.expectEqual(0x0D, enter_up[0].unit);
}

test "win32: a press has a record for each character message" {
    const testing = std.testing;
    const Text = Surface.Text;
    const pressed = Surface.KeyRecords.pressed;
    const fields: input.KeyEvent.Win32Record = .{
        .virtual_key = 0x0D,
        .scan_code = 0x1C,
        .control_key_state = 0x20,
        .repeat_count = 2,
    };
    // What Windows sets in every character message of a key message
    // but the last.
    const more: win32.LPARAM = fake_message;

    // No message, no record: the key message's own is `forMessage`'s.
    try testing.expectEqual(0, pressed(&.{}, fields).len);

    // Enter: the control character, though the key text drops it.
    var enter: Text = .{};
    enter.add(win32.WM_CHAR, 0x0D, 0x001C0002);
    try testing.expectEqualSlices(input.KeyEvent.Win32Record, &.{
        .{ .virtual_key = 0x0D, .scan_code = 0x1C, .unit = 0x0D, .control_key_state = 0x20, .repeat_count = 2 },
    }, pressed(&enter, fields).slice());

    // A dead key: the key, with no character yet.
    var dead: Text = .{};
    dead.add(win32.WM_DEADCHAR, '^', 0x00290001);
    const accent = pressed(&dead, fields).slice();
    try testing.expectEqual(1, accent.len);
    try testing.expectEqual(0, accent[0].unit);
    try testing.expectEqual(0x1C, accent[0].scan_code);

    // Enter after it: the accent did not combine and comes first, as
    // this key's but with no scan code, and then Enter.
    var flushed: Text = .{};
    flushed.add(win32.WM_CHAR, '^', 0x001C0001 | more);
    flushed.add(win32.WM_CHAR, 0x0D, 0x001C0001);
    try testing.expectEqualSlices(input.KeyEvent.Win32Record, &.{
        .{ .virtual_key = 0x0D, .scan_code = 0, .unit = '^', .control_key_state = 0x20, .repeat_count = 2 },
        .{ .virtual_key = 0x0D, .scan_code = 0x1C, .unit = 0x0D, .control_key_state = 0x20, .repeat_count = 2 },
    }, pressed(&flushed, fields).slice());

    // A key that types a letter outside the Basic Multilingual Plane:
    // each half, the first with no scan code. A key that types two
    // letters is the same.
    var pair: Text = .{};
    pair.add(win32.WM_CHAR, 0xD83A, more);
    pair.add(win32.WM_CHAR, 0xDD3B, 0);
    const halves = pressed(&pair, fields).slice();
    try testing.expectEqual(2, halves.len);
    try testing.expectEqual(0xD83A, halves[0].unit);
    try testing.expectEqual(0, halves[0].scan_code);
    try testing.expectEqual(0xDD3B, halves[1].unit);
    try testing.expectEqual(0x1C, halves[1].scan_code);

    // An accent in front of a dead key of its own, on a layout that
    // has one follow the other.
    var chained: Text = .{};
    chained.add(win32.WM_CHAR, '^', more);
    chained.add(win32.WM_DEADCHAR, 0xB4, 0);
    const chain = pressed(&chained, fields).slice();
    try testing.expectEqual(2, chain.len);
    try testing.expectEqual('^', chain[0].unit);
    try testing.expectEqual(0, chain[1].unit);
    try testing.expectEqual(0x1C, chain[1].scan_code);

    // A system character is a character like another.
    var sys: Text = .{};
    sys.add(win32.WM_SYSCHAR, 'f', 0x20210001);
    try testing.expectEqual('f', pressed(&sys, fields).own().?.unit);
}

test "win32: AltGr's Left Ctrl has its record in front of the Right Alt's" {
    const testing = std.testing;
    const Text = Surface.Text;
    const KeyRecords = Surface.KeyRecords;
    const Record = input.KeyEvent.Win32Record;
    const up: win32.LPARAM = @bitCast(@as(usize, 0xC0000000));
    const ctrl_msg: win32.LPARAM = 0x001D0001;
    const fake: win32.LPARAM = fake_message;
    const alt_msg: win32.LPARAM = 0x01380001;
    const alt_scan = scanCode(win32.VK_MENU, alt_msg);

    // The key state at each of the four messages of AltGr pressed and
    // let go: Ctrl down, Right Alt down, Ctrl up, Right Alt up.
    const idle = std.mem.zeroes([256]win32.BYTE);
    var ctrl = idle;
    ctrl[@intCast(win32.VK_CONTROL)] = 0x80;
    ctrl[@intCast(win32.VK_LCONTROL)] = 0x80;
    var both = ctrl;
    both[@intCast(win32.VK_MENU)] = 0x80;
    both[@intCast(win32.VK_RMENU)] = 0x80;
    var alt = idle;
    alt[@intCast(win32.VK_MENU)] = 0x80;
    alt[@intCast(win32.VK_RMENU)] = 0x80;

    // What the window procedure does with them.
    const Keys = struct {
        records: KeyRecords = .{},

        fn ctrlMessage(self: *@This(), lparam: win32.LPARAM, action: input.Action, state: ?*const [256]win32.BYTE) void {
            _ = self.records.takeAltGrCtrl();
            self.records.altGrCtrl(win32.VK_CONTROL, lparam, action, state);
        }

        fn message(
            self: *@This(),
            msg: win32.UINT,
            vk: win32.UINT,
            lparam: win32.LPARAM,
            scan: u32,
            action: input.Action,
            state: *const [256]win32.BYTE,
        ) input.KeyEvent.Win32Records {
            const none: Text = .{};
            const kept = self.records.takeAltGrCtrl();
            return KeyRecords.afterAltGrCtrl(
                kept,
                vk,
                lparam,
                self.records.forMessage(msg, vk, lparam, scan, action, &none, state),
            );
        }
    };
    var keys: Keys = .{};

    // As a console window of Windows' own has them: Ctrl with only
    // itself held, then Right Alt with both; Ctrl up with Right Alt
    // still held, then Right Alt with nothing.
    keys.ctrlMessage(ctrl_msg, .press, &ctrl);
    try testing.expectEqualSlices(Record, &.{
        .{ .virtual_key = 0x11, .scan_code = 0x1D, .control_key_state = 0x0008 },
        .{ .virtual_key = 0x12, .scan_code = 0x38, .control_key_state = 0x0109 },
    }, keys.message(win32.WM_KEYDOWN, win32.VK_MENU, alt_msg, alt_scan, .press, &both).slice());
    keys.ctrlMessage(ctrl_msg | up, .release, &alt);
    try testing.expectEqualSlices(Record, &.{
        .{ .virtual_key = 0x11, .scan_code = 0x1D, .control_key_state = 0x0001 },
        .{ .virtual_key = 0x12, .scan_code = 0x38, .control_key_state = 0x0100 },
    }, keys.message(win32.WM_KEYUP, win32.VK_MENU, alt_msg | up, alt_scan, .release, &idle).slice());

    // The real Left Ctrl pressed and let go while AltGr is held has
    // its own, and AltGr's Ctrl is still released after it.
    keys.ctrlMessage(ctrl_msg, .press, &ctrl);
    try testing.expectEqual(2, keys.message(win32.WM_KEYDOWN, win32.VK_MENU, alt_msg, alt_scan, .press, &both).len);
    try testing.expectEqual(1, keys.message(win32.WM_KEYDOWN, win32.VK_CONTROL, ctrl_msg, 0x1D, .press, &both).len);
    try testing.expectEqual(1, keys.message(win32.WM_KEYUP, win32.VK_CONTROL, ctrl_msg | up, 0x1D, .release, &alt).len);
    keys.ctrlMessage(ctrl_msg | up, .release, &alt);
    const after = keys.message(win32.WM_KEYUP, win32.VK_MENU, alt_msg | up, alt_scan, .release, &idle).slice();
    try testing.expectEqual(2, after.len);
    try testing.expectEqual(0x11, after[0].virtual_key);

    // A release with no press before it has none, and the Right Alt
    // only its own.
    keys.ctrlMessage(ctrl_msg | up, .release, &alt);
    try testing.expectEqual(0, keys.message(win32.WM_KEYUP, win32.VK_MENU, alt_msg | up, alt_scan, .release, &idle).len);
    keys.ctrlMessage(ctrl_msg | up, .release, &alt);
    try testing.expectEqual(1, keys.message(win32.WM_KEYDOWN, win32.VK_MENU, alt_msg, alt_scan, .press, &alt).len);
    _ = keys.message(win32.WM_KEYUP, win32.VK_MENU, alt_msg | up, alt_scan, .release, &idle);

    // It is for the key message behind it alone: not another key's,
    // nor a Right Alt's that comes later, nor the Left Alt's.
    keys.ctrlMessage(ctrl_msg, .press, &ctrl);
    try testing.expectEqual(1, keys.message(win32.WM_KEYDOWN, 0x74, 0x003F0001, 0x3F, .press, &ctrl).len);
    try testing.expectEqual(1, keys.message(win32.WM_KEYDOWN, win32.VK_MENU, alt_msg, alt_scan, .press, &both).len);
    keys = .{};
    keys.ctrlMessage(ctrl_msg, .press, &ctrl);
    try testing.expectEqual(1, keys.message(win32.WM_SYSKEYDOWN, win32.VK_MENU, 0x20380001, 0x38, .press, &both).len);

    // One Windows marked has no record, as there, and neither has its
    // release. Nor has one whose key state cannot be read.
    keys = .{};
    keys.ctrlMessage(ctrl_msg | fake, .press, &ctrl);
    try testing.expectEqual(1, keys.message(win32.WM_KEYDOWN, win32.VK_MENU, alt_msg, alt_scan, .press, &both).len);
    keys.ctrlMessage(ctrl_msg | up, .release, &alt);
    try testing.expectEqual(1, keys.message(win32.WM_KEYUP, win32.VK_MENU, alt_msg | up, alt_scan, .release, &idle).len);
    keys.ctrlMessage(ctrl_msg, .press, null);
    try testing.expectEqual(1, keys.message(win32.WM_KEYDOWN, win32.VK_MENU, alt_msg, alt_scan, .press, &both).len);

    // Any key message so marked has none, pressed or released.
    try testing.expectEqual(0, keys.message(win32.WM_KEYDOWN, 0x74, 0x003F0001 | fake, 0x3F, .press, &idle).len);
    try testing.expectEqual(0, keys.message(win32.WM_KEYUP, 0x74, 0x003F0001 | fake | up, 0x3F, .release, &idle).len);
    try testing.expectEqual(1, keys.message(win32.WM_KEYDOWN, 0x74, 0x003F0001, 0x3F, .press, &idle).len);
    try testing.expectEqual(0, keys.message(win32.WM_KEYUP, 0x74, 0x003F0001 | fake | up, 0x3F, .release, &idle).len);
}

test "win32: a release has a record for each character the key types then" {
    const testing = std.testing;
    const released = Surface.KeyRecords.released;
    const fields: input.KeyEvent.Win32Record = .{
        .virtual_key = 0xDC,
        .scan_code = 0x29,
        .control_key_state = 0x20,
    };

    // Nothing typed, no record: the key message's own is `forMessage`'s.
    try testing.expectEqual(0, released(.{}, fields).len);

    // One character.
    var one: TypedUnits = .{ .len = 1 };
    one.units[0] = 'a';
    try testing.expectEqualSlices(input.KeyEvent.Win32Record, &.{
        .{ .virtual_key = 0xDC, .scan_code = 0x29, .unit = 'a', .control_key_state = 0x20 },
    }, released(one, fields).slice());

    // A dead key let go while its accent waits types it twice, and
    // only the last has the scan code. A key that types two letters is
    // the same.
    var twice: TypedUnits = .{ .len = 2 };
    twice.units[0] = '^';
    twice.units[1] = '^';
    try testing.expectEqualSlices(input.KeyEvent.Win32Record, &.{
        .{ .virtual_key = 0xDC, .scan_code = 0, .unit = '^', .control_key_state = 0x20 },
        .{ .virtual_key = 0xDC, .scan_code = 0x29, .unit = '^', .control_key_state = 0x20 },
    }, released(twice, fields).slice());

    // Let go with nothing waiting it types nothing: one record with no
    // character, and not its accent.
    var dead: TypedUnits = .{ .len = 1, .dead = true };
    dead.units[0] = '^';
    try testing.expectEqualSlices(input.KeyEvent.Win32Record, &.{
        .{ .virtual_key = 0xDC, .scan_code = 0x29, .unit = 0, .control_key_state = 0x20 },
    }, released(dead, fields).slice());
}

test "win32: key text pairs surrogates split between keystrokes" {
    const Text = Surface.Text;
    const t = std.testing;

    // SendInput's U+1F600: one VK_PACKET keystroke per UTF-16 unit, each
    // with its own WM_CHAR. A keystroke with no text in between (a
    // modifier) keeps the high half waiting.
    var carry: ?u16 = null;
    const keystrokes = [_]struct { units: []const u16, want: []const u8, carry: ?u16 }{
        .{ .units = &.{0xD83D}, .want = "", .carry = 0xD83D },
        .{ .units = &.{}, .want = "", .carry = 0xD83D },
        .{ .units = &.{0xDE00}, .want = "\u{1F600}", .carry = null },
        // A high half that no low half follows is dropped, not the text.
        .{ .units = &.{0xD83D}, .want = "", .carry = 0xD83D },
        .{ .units = &.{'a'}, .want = "a", .carry = null },
        // A pair in one keystroke after text that ended with a high half.
        .{ .units = &.{ 'b', 0xD83D }, .want = "b", .carry = 0xD83D },
        .{ .units = &.{ 0xD83D, 0xDE00 }, .want = "\u{1F600}", .carry = null },
    };
    for (keystrokes) |k| {
        var text: Text = .{};
        for (k.units) |u| text.add(win32.WM_CHAR, u, 0);
        text.finish(&carry);
        try t.expectEqualStrings(k.want, text.utf8());
        try t.expectEqual(k.carry, carry);
    }
}

test "win32: key modifiers for AltGr and consumed Shift" {
    const Case = struct {
        mods: input.Mods,
        msg: win32.UINT = win32.WM_CHAR,
        units: []const u16,
        shiftless: u21,
        want: input.Mods,
        consumed: input.Mods = .{},
    };
    const cases = [_]Case{
        // German AltGr+Q: '@' arrives as WM_CHAR under LCtrl+RAlt.
        .{
            .mods = .{ .ctrl = true, .alt = true },
            .units = &.{'@'},
            .shiftless = 'q',
            .want = .{},
        },
        // Alt+A keeps its Alt, so the encoder prefixes ESC.
        .{
            .mods = .{ .alt = true },
            .msg = win32.WM_SYSCHAR,
            .units = &.{'a'},
            .shiftless = 'a',
            .want = .{ .alt = true },
        },
        // Text only from WM_SYSCHAR is Alt's, not AltGr's, even with Ctrl
        // down: Ctrl+Alt keeps both.
        .{
            .mods = .{ .ctrl = true, .alt = true },
            .msg = win32.WM_SYSCHAR,
            .units = &.{'a'},
            .shiftless = 'a',
            .want = .{ .ctrl = true, .alt = true },
        },
        // Ctrl+Alt with no text, or only a dropped control character, is
        // a chord, not AltGr.
        .{
            .mods = .{ .ctrl = true, .alt = true },
            .units = &.{},
            .shiftless = 'a',
            .want = .{ .ctrl = true, .alt = true },
        },
        .{
            .mods = .{ .ctrl = true, .alt = true },
            .units = &.{0x01},
            .shiftless = 'a',
            .want = .{ .ctrl = true, .alt = true },
        },
        // Shift that changed the character was consumed; it stays in mods.
        .{
            .mods = .{ .shift = true },
            .units = &.{'A'},
            .shiftless = 'a',
            .want = .{ .shift = true },
            .consumed = .{ .shift = true },
        },
        .{
            .mods = .{ .shift = true },
            .units = &.{'!'},
            .shiftless = '1',
            .want = .{ .shift = true },
            .consumed = .{ .shift = true },
        },
        // Caps Lock+Shift+A gives "a", which Shift changed from "A".
        .{
            .mods = .{ .shift = true, .caps_lock = true },
            .units = &.{'a'},
            .shiftless = 'A',
            .want = .{ .shift = true, .caps_lock = true },
            .consumed = .{ .shift = true },
        },
        // Shift that did not change it, or whose text was dropped
        // (Shift+Enter), was not: the encoder still needs it.
        .{
            .mods = .{ .shift = true },
            .units = &.{' '},
            .shiftless = ' ',
            .want = .{ .shift = true },
        },
        .{
            .mods = .{ .shift = true },
            .units = &.{0x0D},
            .shiftless = 0x0D,
            .want = .{ .shift = true },
        },
    };
    for (cases) |c| {
        var text: Surface.Text = .{};
        var carry: ?u16 = null;
        for (c.units) |u| text.add(c.msg, u, 0);
        text.finish(&carry);
        const got = Surface.keyMods(c.mods, &text, c.shiftless, Surface.isAltGr(c.mods, &text));
        try std.testing.expectEqual(c.want, got.mods);
        try std.testing.expectEqual(c.consumed, got.consumed);
    }
}

test "win32: AltGr's release reports its press's modifiers" {
    const t = std.testing;
    const ctrl_alt: input.Mods = .{ .ctrl = true, .alt = true };
    var held: std.bit_set.Static(512) = .empty;
    const q = 0x10;
    const a = 0x1E;

    // German AltGr+Q: '@' on the press and the repeat, no text on the
    // release, with LCtrl+RAlt down throughout. All three report neither.
    var at: Surface.Text = .{};
    var carry: ?u16 = null;
    at.add(win32.WM_CHAR, '@', 0);
    at.finish(&carry);
    const none: Surface.Text = .{};
    for ([_]struct { input.Action, *const Surface.Text }{
        .{ .press, &at },
        .{ .repeat, &at },
        .{ .release, &none },
    }) |ev| {
        const alt_gr = Surface.altGrKey(&held, q, ev[0], ctrl_alt, ev[1]);
        try t.expect(alt_gr);
        try t.expectEqual(input.Mods{}, Surface.keyMods(ctrl_alt, ev[1], 'q', alt_gr).mods);
    }
    try t.expect(!held.isSet(q));

    // A Ctrl+Alt chord that types nothing keeps both on press and release,
    // and a release whose press was AltGr does not leak to another key.
    _ = Surface.altGrKey(&held, q, .press, ctrl_alt, &at);
    try t.expect(!Surface.altGrKey(&held, a, .press, ctrl_alt, &none));
    try t.expect(!Surface.altGrKey(&held, a, .release, ctrl_alt, &none));
    try t.expect(Surface.altGrKey(&held, q, .release, ctrl_alt, &none));
}

test "win32: the first Shift released of two is owed a release" {
    const t = std.testing;

    // LShift and RShift pressed, then both released: Windows sends a key-up
    // for only one of them.
    var shift: Surface.ShiftKeys = .{};
    shift.sent(.shift_left, .press);
    shift.sent(.shift_right, .press);
    shift.sent(.shift_right, .release);
    try t.expectEqual(input.Key.shift_left, shift.owed(false, false));
    shift.sent(.shift_left, .release);
    try t.expectEqual(null, shift.owed(false, false));

    // Not while that Shift is still down.
    shift.sent(.shift_left, .press);
    shift.sent(.shift_right, .press);
    shift.sent(.shift_right, .release);
    try t.expectEqual(null, shift.owed(true, false));

    // Never for a Shift whose press the core did not see.
    shift = .{};
    shift.sent(.shift_right, .press);
    shift.sent(.shift_right, .release);
    try t.expectEqual(null, shift.owed(false, false));
}

test "win32: ime plan for a composition message" {
    const Ime = Surface.Ime;
    const A = Ime.Action;
    const comp = win32.GCS_COMPSTR;
    const result = win32.GCS_RESULTSTR;
    const cursor_pos = win32.GCS_CURSORPOS;
    const attr_clause = win32.GCS_COMPATTR | win32.GCS_COMPCLAUSE;
    const result_clause = win32.GCS_RESULTCLAUSE;

    const Case = struct { bits: u32, owner: Ime.Preedit, safe: bool, want: []const A };
    const cases = [_]Case{
        // No flag at all: cancelled. Only the IME's own preedit is cleared.
        .{ .bits = 0, .owner = .ime, .safe = true, .want = &.{.clear_preedit} },
        .{ .bits = 0, .owner = .dead_key, .safe = true, .want = &.{} },
        .{ .bits = 0, .owner = .none, .safe = true, .want = &.{} },
        // Flags outside GCS_ALL do not make it a live update.
        .{ .bits = 0x4000, .owner = .ime, .safe = true, .want = &.{.clear_preedit} },

        // A caret or clause change is a live update, never a cancel.
        .{ .bits = cursor_pos, .owner = .ime, .safe = true, .want = &.{.update_preedit} },
        .{ .bits = attr_clause, .owner = .ime, .safe = true, .want = &.{.update_preedit} },
        .{ .bits = comp, .owner = .none, .safe = true, .want = &.{.update_preedit} },

        // A result is delivered whatever the owner says, preedit cleared first.
        .{ .bits = result, .owner = .none, .safe = true, .want = &.{.commit_result} },
        .{ .bits = result | result_clause, .owner = .ime, .safe = true, .want = &.{ .clear_preedit, .commit_result } },
        .{ .bits = result, .owner = .dead_key, .safe = true, .want = &.{ .clear_preedit, .commit_result } },
        // Korean: a syllable is committed and the next one starts at once.
        .{ .bits = result | comp, .owner = .ime, .safe = true, .want = &.{ .clear_preedit, .commit_result, .update_preedit } },

        // Without the core nothing calls it: results wait, the rest is dropped.
        .{ .bits = 0, .owner = .ime, .safe = false, .want = &.{} },
        .{ .bits = comp, .owner = .ime, .safe = false, .want = &.{} },
        .{ .bits = result, .owner = .ime, .safe = false, .want = &.{.defer_result} },
        .{ .bits = result | comp, .owner = .none, .safe = false, .want = &.{.defer_result} },
    };
    for (cases) |c| {
        const got = Ime.plan(c.bits, c.owner, c.safe);
        try std.testing.expectEqualSlices(A, c.want, got.actions());
    }

    // A deferred result (`flushIme`) replaces the same preedits.
    try std.testing.expect(!Ime.Preedit.none.clearedByCommit());
    try std.testing.expect(Ime.Preedit.dead_key.clearedByCommit());
    try std.testing.expect(Ime.Preedit.ime.clearedByCommit());

    // Every result is either committed or deferred, for every input.
    for ([_]Ime.Preedit{ .none, .dead_key, .ime }) |owner| {
        for ([_]bool{ false, true }) |safe| {
            for ([_]u32{ result, result | comp, result | cursor_pos, win32.GCS_ALL }) |bits| {
                var delivered: usize = 0;
                for (Ime.plan(bits, owner, safe).actions()) |a| {
                    if (a == .commit_result or a == .defer_result) delivered += 1;
                }
                try std.testing.expectEqual(1, delivered);
            }
        }
    }
}

test "win32: ime forms follow the cursor cell" {
    const Ime = Surface.Ime;
    const client: win32.RECT = .{ .left = 0, .top = 0, .right = 2000, .bottom = 1000 };

    // 200% DPI, 20x40 px cells, cursor at column 3, row 2, two cells of
    // preedit. The core reports the cell's middle and bottom in 96-DPI
    // pixels, and the width in physical pixels.
    const pos: apprt.IMEPos = .{ .x = (3 * 20 + 10) / 2.0, .y = (3 * 40) / 2.0, .width = 40, .height = 40 / 2.0 };
    const form = Ime.formFor(pos, 2.0, 20, client);
    try std.testing.expectEqual(win32.RECT{ .left = 60, .top = 80, .right = 100, .bottom = 120 }, form.rc);
    try std.testing.expectEqual(win32.POINT{ .x = 60, .y = 120 }, form.pt);

    // No preedit yet: one cell wide.
    var none = pos;
    none.width = 0;
    try std.testing.expectEqual(@as(win32.LONG, 80), Ime.formFor(none, 2.0, 20, client).rc.right);

    // Never outside the client area, whatever the core reports.
    const wild: apprt.IMEPos = .{ .x = 5000, .y = -50, .width = std.math.nan(f64), .height = 1e12 };
    const clamped = Ime.formFor(wild, 2.0, 20, client).rc;
    try std.testing.expect(clamped.left >= 0 and clamped.right <= 2000 and clamped.left <= clamped.right);
    try std.testing.expect(clamped.top >= 0 and clamped.bottom <= 1000 and clamped.top <= clamped.bottom);
}

test "win32: ime message fields" {
    const Ime = Surface.Ime;

    // ISC_SHOWUICOMPOSITIONWINDOW is bit 31 of a sign-extended value.
    const all: win32.LPARAM = @bitCast(@as(usize, 0xFFFF_FFFF_C000_000F));
    const want: win32.LPARAM = @bitCast(@as(usize, 0xFFFF_FFFF_4000_000F));
    try std.testing.expectEqual(want, Ime.setContextLparam(all));
    try std.testing.expectEqual(@as(win32.LPARAM, 0x4000_000F), Ime.setContextLparam(0x4000_000F));

    // Scan code 0x1E, not extended; then the same with the extended flag.
    try std.testing.expectEqual(@as(usize, 0x01E), Ime.scanSlot(0x001E_0001));
    try std.testing.expectEqual(@as(usize, 0x11E), Ime.scanSlot(@bitCast(@as(usize, 0xC11E_0001))));
}

test "win32: ime withholds the release of a key it claimed" {
    const Ime = Surface.Ime;
    const down = win32.WM_KEYDOWN;
    const up = win32.WM_KEYUP;
    const vk_a: win32.WPARAM = 0x41;
    // Scan code 0x1E (A): its key-down, its key-up, and the same key with
    // the extended flag, which is another slot.
    const a_down: win32.LPARAM = 0x001E_0001;
    const a_up: win32.LPARAM = @bitCast(@as(usize, 0xC01E_0001));
    const ext_up: win32.LPARAM = @bitCast(@as(usize, 0xC11E_0001));

    // A key the IME never claimed reaches the core both ways.
    {
        var ime: Ime = .{};
        try std.testing.expectEqual(.deliver, ime.filterKey(down, vk_a, a_down));
        try std.testing.expectEqual(.deliver, ime.filterKey(up, vk_a, a_up));
    }

    // The IME claims the press; its release comes with the real virtual
    // key and is withheld once. Alt held makes them WM_SYS* messages.
    for ([_][2]win32.UINT{
        .{ win32.WM_KEYDOWN, win32.WM_KEYUP },
        .{ win32.WM_SYSKEYDOWN, win32.WM_SYSKEYUP },
    }) |pair| {
        var ime: Ime = .{};
        try std.testing.expectEqual(.withhold, ime.filterKey(pair[0], win32.VK_PROCESSKEY, a_down));
        try std.testing.expectEqual(.deliver, ime.filterKey(pair[1], vk_a, ext_up));
        try std.testing.expectEqual(.withhold, ime.filterKey(pair[1], vk_a, a_up));
        try std.testing.expectEqual(.deliver, ime.filterKey(pair[1], vk_a, a_up));
    }

    // The release comes as VK_PROCESSKEY too: the slot stays set until
    // the key's next press, which reaches the core with its release.
    {
        var ime: Ime = .{};
        try std.testing.expectEqual(.withhold, ime.filterKey(down, win32.VK_PROCESSKEY, a_down));
        try std.testing.expectEqual(.withhold, ime.filterKey(up, win32.VK_PROCESSKEY, a_up));
        try std.testing.expectEqual(.deliver_withheld, ime.filterKey(down, vk_a, a_down));
        try std.testing.expectEqual(.deliver, ime.filterKey(up, vk_a, a_up));
    }
}

test "win32: key messages under a prompt never reach the core" {
    // A prompt disables its owner, but its message loop still dispatches
    // key messages another program posts or sends to the window. They are
    // dropped there, so the core surface is left uninitialized: the test
    // crashes if a handler calls into it. A message-only window stands in
    // for the surface's.
    const hwnd = win32.CreateWindowExW(
        0,
        L("STATIC"),
        null,
        0,
        0,
        0,
        0,
        0,
        win32.HWND_MESSAGE,
        null,
        null,
        null,
    ) orelse return error.TestUnexpectedResult;
    defer _ = win32.DestroyWindow(hwnd);

    var app: App = undefined;
    app.ticking = false;
    app.prompt_depth = 1;

    // Static because the struct embeds a whole CoreSurface.
    const s = struct {
        var surface: Surface = undefined;
    };
    const surface = &s.surface;
    surface.app = &app;
    surface.hwnd = hwnd;
    surface.render_hwnd = null;
    surface.core_state = .live;
    surface.ime = .{};

    // Scan code 0x1E (A): a press, a repeat and a release.
    const vk_a: win32.WPARAM = 0x41;
    const a_down: win32.LPARAM = 0x001E_0001;
    const a_repeat: win32.LPARAM = 0x401E_0001;
    const a_up: win32.LPARAM = @bitCast(@as(usize, 0xC01E_0001));
    const slot = Surface.Ime.scanSlot(a_down);

    // A repeat's press may have reached the core before the prompt, so its
    // release must not be withheld.
    try std.testing.expectEqual(0, surface.handleMessage(hwnd, win32.WM_KEYDOWN, vk_a, a_repeat));
    try std.testing.expect(!surface.ime.swallow_up.isSet(slot));

    try std.testing.expectEqual(0, surface.handleMessage(hwnd, win32.WM_KEYDOWN, vk_a, a_down));
    try std.testing.expectEqual(0, surface.handleMessage(hwnd, win32.WM_CHAR, 'a', a_down));
    try std.testing.expect(surface.ime.swallow_up.isSet(slot));

    // Once the prompt is gone the release of the dropped press is
    // withheld too, so the core never sees a release without its press.
    app.prompt_depth = 0;
    _ = surface.handleMessage(hwnd, win32.WM_KEYUP, vk_a, a_up);
    try std.testing.expect(!surface.ime.swallow_up.isSet(slot));
}

test "win32: ime completes Korean on focus loss and cancels the rest" {
    const Ime = Surface.Ime;
    // Any Korean sublanguage, or none.
    try std.testing.expectEqual(win32.CPS_COMPLETE, Ime.focusLossAction(0x0412));
    try std.testing.expectEqual(win32.CPS_COMPLETE, Ime.focusLossAction(0x0812));
    try std.testing.expectEqual(win32.CPS_COMPLETE, Ime.focusLossAction(0x0012));
    // Japanese, Chinese, English, no layout.
    try std.testing.expectEqual(win32.CPS_CANCEL, Ime.focusLossAction(0x0411));
    try std.testing.expectEqual(win32.CPS_CANCEL, Ime.focusLossAction(0x0804));
    try std.testing.expectEqual(win32.CPS_CANCEL, Ime.focusLossAction(0x0409));
    try std.testing.expectEqual(win32.CPS_CANCEL, Ime.focusLossAction(0));
    // The primary language is 10 bits: 0x212 (custom range) is not Korean.
    try std.testing.expectEqual(win32.CPS_CANCEL, Ime.focusLossAction(0x0212));
}

test "win32: losing focus mid-drag wakes the app loop" {
    // WM_KILLFOCUS is sent, so GetMessageW in `App.run` does not return
    // for it; the release owed for a held button (syncDeferredMouse) is
    // only sent once something is posted. A message-only window stands in
    // for both the app's and the surface's: the handler only needs a
    // queue to post to and a window that does not hold the capture, as
    // after the system has already taken it away.
    const hwnd = win32.CreateWindowExW(
        0,
        L("STATIC"),
        null,
        0,
        0,
        0,
        0,
        0,
        win32.HWND_MESSAGE,
        null,
        null,
        null,
    ) orelse return error.TestUnexpectedResult;
    defer _ = win32.DestroyWindow(hwnd);

    var app: App = undefined;
    app.msg_hwnd = hwnd;
    app.wake_pending = .init(.idle);

    // Only what the focus handler reads, with no core surface. Static
    // because the struct embeds a whole CoreSurface.
    const s = struct {
        var surface: Surface = undefined;
    };
    const surface = &s.surface;
    surface.app = &app;
    surface.hwnd = hwnd;
    surface.render_hwnd = null;
    surface.core_state = .none;
    surface.ime = .{};
    surface.preedit = .none;

    const Case = struct { held: Surface.Mouse.Button.Set, want: bool };
    const cases = [_]Case{
        .{ .held = .initOne(.left), .want = true },
        // Nothing is owed, so nothing needs the loop.
        .{ .held = .empty, .want = false },
    };
    for (cases) |c| {
        surface.focused = true;
        surface.mouse = .init();
        surface.mouse.held = c.held;
        _ = surface.handleMessage(hwnd, win32.WM_KILLFOCUS, 0, 0);

        const woken = app.testTakeWakeup();
        try std.testing.expectEqual(c.want, woken);
    }
}

test "win32: a teardown dispatched inside another waits for it" {
    // A teardown pumps messages while it waits for its surface's threads
    // (App.waitForThread), so another window's WM_GHOSTTY_DESTROY can be
    // dispatched inside it. That one is deferred while the first is still
    // on the stack, and runs at once otherwise. Two message-only windows
    // stand in for the frame and the terminal's window: with no core
    // surface, a teardown that runs only destroys the frame, which would
    // take a real terminal's window with it.
    var app: App = undefined;
    app.terminating = false;
    app.ticking = false;
    app.prompt_depth = 0;
    app.terminal_loops = 0;
    // A teardown that runs posts the deferred ones again; there are none.
    app.surfaces = .empty;

    // Static because the struct embeds a whole CoreSurface.
    const s = struct {
        var surface: Surface = undefined;
        var window: Window = undefined;
        var tab: Window.Tab = .{};
        var tabs = [_]*Window.Tab{&tab};
    };
    const surface = &s.surface;
    surface.app = &app;
    surface.window = &s.window;
    surface.core_state = .none;
    surface.closing = true;
    surface.parked = false;
    s.window.tabs = .fromOwnedSlice(&s.tabs);
    s.window.selected = 0;
    // The window's only terminal, so a teardown that runs takes the window.
    s.tab.tree = try .init(std.testing.allocator, surface);
    defer s.tab.tree.deinit();
    s.window.app = &app;
    app.windows = .empty;

    const messageWindow = struct {
        fn create() !win32.HWND {
            return win32.CreateWindowExW(
                0,
                L("STATIC"),
                null,
                0,
                0,
                0,
                0,
                0,
                win32.HWND_MESSAGE,
                null,
                null,
                null,
            ) orelse error.TestUnexpectedResult;
        }
    }.create;

    for ([_]u32{ 1, 0 }) |depth| {
        const frame = try messageWindow();
        defer if (win32.IsWindow(frame).toBool()) {
            _ = win32.DestroyWindow(frame);
        };
        const pane = try messageWindow();
        defer _ = win32.DestroyWindow(pane);
        surface.hwnd = pane;
        surface.render_hwnd = null;
        s.window.hwnd = frame;
        surface.destroy_deferred = false;
        app.teardown_depth = depth;

        _ = surface.handleMessage(pane, WM_GHOSTTY_DESTROY, 0, 0);

        const deferred = depth > 0;
        try std.testing.expectEqual(deferred, surface.destroy_deferred);
        try std.testing.expectEqual(deferred, win32.IsWindow(frame).toBool());
    }
}

test "win32: a finished teardown posts the ones it deferred again" {
    // A teardown deferred because another one was running is posted again
    // as soon as that one is done (`destroyPosted`), not only when `run`
    // comes round, which inside another window's size/move loop is once the
    // user lets go. Message-only windows stand in for the surfaces': with no
    // core surface, a teardown that runs only destroys its window.
    const alloc = std.testing.allocator;
    var app: App = undefined;
    app.terminating = false;
    app.ticking = false;
    app.prompt_depth = 0;
    app.teardown_depth = 0;
    app.terminal_loops = 0;
    app.surfaces = .empty;
    defer app.surfaces.deinit(alloc);

    // Static because the struct embeds a whole CoreSurface. Each surface's
    // window is its own message-only window: a teardown destroys it.
    const s = struct {
        var done: Surface = undefined;
        var waiting: Surface = undefined;
        var windows: [2]Window = undefined;
    };
    const both = [_]*Surface{ &s.done, &s.waiting };
    for (both, &s.windows) |surface, *window| {
        surface.app = &app;
        surface.window = window;
        surface.core_state = .none;
        surface.closing = true;
        surface.parked = false;
        surface.render_hwnd = null;
        surface.hwnd = win32.CreateWindowExW(
            0,
            L("STATIC"),
            null,
            0,
            0,
            0,
            0,
            0,
            win32.HWND_MESSAGE,
            null,
            null,
            null,
        ) orelse return error.TestUnexpectedResult;
        window.hwnd = surface.hwnd;
    }
    defer for (both) |surface| {
        if (win32.IsWindow(surface.hwnd).toBool()) _ = win32.DestroyWindow(surface.hwnd);
    };
    // Each the only terminal of its window, so a teardown that runs takes
    // the window.
    app.windows = .empty;
    for (&s.windows) |*window| window.app = &app;
    var tabs: [2]Window.Tab = .{ .{}, .{} };
    var tab_lists: [2][1]*Window.Tab = .{ .{&tabs[0]}, .{&tabs[1]} };
    for (&s.windows, &tab_lists) |*window, *list| {
        window.tabs = .fromOwnedSlice(list);
        window.selected = 0;
    }
    tabs[0].tree = try .init(alloc, &s.done);
    defer tabs[0].tree.deinit();
    tabs[1].tree = try .init(alloc, &s.waiting);
    defer tabs[1].tree.deinit();
    s.done.destroy_deferred = false;
    s.waiting.destroy_deferred = true;
    try app.surfaces.append(alloc, &s.waiting);

    _ = s.done.handleMessage(s.done.hwnd, WM_GHOSTTY_DESTROY, 0, 0);

    try std.testing.expect(!s.waiting.destroy_deferred);
    var msg: win32.MSG = undefined;
    try std.testing.expect(win32.PeekMessageW(
        &msg,
        s.waiting.hwnd,
        WM_GHOSTTY_DESTROY,
        WM_GHOSTTY_DESTROY,
        win32.PM_REMOVE,
    ).toBool());
}

test "win32: a new terminal inherits only an existing working directory, else the configured one" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const dir_path = try tmp_dir.dir.realPathFileAlloc(testing.io, ".", alloc);
    defer alloc.free(dir_path);
    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "file", .data = "" });
    const file_path = try std.fs.path.join(alloc, &.{ dir_path, "file" });
    defer alloc.free(file_path);
    const missing_path = try std.fs.path.join(alloc, &.{ dir_path, "missing" });
    defer alloc.free(missing_path);

    // A name no directory can have, and bytes that are not UTF-8, which
    // CreateProcessW's environment block cannot take as PWD.
    const bad_name = try std.mem.concat(alloc, u8, &.{ dir_path, "\\a|b" });
    defer alloc.free(bad_name);
    const not_utf8 = try std.mem.concat(alloc, u8, &.{ dir_path, "\\a\xffb" });
    defer alloc.free(not_utf8);

    var config = try configpkg.Config.default(alloc);
    defer config.deinit();
    const configured = config.@"working-directory";

    // A file, a missing path, a bad name, or a path that is not absolute:
    // the configured directory goes back in, in place of the copy newConfig
    // made of the same path. A relative one would reach openDirAbsolute's
    // assert.
    for ([_][]const u8{ file_path, missing_path, bad_name, not_utf8, "relative\\dir", "C:relative" }) |wd| {
        config.@"working-directory" = .{ .path = wd };
        Surface.inheritWorkingDirectory(&config, configured, wd);
        try testing.expectEqualDeep(configured, config.@"working-directory");
    }
    // Nothing: newConfig's choice stands.
    Surface.inheritWorkingDirectory(&config, configured, "");
    try testing.expectEqualDeep(configured, config.@"working-directory");

    // No asking terminal: the focused terminal's, which newConfig put in,
    // is checked the same way.
    config.@"working-directory" = .{ .path = file_path };
    Surface.inheritWorkingDirectory(&config, configured, null);
    try testing.expectEqualDeep(configured, config.@"working-directory");
    config.@"working-directory" = .{ .path = dir_path };
    Surface.inheritWorkingDirectory(&config, configured, null);
    try testing.expectEqualStrings(dir_path, config.@"working-directory".?.path);

    config.@"working-directory" = configured;
    Surface.inheritWorkingDirectory(&config, configured, dir_path);
    const got = config.@"working-directory" orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings(dir_path, got.path);
}

test "win32: a closing surface leaves the core and its window requests" {
    // What detachCore does, the first step of every teardown. That a stop
    // calls it before any other step is covered by the tests of a stop in
    // App.zig (`Surface.test_stop`).
    // After it the core no longer routes to the surface, and a window it
    // asked for has no parent, so a surface created later at the same
    // address cannot pass for it.
    const CoreApp = @import("../../App.zig");
    const alloc = std.testing.allocator;
    var core_app: CoreApp = undefined;
    core_app.alloc = alloc;
    core_app.surfaces = .empty;
    defer core_app.surfaces.deinit(alloc);

    var app: App = undefined;
    try @import("App.zig").testApp(&app, &core_app);
    defer @import("App.zig").testCleanup(&app);

    // Static because the struct embeds a whole CoreSurface.
    const s = struct {
        var closing: Surface = undefined;
        var other: Surface = undefined;
    };
    s.closing.app = &app;
    s.other.app = &app;
    // Two, so that the core does not start the quit timer.
    try core_app.surfaces.appendSlice(alloc, &.{ &s.closing, &s.other });
    core_app.focused_surface = &s.closing.core_surface;
    try app.requests.appendSlice(alloc, &.{
        .{ .window = &s.closing.core_surface },
        .{ .window = &s.other.core_surface },
        .{ .window = null },
        .{ .split = .{ .parent = &s.closing.core_surface, .direction = .right } },
    });

    s.closing.detachCore();

    try std.testing.expectEqualSlices(*Surface, &.{&s.other}, core_app.surfaces.items);
    try std.testing.expect(core_app.focused_surface == null);
    // The window it asked for has no parent, and its split is dropped.
    const want = [_]App.Request{
        .{ .window = null },
        .{ .window = &s.other.core_surface },
        .{ .window = null },
        .dropped,
    };
    try std.testing.expectEqual(want.len, app.requests.items.len);
    for (want, app.requests.items) |w, got| {
        try std.testing.expect(std.meta.eql(w, got));
    }
}

test "win32: a finished command notifies by GTK's rule" {
    const testing = std.testing;
    var config = try configpkg.Config.default(testing.allocator);
    defer config.deinit();
    const s = std.time.ns_per_s;
    config.@"notify-on-command-finish-after" = .{ .duration = 5 * s };
    config.@"notify-on-command-finish-action" = .{ .bell = true, .notify = true };
    const long: configpkg.Config.Duration = .{ .duration = 5 * s + 1 };
    const both: CommandReply = .{ .bell = true, .notify = true };
    const none: CommandReply = .{};

    // By the mode, focused or not.
    for ([_]bool{ false, true }) |focused| {
        config.@"notify-on-command-finish" = .never;
        try testing.expectEqual(none, commandFinishedReply(&config, long, focused, false));
        config.@"notify-on-command-finish" = .always;
        try testing.expectEqual(both, commandFinishedReply(&config, long, focused, false));
        config.@"notify-on-command-finish" = .unfocused;
        try testing.expectEqual(if (focused) none else both, commandFinishedReply(&config, long, focused, false));
    }

    // The menu's item overrides `never` and `unfocused` alike, but not the
    // threshold.
    for ([_]configpkg.Config.NotifyOnCommandFinish{ .never, .unfocused, .always }) |mode| {
        config.@"notify-on-command-finish" = mode;
        try testing.expectEqual(both, commandFinishedReply(&config, long, true, true));
        try testing.expectEqual(none, commandFinishedReply(&config, .{ .duration = 5 * s }, true, true));
    }

    // Strictly longer than the threshold, as GTK's `lte` refuses.
    config.@"notify-on-command-finish" = .always;
    try testing.expectEqual(none, commandFinishedReply(&config, .{ .duration = 5 * s }, false, false));
    try testing.expectEqual(none, commandFinishedReply(&config, .{ .duration = 1 }, false, false));
    config.@"notify-on-command-finish-after" = .{ .duration = 0 };
    try testing.expectEqual(both, commandFinishedReply(&config, .{ .duration = 1 }, false, false));
    try testing.expectEqual(none, commandFinishedReply(&config, .{ .duration = 0 }, false, false));

    // Each of the actions on its own.
    config.@"notify-on-command-finish-action" = .{ .bell = false, .notify = true };
    try testing.expectEqual(CommandReply{ .notify = true }, commandFinishedReply(&config, long, false, false));
    config.@"notify-on-command-finish-action" = .{ .bell = true, .notify = false };
    try testing.expectEqual(CommandReply{ .bell = true }, commandFinishedReply(&config, long, false, false));
    config.@"notify-on-command-finish-action" = .{ .bell = false, .notify = false };
    try testing.expectEqual(none, commandFinishedReply(&config, long, false, false));
}

test "win32: a finished command's toast says how it ended and how long it took" {
    const testing = std.testing;
    var buf: [command_body_max]u8 = undefined;
    const took: configpkg.Config.Duration = .{ .duration = 2 * std.time.ns_per_s + 3 * std.time.ns_per_ms + 999 };

    var text = commandFinishedText(&buf, .{ .exit_code = 0, .duration = took });
    try testing.expectEqualStrings("Command Succeeded", text.title);
    try testing.expectEqualStrings("Command took 2s 3ms and exited with code 0.", text.body);
    text = commandFinishedText(&buf, .{ .exit_code = 3, .duration = took });
    try testing.expectEqualStrings("Command Failed", text.title);
    try testing.expectEqualStrings("Command took 2s 3ms and exited with code 3.", text.body);
    text = commandFinishedText(&buf, .{ .exit_code = null, .duration = took });
    try testing.expectEqualStrings("Command Finished", text.title);
    try testing.expectEqualStrings("Command took 2s 3ms.", text.body);

    // The longest body, every unit at its widest, fits; so does the
    // longest duration.
    const ms = std.time.ns_per_ms;
    const widest = 583 * 365 * std.time.ns_per_day + 51 * std.time.ns_per_week + 6 * std.time.ns_per_day +
        23 * std.time.ns_per_hour + 59 * std.time.ns_per_min + 59 * std.time.ns_per_s + 999 * ms + 999_999;
    text = commandFinishedText(&buf, .{ .exit_code = 255, .duration = .{ .duration = widest } });
    try testing.expectEqualStrings("Command took 583y 51w 6d 23h 59m 59s 999ms and exited with code 255.", text.body);
    try testing.expectEqual(68, text.body.len);
    text = commandFinishedText(&buf, .{ .exit_code = 255, .duration = .{ .duration = std.math.maxInt(u64) } });
    try testing.expectEqualStrings("Command took 584y 49w 23h 34m 33s 709ms and exited with code 255.", text.body);
}
