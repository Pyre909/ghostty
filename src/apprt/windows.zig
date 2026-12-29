//! Application runtime for Windows, built directly on the Win32 API
//! (user32/gdi32), rendering with Direct3D 11.
//!
//! ## What this is
//!
//!   * `App` owns the process lifecycle: the Win32 message loop, a
//!     message-only window used as the wakeup and timer target, and the
//!     loaded configuration.
//!   * `Surface` owns an `HWND` and hosts a real, initialized `CoreSurface`:
//!     a terminal with its own renderer and IO threads.
//!
//! The renderer is `GenericRenderer(D3D11)` (src/renderer/D3D11.zig). It
//! takes only the `HWND`: it creates its device and swap chain in `init`,
//! on the main thread inside `CoreSurface.init`, and resizes and presents
//! the swap chain on the render thread. The main thread makes no graphics
//! calls once a surface exists: WM_PAINT only asks the core for a frame.
//!
//! ## Invariants this runtime depends on
//!
//!   * **No window is destroyed from inside a core frame.** The core calls
//!     `CoreSurface.close` from its own stack (`Surface.childExited`,
//!     `Surface.keyCallback`), and
//!     `CoreSurface.deinit` would free memory those frames still use. Every
//!     close therefore posts `WM_GHOSTTY_DESTROY` and the teardown runs later,
//!     from a message loop (`Surface.destroyPosted`).
//!   * **Teardowns do not nest.** A teardown pumps messages while it waits
//!     for its surface's threads (`App.waitForThread`); another one
//!     dispatched there waits until the first has finished
//!     (`App.teardown_depth`).
//!   * **`core_app.tick` never reenters itself**, and never runs while a
//!     modal confirmation prompt is up (`App.canReenterCore`). A prompt
//!     is therefore modal to every window, not only its own
//!     (`App.beginPrompt`).
//!
//! ## Windows
//!
//! A window holds tabs, each with its terminals in a split tree, and shows
//! one, laid out over its client area (`Window`, `Tab`). A new window
//! shows where `window-position-x` and `window-position-y` say when both
//! are set, what shows of its frame kept inside the work area of the
//! nearest monitor (`Window.applyInitialPosition`).
//! `.move_tab_to_new_window` moves a tab whole into a new window: its
//! terminals keep their windows and cores and only change frames
//! (`Window.moveTabTo`). A tab dragged in the tab bar moves among the
//! others, and dropped outside its window moves to a new one placed
//! under the pointer (`TabBar.Drag`); a drop on another Ghostty window's
//! bar also makes a new window. A divider between terminals is dragged
//! from its line or 3 DIP beside it, and a double click there equalizes
//! the tab's splits (`Dividers`). With `window-step-resize` a drag of the
//! frame's border sizes it by the focused terminal's cells
//! (`Window.stepSizing`). An action that lays out terminals,
//! moves the focus to another window or tab, or frees core state, such as
//! `.new_split`, `.goto_tab`, `.toggle_fullscreen`,
//! `.move_tab_to_new_window` or a full `.reload_config`, is recorded and
//! carried out by `App.run` once the core frame that asked has returned,
//! and so are the frame change a new configuration's `window-decoration`
//! makes and the scroll bars its `scrollbar` gives the terminals or takes
//! (`App.requests`, which `App.Request` lists); `.goto_split` moves
//! the focus once the core's key callback has returned
//! (`Tab.pending_focus`), or after such a request when it follows one,
//! and ends a zoom or moves it (`Window.focusFromGoto`).
//! The process quits when its last window closes unless
//! `quit-after-last-window-closed` is false and a registered global
//! keybind opens a window, the only way to open one with none left
//! (`App.setQuitTimer`). `toggle_visibility` with one of Ghostty's windows
//! in the foreground, or a terminal's inspector, minimizes every window
//! that shows and hides the quick terminal, unless that is the only
//! window and no global keybind for the action could show it again; with
//! none there it shows those again and brings forward the one that was
//! in front (`App.toggleVisibility`). An inspector's window is left as
//! it is.
//!
//! ## Search
//!
//! `.start_search` opens a terminal's search bar over its top-right
//! corner, as GTK's search overlay floats over its surface, and moves the
//! focus into its field once the core frame that asked has returned
//! (`App.search_focus`); `.end_search`, Escape in the field or its close
//! button hides it and gives the terminal the focus back. The bar is a
//! child window of the frame placed above the terminal, not of the
//! terminal, whose flip-model swap chain would hide it, so every layout
//! places it (`SearchBar.place`). Typing in the field searches the
//! terminal's scrollback through the core's `search:<text>` once the text
//! has settled, as GTK's search entry waits (`SearchBar.Debounce`); Enter,
//! Shift+Enter and the bar's buttons ask for the next and previous match,
//! and `.search_total` and `.search_selected` make its count. The core's
//! renderer draws the matches. In the field, its own keys come first; then
//! the terminal's bindings for the app, the window, its tabs and splits,
//! search, the command palette and the title prompts still act, and copy,
//! paste and select all act on the field (`overlay_keys`). Every other key
//! is the field's: nothing typed there reaches the terminal. Leader
//! sequences and key tables are not started from the field.
//!
//! ## Title prompts
//!
//! `.prompt_title` asks for a terminal's own title or its tab's in a
//! dialog over its window, as GTK's title dialog does (`TitleDialog`),
//! opened by `App.run` once the core frame that asked has returned. OK
//! sets the title, an empty one clears it, Cancel changes nothing. The
//! terminal's title from it is shown wherever its title shows, in place of
//! the program's, which OSC titles keep changing underneath
//! (`Surface.effectiveTitle`); the core's own title stays the program's.
//! The dialog is modeless, its keys handed to IsDialogMessageW by `run`
//! (and by a teardown's wait), so output and requests keep running in
//! every window, and modal to its
//! window, whose frame it holds disabled; a frame is enabled only when
//! neither it nor a confirmation prompt holds it (`App.beginPrompt`).
//! `.prompt_title` for a window is not supported: a window has no title
//! of its own here, its caption being its shown tab's, and the binding is
//! documented as Linux-only (`App.requestTitlePrompt`).
//!
//! ## Command palette
//!
//! `.toggle_command_palette` opens a window's command palette, or closes
//! it, from `App.run` once the core frame that asked has returned
//! (`CommandPalette`). As GTK's, it lists the configuration's
//! `command-palette-entry` commands this runtime carries out
//! (`CommandPalette.supported`, an exhaustive switch) with their
//! shortcuts, and a "Focus: <title>" entry for each terminal, sorted by
//! title; typing filters them by title or action, title matches first. It
//! is a child window of the frame, at the top centre of the area under the
//! tab bar and above the terminals, as the search bars are, with an EDIT
//! over an owner-drawn LISTBOX. Up, Down, PgUp and PgDn move the
//! selection, Enter or a click runs it, Escape closes; the field's other
//! keys follow the search field's rules (`overlay_keys`). It closes before
//! its entry runs, which happens on the window's focused terminal, or for
//! a jump focuses that terminal in its tab and window; it also closes when
//! its frame is deactivated, when the layout leaves no room for it, and
//! with its terminal or window; the terminal gets the focus back.
//!
//! ## Tab overview
//!
//! `.toggle_tab_overview` opens a window's tab overview, or closes it,
//! from `App.run` as the palette is (`TabOverview`). As GTK's and macOS's,
//! it shows every tab of the window as a card, in the tabs' order, over
//! all of the frame's client area: the card's label is the bar's, with the
//! tab's `goto_tab` shortcut and a close glyph. Typing in its field keeps
//! the tabs whose label or directory holds the text; the arrows, Tab,
//! PgUp and PgDn move the selection, Enter or a click shows the tab,
//! Delete with no text, the close glyph or a middle click closes it, "+"
//! opens a new one, and Escape empties the field, then closes. A card's
//! preview is the terminals' background, with nothing of the tab's
//! screen: a hidden terminal has no frame to copy. The palette and the
//! overview are never open together.
//!
//! ## Link previews
//!
//! `.mouse_over_link` shows the URL of the link under the pointer over the
//! bottom-left corner of its terminal, and an empty one hides it, as GTK's
//! label does (`LinkPreview`); while the pointer is over that place, the
//! URL shows at the bottom-right instead. Like the search bar, it is a
//! child window of the frame, just above its terminal and under the search
//! bar and the command palette, placed by every layout. It is passive: the
//! pointer and clicks over it go to the terminal under it. Its window is
//! made, hidden, with the terminal's, so that none is made as the pointer
//! reaches a link; every terminal has one.
//!
//! ## Key sequences and key tables
//!
//! `.key_sequence` and `.key_table` show the pending sequence's keys and
//! the active key tables at the bottom centre of the terminal, as GTK's
//! key-state overlay does (`KeyState`): the tables joined with " > ",
//! then "›" and the keys as Windows writes shortcuts, then "…" while the
//! sequence waits for its next key. It is passive as the link preview is,
//! and above it; its window is made the first time it has something to
//! show. GTK's icon, its animated spinner and dragging it to the top are
//! not done.
//!
//! ## Read-only
//!
//! `.readonly`, which the core performs after its `toggle_readonly`
//! binding has flipped its flag, shows "Read-only" over the terminal's
//! top-right corner in GTK's colour for it, or hides it (`ReadOnly`). It is
//! passive as the link preview is, under it and the key-state indicator,
//! and under the terminal's search bar, which covers it while open, as
//! GTK stacks them. Its window is made the first time the terminal is made
//! read-only. GTK's lock icon is not drawn.
//!
//! ## Child exited
//!
//! `.show_child_exited` shows a banner across the bottom of the terminal,
//! as GTK's Adw.Banner does (`ChildExited`): "Command Succeeded" or
//! "Command Failed" by the exit code, over libadwaita's success or error
//! colour mixed with the search bar's, and a Close button that closes the
//! terminal as its WM_CLOSE does. It stands in for the core's own text,
//! also after an abnormal exit, whose command, runtime and exit code are
//! then not shown. It is above the read-only badge and under the link
//! preview; it takes the pointer over its button alone, and never the
//! activation or the focus. Its window is made when the core asks.
//!
//! ## Renderer health
//!
//! `.renderer_health` covers a terminal whose renderer is unhealthy with
//! its background, the app's icon, "Oh, no." and a line on what happened,
//! as macOS's error view does (`RendererHealth`), and hides it once the
//! renderer is healthy again. Direct3D 11 reports a frame unhealthy when
//! its device was lost, and healthy once it has made a new one, which it
//! tries again each second. The view is passive, above the terminal's
//! other overlays but the key-state indicator and the dim, as macOS
//! stacks it; its window is made the first time the renderer is
//! unhealthy.
//!
//! ## Command finished
//!
//! `.command_finished`, which the core sends when a command the shell
//! marked with OSC 133 (C, then D) ends, rings the bell, shows a toast, or
//! both, as `notify-on-command-finish`, its `-action` and its `-after` ask,
//! by GTK's rule (`Surface.commandFinished`): with `unfocused`, only for a
//! terminal without the keyboard focus, which one in another tab or in an
//! inactive window lacks too. The bell is the system's sound that BEL
//! plays (`App.ringBell`); the toast says whether the command succeeded,
//! how long it took and its exit code, as GTK's does, and goes as the
//! terminal's other toasts go. The context menu's "Notify on Next Command
//! Finish" asks for the terminal's next command whatever the mode says,
//! though not for one within `-after`, and that command clears it either
//! way, as on GTK.
//!
//! ## Context menu
//!
//! A right click on a terminal shows GTK's context menu, less what this
//! runtime does not carry out and plus macOS's checked "Read-only"
//! (`ContextMenu`): the system's popup menu, owned by the frame, with each
//! item's shortcut. It opens when the button comes up, if the core left
//! the press to it: with the default `right-click-action`, once it has
//! selected the word or link under the pointer, unless the selection held
//! it already; a program with mouse reporting gets the click instead,
//! unless Shift is held (`mouse-shift-capture`). The terminal then has
//! the focus back, and the chosen item's action is performed on it. No
//! key opens it, and a right click in a divider's band shows none. While
//! it is open the app keeps ticking, and a terminal or window asked to
//! close waits for it; an item chosen after that is dropped. A right
//! click on a terminal's scroll bar shows the bar's own menu instead, and
//! none while the bar is disabled (see Scrollbar).
//!
//! A right click on a tab's label in the tab bar shows that tab's menu
//! (`ContextMenu.showTab`): macOS's Close Tab, Close Other Tabs, Close
//! Tabs to the Right and Move Tab to New Window, and GTK's Change Tab
//! Title…, each performed on the tab clicked, which stays where it was.
//! A double click on a tab's label edits its title in place, as macOS's
//! does (`TabTitleEditor`).
//!
//! ## Scrollbar
//!
//! With `scrollbar = system`, the default, each terminal's window has its
//! own vertical scroll bar (WS_VSCROLL), which shows the scrollback's
//! rows, the screen's page of them and the viewport's place (`ScrollBar`).
//! It is always there, disabled while there is nothing to scroll, so that
//! the grid's width never changes with the output, and it takes its
//! width, SM_CXVSCROLL at the window's DPI, from the grid's: the grid is
//! the client area, `window-width` still counts its columns, and a
//! terminal's least width in a split is a cell beside its bar. Its arrows,
//! its track, its thumb and the system's menu for it (Scroll Here, Top,
//! Bottom, Page Up and Down, Scroll Up and Down) move the viewport through
//! the core's `scroll_to_row`; while the thumb is dragged the bar keeps its
//! place, as macOS's scroller does, and the output goes on. A press on
//! the bar runs a loop inside the terminal's DefWindowProcW until the
//! button comes up, and the menu another: the app keeps ticking through
//! both, and a terminal or window asked to close waits for them to end.
//! The bar is dark in a dark frame. Beside a divider it keeps its pixels:
//! the divider's band there is the line and the other side's 3 DIP. The
//! overlays and the search bar stay off it, and the command palette off
//! the bars along the window's right edge: in a split it covers the
//! terminals left of others, their bars with them. With `never` no
//! terminal has one, and a new configuration gives the terminals their
//! bar, or takes it, from `App.run`.
//!
//! GTK's scrollbar floats over the terminal, shows while it scrolls or the
//! pointer is near it, and takes none of its width; macOS's is the same.
//! Neither has the menu. Past 2^31 - 1 rows, which SetScrollInfo cannot
//! take, the thumb's positions run only from 0 to 2^31 less the screen's
//! rows, and the arrows and the track reach the rest.
//!
//! A wheel's notch scrolls the system's lines per notch, in the core's
//! ticks (`Surface.Mouse.Notches`). A precision touchpad's pan, which
//! Windows sends as wheel turns of less than a notch, and a
//! high-resolution wheel scroll line by line, as GTK's and macOS's
//! precision scrolling does, a notch's worth as many lines as a notch;
//! sideways, as many columns as a notch, which is one
//! (`Surface.Mouse.Lines`).
//!
//! ## Dropped files and text
//!
//! Files and text dragged onto a terminal reach its OLE drop target
//! (`DropTarget`), which every terminal's window registers; WM_DROPFILES
//! (the window has WS_EX_ACCEPTFILES), which carries files only and which
//! Windows sends only to a window with no drop target, is what a terminal
//! falls back to when its target could not be registered
//! (`Surface.dropFiles`). The drop only reads what was dropped: the
//! paste runs from a message the terminal posts to itself
//! (WM_GHOSTTY_DROP), since the program a drag comes from waits for the
//! drop to return and a paste may ask first. A drag is taken as a copy,
//! or a link where its source allows no copy, never a move.
//!
//! Text is pasted as it is, through the paste protection, as macOS and
//! GTK paste a dropped string: what the core finds unsafe asks first.
//! Files paste their paths, joined by spaces with no newline after, as
//! macOS joins them, through the same protection; a drag with both
//! pastes the files, as macOS reads an item's file before its string.
//! Each path is quoted for the shell the terminal starts, as the shell
//! integration names it, in any case and with or without `.exe`
//! (`drop.shellOf`): left bare for cmd and PowerShell when it needs
//! nothing, else cmd's double quotes, PowerShell's or elvish's single
//! quotes, nushell's single quotes or raw string, and macOS's backslashes
//! for bash, zsh and fish. A shell Ghostty does not know gets cmd's
//! double quotes, always, and a drop holding `$`, a backtick or `!`,
//! which a POSIX shell expands in them, asks first (`drop.asks`). On the
//! fallback, an elevated Ghostty takes no drop from a program that is
//! not, Explorer included: UIPI blocks WM_DROPFILES from a lower
//! integrity level unless the window lets it through
//! (ChangeWindowMessageFilterEx), which this one does not (not tried,
//! and not tried with the drop target either).
//!
//! ## Session end
//!
//! Shutdown, restart, sign-out, and the Restart Manager closing Ghostty
//! for an installer are never refused, even with a command running
//! (WM_QUERYENDSESSION returns TRUE): macOS asks nothing then
//! (`AppDelegate.applicationShouldTerminate`), and GTK takes no part in
//! ending a session. At WM_ENDSESSION every window closes with its
//! terminals, as a quit closes them (`App.endSession`): their programs
//! end, their toasts leave the notification center, as macOS removes its
//! own, and the message loop quits, as ENDSESSION_CLOSEAPP asks. This
//! cannot wait for the loop, as the process may be ended once the message
//! returns. Where no teardown may run, the windows and their toasts are
//! left until the loop has quit, which the session may not wait for:
//! when the end comes inside another handler of Ghostty's, which it can
//! reach while that one waits on another process, or inside a tick, a
//! prompt, another teardown, or a terminal's menu or scroll bar. Once the
//! windows are closing for good nothing more is shown: a prompt is
//! answered Cancel, and a toast is refused. Ghostty does not ask to be
//! started again after an update (RegisterApplicationRestart).
//!
//! ## What is still missing
//!
//! Not implemented: a picture of each tab in the tab overview.
//! `performAction` returns `false`, the contract's word for "unsupported",
//! for every action it does not name; this runtime never claims an action
//! it did not carry out.
//!
//! Links open through the shell's `open` verb (`App.openLink`); a text
//! file of a kind no program is registered for opens with the program for
//! text files, as macOS falls back to its default text editor. An OSC 8
//! target and a link found in the terminal's text are program output, so
//! only a well-formed http, https or mailto link is opened from one;
//! anything else is refused with a notice (`App.linkRefused`).
//!
//! An IME composition is drawn inline as the core's preedit. The IME's own
//! composition window is therefore turned off (WM_IME_SETCONTEXT), and
//! WM_IME_COMPOSITION is consumed: its result is read once and sent to the
//! core as a text-only key event, and DefWindowProcW never turns it into
//! WM_CHARs. The candidate window is placed at the cursor cell
//! (`Surface.imePlace`). See `Surface.Ime`.
//!
//! `show_on_screen_keyboard` asks Windows for its touch keyboard for the
//! terminal's window, and is performed if Windows says the keyboard
//! shows (`input_pane.zig`), which is Windows' to decide: on a machine
//! with a keyboard and no touch screen it says no. Windows hides it
//! again; nothing here does.

const std = @import("std");

const apprt = @import("../apprt.zig");
const internal_os = @import("../os/main.zig");
const CoreSurface = @import("../Surface.zig");

// The required comptime API for any apprt.
pub const App = @import("windows/App.zig").App;
pub const Surface = @import("windows/Surface.zig").Surface;
pub const resourcesDir = internal_os.resourcesDir;

comptime {
    // Zig only analyzes function bodies it reaches. A Windows exe reaches
    // the contract through CoreSurface, but only for the methods and action
    // keys the core actually calls in that configuration; these references
    // keep the whole contract type-checked (and every performAction key
    // instantiated) whenever this file is the selected runtime, so it cannot
    // rot silently against core changes.
    //
    // Guarded on this file being the selected runtime, not merely on the
    // target. src/apprt.zig imports it unconditionally on every platform,
    // and a Windows library build resolves it as soon as anything names
    // `apprt.windows`, while that build's surfaces are
    // `apprt.embedded.Surface`, which this contract does not describe.
    if (apprt.runtime == @This()) {
        _ = &App.performIpc;
        _ = &App.wakeup;
        _ = &App.startQuitTimer;

        _ = &Surface.core;
        _ = &Surface.rtApp;
        _ = &Surface.close;
        _ = &Surface.getContentScale;
        _ = &Surface.getSize;
        _ = &Surface.getCursorPos;
        _ = &Surface.getTitle;
        _ = &Surface.supportsClipboard;
        _ = &Surface.clipboardRequest;
        _ = &Surface.setClipboard;
        _ = &Surface.defaultTermioEnv;

        // Every button this runtime reports must index the core's
        // click_state (`CoreSurface.Mouse.click_state`, indexed in
        // `Surface.mouseButtonCallback`); input.MouseButton.eleven
        // does not, since the array has `max` (= 11) entries.
        const click_states = @typeInfo(
            @FieldType(@FieldType(CoreSurface, "mouse"), "click_state"),
        ).array.len;
        for (std.enums.values(Surface.Mouse.Button)) |b| {
            if (@backingInt(b.core()) >= click_states) {
                @compileError("mouse button " ++ @tagName(b) ++ " is outside the core's click_state");
            }
        }

        // performAction is comptime-dispatched per key, so each key is a
        // separate instantiation and a separate chance to be wrong.
        for (@typeInfo(apprt.Action.Key).@"enum".field_names) |name| {
            const key = @field(apprt.Action.Key, name);
            _ = &struct {
                fn thunk(
                    app: *App,
                    target: apprt.Target,
                    value: apprt.Action.Value(key),
                ) !bool {
                    return app.performAction(target, key, value);
                }
            }.thunk;
        }
    }
}

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("windows/App.zig");
    _ = @import("windows/ChildExited.zig");
    _ = @import("windows/ClipboardDialog.zig");
    _ = @import("windows/CommandPalette.zig");
    _ = @import("windows/ContextMenu.zig");
    _ = @import("windows/Dividers.zig");
    _ = @import("windows/FrameColors.zig");
    _ = @import("windows/Hotkeys.zig");
    _ = @import("windows/Inspector.zig");
    _ = @import("windows/KeyState.zig");
    _ = @import("windows/LinkPreview.zig");
    _ = @import("windows/MessageDialog.zig");
    _ = @import("windows/Mica.zig");
    _ = @import("windows/Overlays.zig");
    _ = @import("windows/ProgressBar.zig");
    _ = @import("windows/ReadOnly.zig");
    _ = @import("windows/RendererHealth.zig");
    _ = @import("windows/ResizeOverlay.zig");
    _ = @import("windows/AppNotice.zig");
    _ = @import("windows/SaveDialog.zig");
    _ = @import("windows/ScrollBar.zig");
    _ = @import("windows/SearchBar.zig");
    _ = @import("windows/Session.zig");
    _ = @import("windows/State.zig");
    _ = @import("windows/Surface.zig");
    _ = @import("windows/Tab.zig");
    _ = @import("windows/TabBar.zig");
    _ = @import("windows/TabOverview.zig");
    _ = @import("windows/TabTitleEditor.zig");
    _ = @import("windows/Thumbnails.zig");
    _ = @import("windows/TitleDialog.zig");
    _ = @import("windows/Transparency.zig");
    _ = @import("windows/Undo.zig");
    _ = @import("windows/Window.zig");
    _ = @import("windows/clipboard.zig");
    _ = @import("windows/com_abi_test.zig");
    _ = @import("windows/Chrome.zig");
    _ = @import("windows/d2d1.zig");
    _ = @import("windows/default_terminal.zig");
    _ = @import("windows/desktop_notifications.zig");
    _ = @import("windows/dialog.zig");
    _ = @import("windows/drop.zig");
    _ = @import("windows/handoff.zig");
    _ = @import("windows/http.zig");
    _ = @import("windows/imgui.zig");
    _ = @import("windows/input_pane.zig");
    _ = @import("windows/ipc.zig");
    _ = @import("windows/IpcClient.zig");
    _ = @import("windows/IpcServer.zig");
    _ = @import("windows/jumplist.zig");
    _ = @import("windows/About.zig");
    _ = @import("windows/BellBadge.zig");
    _ = @import("windows/Overrides.zig");
    _ = @import("windows/key.zig");
    _ = @import("windows/overlay_keys.zig");
    _ = @import("windows/registry.zig");
    _ = @import("windows/taskbar.zig");
    _ = @import("windows/toast.zig");
    _ = @import("windows/Updater.zig");
    _ = @import("windows/update_feed.zig");
    _ = @import("windows/win32.zig");
}
