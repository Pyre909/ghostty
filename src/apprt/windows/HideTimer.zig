//! The timer that hides one of a terminal's overlays some time after it
//! last showed, as the resize overlay (ResizeOverlay.zig) and the notice
//! (AppNotice.zig) do: a WM_TIMER on the terminal's own window, by an id
//! of the overlay's, started again each time the overlay shows.

const std = @import("std");
const builtin = @import("builtin");

const win32 = @import("win32.zig");
const Surface = @import("Surface.zig").Surface;

const log = std.log.scoped(.win32);

/// An overlay's timer, the WM_TIMER `id` on its terminal's window, which
/// the terminal's procedure gives the overlay.
pub fn HideTimer(comptime id: win32.UINT_PTR) type {
    return struct {
        const Self = @This();

        /// When the overlay hides, in `now`'s milliseconds: the time it
        /// was given after it last showed (`start`); null while the timer
        /// does not run.
        hides_at: ?u64 = null,

        /// For tests: the time the overlay is driven with (`now`), in
        /// place of GetTickCount64's.
        pub var test_now: if (builtin.is_test) ?u64 else void = if (builtin.is_test) null else {};

        /// For tests: SetTimer failing (`set`), as it does when the
        /// process has used up its timers.
        pub var test_fails: if (builtin.is_test) bool else void = if (builtin.is_test) false else {};

        /// The time in milliseconds the overlay's times are measured
        /// with.
        pub fn now() u64 {
            if (builtin.is_test) if (test_now) |t| return t;
            return win32.GetTickCount64();
        }

        /// Start, or start again, the timer on `surface`, to fire in `ms`
        /// (at least USER_TIMER_MINIMUM); false if it cannot be.
        fn set(surface: *Surface, ms: u32) bool {
            if (builtin.is_test) if (test_fails) return false;
            return win32.SetTimer(surface.hwnd, id, @max(ms, win32.USER_TIMER_MINIMUM), null) != 0;
        }

        /// The overlay shows: it hides `ms` from now, in place of the
        /// time an earlier showing gave it. False if the timer cannot be
        /// started, which would leave the overlay shown: its owner hides
        /// it. The one of an earlier showing is stopped then.
        pub fn start(self: *Self, surface: *Surface, ms: u32) bool {
            if (!set(surface, ms)) {
                self.stop(surface);
                return false;
            }
            self.hides_at = now() +| ms;
            return true;
        }

        /// Stop the timer, if it runs.
        pub fn stop(self: *Self, surface: *Surface) void {
            if (self.running()) _ = win32.KillTimer(surface.hwnd, id);
            self.hides_at = null;
        }

        /// Whether the timer runs: it was started, and has neither been
        /// stopped nor fired for the overlay to hide.
        pub fn running(self: *const Self) bool {
            return self.hides_at != null;
        }

        /// The timer fired on `surface`: whether the overlay is to hide
        /// now, the timer stopped. Not while it shows something
        /// (`showing`) and its time has not come: a WM_TIMER already due
        /// as a showing started the timer again can come early, and the
        /// timer is started again for the rest; if it cannot be, logged,
        /// the overlay hides now.
        pub fn fired(self: *Self, surface: *Surface, showing: bool) bool {
            const t = now();
            if (showing) if (self.hides_at) |at| if (t < at) {
                const rest = @min(at - t, std.math.maxInt(u32));
                if (set(surface, @intCast(rest))) return false;
                log.warn("cannot start an overlay's timer again id={} err={}", .{ id, win32.GetLastError() });
            };
            self.stop(surface);
            return true;
        }
    };
}
