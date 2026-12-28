//! The accent colour the user chose in the Settings app, in the shades
//! Windows' own apps draw it in, for what the frames' controls fill with
//! it or write in it. From the Windows Runtime's
//! Windows.UI.ViewManagement.UISettings, which Microsoft names for a
//! desktop program's accent colour:
//! https://learn.microsoft.com/en-us/windows/apps/desktop/modernize/ui/apply-windows-themes
//! GetSysColor's COLOR_HIGHLIGHT does not follow it: that stayed Windows'
//! blue under an orange accent (measured, build 26300).
//!
//! The first question costs some 2.5 ms, so nothing is asked before
//! something is drawn in the accent (`accent`); the answer is kept until
//! a frame hears that the system's colours changed (`changed`). On the
//! main thread only, which is in an apartment (`App.init`).
//!
//! UISettings' interface is a vtable struct in the order of the Windows
//! SDK's header (Include\<version>\winrt\windows.ui.viewmanagement.h),
//! which mingw does not ship, as input_pane.zig's are.

const std = @import("std");
const builtin = @import("builtin");
const windows = std.os.windows;

const win32 = @import("win32.zig");
const com = @import("../../os/com.zig");

const HRESULT = win32.HRESULT;
const GUID = windows.GUID;
const Slot = com.Slot;
const log = std.log.scoped(.win32);

/// The accent's shades.
pub const Accent = struct {
    /// The accent itself, to tint a ground of any kind.
    base: win32.COLORREF,
    on_light: On,
    on_dark: On,

    /// The shades for a light or a dark ground, which are those WinUI's
    /// light and dark themes take (AccentFillColorDefaultBrush and
    /// AccentTextFillColorPrimaryBrush in its
    /// Common_themeresources_any.xaml): a darker one on a light ground, a
    /// lighter one on a dark one, the text's a step further than what is
    /// filled.
    pub const On = struct { fill: win32.COLORREF, text: win32.COLORREF };

    pub fn on(self: Accent, dark: bool) On {
        return if (dark) self.on_dark else self.on_light;
    }
};

/// The accent as it was last read; null until it is drawn in, and once
/// `forget` says that it may have changed unheard.
var known: ?Accent = null;

/// For tests: the accent, in place of the system's, which a test does not
/// ask for (`read`).
pub var test_accent: if (builtin.is_test) Accent else void = if (builtin.is_test) test_default else {};

/// For tests: an accent of five colours, no two of them the same.
pub const test_default: Accent = .{
    .base = win32.rgb(0x00, 0x78, 0xd4),
    .on_light = .{ .fill = win32.rgb(0x00, 0x67, 0xc0), .text = win32.rgb(0x00, 0x3e, 0x92) },
    .on_dark = .{ .fill = win32.rgb(0x4c, 0xc2, 0xff), .text = win32.rgb(0x99, 0xeb, 0xff) },
};

pub fn accent() Accent {
    return known orelse {
        const now = read();
        known = now;
        return now;
    };
}

/// The system's colours may have changed: whether the accent is another
/// than the one last read, which it is from here on. False for one never
/// read, as nothing shows it. Windows tells every frame of one change
/// several times; only the first finds another accent.
pub fn changed() bool {
    const before = known orelse return false;
    const now = read();
    known = now;
    return !std.meta.eql(before, now);
}

/// No frame was there to hear of a change: the next that draws in the
/// accent reads it again.
pub fn forget() void {
    known = null;
}

/// The system's accent; where Windows does not say, its highlight colour,
/// lightened and darkened for text. A failed call is logged.
fn read() Accent {
    if (builtin.is_test) return test_accent;
    return ask() catch instead(win32.GetSysColor(win32.COLOR_HIGHLIGHT));
}

fn instead(highlight: win32.COLORREF) Accent {
    return .{
        .base = highlight,
        .on_light = .{ .fill = highlight, .text = win32.lerp(highlight, win32.rgb(0, 0, 0), 150) },
        .on_dark = .{ .fill = highlight, .text = win32.lerp(highlight, win32.rgb(0xff, 0xff, 0xff), 450) },
    };
}

/// Windows.UI.ViewManagement.UIColorType, as far as it is asked for.
const ColorType = enum(i32) { accent_dark_2 = 3, accent_dark_1 = 4, accent = 5, accent_light_2 = 7, accent_light_3 = 8 };

/// Windows.UI.Color.
const Color = extern struct { a: u8, r: u8, g: u8, b: u8 };

const IUISettings3 = extern struct {
    vtable: *const VTable,

    pub const IID: GUID = GUID.parse("{03021be4-5254-4781-8194-5168f7d06d7b}");

    /// IUnknown, IInspectable and IUISettings3, flattened.
    const VTable = extern struct {
        base: com.IUnknown.VTable,
        GetIids: Slot,
        GetRuntimeClassName: Slot,
        GetTrustLevel: Slot,
        GetColorValue: *const fn (*IUISettings3, ColorType, *Color) callconv(.winapi) HRESULT,
        add_ColorValuesChanged: Slot,
        remove_ColorValuesChanged: Slot,
    };

    fn color(self: *IUISettings3, which: ColorType) error{UISettingsFailed}!win32.COLORREF {
        var c: Color = undefined;
        try win32.checkHr(self.vtable.GetColorValue(self, which, &c), error.UISettingsFailed, "accent: GetColorValue");
        return win32.rgb(c.r, c.g, c.b);
    }
};

fn ask() error{UISettingsFailed}!Accent {
    const class = std.unicode.utf8ToUtf16LeStringLiteral("Windows.UI.ViewManagement.UISettings");
    var name: win32.HSTRING = null;
    try win32.checkHr(win32.WindowsCreateString(class.ptr, @intCast(class.len), &name), error.UISettingsFailed, "accent: WindowsCreateString");
    defer _ = win32.WindowsDeleteString(name);

    var out: ?*anyopaque = null;
    try win32.checkHr(win32.RoActivateInstance(name, &out), error.UISettingsFailed, "accent: RoActivateInstance");
    const object: *com.IUnknown = @ptrCast(@alignCast(out orelse return error.UISettingsFailed));
    defer com.release(object);

    const settings = com.queryInterface(object, IUISettings3) catch {
        log.warn("accent: QueryInterface(IUISettings3) failed", .{});
        return error.UISettingsFailed;
    };
    defer com.release(settings);

    return .{
        .base = try settings.color(.accent),
        .on_light = .{ .fill = try settings.color(.accent_dark_1), .text = try settings.color(.accent_dark_2) },
        .on_dark = .{ .fill = try settings.color(.accent_light_2), .text = try settings.color(.accent_light_3) },
    };
}

test "win32: the accent's interface has the header's slots" {
    // __x_ABI_CWindows_CUI_CViewManagement_CIUISettings3Vtbl in
    // windows.ui.viewmanagement.h: IUnknown's 3, IInspectable's 3 and its
    // own 3.
    const testing = std.testing;
    const p = @sizeOf(usize);
    try testing.expectEqual(9 * p, @sizeOf(IUISettings3.VTable));
    try testing.expectEqual(2 * p, @offsetOf(IUISettings3.VTable, "base") + @offsetOf(com.IUnknown.VTable, "Release"));
    try testing.expectEqual(6 * p, @offsetOf(IUISettings3.VTable, "GetColorValue"));
    try testing.expectEqual(4, @sizeOf(Color));
    try testing.expectEqual(GUID{
        .Data1 = 0x03021be4,
        .Data2 = 0x5254,
        .Data3 = 0x4781,
        .Data4 = .{ 0x81, 0x94, 0x51, 0x68, 0xf7, 0xd0, 0x6d, 0x7b },
    }, IUISettings3.IID);
}

test "win32: Windows gives the accent's shades" {
    // The request itself (`ask`), which no other test makes. Against where
    // the Settings app writes them, from the lightest to the darkest, four
    // bytes each, red first; under a contrast theme every shade is the
    // theme's highlight instead.
    const testing = std.testing;
    const hr = win32.CoInitializeEx(null, win32.COINIT_APARTMENTTHREADED);
    defer if (hr >= 0) win32.CoUninitialize();
    const got = try ask();
    var bytes: [32]u8 = undefined;
    var size: win32.DWORD = bytes.len;
    const rc = win32.RegGetValueW(
        win32.HKEY_CURRENT_USER,
        std.unicode.utf8ToUtf16LeStringLiteral("Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Accent"),
        std.unicode.utf8ToUtf16LeStringLiteral("AccentPalette"),
        win32.RRF_RT_REG_BINARY,
        null,
        &bytes,
        &size,
    );
    if (rc != 0 or size != bytes.len) return error.SkipZigTest;
    const at = struct {
        fn f(b: *const [32]u8, i: usize) win32.COLORREF {
            return win32.rgb(b[i * 4], b[i * 4 + 1], b[i * 4 + 2]);
        }
    }.f;
    try testing.expectEqual(Accent{
        .base = at(&bytes, 3),
        .on_light = .{ .fill = at(&bytes, 4), .text = at(&bytes, 5) },
        .on_dark = .{ .fill = at(&bytes, 1), .text = at(&bytes, 0) },
    }, got);
}

test "win32: the accent is read once, and again as the system's colours change" {
    const testing = std.testing;
    forget();
    defer forget();
    defer test_accent = test_default;
    // Nothing is drawn in it yet: a change is not one, and asks nothing.
    test_accent = instead(win32.rgb(1, 2, 3));
    try testing.expect(!changed());
    test_accent = test_default;
    try testing.expectEqual(test_default, accent());
    try testing.expect(!changed());

    // Another: kept as it was until a frame hears of it, then new once.
    test_accent = instead(win32.rgb(0xe0, 0x60, 0x00));
    try testing.expectEqual(test_default, accent());
    try testing.expect(changed());
    try testing.expectEqual(win32.rgb(0xe0, 0x60, 0x00), accent().on(true).fill);
    try testing.expect(!changed());

    // One that only a shade tells apart.
    test_accent.on_dark.text = win32.rgb(1, 2, 3);
    try testing.expect(changed());

    // With no frame to hear of it.
    test_accent = test_default;
    forget();
    try testing.expectEqual(test_default, accent());
}

test "win32: without the system's accent, its highlight colour is taken" {
    const testing = std.testing;
    const a = instead(win32.rgb(0x40, 0x80, 0xc0));
    try testing.expectEqual(win32.rgb(0x40, 0x80, 0xc0), a.base);
    try testing.expectEqual(a.base, a.on(true).fill);
    try testing.expectEqual(a.base, a.on(false).fill);
    // The text is lighter on a dark ground, darker on a light one.
    try testing.expect(win32.lerp(a.base, win32.rgb(0xff, 0xff, 0xff), 450) == a.on(true).text);
    try testing.expect(win32.lerp(a.base, 0, 150) == a.on(false).text);
    try testing.expect(a.on(true).text != a.on(false).text);
}
