//! The colours the user gave Windows, for what the frames' controls draw:
//! the accent, and those of a contrast theme.
//!
//! The accent (`accent`) is the one chosen in the Settings app, in the
//! shades Windows' own apps draw it in. From the Windows Runtime's
//! Windows.UI.ViewManagement.UISettings, which Microsoft names for a
//! desktop program's accent colour:
//! https://learn.microsoft.com/en-us/windows/apps/desktop/modernize/ui/apply-windows-themes
//! GetSysColor's COLOR_HIGHLIGHT does not follow it: that stayed Windows'
//! blue under an orange accent (measured, build 26300).
//!
//! The first question costs some 2.5 ms, so nothing is asked before
//! something is drawn in the accent; the answer is kept until a frame
//! hears that the system's colours changed (`changed`). On the main
//! thread only, which is in an apartment (`App.init`).
//!
//! Under a contrast theme (Settings, Accessibility), a control is drawn
//! in the theme's few colours alone (`contrast`), whatever the
//! configuration says. Each of them can be any colour at all, and only
//! those Windows pairs are sure to be told apart: so a text's colour goes
//! by what it is on (`on`), and what a slight tint shows otherwise, a line
//! or the theme's highlight shows.
//! https://learn.microsoft.com/en-us/windows/apps/design/accessibility/high-contrast-themes
//!
//! UISettings' interface is a vtable struct in the order of the Windows
//! SDK's header (Include\<version>\winrt\windows.ui.viewmanagement.h),
//! which mingw does not ship, as input_pane.zig's are.

const std = @import("std");
const builtin = @import("builtin");
const windows = std.os.windows;

const win32 = @import("win32.zig");
const com = @import("../../os/com.zig");
const terminal = @import("../../terminal/main.zig");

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
    /// AccentTextFillColorPrimaryBrush): a darker one on a light ground, a
    /// lighter one on a dark one, the text's a step further than what is
    /// filled.
    /// https://github.com/microsoft/microsoft-ui-xaml/blob/76e3bc4a30d40f2751eb0d5280a5694b170269b9/controls/dev/CommonStyles/Common_themeresources_any.xaml
    pub const On = struct { fill: win32.COLORREF, text: win32.COLORREF };

    /// The shades for a dark ground, or for a light one.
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

/// The accent; under a contrast theme its highlight, in every shade.
pub fn accent() Accent {
    if (contrast()) |c| return .{
        .base = c.highlight,
        .on_light = .{ .fill = c.highlight, .text = c.highlight },
        .on_dark = .{ .fill = c.highlight, .text = c.highlight },
    };
    return known orelse {
        const now = read();
        known = now;
        return now;
    };
}

/// A contrast theme's colours that the controls are drawn in, in the pairs
/// Windows gives them in: a ground, and what is written on it.
pub const Contrast = struct {
    /// COLOR_WINDOW and COLOR_WINDOWTEXT: a page, a field, a list.
    window: win32.COLORREF,
    text: win32.COLORREF,
    /// COLOR_BTNFACE and COLOR_BTNTEXT: a bar, a button.
    face: win32.COLORREF,
    face_text: win32.COLORREF,
    /// COLOR_HIGHLIGHT and COLOR_HIGHLIGHTTEXT: what is selected, or under
    /// the pointer.
    highlight: win32.COLORREF,
    highlight_text: win32.COLORREF,

    /// What is written on `ground` for `color`, if `ground` is one of
    /// these; on the text's colour, the window's. `color` itself where the
    /// two are a pair: a theme can give two grounds one colour, and each
    /// its own text.
    fn on(self: Contrast, ground: win32.COLORREF, color: win32.COLORREF) ?win32.COLORREF {
        const pairs = [_][2]win32.COLORREF{
            .{ self.highlight, self.highlight_text },
            .{ self.window, self.text },
            .{ self.face, self.face_text },
            .{ self.text, self.window },
        };
        for (pairs) |p| if (ground == p[0] and color == p[1]) return color;
        for (pairs) |p| if (ground == p[0]) return p[1];
        return null;
    }
};

/// The contrast theme that was last found on, if one was; null until it is
/// asked for, and once `forget` says that it may have changed unheard.
var known_contrast: ?struct { on: ?Contrast } = null;

/// For tests: the contrast theme that is on, in place of the system's.
pub var test_contrast: if (builtin.is_test) ?Contrast else void = if (builtin.is_test) null else {};

/// For tests: a dark and a light theme, of colours no real one has: any
/// of the other four drawn on a ground, however thin, has a pixel that is
/// not between the ground's colour and that of what goes on it.
pub const test_contrasts = [_]Contrast{ .{
    .window = win32.rgb(0x40, 0x20, 0x00),
    .text = win32.rgb(0x40, 0xff, 0x40),
    .face = win32.rgb(0xff, 0x20, 0xff),
    .face_text = win32.rgb(0xff, 0xa0, 0x00),
    .highlight = win32.rgb(0x60, 0x20, 0xff),
    .highlight_text = win32.rgb(0x20, 0xff, 0xff),
}, .{
    .window = win32.rgb(0x60, 0xe0, 0xc0),
    .text = win32.rgb(0x80, 0x40, 0xc0),
    .face = win32.rgb(0xa0, 0xa0, 0xff),
    .face_text = win32.rgb(0x00, 0x00, 0xff),
    .highlight = win32.rgb(0x00, 0x00, 0x80),
    .highlight_text = win32.rgb(0x00, 0xe0, 0x60),
} };

/// Whether `c` is light, by the measure macOS and GTK take of a terminal
/// background's luminance (`RGB.perceivedLuminance`).
pub fn isLight(c: win32.COLORREF) bool {
    const bg: terminal.color.RGB = .{
        .r = @truncate(c),
        .g = @truncate(c >> 8),
        .b = @truncate(c >> 16),
    };
    return bg.perceivedLuminance() > 0.5;
}

/// The contrast theme's colours while one is on; else null.
pub fn contrast() ?Contrast {
    if (known_contrast) |k| return k.on;
    const now = readContrast();
    known_contrast = .{ .on = now };
    return now;
}

/// What is written or drawn on `ground` in `color`: under a contrast
/// theme, in the colour that goes with `ground` instead, if it is one of
/// the theme's.
pub fn on(ground: win32.COLORREF, color: win32.COLORREF) win32.COLORREF {
    const c = contrast() orelse return color;
    return c.on(ground, color) orelse color;
}

/// Which of the colours are other than they were (`changed`).
pub const Changed = struct { accent: bool = false, contrast: bool = false };

/// The system's colours may have changed: whether what was last read is
/// other than it was, and it is as it is now from here on. False for what
/// was never read, as nothing shows it. Windows tells every frame of one
/// change several times; only the first finds another.
pub fn changed() Changed {
    var was: Changed = .{};
    if (known_contrast) |before| {
        const now = readContrast();
        known_contrast = .{ .on = now };
        was.contrast = !std.meta.eql(before.on, now);
    }
    if (known) |before| {
        const now = read();
        known = now;
        was.accent = !std.meta.eql(before, now);
    }
    return was;
}

/// No frame was there to hear of a change: the next that draws in the
/// colours reads them again.
pub fn forget() void {
    known = null;
    known_contrast = null;
}

/// The contrast theme that is on. Its colours are GetSysColor's; off, that
/// answers with the default theme's, which the controls do not draw in.
fn readContrast() ?Contrast {
    if (builtin.is_test) return test_contrast;
    return askContrast();
}

fn askContrast() ?Contrast {
    var now: win32.HIGHCONTRASTW = .{};
    if (!win32.SystemParametersInfoW(win32.SPI_GETHIGHCONTRAST, now.cbSize, &now, 0).toBool()) {
        log.warn("cannot ask for the contrast theme err={}", .{win32.GetLastError()});
        return null;
    }
    if (now.dwFlags & win32.HCF_HIGHCONTRASTON == 0) return null;
    return .{
        .window = win32.GetSysColor(win32.COLOR_WINDOW),
        .text = win32.GetSysColor(win32.COLOR_WINDOWTEXT),
        .face = win32.GetSysColor(win32.COLOR_BTNFACE),
        .face_text = win32.GetSysColor(win32.COLOR_BTNTEXT),
        .highlight = win32.GetSysColor(win32.COLOR_HIGHLIGHT),
        .highlight_text = win32.GetSysColor(win32.COLOR_HIGHLIGHTTEXT),
    };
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

    const VTable = extern struct {
        base: com.IInspectable.VTable,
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

    out = null;
    try win32.checkHr(object.vtable.QueryInterface(object, &IUISettings3.IID, &out), error.UISettingsFailed, "accent: QueryInterface");
    const settings: *IUISettings3 = @ptrCast(@alignCast(out orelse return error.UISettingsFailed));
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
    try testing.expectEqual(0, @offsetOf(IUISettings3.VTable, "base"));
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
    // theme's highlight instead, and those stay as they were.
    const testing = std.testing;
    const hr = win32.CoInitializeEx(null, win32.COINIT_APARTMENTTHREADED);
    defer if (hr >= 0) win32.CoUninitialize();
    const got = try ask();
    if (askContrast()) |c| {
        const all: Accent.On = .{ .fill = c.highlight, .text = c.highlight };
        return testing.expectEqual(Accent{ .base = c.highlight, .on_light = all, .on_dark = all }, got);
    }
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
    try testing.expectEqual(Changed{}, changed());
    test_accent = test_default;
    try testing.expectEqual(test_default, accent());
    try testing.expectEqual(Changed{}, changed());

    // Another: kept as it was until a frame hears of it, then new once.
    test_accent = instead(win32.rgb(0xe0, 0x60, 0x00));
    try testing.expectEqual(test_default, accent());
    try testing.expectEqual(Changed{ .accent = true }, changed());
    try testing.expectEqual(win32.rgb(0xe0, 0x60, 0x00), accent().on(true).fill);
    try testing.expectEqual(Changed{}, changed());

    // One that only a shade tells apart.
    test_accent.on_dark.text = win32.rgb(1, 2, 3);
    try testing.expectEqual(Changed{ .accent = true }, changed());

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

test "win32: the contrast theme is asked for" {
    // The request itself (`askContrast`), which no other test makes: a
    // struct of another size is refused. The theme that is on, or that
    // none is, is the system's.
    var now: win32.HIGHCONTRASTW = .{};
    try std.testing.expect(win32.SystemParametersInfoW(win32.SPI_GETHIGHCONTRAST, now.cbSize, &now, 0).toBool());
    const on_now = now.dwFlags & win32.HCF_HIGHCONTRASTON != 0;
    const got = askContrast();
    try std.testing.expectEqual(on_now, got != null);
    if (got) |c| try std.testing.expectEqual(win32.GetSysColor(win32.COLOR_HIGHLIGHTTEXT), c.highlight_text);
}

test "win32: a colour is light or dark as macOS and GTK say" {
    const testing = std.testing;
    // Ghostty's default background is dark, a pale one
    // light, and mid-gray on either side of a half.
    try testing.expect(!isLight(win32.rgb(0x28, 0x2c, 0x34)));
    try testing.expect(isLight(win32.rgb(0xfd, 0xf6, 0xe3)));
    try testing.expect(isLight(win32.rgb(0x80, 0x80, 0x80)));
    try testing.expect(!isLight(win32.rgb(0x7f, 0x7f, 0x7f)));
    // Green weighs most, blue least.
    try testing.expect(isLight(win32.rgb(0, 0xdb, 0)));
    try testing.expect(!isLight(win32.rgb(0, 0, 0xff)));
    // An orange is light, and the blue with its red and blue swapped is not.
    try testing.expect(isLight(win32.rgb(0xff, 0x60, 0)));
    try testing.expect(!isLight(win32.rgb(0, 0x60, 0xff)));
}

test "win32: no colour of the tests' contrast themes passes for another" {
    for (test_contrasts) |c| {
        const all = [_]win32.COLORREF{ c.window, c.text, c.face, c.face_text, c.highlight, c.highlight_text };
        for (all, 0..) |one, i| for (all[i + 1 ..]) |other| try std.testing.expect(one != other);
    }
    // A pixel of a colour that does not belong on `ground` is off it, in
    // some channel, away from the colour that does.
    for (test_contrasts) |c| for ([_]win32.COLORREF{ c.window, c.text, c.face, c.highlight }) |ground| {
        const right = c.on(ground, ground).?;
        for ([_]win32.COLORREF{ c.window, c.text, c.face, c.face_text, c.highlight, c.highlight_text }) |wrong| {
            if (wrong == ground or wrong == right) continue;
            var seen = false;
            for ([_]u5{ 0, 8, 16 }) |shift| {
                const from: i32 = @intCast((ground >> shift) & 0xff);
                const to = @as(i32, @intCast((right >> shift) & 0xff)) - from;
                const off = @as(i32, @intCast((wrong >> shift) & 0xff)) - from;
                if (@abs(off) >= 0x20 and off * to <= 0) seen = true;
            }
            try std.testing.expect(seen);
        }
    };
}

test "win32: what is on a contrast theme's colour is in the one that goes with it" {
    const testing = std.testing;
    forget();
    defer forget();
    defer test_contrast = null;
    const other = win32.rgb(1, 2, 3);
    try testing.expectEqual(other, on(test_contrasts[0].window, other));

    for (test_contrasts) |c| {
        test_contrast = c;
        forget();
        try testing.expectEqual(c, contrast().?);
        try testing.expectEqual(c.text, on(c.window, other));
        try testing.expectEqual(c.face_text, on(c.face, other));
        try testing.expectEqual(c.highlight_text, on(c.highlight, other));
        try testing.expectEqual(c.window, on(c.text, other));
        // A colour that is none of the theme's, as a terminal's.
        try testing.expectEqual(other, on(win32.rgb(9, 9, 9), other));
        // The accent is the theme's highlight, whatever the user's is.
        for ([_]bool{ false, true }) |dark| {
            try testing.expectEqual(Accent.On{ .fill = c.highlight, .text = c.highlight }, accent().on(dark));
        }
    }

    // A theme whose bar is its highlight's colour: what is written on it
    // is still one that goes with a ground of that colour.
    var same = test_contrasts[0];
    same.face = same.highlight;
    test_contrast = same;
    forget();
    try testing.expectEqual(same.highlight_text, on(same.face, other));

    // One whose bar is its window's colour, as Windows' own dark one:
    // each keeps its own text.
    var flat = test_contrasts[0];
    flat.face = flat.window;
    test_contrast = flat;
    forget();
    try testing.expectEqual(flat.face_text, on(flat.face, flat.face_text));
    try testing.expectEqual(flat.text, on(flat.window, flat.text));
    try testing.expectEqual(flat.text, on(flat.window, other));
}

test "win32: a contrast theme is read once, and again as the system's colours change" {
    const testing = std.testing;
    forget();
    defer forget();
    defer test_contrast = null;
    // Never asked for: nothing shows it.
    test_contrast = test_contrasts[0];
    try testing.expectEqual(Changed{}, changed());
    test_contrast = null;
    try testing.expectEqual(null, contrast());
    test_contrast = test_contrasts[0];
    try testing.expectEqual(null, contrast());
    try testing.expectEqual(Changed{ .contrast = true }, changed());
    try testing.expectEqual(test_contrasts[0], contrast().?);
    try testing.expectEqual(Changed{}, changed());
    // One colour of the theme that is on.
    test_contrast.?.face_text = win32.rgb(1, 2, 3);
    try testing.expectEqual(Changed{ .contrast = true }, changed());
    try testing.expectEqual(win32.rgb(1, 2, 3), contrast().?.face_text);
    test_contrast = null;
    try testing.expectEqual(Changed{ .contrast = true }, changed());
    try testing.expectEqual(null, contrast());
}
