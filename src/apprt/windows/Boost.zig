//! While a window is in front, Windows runs its process ahead of the
//! others: its threads wake with a higher priority. A terminal's output
//! comes from two more processes, the program started in its console and
//! the console's host (`ptypkg.Processes`), which would compete with
//! everything else that runs. So a window names those of its shown tab,
//! and Windows gives them its place: beside 16 busy threads on 8
//! processors a console host then answered its program in 40 ms in place
//! of 71 ms, as in Windows Terminal, which does this too. Alone it makes
//! no difference.
//!
//! What the program starts is not named, as in Windows Terminal. One that
//! ended may stay in the list: Windows takes the others.
//!
//! Ref: https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-setadditionalforegroundboostprocesses

const win32 = @import("win32.zig");
const Window = @import("Window.zig");

const log = @import("std").log.scoped(.win32);

/// The most processes a window can name.
pub const max = 32;

/// Name the processes of the window's shown tab, those of the first panes
/// if there are more than `max`. Called wherever another tab shows, a
/// terminal joins or leaves the tab (`Window.relayout`), and once a
/// terminal's program has started (`Surface.consoleProcesses`). Windows
/// boosts them each time the window comes to the front, and at once if it
/// is there, so this has nothing to do with the activation. A call takes
/// 0.1 to 0.2 ms, so not for each step of a resize (`Window.refit`).
pub fn sync(window: *Window) void {
    const name = window.app.set_boost_processes orelse return;
    var list: [max]win32.HANDLE = undefined;
    var len: usize = 0;
    var it = window.tab().tree.iterator();
    while (it.next()) |entry| {
        const processes = entry.view.processes orelse continue;
        for ([_]?win32.HANDLE{ processes.program, processes.host }) |process| {
            const handle = process orelse continue;
            if (len == max) break;
            list[len] = handle;
            len += 1;
        }
    }
    if (!name(window.hwnd, @intCast(len), if (len > 0) &list else null).toBool())
        log.debug("processes={} not boosted with their window err={}", .{ len, win32.GetLastError() });
}
