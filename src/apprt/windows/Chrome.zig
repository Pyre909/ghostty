//! What the window's own controls draw with, instead of GDI: Direct2D and
//! DirectWrite on a swap chain that DWM composes, a layer, over what the
//! control's window itself paints. The tab bar is repainted in 1.2 ms with
//! one tab and 1.3 with ten, where GDI took 1.3 and 2.7; shapes have smooth
//! edges, and over Mica a pixel has the alpha it was drawn with.
//!
//! One device serves every control of the process (`Device`), and only them:
//! a terminal's renderer has its own, on its own thread. It takes about 20
//! ms to make, so a thread makes it, the first time a control paints
//! (`want`); until it is there the controls paint with GDI, as they do for
//! good where it cannot be made. Nothing waits for it.
//!
//! A control has a layer of its own (`Layer`), made at its first paint with
//! the device. Measured (build 26300), and why it is as it is:
//!
//! - It lies under the control's child windows. Over them it hid a text
//!   field in the control, in an opaque frame.
//! - Such a field is to be layered with alpha 255 (`Transparency.layer`).
//!   One that is not shows added to what is behind the frame over Mica.
//! - In a transparent frame, whose controls are layered, what the layer
//!   leaves clear shows black: such a control is painted opaque, but for
//!   where its window is taken away under the layer (`Transparency.setKey`).
//!   So are round corners over a terminal made, in any frame. The window
//!   is not to be taken away under the rest: a click there would be the
//!   terminal's, though the layer is over it.
//! - A swap chain rather than a DirectComposition surface: as fast to
//!   paint, and after a device was lost it showed one picture without the
//!   control where the surface showed ten.
//!
//! The device can be lost at any time, to a driver's update or its reset. A
//! control that paints finds out as it does; the others, which may not
//! paint for hours, would show nothing until then, so an event tells the
//! app (`Watch`). It takes every layer away, which leaves GDI's painting,
//! and has another device made (`App.chromeLost`).
const Chrome = @This();

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

const App = @import("App.zig");
const D3D11 = @import("../../renderer/D3D11.zig");
const api = @import("../../renderer/d3d11/api.zig");
const com = @import("../../os/com.zig");
const d2d1 = @import("d2d1.zig");
const dwrite = @import("../../font/directwrite/api.zig");
const global = @import("../../global.zig");
const internal_os = @import("../../os/main.zig");
const win32 = @import("win32.zig");

const L = std.unicode.utf8ToUtf16LeStringLiteral;
const RECT = win32.RECT;

const log = std.log.scoped(.win32);

/// The device, once `take` has it from its maker.
device: ?Device = null,
/// The thread that is making the device.
maker: ?*Maker = null,
/// Whether a device could not be made. Not asked for again: what stops one
/// (no d2d1.dll, no memory) would stop the next, and each paint would try.
refused: bool = false,

/// For tests: whether `want` makes a device. The tests of the app's own
/// windows paint with GDI, as they did before.
pub var test_makes: if (builtin.is_test) bool else void = if (builtin.is_test) false else {};

/// For tests: whether every device answers that it is lost.
pub var test_lost: if (builtin.is_test) bool else void = if (builtin.is_test) false else {};

/// For tests: how many devices there are.
pub var test_devices: if (builtin.is_test) std.atomic.Value(u32) else void = if (builtin.is_test) .init(0) else {};

/// For tests: what `Device.checkLost` takes the next answer it is given of
/// `what` for, once.
pub var test_fail: if (builtin.is_test) ?struct { what: []const u8, hr: win32.HRESULT } else void =
    if (builtin.is_test) null else {};

/// For tests: called with each picture once it is drawn, before it is
/// shown.
pub var test_drawn: if (builtin.is_test) ?*const fn (Painter) void else void =
    if (builtin.is_test) null else {};

/// Have the device made, unless it is there, being made or refused. The
/// app's window `hwnd` is told with WM_GHOSTTY_CHROME when it is there, and
/// again if it is lost.
pub fn want(self: *Chrome, alloc: Allocator, hwnd: win32.HWND) void {
    if (builtin.is_test and !test_makes) return;
    if (self.device != null or self.maker != null or self.refused) return;
    self.maker = Maker.start(alloc, hwnd) catch |err| {
        log.warn("cannot start the thread for the controls' device, so GDI draws them err={}", .{err});
        self.refused = true;
        return;
    };
}

/// The device, if it is there. Waits for nothing but a thread that has
/// nothing left to do. `alloc` is `want`'s.
pub fn take(self: *Chrome, alloc: Allocator) ?*Device {
    if (self.device) |*device| return device;
    const maker = self.maker orelse return null;
    if (!maker.done.load(.acquire)) return null;
    self.device = maker.finish(alloc);
    self.maker = null;
    if (self.device) |*device| return device;
    self.refused = true;
    return null;
}

/// `Layer.release` for a window that stays, or may come back.
pub fn releaseLayer(self: *Chrome, alloc: Allocator, layer: *Layer) void {
    layer.release(alloc, if (self.device) |*device| device else null);
}

/// Release the device, waiting for the thread that is making one. The
/// caller has released the layers made with it: `App.chromeLost` those of
/// the app's windows, `Window.park` and `TabBar.Bar.release` those of the
/// windows that leave them. `alloc` is `want`'s.
pub fn release(self: *Chrome, alloc: Allocator) void {
    if (self.maker) |maker| self.device = maker.finish(alloc);
    self.maker = null;
    if (self.device) |*device| device.deinit();
    self.device = null;
}

/// The thread that makes the device, and what it made.
const Maker = struct {
    hwnd: win32.HWND,
    thread: std.Thread,
    made: ?Device = null,
    /// Set last by the thread, after `made`.
    done: std.atomic.Value(bool) = .init(false),

    fn start(alloc: Allocator, hwnd: win32.HWND) !*Maker {
        const self = try alloc.create(Maker);
        errdefer alloc.destroy(self);
        self.* = .{ .hwnd = hwnd, .thread = undefined };
        self.thread = try std.Thread.spawn(internal_os.thread_config, run, .{self});
        self.thread.setName(global.io(), "chrome") catch {};
        return self;
    }

    fn run(self: *Maker) void {
        self.made = Device.init(self.hwnd) catch |err| made: {
            log.warn("no device for the controls, so GDI draws them err={}", .{err});
            break :made null;
        };
        const hwnd = self.hwnd;
        self.done.store(true, .release);
        // Not `self` after that: `finish` may have freed it. If the post
        // fails the next paint finds the device all the same.
        _ = win32.PostMessageW(hwnd, App.WM_GHOSTTY_CHROME, 0, 0);
    }

    /// What was made, once the thread has ended; `self` is freed.
    fn finish(self: *Maker, alloc: Allocator) ?Device {
        self.thread.join();
        defer alloc.destroy(self);
        return self.made;
    }
};

pub const Error = error{
    /// The device is gone, and with it everything made on it.
    ChromeLost,
    ChromeFailed,
};

/// The device every control is drawn with, and what is made with it once.
pub const Device = struct {
    d3d: *api.ID3D11Device,
    context: *api.ID3D11DeviceContext,
    factory: *api.IDXGIFactory2,
    d2d: *d2d1.ID2D1DeviceContext,
    /// Given each shape's colour before it is drawn.
    brush: *d2d1.ID2D1SolidColorBrush,
    /// Of every line: its ends are round, so two that share one join there.
    stroke: *d2d1.ID2D1StrokeStyle,
    text: *dwrite.IDWriteFactory,
    interop: *dwrite.IDWriteGdiInterop,
    /// Made with no rendering device, so that it takes any layer's chain.
    compositor: *api.IDCompositionDevice,
    watch: ?Watch,
    /// Whether a picture drawn with it was shown (`App.chromeLost`).
    shown: bool = false,

    fn init(hwnd: win32.HWND) !Device {
        // Direct2D needs a device made for BGRA.
        const made = try D3D11.createDevice(api.D3D11_CREATE_DEVICE_BGRA_SUPPORT);
        errdefer com.release(made.device);
        errdefer com.release(made.context);
        const dxgi = try com.queryInterface(made.device, api.IDXGIDevice);
        defer com.release(dxgi);
        const factory = factory: {
            var got: ?*api.IDXGIAdapter = null;
            try check("IDXGIDevice.GetAdapter", dxgi.vtable.GetAdapter(dxgi, &got));
            const adapter = got orelse return error.ChromeFailed;
            defer com.release(adapter);
            break :factory try adapter.getParent(api.IDXGIFactory2);
        };
        errdefer com.release(factory);

        const d2d, const stroke = d2d: {
            const create = try systemProc(d2d1.D2D1CreateFactoryFn, "d2d1.dll", "D2D1CreateFactory");
            // Made on one thread and then used on another, never on two at
            // once, which is all a single-threaded factory asks.
            var made_factory: ?*anyopaque = null;
            try check("D2D1CreateFactory", create(.SINGLE_THREADED, &d2d1.ID2D1Factory1.IID, null, &made_factory));
            const d2d_factory: *d2d1.ID2D1Factory1 = @ptrCast(@alignCast(made_factory orelse return error.ChromeFailed));
            defer com.release(d2d_factory);
            const base = d2d_factory.factory();
            var made_stroke: ?*d2d1.ID2D1StrokeStyle = null;
            try check("ID2D1Factory.CreateStrokeStyle", base.vtable.CreateStrokeStyle(base, &.{
                .startCap = .ROUND,
                .endCap = .ROUND,
                .dashCap = .FLAT,
                .lineJoin = .ROUND,
                .miterLimit = 1,
                .dashStyle = .SOLID,
                .dashOffset = 0,
            }, null, 0, &made_stroke));
            const stroke = made_stroke orelse return error.ChromeFailed;
            errdefer com.release(stroke);
            var made_device: ?*d2d1.ID2D1Device = null;
            try check("ID2D1Factory1.CreateDevice", d2d_factory.vtable.CreateDevice(d2d_factory, dxgi, &made_device));
            const device = made_device orelse return error.ChromeFailed;
            defer com.release(device);
            var context: ?*d2d1.ID2D1DeviceContext = null;
            try check("ID2D1Device.CreateDeviceContext", device.vtable.CreateDeviceContext(
                device,
                d2d1.D2D1_DEVICE_CONTEXT_OPTIONS_NONE,
                &context,
            ));
            break :d2d .{ context orelse return error.ChromeFailed, stroke };
        };
        errdefer com.release(stroke);
        errdefer com.release(d2d);
        var made_brush: ?*d2d1.ID2D1SolidColorBrush = null;
        try check("ID2D1RenderTarget.CreateSolidColorBrush", d2d.target().vtable.CreateSolidColorBrush(
            d2d.target(),
            &colorOf(0),
            null,
            &made_brush,
        ));
        const brush = made_brush orelse return error.ChromeFailed;
        errdefer com.release(brush);

        const text = text: {
            const create = try systemProc(dwrite.DWriteCreateFactoryFn, "dwrite.dll", "DWriteCreateFactory");
            var made_factory: ?*com.IUnknown = null;
            // The process's one, which its fonts are cached in.
            try check("DWriteCreateFactory", create(.SHARED, &dwrite.IID_IDWriteFactory, &made_factory));
            break :text @as(*dwrite.IDWriteFactory, @ptrCast(@alignCast(made_factory orelse return error.ChromeFailed)));
        };
        errdefer com.release(text);
        const interop = try text.getGdiInterop();
        errdefer com.release(interop);

        const compositor = compositor: {
            const create = try systemProc(api.DCompositionCreateDeviceFn, "dcomp.dll", "DCompositionCreateDevice");
            var device: ?*anyopaque = null;
            try check("DCompositionCreateDevice", create(null, &api.IDCompositionDevice.IID, &device));
            break :compositor @as(*api.IDCompositionDevice, @ptrCast(@alignCast(device orelse return error.ChromeFailed)));
        };
        errdefer com.release(compositor);

        if (builtin.is_test) _ = test_devices.fetchAdd(1, .monotonic);
        return .{
            .d3d = made.device,
            .context = made.context,
            .factory = factory,
            .d2d = d2d,
            .brush = brush,
            .stroke = stroke,
            .text = text,
            .interop = interop,
            .compositor = compositor,
            .watch = Watch.init(made.device, hwnd),
        };
    }

    fn deinit(self: *Device) void {
        if (self.watch) |*watch| watch.deinit();
        com.release(self.compositor);
        com.release(self.interop);
        com.release(self.text);
        com.release(self.stroke);
        com.release(self.brush);
        com.release(self.d2d);
        com.release(self.factory);
        com.release(self.context);
        com.release(self.d3d);
        self.* = undefined;
        if (builtin.is_test) _ = test_devices.fetchSub(1, .monotonic);
    }

    /// Whether the device is gone: only another shows anything again.
    pub fn lost(self: *const Device) bool {
        if (builtin.is_test and test_lost) return true;
        return com.failed(self.d3d.vtable.GetDeviceRemovedReason(self.d3d));
    }

    /// `check`, telling a lost device apart.
    fn checkLost(self: *const Device, what: []const u8, answer: win32.HRESULT) Error!void {
        var hr = answer;
        if (builtin.is_test) if (test_fail) |fail| if (std.mem.eql(u8, fail.what, what)) {
            hr = fail.hr;
            test_fail = null;
        };
        if (com.succeeded(hr)) return;
        if (hr == d2d1.D2DERR_RECREATE_TARGET or self.lost()) {
            log.warn("the controls' device was lost in {s} hr=0x{x}", .{ what, @as(u32, @bitCast(hr)) });
            return error.ChromeLost;
        }
        return check(what, hr);
    }
};

/// Tells the app when the device is lost, whatever is painting then.
const Watch = struct {
    device: *api.ID3D11Device4,
    cookie: u32,
    event: win32.HANDLE,
    wait: win32.HANDLE,

    const kernel32 = internal_os.windows.exp.kernel32;

    /// Null, logged, if Windows gives none: a loss is then found by the
    /// next paint only.
    fn init(d3d: *api.ID3D11Device, hwnd: win32.HWND) ?Watch {
        const device = com.queryInterface(d3d, api.ID3D11Device4) catch return none("ID3D11Device4", 0);
        const event = win32.CreateEventW(null, .TRUE, .FALSE, null) orelse {
            com.release(device);
            return none("CreateEventW", @intCast(@backingInt(win32.GetLastError())));
        };
        var registered: ?win32.HANDLE = null;
        const waits = kernel32.RegisterWaitForSingleObject(
            &registered,
            event,
            signaled,
            hwnd,
            internal_os.windows.INFINITE,
            internal_os.windows.WT_EXECUTEONLYONCE,
        ).toBool();
        const wait = (if (waits) registered else null) orelse {
            const err: u32 = @intCast(@backingInt(win32.GetLastError()));
            _ = win32.CloseHandle(event);
            com.release(device);
            return none("RegisterWaitForSingleObject", err);
        };
        var self: Watch = .{ .device = device, .cookie = 0, .event = event, .wait = wait };
        const hr = device.vtable.RegisterDeviceRemovedEvent(device, event, &self.cookie);
        if (com.failed(hr)) {
            self.close();
            return none("RegisterDeviceRemovedEvent", @bitCast(hr));
        }
        return self;
    }

    fn none(what: []const u8, code: u32) ?Watch {
        log.warn("a lost device shows in the controls only when they are painted: no {s} code=0x{x}", .{ what, code });
        return null;
    }

    fn deinit(self: *Watch) void {
        self.device.vtable.UnregisterDeviceRemoved(self.device, self.cookie);
        self.close();
    }

    fn close(self: *Watch) void {
        // Returns once no callback runs, which nothing keeps from ending.
        _ = kernel32.UnregisterWaitEx(self.wait, win32.INVALID_HANDLE_VALUE);
        _ = win32.CloseHandle(self.event);
        com.release(self.device);
        self.* = undefined;
    }

    /// On a thread-pool thread.
    fn signaled(context: ?*anyopaque, _: std.os.windows.BOOLEAN) callconv(.winapi) void {
        const hwnd: win32.HWND = @ptrCast(context.?);
        _ = win32.PostMessageW(hwnd, App.WM_GHOSTTY_CHROME, 0, 0);
    }
};

/// `name` of `dll`, loaded from System32 only and never freed, as the
/// renderer loads dcomp.dll: only a process that shows a control needs it.
fn systemProc(comptime Fn: type, comptime dll: []const u8, comptime name: [:0]const u8) Error!Fn {
    const module = win32.LoadLibraryExW(L(dll), null, win32.LOAD_LIBRARY_SEARCH_SYSTEM32) orelse {
        log.warn("cannot load {s} err={}", .{ dll, win32.GetLastError() });
        return error.ChromeFailed;
    };
    const proc = win32.GetProcAddress(module, name) orelse {
        log.warn("{s} has no {s} err={}", .{ dll, name, win32.GetLastError() });
        return error.ChromeFailed;
    };
    return @ptrCast(@alignCast(proc));
}

fn check(what: []const u8, hr: win32.HRESULT) error{ChromeFailed}!void {
    if (com.succeeded(hr)) return;
    log.warn("{s} failed for the controls hr=0x{x}", .{ what, @as(u32, @bitCast(hr)) });
    return error.ChromeFailed;
}

/// A GDI colour as Direct2D takes it, opaque.
fn colorOf(color: win32.COLORREF) d2d1.D2D1_COLOR_F {
    return .{
        .r = @as(f32, @floatFromInt(color & 0xFF)) / 255,
        .g = @as(f32, @floatFromInt((color >> 8) & 0xFF)) / 255,
        .b = @as(f32, @floatFromInt((color >> 16) & 0xFF)) / 255,
        .a = 1,
    };
}

fn rectOf(r: RECT) d2d1.D2D1_RECT_F {
    return .{
        .left = @floatFromInt(r.left),
        .top = @floatFromInt(r.top),
        .right = @floatFromInt(r.right),
        .bottom = @floatFromInt(r.bottom),
    };
}

/// A GDI font as DirectWrite draws it: the same face at the same size, on a
/// line as high, so that text stands where GDI puts it (DT_SINGLELINE and
/// DT_VCENTER), whatever other font a character of it takes. Text at the
/// left that does not fit ends in an ellipsis.
pub const Format = struct {
    text: *dwrite.IDWriteTextFormat,
    /// The line's height in pixels.
    line: i32,

    pub fn init(device: *const Device, font: win32.HGDIOBJ, across: dwrite.DWRITE_TEXT_ALIGNMENT) !Format {
        var lf: win32.LOGFONTW = undefined;
        if (win32.GetObjectW(font, @sizeOf(win32.LOGFONTW), &lf) == 0) return error.ChromeFailed;
        const tm = metricsOf(font) orelse return error.ChromeFailed;

        // DirectWrite takes no other font for a name it does not have, as
        // GDI does: a bitmap font's is one. GDI then draws the control.
        const face = try device.interop.createFontFromLogfont(&lf);
        defer com.release(face);
        const family = try face.getFontFamily();
        defer com.release(family);
        const names = try family.getFamilyNames();
        defer com.release(names);
        var name: [256]u16 = undefined;
        const len = try names.getStringLength(0);
        if (len >= name.len) return error.ChromeFailed;
        try names.getString(0, name[0 .. len + 1]);

        // The user's, which decides between the fonts of the languages
        // that share characters.
        var locale: [win32.LOCALE_NAME_MAX_LENGTH]u16 = undefined;
        const locale_len = win32.GetUserDefaultLocaleName(&locale, locale.len);
        const text = try device.text.createTextFormat(
            name[0..len :0],
            face.getWeight(),
            face.getStyle(),
            face.getStretch(),
            // The height of the font's em, which a LOGFONT may give as the
            // height of its line instead.
            @floatFromInt(@max(1, tm.tmHeight - tm.tmInternalLeading)),
            if (locale_len > 0) locale[0..@intCast(locale_len - 1) :0] else L("en-us"),
        );
        errdefer com.release(text);
        try text.setTextAlignment(across);
        try text.setWordWrapping(.NO_WRAP);
        try text.setUniformLine(@floatFromInt(tm.tmHeight), @floatFromInt(tm.tmAscent));
        // As GDI is asked to: text that is not at the left is cut off.
        if (across != .LEADING) return .{ .text = text, .line = tm.tmHeight };
        const ellipsis = try device.text.createEllipsisTrimmingSign(text);
        defer com.release(ellipsis);
        try text.setTrimming(.{ .granularity = .CHARACTER, .delimiter = 0, .delimiterCount = 0 }, ellipsis);
        return .{ .text = text, .line = tm.tmHeight };
    }

    pub fn deinit(self: Format) void {
        com.release(self.text);
    }
};

/// `font`'s metrics as GDI draws it on the screen.
fn metricsOf(font: win32.HGDIOBJ) ?win32.TEXTMETRICW {
    const screen = win32.GetDC(null) orelse return null;
    defer _ = win32.ReleaseDC(null, screen);
    const old = win32.SelectObject(screen, font) orelse return null;
    defer _ = win32.SelectObject(screen, old);
    var tm: win32.TEXTMETRICW = undefined;
    return if (win32.GetTextMetricsW(screen, &tm).toBool()) tm else null;
}

/// Make `text` one line, in place: a character that ends one, or any other
/// control character, becomes a space. DirectWrite begins a line at each,
/// where GDI's DT_SINGLELINE does not. Both are given the text so, or a
/// control's text would change as its layer comes and goes.
pub fn oneLine(text: []u16) void {
    for (text) |*c| switch (c.*) {
        0...0x1F, 0x7F...0x9F, 0x2028, 0x2029 => c.* = ' ',
        else => {},
    };
}

/// What a layer has where nothing is drawn.
pub const Ground = union(enum) {
    color: win32.COLORREF,
    /// What is behind the frame, which reaches over the control (Mica.zig).
    clear,
};

/// The text of a layer's last picture, laid out. That takes longer than to
/// draw it, and most of a control's text is in its next picture again.
const Texts = struct {
    list: std.ArrayList(Text) = .empty,

    const Text = struct {
        str: []u16,
        /// A reference, so that no other format has this one's address.
        format: *dwrite.IDWriteTextFormat,
        width: f32,
        height: f32,
        layout: *dwrite.IDWriteTextLayout,
        /// Whether it is in the picture being drawn.
        drawn: bool,

        fn deinit(self: Text, alloc: Allocator) void {
            alloc.free(self.str);
            com.release(self.format);
            com.release(self.layout);
        }
    };

    fn deinit(self: *Texts, alloc: Allocator) void {
        for (self.list.items) |text| text.deinit(alloc);
        self.list.deinit(alloc);
        self.* = .{};
    }

    /// `str` laid out in `format` in a box of `width` by `height`, which
    /// `Texts` owns.
    fn get(
        self: *Texts,
        alloc: Allocator,
        device: *const Device,
        str: []const u16,
        format: *dwrite.IDWriteTextFormat,
        width: f32,
        height: f32,
    ) !*dwrite.IDWriteTextLayout {
        for (self.list.items) |*text| {
            if (text.format != format or text.width != width or text.height != height) continue;
            if (!std.mem.eql(u16, text.str, str)) continue;
            text.drawn = true;
            return text.layout;
        }
        try self.list.ensureUnusedCapacity(alloc, 1);
        const copy = try alloc.dupe(u16, str);
        errdefer alloc.free(copy);
        const layout = try device.text.createTextLayout(str, format, width, height);
        com.addRef(format);
        self.list.appendAssumeCapacity(.{
            .str = copy,
            .format = format,
            .width = width,
            .height = height,
            .layout = layout,
            .drawn = true,
        });
        return layout;
    }

    /// The picture is drawn: what is not in it goes.
    fn sweep(self: *Texts, alloc: Allocator) void {
        var i: usize = 0;
        while (i < self.list.items.len) {
            const text = &self.list.items[i];
            if (text.drawn) {
                text.drawn = false;
                i += 1;
            } else self.list.swapRemove(i).deinit(alloc);
        }
    }
};

/// Pixels for a control to draw, blue, green, red and a byte that is not
/// looked at, the top row first.
pub const Image = struct {
    pixels: []const [4]u8,
    width: u32,
    height: u32,
    /// No other image's, in any control: a layer keeps one by it, and
    /// does not look at the pixels again.
    serial: u64,
};

/// The images in a layer's picture as Direct2D draws them, for the next
/// picture that has them.
const Images = struct {
    list: std.ArrayList(Kept) = .empty,

    const Kept = struct {
        serial: u64,
        /// Null if it could not be made, which is not tried again while
        /// the pictures have it.
        brush: ?*d2d1.ID2D1BitmapBrush,
        /// Whether it is in the picture being drawn.
        drawn: bool,

        fn deinit(self: Kept) void {
            if (self.brush) |brush| com.release(brush);
        }
    };

    fn deinit(self: *Images, alloc: Allocator) void {
        for (self.list.items) |kept| kept.deinit();
        self.list.deinit(alloc);
        self.* = .{};
    }

    /// What paints `image`, which `Images` owns. Null if there is none.
    fn get(self: *Images, alloc: Allocator, device: *const Device, image: Image) ?*d2d1.ID2D1BitmapBrush {
        for (self.list.items) |*kept| if (kept.serial == image.serial) {
            kept.drawn = true;
            return kept.brush;
        };
        self.list.ensureUnusedCapacity(alloc, 1) catch return null;
        const brush = make(device, image) catch null;
        self.list.appendAssumeCapacity(.{ .serial = image.serial, .brush = brush, .drawn = true });
        return brush;
    }

    fn make(device: *const Device, image: Image) error{ChromeFailed}!*d2d1.ID2D1BitmapBrush {
        std.debug.assert(image.pixels.len == @as(usize, image.width) * image.height);
        const target = device.d2d.target();
        const properties: d2d1.D2D1_BITMAP_PROPERTIES = .{
            .pixelFormat = .{ .format = .B8G8R8A8_UNORM, .alphaMode = .IGNORE },
            .dpiX = 96,
            .dpiY = 96,
        };
        var made_bitmap: ?*d2d1.ID2D1Bitmap = null;
        try check("ID2D1RenderTarget.CreateBitmap", target.vtable.CreateBitmap(
            target,
            .{ .width = image.width, .height = image.height },
            image.pixels.ptr,
            image.width * 4,
            &properties,
            &made_bitmap,
        ));
        const bitmap = made_bitmap orelse return error.ChromeFailed;
        // The brush has a reference of its own.
        defer com.release(bitmap);
        // Without properties it blends the pixels nearest each point, which
        // where the image is as large as it is drawn is the one there.
        var brush: ?*d2d1.ID2D1BitmapBrush = null;
        try check("CreateBitmapBrush", target.vtable.CreateBitmapBrush(target, bitmap, null, null, &brush));
        return brush orelse error.ChromeFailed;
    }

    /// The picture is drawn: what is not in it goes.
    fn sweep(self: *Images) void {
        var i: usize = 0;
        while (i < self.list.items.len) {
            const kept = &self.list.items[i];
            if (kept.drawn) {
                kept.drawn = false;
                i += 1;
            } else self.list.swapRemove(i).deinit();
        }
    }
};

/// A control's own layer. It keeps the text of its last picture laid out
/// (`texts`) and its images (`images`), in memory of the `alloc` given to
/// `begin`: every call for one layer takes the same one.
pub const Layer = struct {
    bound: ?Bound = null,
    texts: Texts = .{},
    images: Images = .{},
    /// Whether one could not be made or painted: the control is GDI's from
    /// then on, until `release`.
    refused: bool = false,

    const Bound = struct {
        target: *api.IDCompositionTarget,
        visual: *api.IDCompositionVisual,
        chain: *api.IDXGISwapChain1,
        /// The chain's back buffer, null only while it is resized.
        back: ?*d2d1.ID2D1Bitmap1,
        width: u32,
        height: u32,
        clear: bool,
        /// Whether the visual shows the chain: from its first picture on,
        /// so that it is never empty.
        shown: bool,
    };

    /// Take the layer off its window, which shows what GDI painted.
    pub fn release(self: *Layer, alloc: Allocator, device: ?*const Device) void {
        self.refused = false;
        self.texts.deinit(alloc);
        self.images.deinit(alloc);
        const bound = self.bound orelse return;
        self.bound = null;
        // The target is taken from the window as its last reference goes,
        // and the screen follows at the next commit. Whether that fails is
        // not looked at: there is nothing left to try, and GDI paints the
        // control either way.
        if (bound.back) |back| com.release(back);
        com.release(bound.chain);
        com.release(bound.visual);
        com.release(bound.target);
        if (device) |d| _ = d.compositor.vtable.Commit(d.compositor);
    }

    /// Leave the control to GDI until `release`.
    pub fn refuse(self: *Layer, alloc: Allocator, device: *const Device) void {
        self.release(alloc, device);
        self.refused = true;
    }

    /// Begin a picture of the whole layer, `width` by `height`, on `ground`.
    /// `Painter.end` shows it. After an error the control is painted with
    /// GDI: this time, or for good if the layer is now `refused`.
    pub fn begin(
        self: *Layer,
        alloc: Allocator,
        device: *Device,
        hwnd: win32.HWND,
        width: u32,
        height: u32,
        ground: Ground,
    ) Error!Painter {
        if (self.refused) return error.ChromeFailed;
        return self.start(alloc, device, hwnd, width, height, ground) catch |err| self.failed(alloc, device, err);
    }

    fn start(
        self: *Layer,
        alloc: Allocator,
        device: *Device,
        hwnd: win32.HWND,
        width: u32,
        height: u32,
        ground: Ground,
    ) Error!Painter {
        const clear = ground == .clear;
        // A chain's alpha is set as it is made.
        if (self.bound) |bound| if (bound.clear != clear) self.release(alloc, device);
        if (self.bound == null) self.bound = try bind(device, hwnd, width, height, clear);
        const bound = &self.bound.?;
        if (bound.width != width or bound.height != height) try resize(bound, device, width, height);

        const target = device.d2d.target();
        device.d2d.vtable.SetTarget(device.d2d, bound.back.?.image());
        target.vtable.BeginDraw(target);
        // ClearType mixes a pixel's colours with the one under it, which
        // must be known: over what is behind the frame it is not.
        target.vtable.SetTextAntialiasMode(target, if (clear) .GRAYSCALE else .DEFAULT);
        const painter: Painter = .{ .alloc = alloc, .device = device, .layer = self, .ground = ground };
        target.vtable.Clear(target, &painter.groundColor());
        return painter;
    }

    fn failed(self: *Layer, alloc: Allocator, device: *const Device, err: Error) Error {
        self.release(alloc, device);
        self.refused = switch (err) {
            // A lost device's layers all go, and come back with the next.
            error.ChromeLost => false,
            error.ChromeFailed => true,
        };
        return err;
    }

    fn bind(device: *Device, hwnd: win32.HWND, width: u32, height: u32, clear: bool) Error!Bound {
        const desc: api.DXGI_SWAP_CHAIN_DESC1 = .{
            .Width = width,
            .Height = height,
            .Format = .B8G8R8A8_UNORM,
            .Stereo = 0,
            .SampleDesc = .{ .Count = 1, .Quality = 0 },
            .BufferUsage = api.DXGI_USAGE_RENDER_TARGET_OUTPUT,
            .BufferCount = 2,
            // The only scaling a chain made for composition takes.
            .Scaling = .STRETCH,
            .SwapEffect = .FLIP_SEQUENTIAL,
            .AlphaMode = if (clear) .PREMULTIPLIED else .IGNORE,
            .Flags = 0,
        };
        var made_chain: ?*api.IDXGISwapChain1 = null;
        try device.checkLost("CreateSwapChainForComposition", device.factory.vtable.CreateSwapChainForComposition(
            device.factory,
            com.unknown(device.d3d),
            &desc,
            null,
            &made_chain,
        ));
        const chain = made_chain orelse return error.ChromeFailed;
        errdefer com.release(chain);
        const back = try backOf(device, chain, clear);
        errdefer com.release(back);

        // Under the control's children (topmost false).
        const compositor = device.compositor;
        var made_target: ?*api.IDCompositionTarget = null;
        try check("CreateTargetForHwnd", compositor.vtable.CreateTargetForHwnd(compositor, hwnd, 0, &made_target));
        const target = made_target orelse return error.ChromeFailed;
        errdefer com.release(target);
        var made_visual: ?*api.IDCompositionVisual = null;
        try check("CreateVisual", compositor.vtable.CreateVisual(compositor, &made_visual));
        const visual = made_visual orelse return error.ChromeFailed;
        errdefer com.release(visual);
        try check("SetContent", visual.vtable.SetContent(visual, com.unknown(chain)));
        return .{
            .target = target,
            .visual = visual,
            .chain = chain,
            .back = back,
            .width = width,
            .height = height,
            .clear = clear,
            .shown = false,
        };
    }

    fn resize(bound: *Bound, device: *Device, width: u32, height: u32) Error!void {
        // Every use of the buffers ends before they can be resized, the
        // context's of the last picture's too, as `ResizeBuffers` asks:
        // https://learn.microsoft.com/en-us/windows/win32/api/dxgi/nf-dxgi-idxgiswapchain-resizebuffers
        if (bound.back) |back| com.release(back);
        bound.back = null;
        device.context.vtable.ClearState(device.context);
        device.context.vtable.Flush(device.context);
        try device.checkLost("ResizeBuffers", bound.chain.resizeBuffers(0, width, height, .UNKNOWN, 0));
        bound.width = width;
        bound.height = height;
        bound.back = try backOf(device, bound.chain, bound.clear);
    }

    /// `chain`'s back buffer as Direct2D draws into it, a unit a pixel.
    fn backOf(device: *Device, chain: *api.IDXGISwapChain1, clear: bool) Error!*d2d1.ID2D1Bitmap1 {
        const surface = chain.getBuffer(0, api.IDXGISurface) catch {
            return if (device.lost()) error.ChromeLost else error.ChromeFailed;
        };
        defer com.release(surface);
        const properties: d2d1.D2D1_BITMAP_PROPERTIES1 = .{
            .pixelFormat = .{ .format = .B8G8R8A8_UNORM, .alphaMode = if (clear) .PREMULTIPLIED else .IGNORE },
            .dpiX = 96,
            .dpiY = 96,
            .bitmapOptions = d2d1.D2D1_BITMAP_OPTIONS_TARGET | d2d1.D2D1_BITMAP_OPTIONS_CANNOT_DRAW,
            .colorContext = null,
        };
        var back: ?*d2d1.ID2D1Bitmap1 = null;
        try device.checkLost("CreateBitmapFromDxgiSurface", device.d2d.vtable.CreateBitmapFromDxgiSurface(
            device.d2d,
            surface,
            &properties,
            &back,
        ));
        return back orelse error.ChromeFailed;
    }
};

/// Draws one picture of a layer, from `Layer.begin` to `end`.
pub const Painter = struct {
    alloc: Allocator,
    device: *Device,
    layer: *Layer,
    ground: Ground,

    fn target(self: Painter) *d2d1.ID2D1RenderTarget {
        return self.device.d2d.target();
    }

    fn colored(self: Painter, color: win32.COLORREF) *d2d1.ID2D1Brush {
        self.device.brush.setColor(colorOf(color));
        return self.device.brush.brush();
    }

    fn groundColor(self: Painter) d2d1.D2D1_COLOR_F {
        return switch (self.ground) {
            .color => |color| colorOf(color),
            .clear => .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        };
    }

    /// `r` filled with `color`.
    pub fn fill(self: Painter, r: RECT, color: win32.COLORREF) void {
        const t = self.target();
        t.vtable.FillRectangle(t, &rectOf(r), self.colored(color));
    }

    /// Take what was drawn in `r` away again.
    pub fn erase(self: Painter, r: RECT) void {
        const t = self.target();
        t.vtable.PushAxisAlignedClip(t, &rectOf(r), .ALIASED);
        t.vtable.Clear(t, &self.groundColor());
        t.vtable.PopAxisAlignedClip(t);
    }

    /// `r` with its corners rounded to `radius`.
    pub fn round(self: Painter, r: RECT, radius: i32, color: win32.COLORREF) void {
        const t = self.target();
        const f: f32 = @floatFromInt(radius);
        t.vtable.FillRoundedRectangle(t, &.{ .rect = rectOf(r), .radiusX = f, .radiusY = f }, self.colored(color));
    }

    /// `part` of `whole`, whose corners are rounded to `radius`.
    pub fn roundPart(self: Painter, part: RECT, whole: RECT, radius: i32, color: win32.COLORREF) void {
        const t = self.target();
        t.vtable.PushAxisAlignedClip(t, &rectOf(part), .ALIASED);
        self.round(whole, radius, color);
        t.vtable.PopAxisAlignedClip(t);
    }

    /// `picture` drawn as large as `to`, as much of it as is in `part` of
    /// `whole`, whose corners are rounded to `radius`. Nothing if it cannot
    /// be made, which is logged.
    pub fn image(self: Painter, picture: Image, to: RECT, part: RECT, whole: RECT, radius: i32) void {
        const kept = self.layer.images.get(self.alloc, self.device, picture) orelse return;
        const box = rectOf(to);
        const width: f32 = @floatFromInt(picture.width);
        const height: f32 = @floatFromInt(picture.height);
        const across = (box.right - box.left) / width;
        const down = (box.bottom - box.top) / height;
        const brush = kept.brush();
        brush.vtable.SetTransform(brush, &.{ .m = .{ .{ across, 0 }, .{ 0, down }, .{ box.left, box.top } } });

        const t = self.target();
        const f: f32 = @floatFromInt(radius);
        t.vtable.PushAxisAlignedClip(t, &rectOf(part), .ALIASED);
        t.vtable.PushAxisAlignedClip(t, &box, .ALIASED);
        t.vtable.FillRoundedRectangle(t, &.{ .rect = rectOf(whole), .radiusX = f, .radiusY = f }, brush);
        t.vtable.PopAxisAlignedClip(t);
        t.vtable.PopAxisAlignedClip(t);
    }

    /// The circle that fills `r`, a square.
    pub fn disc(self: Painter, r: RECT, color: win32.COLORREF) void {
        const t = self.target();
        const f = rectOf(r);
        const radius = (f.right - f.left) / 2;
        t.vtable.FillEllipse(t, &.{
            .point = .{ .x = f.left + radius, .y = f.top + radius },
            .radiusX = radius,
            .radiusY = radius,
        }, self.colored(color));
    }

    /// A line `width` wide with round ends, from the pixel at `from` to the
    /// one at `to`: through their middles, or for an even width their upper
    /// left corners, which keeps its edges on whole pixels.
    pub fn line(self: Painter, from: win32.POINT, to: win32.POINT, width: i32, color: win32.COLORREF) void {
        const t = self.target();
        const half: f32 = if (@mod(width, 2) == 0) 0 else 0.5;
        t.vtable.DrawLine(
            t,
            .{ .x = @as(f32, @floatFromInt(from.x)) + half, .y = @as(f32, @floatFromInt(from.y)) + half },
            .{ .x = @as(f32, @floatFromInt(to.x)) + half, .y = @as(f32, @floatFromInt(to.y)) + half },
            self.colored(color),
            @floatFromInt(width),
            self.device.stroke,
        );
    }

    /// `str`, a single line (`oneLine`), half way down `r` and cut off at
    /// its edges. An emoji has its colours.
    pub fn text(self: Painter, str: []const u16, r: RECT, format: Format, color: win32.COLORREF) void {
        const t = self.target();
        var box = rectOf(r);
        // Rounded as DrawTextW rounds it.
        box.top += @floatFromInt(@divTrunc(r.bottom - r.top - format.line, 2));
        const options = d2d1.D2D1_DRAW_TEXT_OPTIONS_CLIP | d2d1.D2D1_DRAW_TEXT_OPTIONS_ENABLE_COLOR_FONT;
        const brush = self.colored(color);
        const texts = &self.layer.texts;
        if (texts.get(self.alloc, self.device, str, format.text, box.right - box.left, box.bottom - box.top)) |layout| {
            t.vtable.DrawTextLayout(t, .{ .x = box.left, .y = box.top }, layout, brush, options);
        } else |_| {
            // Not kept, which it need not be: laid out for this picture.
            t.vtable.DrawText(t, str.ptr, @intCast(str.len), format.text, &box, brush, options, .NATURAL);
        }
    }

    /// Show the picture. After an error it is not shown, and the control is
    /// painted with GDI (`Layer.begin`).
    pub fn end(self: Painter) Error!void {
        self.show() catch |err| return self.layer.failed(self.alloc, self.device, err);
    }

    fn show(self: Painter) Error!void {
        const t = self.target();
        const hr = t.vtable.EndDraw(t, null, null);
        self.device.d2d.vtable.SetTarget(self.device.d2d, null);
        try self.device.checkLost("EndDraw", hr);
        if (builtin.is_test) if (test_drawn) |f| f(self);
        const bound = &self.layer.bound.?;
        try self.device.checkLost("Present", bound.chain.present(0, 0));
        self.device.shown = true;
        self.layer.texts.sweep(self.alloc);
        self.layer.images.sweep();
        if (bound.shown) return;
        try check("SetRoot", bound.target.vtable.SetRoot(bound.target, bound.visual));
        const compositor = self.device.compositor;
        try check("IDCompositionDevice.Commit", compositor.vtable.Commit(compositor));
        bound.shown = true;
    }
};

/// For tests: the pixels of a layer's picture before it is shown, BGRA as
/// a u32 is, alpha highest.
pub const TestPicture = struct {
    var pixels: [1200 * 800]u32 = undefined;
    /// How wide the last picture is.
    pub var width: usize = 0;
    var height: usize = 0;

    /// For `test_drawn`: the picture is read back.
    pub fn drawn(painter: Painter) void {
        read(painter) catch |err| std.debug.panic("no picture read back err={}", .{err});
    }

    fn read(painter: Painter) !void {
        const bound = &painter.layer.bound.?;
        const device = painter.device;
        width = bound.width;
        height = bound.height;
        if (width * height > pixels.len) return error.TooLarge;
        const back = try bound.chain.getBuffer(0, api.ID3D11Texture2D);
        defer com.release(back);
        const desc: api.D3D11_TEXTURE2D_DESC = .{
            .Width = bound.width,
            .Height = bound.height,
            .MipLevels = 1,
            .ArraySize = 1,
            .Format = .B8G8R8A8_UNORM,
            .SampleDesc = .{ .Count = 1, .Quality = 0 },
            .Usage = .STAGING,
            .BindFlags = 0,
            .CPUAccessFlags = api.D3D11_CPU_ACCESS_READ,
            .MiscFlags = 0,
        };
        var made: ?*api.ID3D11Texture2D = null;
        try check("CreateTexture2D", device.d3d.vtable.CreateTexture2D(device.d3d, &desc, null, &made));
        const staging = made.?;
        defer com.release(staging);
        device.context.vtable.CopyResource(device.context, staging.resource(), back.resource());
        var mapped: api.D3D11_MAPPED_SUBRESOURCE = undefined;
        try check("Map", device.context.vtable.Map(device.context, staging.resource(), 0, .READ, 0, &mapped));
        defer device.context.vtable.Unmap(device.context, staging.resource(), 0);
        const data: [*]const u8 = @ptrCast(mapped.pData.?);
        for (0..height) |y| {
            const row: [*]const u32 = @ptrCast(@alignCast(data + y * mapped.RowPitch));
            @memcpy(pixels[y * width ..][0..width], row[0..width]);
        }
    }

    /// The last picture's rows, with nothing between them.
    fn all() []const u32 {
        return pixels[0 .. width * height];
    }

    /// The last picture's pixel at `x`, `y`.
    pub fn at(x: usize, y: usize) u32 {
        return all()[y * width + x];
    }
};

/// For tests: the tab titles' font for `family`, one that ships with
/// Windows; an error where it is not installed, for which a title would take
/// the message font (`TabBar.titleFont`). The caller deletes it.
fn testFont(dpi: u32, family: []const u8) !win32.HGDIOBJ {
    const lf = @import("TabBar.zig").titleLogFont(dpi, family) orelse return error.TestUnexpectedResult;
    return win32.CreateFontIndirectW(&lf) orelse error.TestUnexpectedResult;
}

/// For tests: a hidden window for a layer.
fn testHwnd() !win32.HWND {
    return win32.CreateWindowExW(
        0,
        L("STATIC"),
        null,
        win32.WS_POPUP,
        0,
        0,
        400,
        120,
        null,
        null,
        null,
        null,
    ) orelse error.TestUnexpectedResult;
}

test "win32: what would end a line in a control's text is a space" {
    var text = L("a\tb\r\nc\u{85}d\u{2028}e\u{2029}f\u{7F}g \u{A0}h\u{1F600}").*;
    oneLine(&text);
    try std.testing.expectEqualSlices(u16, L("a b  c d e f g \u{A0}h\u{1F600}"), &text);
}

test "win32: a control's layer shows what it is drawn, on its colour or on nothing" {
    // Read back before it is shown: whole pixels, the ground where nothing
    // is drawn or it was erased, round corners, and again at another size
    // and on another ground.
    const testing = std.testing;
    const hwnd = try testHwnd();
    defer _ = win32.DestroyWindow(hwnd);
    var device = try Device.init(hwnd);
    defer device.deinit();
    test_drawn = &TestPicture.drawn;
    defer test_drawn = null;

    const red = win32.rgb(0xE0, 0x10, 0x20);
    const drawn: u32 = 0xFFE0_1020;
    var layer: Layer = .{};
    defer layer.release(testing.allocator, &device);
    const Case = struct { width: u32, height: u32, ground: Ground, bare: u32 };
    for ([_]Case{
        .{ .width = 200, .height = 40, .ground = .{ .color = win32.rgb(1, 2, 3) }, .bare = 0x0001_0203 },
        .{ .width = 320, .height = 60, .ground = .{ .color = win32.rgb(1, 2, 3) }, .bare = 0x0001_0203 },
        .{ .width = 320, .height = 60, .ground = .clear, .bare = 0 },
        .{ .width = 150, .height = 30, .ground = .clear, .bare = 0 },
        .{ .width = 150, .height = 30, .ground = .{ .color = win32.rgb(9, 8, 7) }, .bare = 0x0009_0807 },
    }) |c| {
        const painter = try layer.begin(testing.allocator, &device, hwnd, c.width, c.height, c.ground);
        painter.fill(.{ .left = 10, .top = 5, .right = 20, .bottom = 15 }, red);
        painter.fill(.{ .left = 30, .top = 5, .right = 60, .bottom = 25 }, red);
        painter.erase(.{ .left = 40, .top = 10, .right = 50, .bottom = 20 });
        painter.round(.{ .left = 70, .top = 5, .right = 100, .bottom = 25 }, 8, red);
        painter.disc(.{ .left = 110, .top = 5, .right = 130, .bottom = 25 }, red);
        try painter.end();
        try testing.expectEqual(c.width, TestPicture.width);
        try testing.expectEqual(c.height, TestPicture.height);
        try testing.expect(layer.bound.?.shown and device.shown);

        // An opaque chain's alpha is not asked about: DWM ignores it.
        const mask: u32 = if (c.ground == .clear) 0xFFFF_FFFF else 0x00FF_FFFF;
        const Pixel = struct { x: usize, y: usize, red: bool };
        for ([_]Pixel{
            // The rectangle's outermost pixels, and those around them.
            .{ .x = 10, .y = 5, .red = true },
            .{ .x = 19, .y = 14, .red = true },
            .{ .x = 9, .y = 5, .red = false },
            .{ .x = 10, .y = 4, .red = false },
            .{ .x = 20, .y = 14, .red = false },
            .{ .x = 19, .y = 15, .red = false },
            // What was erased, and what is around it.
            .{ .x = 39, .y = 10, .red = true },
            .{ .x = 40, .y = 10, .red = false },
            .{ .x = 49, .y = 19, .red = false },
            .{ .x = 50, .y = 19, .red = true },
            // A corner is not drawn, the sides are.
            .{ .x = 70, .y = 5, .red = false },
            .{ .x = 99, .y = 24, .red = false },
            .{ .x = 85, .y = 5, .red = true },
            .{ .x = 70, .y = 15, .red = true },
            .{ .x = 110, .y = 5, .red = false },
            .{ .x = 120, .y = 15, .red = true },
        }) |p| {
            const expected = if (p.red) drawn else c.bare;
            testing.expectEqual(expected & mask, TestPicture.at(p.x, p.y) & mask) catch |err| {
                std.debug.print("pixel {d},{d} of {d}x{d}\n", .{ p.x, p.y, c.width, c.height });
                return err;
            };
        }
    }

    // Refused, it draws nothing until it is released.
    layer.refuse(testing.allocator, &device);
    try testing.expect(layer.bound == null);
    try testing.expectError(error.ChromeFailed, layer.begin(testing.allocator, &device, hwnd, 200, 40, .clear));
    layer.release(testing.allocator, &device);
    const painter = try layer.begin(testing.allocator, &device, hwnd, 200, 40, .clear);
    try painter.end();
}

test "win32: a control's layer that fails goes, for good unless its device is lost" {
    // Whichever call it is that fails, after a picture that was shown. With
    // a lost device the next one's layer is welcome; else the control is
    // GDI's until the layer is released.
    const testing = std.testing;
    const alloc = testing.allocator;
    const hwnd = try testHwnd();
    defer _ = win32.DestroyWindow(hwnd);
    var device = try Device.init(hwnd);
    defer device.deinit();
    defer test_fail = null;
    var layer: Layer = .{};
    defer layer.release(alloc, &device);

    for ([_][]const u8{ "CreateSwapChainForComposition", "CreateBitmapFromDxgiSurface", "ResizeBuffers", "EndDraw", "Present" }) |what| {
        for ([_]bool{ true, false }) |lost| {
            const first = try layer.begin(alloc, &device, hwnd, 200, 40, .clear);
            try first.end();
            try testing.expect(layer.bound.?.shown);

            test_fail = .{ .what = what, .hr = if (lost) d2d1.D2DERR_RECREATE_TARGET else com.E_FAIL };
            // Another size, for which the buffers are resized, or another
            // ground, for which the chain is made again.
            const ground: Ground = if (std.mem.eql(u8, what, "CreateSwapChainForComposition")) .{ .color = 0 } else .clear;
            const result: Error!void = if (layer.begin(alloc, &device, hwnd, 300, 40, ground)) |painter| painter.end() else |err| err;
            try testing.expectError(if (lost) error.ChromeLost else error.ChromeFailed, result);
            try testing.expect(test_fail == null);
            try testing.expect(layer.bound == null);
            try testing.expectEqual(!lost, layer.refused);
            if (lost) continue;
            try testing.expectError(error.ChromeFailed, layer.begin(alloc, &device, hwnd, 200, 40, .clear));
            layer.release(alloc, &device);
        }
    }
}

test "win32: a layer and GDI draw an image on the same pixels" {
    // Four colours in a grid no neighbour repeats, so that a pixel taken
    // from beside its own shows. As large as it is, moved half out of the
    // part it is drawn in. Then larger and smaller, each quarter of it one
    // colour: the same but where they meet, which the two blend each in
    // its way. And the corners of a layer's. The DC is left as it was, and
    // the layer's brush is the same one for the same image.
    const testing = std.testing;
    const alloc = testing.allocator;
    const Canvas = @import("Canvas.zig").Canvas;
    const Dib = @import("Dib.zig");
    const hwnd = try testHwnd();
    defer _ = win32.DestroyWindow(hwnd);
    var device = try Device.init(hwnd);
    defer device.deinit();
    test_drawn = &TestPicture.drawn;
    defer test_drawn = null;
    var layer: Layer = .{};
    defer layer.release(alloc, &device);
    const screen = win32.GetDC(null) orelse return error.TestUnexpectedResult;
    defer _ = win32.ReleaseDC(null, screen);
    const mem = win32.CreateCompatibleDC(screen) orelse return error.TestUnexpectedResult;
    defer _ = win32.DeleteDC(mem);
    const dib = Dib.init(mem, 100, 60) orelse return error.TestUnexpectedResult;
    defer dib.deinit();
    const old_bitmap = win32.SelectObject(mem, dib.bitmap);
    defer _ = win32.SelectObject(mem, old_bitmap.?);

    var grid: [40 * 30][4]u8 = undefined;
    for (&grid, 0..) |*p, i| p.* = switch ((i % 40 % 2) + 2 * (i / 40 % 2)) {
        0 => .{ 250, 20, 10, 0 },
        1 => .{ 10, 250, 20, 255 },
        2 => .{ 20, 10, 250, 7 },
        else => .{ 128, 200, 90, 0 },
    };
    var quarters: [40 * 30][4]u8 = undefined;
    for (&quarters, 0..) |*p, i| p.* = grid[(i % 40 / 20) + 40 * (i / 40 / 15)];
    const plain: [40 * 30][4]u8 = @splat(.{ 30, 90, 180, 0 });
    const ground = win32.rgb(1, 2, 3);
    const part: RECT = .{ .left = 10, .top = 5, .right = 60, .bottom = 40 };
    var last: struct { serial: u64 = 0, brush: ?*d2d1.ID2D1BitmapBrush = null } = .{};
    const Case = struct { pixels: []const [4]u8, serial: u64, to: RECT };
    for ([_]Case{
        .{ .pixels = &grid, .serial = 1, .to = .{ .left = 15, .top = 6, .right = 55, .bottom = 36 } },
        .{ .pixels = &grid, .serial = 1, .to = .{ .left = 31, .top = -9, .right = 71, .bottom = 21 } },
        .{ .pixels = &quarters, .serial = 2, .to = .{ .left = -8, .top = -8, .right = 72, .bottom = 52 } },
        .{ .pixels = &quarters, .serial = 2, .to = .{ .left = 12, .top = 6, .right = 32, .bottom = 16 } },
    }) |c| {
        const picture: Image = .{ .pixels = c.pixels, .width = 40, .height = 30, .serial = c.serial };
        const on_dc: Canvas = .{ .gdi = mem };
        on_dc.fill(.{ .left = 0, .top = 0, .right = 100, .bottom = 60 }, ground);
        // An origin of its own, which drawing must not leave at 0,0.
        _ = win32.SetBrushOrgEx(mem, 3, 3, null);
        const mode = win32.GetStretchBltMode(mem);
        try testing.expect(mode != 0 and mode != win32.HALFTONE);
        on_dc.image(picture, c.to, part, part, 0);
        _ = win32.GdiFlush();
        try testing.expectEqual(mode, win32.GetStretchBltMode(mem));
        var origin: win32.POINT = undefined;
        try testing.expect(win32.GetBrushOrgEx(mem, &origin).toBool());
        try testing.expectEqual([2]i32{ 3, 3 }, [2]i32{ origin.x, origin.y });

        const painter = try layer.begin(alloc, &device, hwnd, 100, 60, .{ .color = ground });
        const on_layer: Canvas = .{ .layer = painter };
        on_layer.image(picture, c.to, part, part, 0);
        try painter.end();
        // It is kept for the next picture, and only that.
        try testing.expectEqual(1, layer.images.list.items.len);
        const brush = layer.images.list.items[0].brush;
        try testing.expect(brush != null);
        try testing.expectEqual(c.serial == last.serial, brush == last.brush);
        last = .{ .serial = c.serial, .brush = brush };

        const same = c.to.right - c.to.left == 40;
        for (0..60) |y| for (0..100) |x| {
            errdefer std.debug.print("image {d} at {d},{d}: pixel {d},{d}\n", .{ c.serial, c.to.left, c.to.top, x, y });
            const across: i32 = @intCast(x);
            const down: i32 = @intCast(y);
            const in = across >= @max(part.left, c.to.left) and across < @min(part.right, c.to.right) and
                down >= @max(part.top, c.to.top) and down < @min(part.bottom, c.to.bottom);
            // From the image's middle, which is a pixel's edge here.
            const right = across - @divExact(c.to.left + c.to.right, 2);
            const below = down - @divExact(c.to.top + c.to.bottom, 2);
            if (in and !same and (@abs(right * 2 + 1) < 5 or @abs(below * 2 + 1) < 5)) continue;
            const expected: [3]u8 = if (!in)
                .{ 3, 2, 1 }
            else if (same)
                grid[@intCast((down - c.to.top) * 40 + across - c.to.left)][0..3].*
            else
                grid[@as(usize, @intFromBool(right >= 0)) + 40 * @as(usize, @intFromBool(below >= 0))][0..3].*;
            const drawn: [4]u8 = @bitCast(TestPicture.at(x, y));
            try testing.expectEqual(expected, drawn[0..3].*);
            try testing.expectEqual(expected, dib.pixels[y * 100 + x][0..3].*);
        };
        // All of the DC can be drawn on again.
        on_dc.fill(.{ .left = 0, .top = 0, .right = 100, .bottom = 60 }, win32.rgb(4, 5, 6));
        _ = win32.GdiFlush();
        try testing.expectEqual([3]u8{ 6, 5, 4 }, dib.pixels[0][0..3].*);
    }

    // The corners a rounded card has at the part the image is in: the
    // upper two of it.
    const painter = try layer.begin(alloc, &device, hwnd, 100, 60, .{ .color = ground });
    const whole: RECT = .{ .left = 10, .top = 5, .right = 60, .bottom = 50 };
    painter.image(.{ .pixels = &plain, .width = 40, .height = 30, .serial = 3 }, .{ .left = 0, .top = 0, .right = 80, .bottom = 60 }, part, whole, 8);
    try painter.end();
    for ([_]struct { usize, usize, bool }{
        .{ 10, 5, false }, .{ 59, 5, false }, .{ 30, 5, true },   .{ 10, 20, true },
        .{ 10, 39, true }, .{ 59, 39, true }, .{ 30, 40, false }, .{ 9, 20, false },
    }) |c| {
        const x, const y, const in = c;
        const drawn: [4]u8 = @bitCast(TestPicture.at(x, y));
        try testing.expectEqual(if (in) [3]u8{ 30, 90, 180 } else [3]u8{ 3, 2, 1 }, drawn[0..3].*);
    }

    // Without memory to keep it in there is no image, and the picture is
    // shown all the same. The next picture has it.
    layer.release(alloc, &device);
    for ([_]Allocator{ testing.failing_allocator, alloc }, [_][3]u8{ .{ 3, 2, 1 }, .{ 30, 90, 180 } }) |a, expected| {
        const p = try layer.begin(a, &device, hwnd, 100, 60, .{ .color = ground });
        p.image(.{ .pixels = &plain, .width = 40, .height = 30, .serial = 4 }, part, part, part, 0);
        try p.end();
        const drawn: [4]u8 = @bitCast(TestPicture.at(30, 20));
        try testing.expectEqual(expected, drawn[0..3].*);
    }
}

test "win32: a layer's line lies on GDI's pixels, with round ends" {
    // Straight ones cover the rows and columns GDI's pen does, whole, and
    // nothing beside them, and end in half a circle; a slanted one covers
    // its two ends, and its corners are not left open, as two lines that
    // share an end are drawn.
    const testing = std.testing;
    const hwnd = try testHwnd();
    defer _ = win32.DestroyWindow(hwnd);
    var device = try Device.init(hwnd);
    defer device.deinit();
    test_drawn = &TestPicture.drawn;
    defer test_drawn = null;
    var layer: Layer = .{};
    defer layer.release(testing.allocator, &device);
    const screen = win32.GetDC(null) orelse return error.TestUnexpectedResult;
    defer _ = win32.ReleaseDC(null, screen);
    const mem = win32.CreateCompatibleDC(screen) orelse return error.TestUnexpectedResult;
    defer _ = win32.DeleteDC(mem);
    const bitmap = win32.CreateCompatibleBitmap(screen, 100, 40) orelse return error.TestUnexpectedResult;
    defer _ = win32.DeleteObject(bitmap);
    const old_bitmap = win32.SelectObject(mem, bitmap);
    defer _ = win32.SelectObject(mem, old_bitmap.?);

    const white = win32.rgb(255, 255, 255);
    for ([_]i32{ 1, 2, 3, 4 }) |width| {
        const black = win32.CreateSolidBrush(0) orelse return error.TestUnexpectedResult;
        defer _ = win32.DeleteObject(black);
        _ = win32.FillRect(mem, &.{ .left = 0, .top = 0, .right = 100, .bottom = 40 }, black);
        const pen = win32.CreatePen(win32.PS_SOLID, width, white) orelse return error.TestUnexpectedResult;
        defer _ = win32.DeleteObject(pen);
        const old_pen = win32.SelectObject(mem, pen);
        for ([_][2]win32.POINT{
            .{ .{ .x = 10, .y = 20 }, .{ .x = 40, .y = 20 } },
            .{ .{ .x = 60, .y = 5 }, .{ .x = 60, .y = 35 } },
        }) |p| _ = win32.Polyline(mem, &p, p.len);
        _ = win32.SelectObject(mem, old_pen.?);

        const painter = try layer.begin(testing.allocator, &device, hwnd, 100, 40, .{ .color = 0 });
        painter.line(.{ .x = 10, .y = 20 }, .{ .x = 40, .y = 20 }, width, white);
        painter.line(.{ .x = 60, .y = 5 }, .{ .x = 60, .y = 35 }, width, white);
        painter.line(.{ .x = 75, .y = 10 }, .{ .x = 85, .y = 20 }, width, white);
        painter.line(.{ .x = 85, .y = 20 }, .{ .x = 75, .y = 30 }, width, white);
        try painter.end();

        // Away from their ends.
        for (0..40) |y| try testing.expectEqual(win32.GetPixel(mem, 25, @intCast(y)), TestPicture.at(25, y) & 0xFF_FFFF);
        for (50..70) |x| try testing.expectEqual(win32.GetPixel(mem, @intCast(x), 20), TestPicture.at(x, 20) & 0xFF_FFFF);
        for ([_][2]usize{ .{ 75, 10 }, .{ 80, 15 }, .{ 85, 20 }, .{ 80, 25 }, .{ 75, 30 } }) |at| {
            try testing.expect(TestPicture.at(at[0], at[1]) & 0xFF > 0x60);
        }

        // At each end, the outermost corner pixel of the box round the
        // line is covered in part: a flat end leaves it black, and a square
        // one covers it whole. A line 1 wide covers its one pixel there
        // whole, and a flat end half of it.
        const n: usize = @intCast(width);
        for ([_]usize{ 10 - n / 2, 40 + (n - 1) / 2 }) |x| {
            const got = TestPicture.at(x, 20 - n / 2) & 0xFF;
            errdefer std.debug.print("an end of a line {d} wide at {d}: {d} of 255\n", .{ width, x, got });
            try testing.expect(if (n == 1) got > 0xC0 else got > 0x40 and got < 0xC0);
        }
    }
}

test "win32: a layer's text stands where GDI puts it" {
    // The bar changes from one to the other as the device comes and goes,
    // and its text is not to jump. The ink of the same text in the same
    // box, at five DPIs, in the message font and one of another shape,
    // Consolas, which ships with Windows, at each side of the box and in
    // its middle: on the same rows of pixels.
    const testing = std.testing;
    const TabBar = @import("TabBar.zig");
    const Dib = @import("Dib.zig");
    const hwnd = try testHwnd();
    defer _ = win32.DestroyWindow(hwnd);
    var device = try Device.init(hwnd);
    defer device.deinit();
    test_drawn = &TestPicture.drawn;
    defer test_drawn = null;
    var layer: Layer = .{};
    defer layer.release(testing.allocator, &device);
    const screen = win32.GetDC(null) orelse return error.TestUnexpectedResult;
    defer _ = win32.ReleaseDC(null, screen);

    const text = L("Hxgp 12");
    const Across = struct { layer: dwrite.DWRITE_TEXT_ALIGNMENT, gdi: win32.UINT };
    for ([_]u32{ 96, 120, 144, 192, 240 }) |dpi| for ([_]?[]const u8{ null, "Consolas" }) |family| for ([_]Across{
        .{ .layer = .LEADING, .gdi = 0 },
        .{ .layer = .CENTER, .gdi = win32.DT_CENTER },
        .{ .layer = .TRAILING, .gdi = win32.DT_RIGHT },
    }) |across| {
        const font = if (family) |f| try testFont(dpi, f) else TabBar.messageFont(dpi) orelse return error.TestUnexpectedResult;
        defer _ = win32.DeleteObject(font);
        const box: RECT = .{ .left = 12, .top = 0, .right = 380, .bottom = @intCast(34 * dpi / 96) };

        const mem = win32.CreateCompatibleDC(screen) orelse return error.TestUnexpectedResult;
        defer _ = win32.DeleteDC(mem);
        const dib = Dib.init(mem, 400, 120) orelse return error.TestUnexpectedResult;
        defer dib.deinit();
        @memset(dib.pixels, .{ 0, 0, 0, 0 });
        const old_bitmap = win32.SelectObject(mem, dib.bitmap);
        const old_font = win32.SelectObject(mem, font);
        _ = win32.SetBkMode(mem, win32.TRANSPARENT);
        _ = win32.SetTextColor(mem, win32.rgb(255, 255, 255));
        var r = box;
        _ = win32.DrawTextW(mem, text, text.len, &r, win32.DT_SINGLELINE | win32.DT_VCENTER | win32.DT_NOPREFIX | across.gdi);
        _ = win32.SelectObject(mem, old_font.?);
        _ = win32.SelectObject(mem, old_bitmap.?);
        const gdi = inkOf(@ptrCast(@alignCast(dib.pixels)), 400);

        const format = try Format.init(&device, font, across.layer);
        defer format.deinit();
        const painter = try layer.begin(testing.allocator, &device, hwnd, 400, 120, .{ .color = 0 });
        painter.text(text, box, format, win32.rgb(255, 255, 255));
        try painter.end();
        const drawn = inkOf(TestPicture.all(), 400);
        try testing.expectEqual(gdi.top, drawn.top);
        try testing.expectEqual(gdi.bottom, drawn.bottom);
        // Glyphs lie between pixels, and are as wide as they were designed,
        // where GDI rounds both: at most what was seen at each side, for
        // text at the left 3 pixels in 123.
        const near: [2]i32 = switch (across.layer) {
            .TRAILING => .{ 4, 1 },
            .CENTER => .{ 2, 1 },
            else => .{ 1, 4 },
        };
        try testing.expect(@abs(gdi.left - drawn.left) <= near[0]);
        try testing.expect(@abs(gdi.right - drawn.right) <= near[1]);
    };
}

test "win32: a layer keeps text laid out for as long as its pictures have it" {
    // The same picture whether its text is laid out by Direct2D itself, as
    // with no memory to keep it in, for this picture, or for the last one.
    // Each row differs from the first in one thing: the box's width or its
    // height, where the text goes in it, the font (Consolas ships with
    // Windows), or the text, which is as long.
    const testing = std.testing;
    const alloc = testing.allocator;
    const TabBar = @import("TabBar.zig");
    const hwnd = try testHwnd();
    defer _ = win32.DestroyWindow(hwnd);
    var device = try Device.init(hwnd);
    defer device.deinit();
    test_drawn = &TestPicture.drawn;
    defer test_drawn = null;
    var layer: Layer = .{};
    defer layer.release(alloc, &device);
    const message = TabBar.messageFont(96) orelse return error.TestUnexpectedResult;
    defer _ = win32.DeleteObject(message);
    const consolas = try testFont(96, "Consolas");
    defer _ = win32.DeleteObject(consolas);
    const one: Format = try .init(&device, message, .LEADING);
    defer one.deinit();
    const other: Format = try .init(&device, consolas, .LEADING);
    defer other.deinit();
    const right: Format = try .init(&device, message, .TRAILING);
    defer right.deinit();

    const Row = struct { str: []const u16 = L("A title too long for any of the boxes it is in"), width: i32 = 200, height: i32 = 20, format: Format };
    const rows = [_]Row{
        .{ .format = one },
        .{ .format = one, .width = 120 },
        .{ .format = one, .height = 8 },
        .{ .format = right },
        .{ .format = other },
        .{ .format = one, .str = L("A title as long, and not the one of the others") },
    };
    const picture = struct {
        fn picture(a: Allocator, d: *Device, l: *Layer, h: win32.HWND, some: []const Row) !u64 {
            const painter = try l.begin(a, d, h, 400, 120, .{ .color = 0 });
            for (some, 0..) |row, i| {
                const top: i32 = @intCast(i * 20);
                painter.text(row.str, .{ .left = 10, .top = top, .right = 10 + row.width, .bottom = top + row.height }, row.format, win32.rgb(255, 255, 255));
            }
            try painter.end();
            const pixels = TestPicture.all();
            try testing.expectEqual(400 * 120, pixels.len);
            for (0..some.len) |i| {
                const ink = inkOf(pixels[i * 20 * 400 ..][0 .. 20 * 400], 400);
                try testing.expect(ink.right > ink.left);
            }
            return std.hash.Wyhash.hash(0, @ptrCast(pixels));
        }
    }.picture;

    var none: testing.FailingAllocator = .init(alloc, .{ .fail_index = 0 });
    const expected = try picture(none.allocator(), &device, &layer, hwnd, &rows);
    const texts = &layer.texts.list;
    try testing.expectEqual(0, texts.items.len);
    try testing.expectEqual(expected, try picture(alloc, &device, &layer, hwnd, &rows));
    try testing.expectEqual(rows.len, texts.items.len);
    var laid: [rows.len]*dwrite.IDWriteTextLayout = undefined;
    for (texts.items, &laid) |text, *l| l.* = text.layout;
    try testing.expectEqual(expected, try picture(alloc, &device, &layer, hwnd, &rows));
    try testing.expectEqual(rows.len, texts.items.len);
    for (texts.items, laid) |text, l| try testing.expectEqual(l, text.layout);

    // What a picture does not have goes, the rest stays.
    _ = try picture(alloc, &device, &layer, hwnd, rows[1..3]);
    try testing.expectEqual(2, texts.items.len);
    for (texts.items) |text| try testing.expect(text.layout == laid[1] or text.layout == laid[2]);
    _ = try picture(alloc, &device, &layer, hwnd, &.{});
    try testing.expectEqual(0, texts.items.len);
}

/// For tests: the smallest box around the pixels of half the brightness
/// and more.
fn inkOf(pixels: []const u32, width: usize) RECT {
    var box: RECT = .{ .left = std.math.maxInt(i32), .top = std.math.maxInt(i32), .right = 0, .bottom = 0 };
    for (pixels, 0..) |p, i| {
        // Green, which ClearType puts in the pixel's middle.
        if ((p >> 8) & 0xFF < 0x80) continue;
        const x: i32 = @intCast(i % width);
        const y: i32 = @intCast(i / width);
        box.left = @min(box.left, x);
        box.top = @min(box.top, y);
        box.right = @max(box.right, x + 1);
        box.bottom = @max(box.bottom, y + 1);
    }
    return box;
}

test "win32: a font DirectWrite does not have leaves the control to GDI" {
    // A bitmap font, which GDI has and DirectWrite does not: no other face
    // takes its place unasked. Fixedsys ships with Windows.
    const hwnd = try testHwnd();
    defer _ = win32.DestroyWindow(hwnd);
    var device = try Device.init(hwnd);
    defer device.deinit();
    const font = try testFont(96, "Fixedsys");
    defer _ = win32.DeleteObject(font);
    try std.testing.expectError(error.DirectWriteFailed, Format.init(&device, font, .LEADING));
}

test "win32: the controls' device is made on a thread, once, and tells when it is lost" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const hwnd = try testHwnd();
    defer _ = win32.DestroyWindow(hwnd);
    test_makes = true;
    defer test_makes = false;

    // Not there until its thread is done, whose message says so.
    const devices = test_devices.load(.monotonic);
    var chrome: Chrome = .{};
    defer chrome.release(alloc);
    try testing.expect(chrome.take(alloc) == null);
    chrome.want(alloc, hwnd);
    const maker = chrome.maker orelse return error.TestUnexpectedResult;
    chrome.want(alloc, hwnd);
    try testing.expectEqual(maker, chrome.maker.?);
    try testing.expect(testTold(hwnd));
    const device = chrome.take(alloc) orelse return error.TestUnexpectedResult;
    try testing.expect(chrome.maker == null);
    try testing.expectEqual(devices + 1, test_devices.load(.monotonic));
    try testing.expect(!device.lost());
    chrome.want(alloc, hwnd);
    try testing.expect(chrome.maker == null);

    // The event Windows sets as the device goes.
    const watch = device.watch orelse return error.TestUnexpectedResult;
    try testing.expect(!testMessage(hwnd));
    try testing.expect(internal_os.windows.exp.kernel32.SetEvent(watch.event).toBool());
    try testing.expect(testTold(hwnd));

    // Released while the thread still makes one: waited for, not leaked.
    chrome.release(alloc);
    try testing.expectEqual(devices, test_devices.load(.monotonic));
    chrome.want(alloc, hwnd);
    chrome.release(alloc);
    try testing.expect(chrome.device == null and chrome.maker == null);
    try testing.expectEqual(devices, test_devices.load(.monotonic));
    // Its message is still there, which finds no device.
    try testing.expect(testMessage(hwnd));
    try testing.expect(chrome.take(alloc) == null);
    // And one made after that.
    chrome.want(alloc, hwnd);
    try testing.expect(testTold(hwnd));
    try testing.expect(chrome.take(alloc) != null);
}

/// For tests: whether a WM_GHOSTTY_CHROME waits for `hwnd`, taking it.
fn testMessage(hwnd: win32.HWND) bool {
    var msg: win32.MSG = undefined;
    return win32.PeekMessageW(&msg, hwnd, App.WM_GHOSTTY_CHROME, App.WM_GHOSTTY_CHROME, win32.PM_REMOVE).toBool();
}

/// For tests: whether `hwnd` is sent WM_GHOSTTY_CHROME within 10 seconds,
/// taking it.
pub fn testTold(hwnd: win32.HWND) bool {
    const end = win32.GetTickCount64() + 10_000;
    while (win32.GetTickCount64() < end) {
        if (testMessage(hwnd)) return true;
        win32.Sleep(1);
    }
    return false;
}
