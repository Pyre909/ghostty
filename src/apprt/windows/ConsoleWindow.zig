//! A program can hide the window of its console, and show it again: the
//! console of `powershell -WindowStyle Hidden`, as a script started by a
//! shortcut or the task scheduler, is to run unseen. The window it finds
//! (GetConsoleWindow) is one that the console's host keeps for it and that
//! nobody sees (`Pty.setOwner`); the one on the screen is ours.
//!
//! So the window of a console Windows handed off, which opened for that
//! program alone, follows the console's: it leaves the screen and the
//! taskbar with it, and comes back with it, as the classic console's does.
//! Not the window of a terminal the user opened, which is theirs and not a
//! program's to take away. Windows Terminal minimizes its window, and
//! leaves the button on the taskbar.
//!
//! Windows tells of any window shown or hidden by an event, of another
//! process's too, and this listens to the host's. The host also says so in
//! the terminal's output, in the codes for restoring and minimizing a
//! window (`CSI 1 t`, `CSI 2 t`), but any program can print those, and so
//! can a file it shows.

const ConsoleWindow = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;

const App = @import("App.zig").App;
const Surface = @import("Surface.zig").Surface;
const win32 = @import("win32.zig");
const internal_os = @import("../../os/main.zig");
const L = std.unicode.utf8ToUtf16LeStringLiteral;

const log = std.log.scoped(.win32);

app: *App,
hook: win32.HWINEVENTHOOK,

/// The console's window, once an event told of it. Null until then, and
/// the terminal's window then stays: the host makes its own hidden, and
/// shows it as the program starts (`Pty.showConsole`), so that one found
/// hidden without an event need not be hidden by the program.
hwnd: ?win32.HWND = null,

/// An event has come that `sync` has not acted on.
changed: bool = false,

node: std.DoublyLinkedList.Node = .{},

/// This thread's watches. Per thread, as a hook is: its callback is given
/// no pointer, only the hook.
threadlocal var watches: std.DoublyLinkedList = .{};

/// The class of the window a host gives a console that shows elsewhere.
/// https://github.com/microsoft/terminal/blob/v1.25.3551.0/src/interactivity/base/InteractivityFactory.cpp
const class_name = L("PseudoConsoleWindow");

/// Watch the window of the console whose host is the process `host`, from
/// this thread's message loop. Called while the host waits for the console
/// to be taken, before the console's program runs (`handoff.queue`), so
/// that nothing it does is missed. Null, logged, when it cannot be
/// watched: the terminal's window then shows whatever the program asks.
pub fn watch(alloc: Allocator, app: *App, host: win32.HANDLE) ?*ConsoleWindow {
    // Zero for a failure, which is every process to the hook.
    const pid = internal_os.windows.exp.kernel32.GetProcessId(host);
    if (pid == 0) {
        log.warn("GetProcessId failed: a console's window is not followed err={}", .{win32.GetLastError()});
        return null;
    }
    const self = alloc.create(ConsoleWindow) catch |err| {
        log.warn("a console's window is not followed err={}", .{err});
        return null;
    };
    const hook = win32.SetWinEventHook(
        win32.EVENT_OBJECT_SHOW,
        win32.EVENT_OBJECT_HIDE,
        null,
        &event,
        pid,
        0,
        win32.WINEVENT_OUTOFCONTEXT,
    ) orelse {
        log.warn("SetWinEventHook failed: a console's window is not followed err={}", .{win32.GetLastError()});
        alloc.destroy(self);
        return null;
    };
    self.* = .{ .app = app, .hook = hook };
    watches.append(&self.node);
    return self;
}

pub fn unwatch(self: *ConsoleWindow, alloc: Allocator) void {
    _ = win32.UnhookWinEvent(self.hook);
    watches.remove(&self.node);
    alloc.destroy(self);
}

/// A window of a console's host was shown or hidden. As with
/// `App.cloakEvent`, called wherever the thread looks at its queue, so
/// also with a terminal locked by the core: it only wakes `App.run`,
/// which calls `sync`.
fn event(
    hook: win32.HWINEVENTHOOK,
    _: win32.DWORD,
    hwnd: ?win32.HWND,
    id_object: win32.LONG,
    id_child: win32.LONG,
    _: win32.DWORD,
    _: win32.DWORD,
) callconv(.winapi) void {
    if (id_object != win32.OBJID_WINDOW or id_child != win32.CHILDID_SELF) return;
    if (!isConsole(hwnd orelse return)) return;
    var it = watches.first;
    while (it) |node| : (it = node.next) {
        const self: *ConsoleWindow = @fieldParentPtr("node", node);
        if (self.hook != hook) continue;
        self.hwnd = hwnd;
        self.changed = true;
        self.app.wakeup();
        return;
    }
}

/// Not for a window already destroyed, which has no class: the console's
/// goes with the console.
fn isConsole(hwnd: win32.HWND) bool {
    // One more than the name, so that a longer one is not cut to it.
    var buf: [class_name.len + 1:0]u16 = undefined;
    const len = win32.GetClassNameW(hwnd, &buf, buf.len + 1);
    return std.mem.eql(u16, buf[0..@intCast(len)], class_name);
}

/// Have the windows of consoles handed off follow what their programs did
/// to the consoles' windows. Called by `App.run`, where a window may be
/// hidden and shown and the core told of it. By the state a console's
/// window is in now, whatever the events said: one that comes late or
/// twice does no harm. The lists cannot change during the loops: hiding
/// and showing a window opens and closes none.
pub fn sync(app: *App) void {
    for (app.surfaces.items) |surface| {
        const self = surface.console_window orelse continue;
        // One closing may yet stay, if its close is not agreed to.
        if (!self.changed or surface.closing) continue;
        self.changed = false;
        const hwnd = self.hwnd orelse continue;
        if (!win32.IsWindow(hwnd).toBool()) continue;
        if (win32.IsWindowVisible(hwnd).toBool()) {
            // Whichever program did it: another can go on in the console
            // once the one it was handed off with has ended.
            surface.window.showForConsole();
        } else if (!ended(surface)) {
            // At its end the console's window goes, hidden first, which no
            // program asked for. So a hide by another program, after the
            // first has ended, is not followed: the window stays.
            surface.window.hideForConsole();
        }
    }
    // A hidden window that has come to hold more than the console, or
    // whose program ended with the terminal kept, shows.
    for (app.windows.items) |window| {
        if (window.console_hidden and !window.closing and !window.ofConsole()) window.reveal();
    }
}

/// Whether the program the console was handed off with has ended, which is
/// before its console does.
fn ended(surface: *const Surface) bool {
    const processes = surface.processes orelse return false;
    var code: win32.DWORD = undefined;
    if (!win32.GetExitCodeProcess(processes.program orelse return false, &code).toBool()) return false;
    return code != win32.STILL_ACTIVE;
}
