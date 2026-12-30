//! Windows' setting for scroll bars, "Always show scrollbars" (Settings,
//! Accessibility, Visual effects): whether they hide while they are not
//! used, which decides the kind the terminals have (`ScrollBar.kindOf`).
//!
//! The documented way to it is the Windows Runtime's
//! UISettings.AutoHideScrollBars, and its AutoHideScrollBarsChanged, which
//! WinUI's own scroll bars follow:
//! https://learn.microsoft.com/en-us/uwp/api/windows.ui.viewmanagement.uisettings.autohidescrollbars
//! Making the object takes 1.1 to 1.7 ms (measured), so the first window
//! does not wait for it: it goes by the value the Settings app keeps in
//! the registry (`init`), read in under 0.1 ms, and the documented answer
//! is asked for once the first windows are open (`start`).
//!
//! UISettings' interface is a vtable struct in the order of the Windows
//! SDK's header (Include\<version>\winrt\windows.ui.viewmanagement.h),
//! which mingw does not ship, as SystemColors.zig's is. On the main
//! thread only, but for the handler (`Changed`).

const Setting = @This();

const std = @import("std");
const builtin = @import("builtin");
const windows = std.os.windows;

const win32 = @import("win32.zig");
const com = @import("../../os/com.zig");
const internal_os = @import("../../os/main.zig");
const EventToken = @import("toast.zig").EventToken;

const HRESULT = win32.HRESULT;
const HWND = win32.HWND;
const GUID = windows.GUID;
const ULONG = windows.ULONG;
const L = win32.L;
const log = std.log.scoped(.win32);

/// Scroll bars hide while they are not used, as they do unless the user
/// says otherwise.
hide: bool = true,

/// What is asked, held from `start` to `stop`; null if it cannot be
/// made, which leaves `hide` as the registry had it.
settings: ?*IUISettings5 = null,

/// The handler's registration, given back by `stop`; null if Windows took
/// none, and a change then shows in the next process only.
token: ?EventToken = null,

/// As the Settings app last left it: its DWORD under Accessibility, 0 for
/// always shown, absent until the setting is first changed.
pub fn init() Setting {
    return fromRegistry(L("Control Panel\\Accessibility"));
}

/// `init`, from the current user's key `subkey`.
fn fromRegistry(subkey: win32.LPCWSTR) Setting {
    var value: win32.DWORD = 1;
    var size: win32.DWORD = @sizeOf(win32.DWORD);
    const rc = win32.RegGetValueW(
        win32.HKEY_CURRENT_USER,
        subkey,
        L("DynamicScrollbars"),
        win32.RRF_RT_REG_DWORD,
        null,
        &value,
        &size,
    );
    if (rc != internal_os.windows.ERROR_SUCCESS) {
        log.debug("cannot read DynamicScrollbars err={d}, scroll bars hide", .{rc});
        return .{};
    }
    return .{ .hide = value != 0 };
}

/// Ask Windows, and have it post `message` to `hwnd` at each change
/// (`Changed`), which is to call `ask`. The change is heard before the
/// first answer is read, so none falls between. Whether the answer is
/// other than `hide` was.
pub fn start(self: *Setting, hwnd: HWND, message: win32.UINT) bool {
    std.debug.assert(self.settings == null);
    const settings = make() catch return false;
    self.settings = settings;
    self.token = watch(settings, hwnd, message) catch null;
    return self.ask();
}

/// Let go of what `start` took, before COM is uninitialized.
pub fn stop(self: *Setting) void {
    const settings = self.settings orelse return;
    if (self.token) |token| win32.checkHr(
        settings.vtable.remove_AutoHideScrollBarsChanged(settings, token),
        error.UISettingsFailed,
        "scroll bars: remove_AutoHideScrollBarsChanged",
    ) catch {};
    com.release(settings);
    self.token = null;
    self.settings = null;
}

/// For tests: the answer (`ask`), in place of the system's.
pub var test_hide: if (builtin.is_test) ?bool else void = if (builtin.is_test) null else {};

/// Ask Windows again; whether the answer is other than `hide` was, which
/// it now is.
pub fn ask(self: *Setting) bool {
    const now = now: {
        if (builtin.is_test) if (test_hide) |hide| break :now hide;
        const settings = self.settings orelse return false;
        break :now settings.hides() catch return false;
    };
    if (now == self.hide) return false;
    self.hide = now;
    log.info("scroll bars {s}", .{if (now) "hide while not used" else "always show"});
    return true;
}

const Error = error{UISettingsFailed};

fn make() Error!*IUISettings5 {
    const class = std.unicode.utf8ToUtf16LeStringLiteral("Windows.UI.ViewManagement.UISettings");
    var name: win32.HSTRING = null;
    try win32.checkHr(win32.WindowsCreateString(class.ptr, @intCast(class.len), &name), error.UISettingsFailed, "scroll bars: WindowsCreateString");
    defer _ = win32.WindowsDeleteString(name);
    var out: ?*anyopaque = null;
    try win32.checkHr(win32.RoActivateInstance(name, &out), error.UISettingsFailed, "scroll bars: RoActivateInstance");
    const object: *com.IInspectable = @ptrCast(@alignCast(out orelse return error.UISettingsFailed));
    defer com.release(object);
    const u = com.unknown(object);
    out = null;
    try win32.checkHr(u.vtable.QueryInterface(u, &IUISettings5.IID, &out), error.UISettingsFailed, "scroll bars: QueryInterface");
    return @ptrCast(@alignCast(out orelse return error.UISettingsFailed));
}

fn watch(settings: *IUISettings5, hwnd: HWND, message: win32.UINT) Error!EventToken {
    const handler = Changed.create(hwnd, message) catch |err| {
        log.warn("cannot watch the scroll bar setting err={}", .{err});
        return error.UISettingsFailed;
    };
    // Windows holds its own reference while it is registered.
    defer _ = handler.vtable.Release(handler);
    var token: EventToken = undefined;
    try win32.checkHr(settings.vtable.add_AutoHideScrollBarsChanged(settings, handler, &token), error.UISettingsFailed, "scroll bars: add_AutoHideScrollBarsChanged");
    return token;
}

const IUISettings5 = extern struct {
    vtable: *const VTable,

    pub const IID: GUID = GUID.parse("{5349d588-0cb5-5f05-bd34-706b3231f0bd}");

    const VTable = extern struct {
        base: com.IInspectable.VTable,
        get_AutoHideScrollBars: *const fn (*IUISettings5, *u8) callconv(.winapi) HRESULT,
        add_AutoHideScrollBarsChanged: *const fn (*IUISettings5, *Changed, *EventToken) callconv(.winapi) HRESULT,
        remove_AutoHideScrollBarsChanged: *const fn (*IUISettings5, EventToken) callconv(.winapi) HRESULT,
    };

    fn hides(self: *IUISettings5) Error!bool {
        // A Windows Runtime boolean, one byte.
        var value: u8 = 1;
        try win32.checkHr(self.vtable.get_AutoHideScrollBars(self, &value), error.UISettingsFailed, "scroll bars: get_AutoHideScrollBars");
        return value != 0;
    }
};

/// TypedEventHandler<UISettings, UISettingsAutoHideScrollBarsChangedEventArgs>,
/// which Windows calls on a thread of its own (measured). It posts
/// `message` to `hwnd`, for the UI thread to ask again (`ask`). Agile and
/// counted as a toast's handler is (`toast.Activated`), and from the
/// process's own allocator for the same reason: nothing says when Windows
/// lets it go.
const Changed = extern struct {
    vtable: *const VTable,
    refs: std.atomic.Value(u32),
    hwnd: HWND,
    message: win32.UINT,

    const IID: GUID = GUID.parse("{808aef30-2660-51b0-9c11-f75dd42006b4}");

    const VTable = extern struct {
        QueryInterface: *const fn (*Changed, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
        AddRef: *const fn (*Changed) callconv(.winapi) ULONG,
        Release: *const fn (*Changed) callconv(.winapi) ULONG,
        Invoke: *const fn (*Changed, ?*anyopaque, ?*anyopaque) callconv(.winapi) HRESULT,
    };

    const alloc = std.heap.smp_allocator;

    const handler_vtable: VTable = .{
        .QueryInterface = queryInterface,
        .AddRef = addRef,
        .Release = releaseRef,
        .Invoke = invoke,
    };

    /// One reference, the caller's.
    fn create(hwnd: HWND, message: win32.UINT) std.mem.Allocator.Error!*Changed {
        const self = try alloc.create(Changed);
        self.* = .{ .vtable = &handler_vtable, .refs = .init(1), .hwnd = hwnd, .message = message };
        return self;
    }

    fn queryInterface(self: *Changed, iid: *const GUID, out: *?*anyopaque) callconv(.winapi) HRESULT {
        for ([_]*const GUID{ &IID, &win32.IID_IUnknown, &win32.IID_IAgileObject }) |known| {
            if (std.meta.eql(iid.*, known.*)) {
                _ = addRef(self);
                out.* = self;
                return win32.S_OK;
            }
        }
        out.* = null;
        return win32.E_NOINTERFACE;
    }

    fn addRef(self: *Changed) callconv(.winapi) ULONG {
        return self.refs.fetchAdd(1, .monotonic) + 1;
    }

    fn releaseRef(self: *Changed) callconv(.winapi) ULONG {
        const left = self.refs.fetchSub(1, .acq_rel) - 1;
        if (left == 0) alloc.destroy(self);
        return left;
    }

    fn invoke(self: *Changed, _: ?*anyopaque, _: ?*anyopaque) callconv(.winapi) HRESULT {
        // The window may be gone by now, the app quitting: then nothing
        // happens, which is right.
        _ = win32.PostMessageW(self.hwnd, self.message, 0, 0);
        return win32.S_OK;
    }
};

const testing = std.testing;

test "win32: the scroll bar setting's interface has the slots Windows gives it" {
    // windows.ui.viewmanagement.h: IUnknown's 3, IInspectable's 3 and its
    // own 3.
    const slot = @sizeOf(usize);
    try testing.expectEqual(6 * slot, @offsetOf(IUISettings5.VTable, "get_AutoHideScrollBars"));
    try testing.expectEqual(7 * slot, @offsetOf(IUISettings5.VTable, "add_AutoHideScrollBarsChanged"));
    try testing.expectEqual(8 * slot, @offsetOf(IUISettings5.VTable, "remove_AutoHideScrollBarsChanged"));
    try testing.expectEqual(9 * slot, @sizeOf(IUISettings5.VTable));
    // A delegate: IUnknown's 3 and Invoke.
    try testing.expectEqual(3 * slot, @offsetOf(Changed.VTable, "Invoke"));
}

test "win32: the scroll bar setting is read as Settings leaves it, and is to hide when never set" {
    var path_buf: [96]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "Software\\GhosttyTest\\{d}\\scroll-bars", .{std.os.windows.GetCurrentProcessId()});
    var path_w: [96]u16 = undefined;
    const n = try std.unicode.utf8ToUtf16Le(&path_w, path);
    path_w[n] = 0;
    const subkey = path_w[0..n :0];
    // No key, and then no value in it.
    try testing.expect(fromRegistry(subkey).hide);
    var key: win32.HKEY = undefined;
    try testing.expectEqual(0, win32.RegCreateKeyExW(win32.HKEY_CURRENT_USER, subkey, 0, null, win32.REG_OPTION_NON_VOLATILE, win32.KEY_SET_VALUE, null, &key, null));
    defer _ = win32.RegDeleteTreeW(win32.HKEY_CURRENT_USER, subkey);
    defer _ = win32.RegCloseKey(key);
    try testing.expect(fromRegistry(subkey).hide);
    for ([_]win32.DWORD{ 0, 1 }) |value| {
        try testing.expectEqual(0, win32.RegSetValueExW(key, L("DynamicScrollbars"), 0, win32.REG_DWORD, std.mem.asBytes(&value), @sizeOf(win32.DWORD)));
        try testing.expectEqual(value != 0, fromRegistry(subkey).hide);
    }
}

test "win32: a change of the scroll bar setting is posted, by a handler that counts its references" {
    const hwnd = win32.CreateWindowExW(0, L("STATIC"), null, 0, 0, 0, 0, 0, win32.HWND_MESSAGE, null, null, null) orelse
        return error.TestUnexpectedResult;
    defer _ = win32.DestroyWindow(hwnd);
    const message = win32.WM_APP + 0x101;

    const handler = try Changed.create(hwnd, message);
    var out: ?*anyopaque = null;
    for ([_]*const GUID{ &Changed.IID, &win32.IID_IAgileObject }) |iid| {
        try testing.expectEqual(win32.S_OK, handler.vtable.QueryInterface(handler, iid, &out));
        try testing.expectEqual(@as(?*anyopaque, handler), out);
    }
    // Not the interface that made it.
    try testing.expectEqual(win32.E_NOINTERFACE, handler.vtable.QueryInterface(handler, &IUISettings5.IID, &out));
    try testing.expectEqual(null, out);
    try testing.expectEqual(2, handler.vtable.Release(handler));
    try testing.expectEqual(1, handler.vtable.Release(handler));

    try testing.expectEqual(win32.S_OK, handler.vtable.Invoke(handler, null, null));
    var msg: win32.MSG = undefined;
    try testing.expect(win32.PeekMessageW(&msg, hwnd, message, message, win32.PM_REMOVE).toBool());
    try testing.expectEqual(0, handler.vtable.Release(handler));
}

test "win32: Windows answers for its scroll bar setting, and lets its handler go" {
    // The real object, in the apartment the app has (`App.init`).
    const hr = win32.CoInitializeEx(null, win32.COINIT_APARTMENTTHREADED);
    defer if (hr >= 0) win32.CoUninitialize();
    const hwnd = win32.CreateWindowExW(0, L("STATIC"), null, 0, 0, 0, 0, 0, win32.HWND_MESSAGE, null, null, null) orelse
        return error.TestUnexpectedResult;
    defer _ = win32.DestroyWindow(hwnd);

    const settings = try make();
    defer com.release(settings);
    const hide = try settings.hides();
    // What the Settings app left in the registry says the same.
    try testing.expectEqual(hide, init().hide);

    const handler = try Changed.create(hwnd, win32.WM_APP + 0x101);
    var token: EventToken = undefined;
    try testing.expectEqual(win32.S_OK, settings.vtable.add_AutoHideScrollBarsChanged(settings, handler, &token));
    try testing.expect(handler.refs.load(.acquire) > 1);
    try testing.expectEqual(win32.S_OK, settings.vtable.remove_AutoHideScrollBarsChanged(settings, token));
    try testing.expectEqual(0, handler.vtable.Release(handler));

    // As the app holds it.
    var held: Setting = .{ .hide = !hide };
    try testing.expect(held.start(hwnd, win32.WM_APP + 0x101));
    try testing.expectEqual(hide, held.hide);
    try testing.expect(held.token != null);
    try testing.expect(!held.ask());
    held.stop();
    try testing.expect(held.settings == null and held.token == null);
    held.stop();
}
