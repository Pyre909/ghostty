//! Whether the menus Windows draws for the app are light or dark: a
//! terminal's and a tab's (`ContextMenu`), a frame's own, which its title
//! bar's right click and Alt+Space open, and a field's.
//!
//! Windows draws a program's menus light, whatever the mode of its title
//! bars, unless the program asks otherwise, for all of them at once
//! (`follow`). The two functions that do have no documentation and no
//! name, only an ordinal of uxtheme.dll. Chromium and PowerToys' ZoomIt
//! take the same two:
//! https://github.com/chromium/chromium/blob/40b3f2db09d77175939b85c5a9c5b7907a9be7b1/base/win/dark_mode_support.cc
//! https://github.com/microsoft/PowerToys/blob/b38c64175f0ecc5efeabb1cc4baf5c2c9e4d0980/src/modules/ZoomIt/ZoomIt/Utility.cpp
//!
//! They are asked for once, by the first dark frame, and never by an app
//! whose frames are light. Without them the menus stay light.

const std = @import("std");
const builtin = @import("builtin");

const win32 = @import("win32.zig");

const L = win32.L;
const log = std.log.scoped(.win32);

/// What a program prefers its menus to be, as Chromium names the values.
/// The others, allow dark and force light, have no use here.
const Mode = enum(c_int) { default = 0, force_dark = 2, _ };

/// The setting is the process's, so there is one. Used by the UI thread.
var mode: Mode = .default;
var functions: union(enum) { unasked, missing, found: Functions } = .unasked;

const Functions = struct {
    /// Returns the mode there was.
    set: *const fn (Mode) callconv(.winapi) Mode,
    /// Has the menus that were shown before take the new mode too.
    flush: *const fn () callconv(.winapi) void,

    const set_ordinal = 135;
    const flush_ordinal = 136;

    fn load() ?Functions {
        const module = win32.LoadLibraryExW(L("uxtheme.dll"), null, win32.LOAD_LIBRARY_SEARCH_SYSTEM32) orelse {
            log.warn("cannot load uxtheme.dll, menus stay light err={}", .{win32.GetLastError()});
            return null;
        };
        const set = win32.GetProcAddress(module, @ptrFromInt(set_ordinal));
        const flush = win32.GetProcAddress(module, @ptrFromInt(flush_ordinal));
        if (set == null or flush == null) {
            log.warn("uxtheme.dll cannot draw menus dark, they stay light", .{});
            return null;
        }
        return .{ .set = @ptrCast(@alignCast(set.?)), .flush = @ptrCast(@alignCast(flush.?)) };
    }
};

/// Have the menus opened from now on be dark or not, as the frames are.
/// Under a contrast theme they are not: Windows draws them in its colours.
pub fn follow(dark: bool) void {
    const want: Mode = if (dark) .force_dark else .default;
    if (want == mode) return;
    if (functions == .unasked) functions = if (Functions.load()) |f| .{ .found = f } else .missing;
    switch (functions) {
        .unasked => unreachable,
        .missing => {},
        .found => |f| {
            _ = f.set(want);
            f.flush();
            mode = want;
        },
    }
}

/// For tests: the mode Windows holds, which it tells when it is given the
/// same one again; null where it was never given one.
pub fn testHeld() ?bool {
    comptime std.debug.assert(builtin.is_test);
    return switch (functions) {
        .unasked, .missing => null,
        .found => |f| f.set(mode) == .force_dark,
    };
}
