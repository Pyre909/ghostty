//! Graphics API wrapper for Direct3D 11.
//!
//! The Win32 runtime, or a host embedding libghostty through its Windows
//! platform, hands this renderer one thing, the HWND.
//! The renderer owns the device, the immediate context and a DXGI flip-model
//! swap chain, all created in `init` on the main thread inside
//! `CoreSurface.init`, so a GPU that cannot do this fails surface creation
//! where the failure is visible, rather than on the render thread, where it
//! would leave the window blank. Every later call runs under the generic
//! renderer's draw mutex, which is what the single-threaded immediate
//! context requires: usually on the render thread, but a frame can also be
//! drawn from the apprt's or host's thread through `Surface.draw`
//! (ghostty_surface_draw), which renderers must allow.
//!
//! The swap chain is one of two kinds, chosen once, at init (`Chain`): an
//! HWND chain, which DWM composes as opaque, or, for a terminal whose frame
//! is transparent, a composition chain with premultiplied alpha that
//! DirectComposition shows on the window, so that what is behind the window
//! shows through its translucent pixels.
//!
//! Frames render into an offscreen target texture and are copied to the
//! back buffer and presented synchronously from `Frame.complete`, so one
//! swap chain slot is enough. Nothing is exported but a small copy of a
//! frame when the apprt asks for a thumbnail (`exportNext`).
//! The target cannot be the back buffer itself: on resize the generic
//! renderer creates the new target before it drops the old one.
//!
//! A lost device (a GPU reset, a driver update) is latched when Present
//! reports it, or at the end of any frame it failed some other way first.
//! The generic renderer then releases what it created on the device and
//! `recoverDevice` creates a new one for the same window, after which
//! everything is rebuilt lazily, as after an unrealize. A terminal whose
//! window turns transparent or opaque is followed the same way, onto the
//! render window and kind of chain it then asks for (`followWindow`). A
//! device on the software rasterizer is replaced the same way once the
//! adapters change, so a surface that recovered onto it while a driver
//! was being replaced moves back to the GPU when the driver returns.
//!
//! The swap chain is created off the window's thread, which keeps
//! pumping, so DXGI can take an Alt+Enter on it to full-screen before
//! `createGpu` turns that handling off; see `fullscreen_chain`.
//!
//! This is the Windows renderer: every pipeline the other backends draw is
//! here, custom shaders included.
pub const D3D11 = @This();

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const assert = @import("../quirks.zig").inlineAssert;
const apprt = @import("../apprt.zig");
const build_config = @import("../build_config.zig");
const font = @import("../font/main.zig");
const configpkg = @import("../config.zig");
const internal_os = @import("../os/main.zig");
const global = @import("../global.zig");
const rendererpkg = @import("../renderer.zig");
const Renderer = rendererpkg.GenericRenderer(D3D11);
const shadertoy = @import("shadertoy.zig");
const ShaderCache = @import("d3d11/ShaderCache.zig");

/// The Direct3D 11, DXGI and compiler bindings, which the Windows apprt's
/// ImGui backend draws with too.
pub const api = @import("d3d11/api.zig");

pub const GraphicsAPI = D3D11;
pub const Device = @import("d3d11/Device.zig");
pub const Target = @import("d3d11/Target.zig");
pub const Frame = @import("d3d11/Frame.zig");
pub const RenderPass = @import("d3d11/RenderPass.zig");
pub const Pipeline = @import("d3d11/Pipeline.zig");
const bufferpkg = @import("d3d11/buffer.zig");
pub const Buffer = bufferpkg.Buffer;
pub const Sampler = @import("d3d11/Sampler.zig");
pub const Texture = @import("d3d11/Texture.zig");
pub const Picture = @import("d3d11/Picture.zig");
/// What the generic renderer calls it.
pub const ExportedFrame = Picture;
pub const shaders = @import("d3d11/shaders.zig");

/// Custom shaders arrive as HLSL from shadertoy.zig and compile like the
/// built-in ones; `shaders.Shaders.init` builds one post pipeline each.
pub const custom_shader_target: shadertoy.Target = .hlsl;
/// SV_Position is +Y = down, like Metal's fragment position.
pub const custom_shader_y_is_down = true;

/// Whether what this renderer presents is composed with its alpha. An
/// HWND chain is not: DXGI only allows it DXGI_ALPHA_MODE_IGNORE, so DWM
/// composes the window as opaque, and the premultiplied background would
/// show as its colour scaled toward black; generic.zig draws it opaque
/// instead (`opaqueUnlessPresentsAlpha`). The chain changes only by
/// `followWindow`, and by `recoverDevice` when the composition chain it
/// follows to cannot be made; generic.zig asks again after each.
pub fn presentsAlpha(self: *const D3D11) bool {
    return self.chain == .composition;
}

/// The draw call of the cell_bg pipeline, which generic.zig asks for:
/// one four-vertex strip per cell of the grid, in the order of the cell
/// background buffer (shaders/hlsl/cell_bg.vs.hlsl says why it is not
/// one triangle over the screen). No cells, as before the first rebuild,
/// is no instances, and RenderPass.step then draws nothing.
pub fn cellBgDraw(grid: rendererpkg.GridSize) RenderPass.Step.Draw {
    return .{
        .type = .triangle_strip,
        .vertex_count = 4,
        .instance_count = @as(usize, grid.columns) * @as(usize, grid.rows),
    };
}

/// The Windows apprt's Surface, which the renderer follows to a new
/// render window (`followWindow`); void for every other runtime. Chosen
/// from the build options, as apprt.zig chooses the runtime: naming
/// `apprt.windows` here, in a field's type, would bring that apprt's
/// tests into a test build of another runtime.
const RtSurface = if (build_config.artifact == .exe and build_config.app_runtime == .windows) ?*apprt.Surface else void;

/// The two kinds of swap chain; see the top of this file.
const Chain = enum {
    /// CreateSwapChainForHwnd: FLIP_DISCARD, sized by the window, opaque.
    hwnd,
    /// CreateSwapChainForComposition with premultiplied alpha, shown on
    /// the window through a DirectComposition visual (`Composition`).
    composition,
};

/// One slot: presentation is synchronous inside `Frame.complete`, so at
/// most one frame is ever in flight (generic.zig allows a count of 1).
pub const swap_chain_count = 1;

/// Direct3D 11 textures are at most this wide or high.
const max_texture_dimension: u32 = 16384;

/// Time to let pass between recovery attempts after one failed, so a GPU
/// that stays gone is not asked for a device on every frame.
pub const recovery_retry_ms: i64 = 1000;

/// Stale frames dropped in a row before `present` warns that the window's
/// size is not being reported. A drag drops a few at a time, each followed
/// by a matching frame; this many in a row means no resize is coming.
const stale_warn_after: u32 = 120;

const log = std.log.scoped(.d3d11);

const win32 = struct {
    const RECT = internal_os.windows.RECT;
    const GetClientRect = internal_os.windows.exp.user32.GetClientRect;
    const IsWindowVisible = internal_os.windows.exp.user32.IsWindowVisible;

    // For the tests' windows only.
    const WS_POPUP: u32 = 0x80000000;
    const SW_HIDE: i32 = 0;
    const SW_SHOWNOACTIVATE: i32 = 4;
    extern "user32" fn ShowWindow(hwnd: api.HWND, cmd: i32) callconv(.winapi) api.BOOL;
    extern "user32" fn CreateWindowExW(
        ex_style: u32,
        class_name: [*:0]const u16,
        window_name: [*:0]const u16,
        style: u32,
        x: i32,
        y: i32,
        width: i32,
        height: i32,
        parent: ?api.HWND,
        menu: ?*anyopaque,
        instance: ?*anyopaque,
        param: ?*anyopaque,
    ) callconv(.winapi) ?api.HWND;
    extern "user32" fn DestroyWindow(hwnd: api.HWND) callconv(.winapi) api.BOOL;

    pub extern "d3d11" fn D3D11CreateDevice(
        adapter: ?*api.IDXGIAdapter,
        driver_type: api.D3D_DRIVER_TYPE,
        software: ?api.HMODULE,
        flags: api.UINT,
        feature_levels: ?[*]const api.D3D_FEATURE_LEVEL,
        num_feature_levels: api.UINT,
        sdk_version: api.UINT,
        device: ?*?*api.ID3D11Device,
        feature_level: ?*api.D3D_FEATURE_LEVEL,
        context: ?*?*api.ID3D11DeviceContext,
    ) callconv(.winapi) api.HRESULT;
};

/// The one declaration of D3D11CreateDevice, for a caller that needs a
/// particular driver type (`TestDevice`); `createDevice` makes the device a
/// window draws with.
pub const D3D11CreateDevice = win32.D3D11CreateDevice;

/// For tests: a WARP device, which every supported Windows has, GPU
/// driver or not. The ImGui tests draw with it; the shader tests create
/// pipelines on it.
pub const TestDevice = struct {
    device: *api.ID3D11Device,
    context: *api.ID3D11DeviceContext,

    pub fn init() !TestDevice {
        const levels = [_]api.D3D_FEATURE_LEVEL{.@"11_0"};
        var device: ?*api.ID3D11Device = null;
        var context: ?*api.ID3D11DeviceContext = null;
        if (api.failed(D3D11CreateDevice(null, .WARP, null, 0, &levels, levels.len, api.D3D11_SDK_VERSION, &device, null, &context)))
            return error.TestDeviceFailed;
        // A call that succeeds sets both; each is released if the other
        // is missing.
        errdefer if (device) |d| api.release(d);
        errdefer if (context) |c| api.release(c);
        return .{
            .device = device orelse return error.TestDeviceFailed,
            .context = context orelse return error.TestDeviceFailed,
        };
    }

    pub fn deinit(self: TestDevice) void {
        api.release(self.context);
        api.release(self.device);
    }
};

/// The window this renderer presents to. Borrowed from the apprt or the
/// embedding host, which destroys it only after the renderer is gone.
hwnd: api.HWND,

device: *api.ID3D11Device,
context: *api.ID3D11DeviceContext,
swap_chain: *api.IDXGISwapChain1,

/// The feature level the device came up with.
feature_level: api.D3D_FEATURE_LEVEL,

/// D3DCompile from d3dcompiler_47.dll, which is loaded once per process
/// at init so that a missing compiler fails surface creation rather than
/// the first frame.
compile: api.D3DCompileFn,

/// Bound at s0 when a render pass begins, for the steps that sample a
/// texture without naming a sampler: the image steps.
default_sampler: Sampler,

/// Present parameters: the sync interval and the flags. `window-vsync =
/// false` presents with interval 0, and with tearing allowed when DXGI
/// reports support, so the frame rate is not tied to the display. With
/// interval 1, `pacing` still lets a short burst of frames out at 0.
sync_interval: api.UINT,
present_flags: api.UINT,

/// The debug layer's message queue, Debug builds only; its messages go to
/// the log after every present.
info_queue: ?*api.ID3D11InfoQueue = null,

/// Set once the device was lost. Later frames are refused without
/// touching the device until `recoverDevice` replaces it.
lost: bool = false,

/// Whether `window-vsync` is on, kept so that `recoverDevice` creates the
/// new swap chain with the same presentation choice.
vsync: bool,

/// The kind of swap chain this window presents through, chosen at init
/// and by `followWindow`, and kept for `recoverDevice`.
chain: Chain,

/// The terminal drawn, on the Windows apprt, whose render window
/// `followWindow` follows; null for the tests' bare windows.
rt_surface: RtSurface = if (RtSurface == void) {} else null,

/// The terminal's count of render target changes as this renderer last
/// took the target (`Surface.render_changes`): `drawFrameStart` follows
/// when it moved on.
render_changes: u32 = 0,

/// The render window left by `followWindow`, still holding the old chain
/// until `recoverDevice` releases it, then handed back to the terminal to
/// destroy, and kept until the terminal takes it (`drawFrameStart`
/// tries again). Under the draw mutex.
left: ?api.HWND = null,

/// The window the live swap chain presents to: set by `adopt`, cleared
/// once `releaseGpu` or `drawFrameUnlocked` released that chain. A
/// window is never handed back while it is this one, since the terminal
/// would destroy it under the chain. Under the draw mutex.
chain_hwnd: ?api.HWND = null,

/// Set by `followWindow` until `recoverDevice` makes the new chain. A
/// composition chain that cannot be made for the new window then falls
/// back to an HWND chain, as at init, rather than leaving the terminal
/// undrawn; a plain device loss retries the same kind instead.
following: bool = false,

/// The DirectComposition objects that show a composition chain; null for
/// an HWND chain and while the GPU objects are released.
composition: ?Composition = null,

/// Set while the GPU objects are released: after `deinit`, and after a
/// recovery attempt that could not create a replacement device. The
/// release is skipped then, and the next attempt goes straight to
/// creating.
released: bool = false,

/// When the next recovery attempt may run.
recovery: Recovery = .{},

/// A swap chain `releaseGpu` found in full-screen, still held.
///
/// DXGI handles Alt+Enter for a window from the moment a swap chain is
/// created for it until MakeWindowAssociation on that chain's factory
/// says otherwise. Each device brings its own factory, so a chain that
/// `recoverDevice` creates on the render thread is exposed while the
/// window's thread dispatches input. DXGI forbids releasing a chain in
/// full-screen ("Destroying a swap chain" in the DXGI overview), and
/// leaving full-screen sends the window messages and waits for them,
/// which must not happen under the draw mutex: a host may draw from the
/// window's thread (ghostty_surface_draw) and wait on that mutex. So the
/// chain is kept here and `drawFrameUnlocked` leaves full-screen and
/// releases it once the mutex is released. Until then the window has a
/// flip model chain and no other can be created for it, so recovery
/// waits. Render thread only, like recovery; `deinit` after it joined.
fullscreen_chain: ?*api.IDXGISwapChain1 = null,

/// The factory that made the device's adapter, kept only while that
/// adapter is the software rasterizer, to learn when the adapters change.
software_factory: ?*api.IDXGIFactory2 = null,

/// Alpha blending mode
blending: configpkg.Config.AlphaBlending,

/// The size the apprt last reported through the `.resize` message, in
/// pixels. `surfaceSize` answers with it and the swap chain follows it at
/// present time. Zero until the first resize, which the apprt sends right
/// after the surface exists. A minimize does not change it: the apprt
/// reports occlusion instead, and no frame is drawn while invisible.
size: struct { width: u32 = 0, height: u32 = 0 } = .{},

/// The copy asked of the next frame (`exportNext`), and then the copy.
/// Under the draw mutex.
wanted: ?Wanted = null,

/// Frames presented, for the first-present log. Guarded by the generic
/// renderer's draw mutex, like everything `present` touches.
present_count: u64 = 0,

/// Stale frames dropped in a row (see `present`). Guarded by the draw
/// mutex.
stale: StaleFrames = .{},

/// Which frames skip the wait for the display while `sync_interval` is 1
/// (see `PresentPacing`). Guarded by the draw mutex.
pacing: PresentPacing = .{},

/// The sync interval `paceFrame` chose for the frame the render thread
/// is about to draw; null once that frame is over (`present`,
/// `drawFrameUnlocked`). The render thread's alone: a frame drawn on
/// another thread neither reads nor writes it.
paced: ?api.UINT = null,

/// The swap chain's frame-latency handle, which `waitForDisplay` waits
/// on: set while there is a chain made with `sync_interval` 1, null
/// otherwise. Ours to close. Written under both the draw mutex and
/// `signal_lock`, so either is enough to read it.
frame_signal: ?api.HANDLE = null,

/// Held across the wait on `frame_signal`, and by `releaseGpu` while it
/// closes the handle, so that the handle is never closed under a wait.
/// Taken after the draw mutex where both are held; `waitForDisplay`
/// holds it alone.
signal_lock: std.Io.Mutex = .init,

/// The frames that are owed a signal on `frame_signal` (see
/// `DisplayWait`).
display_wait: DisplayWait = .{},

/// Counts stale frames dropped in a row so that `present` can warn, once,
/// about a window whose size is not being reported.
const StaleFrames = struct {
    streak: u32 = 0,
    warned: bool = false,

    /// What `present` does with a frame.
    const Verdict = enum { present, drop, drop_warn };

    /// Decide what `present` does with a frame rendered at `target_w` by
    /// `target_h` for a client area of `client_w` by `client_h`, and count
    /// it. The client size is clamped as `surfaceSize` clamps, so that a
    /// client area larger than a texture can be still matches the target
    /// drawn for it.
    fn frame(
        self: *StaleFrames,
        client_w: i64,
        client_h: i64,
        target_w: i64,
        target_h: i64,
    ) Verdict {
        const cw: i64 = @min(client_w, max_texture_dimension);
        const ch: i64 = @min(client_h, max_texture_dimension);
        if (cw == target_w and ch == target_h) {
            self.presented();
            return .present;
        }
        return if (self.drop(cw, ch)) .drop_warn else .drop;
    }

    /// Count a frame dropped for a client area of `width` by `height`, and
    /// return true if this drop is the one to warn about. The host reports
    /// only nonzero sizes (see ghostty_platform_windows_s), so a client
    /// area collapsed to zero width or height is not a missing report: the
    /// host owes occlusion or a refresh there instead, not a size. Like a
    /// zero-size surface in the generic renderer's drawFrameLocked, it is
    /// not an error, and it ends the streak.
    fn drop(self: *StaleFrames, width: i64, height: i64) bool {
        if (width == 0 or height == 0) {
            self.streak = 0;
            return false;
        }

        self.streak +|= 1;
        if (self.streak != stale_warn_after or self.warned) return false;
        self.warned = true;
        return true;
    }

    /// A frame was presented, which ends the streak: a drag drops a few
    /// frames at a time, each run followed by a matching frame.
    fn presented(self: *StaleFrames) void {
        self.streak = 0;
    }
};

/// When `recoverDevice` may next try to create a device. The deadline is
/// on the `.awake` clock, so time spent asleep counts toward it. The
/// inspector's window (apprt/windows/imgui.zig) paces its own the same way.
pub const Recovery = struct {
    /// Null until an attempt failed: the first one runs at once.
    retry_at: ?std.Io.Timestamp = null,

    /// Milliseconds until the next attempt may run, rounded up so that a
    /// wake after this many finds the deadline passed.
    pub fn delayMs(self: Recovery, now: std.Io.Timestamp) u64 {
        const at = self.retry_at orelse return 0;
        const ns = now.durationTo(at).nanoseconds;
        if (ns <= 0) return 0;
        return @intCast(@divFloor(ns + std.time.ns_per_ms - 1, std.time.ns_per_ms));
    }

    pub fn failed(self: *Recovery, now: std.Io.Timestamp) void {
        self.retry_at = now.addDuration(.fromMilliseconds(recovery_retry_ms));
    }

    pub fn succeeded(self: *Recovery) void {
        self.retry_at = null;
    }
};

/// Which frames are presented without waiting for the display.
///
/// A frame presented with interval 1 waits behind the one already queued,
/// so it shows a refresh later than it could. That is what a key press
/// costs: the renderer is woken for the key and again, well under a
/// millisecond later, for the shell's echo, and the echo's frame waited
/// behind a frame that showed nothing new (measured in a Windows 11
/// guest: 33 ms from key to screen at the median where the display
/// allows 17). Presented with interval 0, a frame takes the place of a
/// queued one instead (Learn: IDXGISwapChain::Present, sync interval 0
/// with a flip model chain). The display still shows whole frames, since
/// tearing has to be asked for.
///
/// Every frame presented that way while output pours in costs
/// throughput, though (the same guest drew 2000 to 3000 frames a second
/// with `window-vsync = false`, and 100 MiB of text took 1.4 times as
/// long). So only a short burst goes without waiting, enough for a key
/// and its echo, and only after a pause in which nothing was presented.
/// A busy terminal draws its next frame as soon as the last is
/// presented, so it never pauses: its frames wait as before, which is
/// what paces it.
pub const PresentPacing = struct {
    /// Frames that may still be presented without waiting.
    ready: u8 = burst,

    /// When the last Present returned; null before the first.
    presented_at: ?std.Io.Timestamp = null,

    /// A key press draws two frames: one for the key, one for its echo.
    pub const burst = 2;

    /// The pause after a Present that makes the burst ready again: one
    /// refresh at 60 Hz.
    ///
    /// That assumes the frame the last Present queued is no longer
    /// waiting by then. The chain is asked to queue one frame at most
    /// (see `createGpu`), and the compositor is expected to take it at
    /// the next refresh; nothing in DXGI promises when. Where it does not
    /// hold (a refresh missed, a display slower than 60 Hz) a frame
    /// presented without waiting replaces the queued one, which is the
    /// older of the two. On a display slower than 60 Hz it also means
    /// that frames this pause to a refresh apart never wait, so some of
    /// them are drawn and never shown.
    ///
    /// A key held down repeats every 33 ms at the fastest. While each
    /// repeat draws its two frames, the burst is ready again for the
    /// next. A third frame waits, and the next repeat's frames wait too
    /// unless that wait ended this pause before them.
    ///
    /// The pause runs from when a Present returned to when the next
    /// frame's interval is chosen, and that is before the frame waits
    /// for the display (`paceFrame`, then `waitForDisplay`). The wait
    /// takes most of a refresh, so counted across it a busy terminal,
    /// whose frames follow each other at once, would look paused.
    pub const pause_ns = std.time.ns_per_s / 60;

    /// The sync interval for a frame about to be drawn at `now`. The
    /// frame takes one of the burst only once it is presented
    /// (`presented`): a frame may turn out to have nothing to draw.
    fn interval(self: *PresentPacing, now: std.Io.Timestamp) api.UINT {
        const paused = if (self.presented_at) |at|
            at.durationTo(now).nanoseconds >= pause_ns
        else
            true;
        if (paused) self.ready = burst;
        return if (self.ready == 0) 1 else 0;
    }

    /// Present returned at `now`, for a frame `chosen` was the interval
    /// chosen for; null for a frame none was chosen for, which takes
    /// none of the burst.
    fn presented(self: *PresentPacing, now: std.Io.Timestamp, chosen: ?api.UINT) void {
        if (chosen == 0) self.ready -|= 1;
        self.presented_at = now;
    }
};

/// What waits for the display, for the frames `PresentPacing` gives
/// interval 1, and how long.
///
/// A swap chain made with the frame-latency flag has a handle that is
/// signalled when the display takes a frame, and its Present returns at
/// once whatever the interval (IDXGISwapChain2::
/// GetFrameLatencyWaitableObject). The frame shows the terminal as it
/// was read before the draw, so the wait comes before the read; a
/// Present that waits shows a terminal a refresh older (Windows
/// Terminal waits the same way).
///
/// The handle counts signals rather than giving one for every Present,
/// so (numbers from a Windows 11 guest at 60 Hz):
///
///   - A frame presented at interval 1 is signalled once, when it is
///     taken. Waiting for that before the next read keeps one frame
///     queued and no more.
///   - A frame presented at interval 0 mostly is not signalled (73 of
///     256 were), so it is owed nothing. Counted as owed one, a wait
///     runs to `cap_ms` for about one key in a hundred.
///   - The signals that do come for such frames, and the one the handle
///     starts with, stay on it until taken. Left there, later frames
///     take them in place of their own, do not wait, and queue up:
///     frames are shown 680 ms after their Present. So every wait ends
///     by taking what is left.
///   - The signal for a frame presented at interval 0 comes when the
///     display takes it, which may be after the next wait has taken
///     what was left: in 14 of 76 runs one came in the 1 to 4 ms
///     between that and the Present of the first frame at interval 1.
///     The wait after took it as that frame's, and every frame of the
///     run was then presented one early and shown a refresh later (49
///     ms after its Present rather than 32). So once the frames that
///     follow such frames have waited `recount_after` times in a row,
///     the wait takes one signal more, the one such a run is behind
///     by. Waiting for those signals before the first frame instead
///     held it longer than the pause that lets frames go at interval
///     0 again (`PresentPacing.pause_ns`), and a key held down lost
///     them.
pub const DisplayWait = struct {
    /// Frames presented at interval 1 whose signal has not been taken.
    /// A Present on any thread adds to it, under the draw mutex; only
    /// `wait` takes from it, one thread at a time.
    owed: std.atomic.Value(u32) = .init(0),

    /// Waits to go until the one that takes a signal more, 0 when
    /// none is to. A Present at interval 0 sets it, on any thread
    /// under the draw mutex; `wait` counts it down.
    recount_in: std.atomic.Value(u32) = .init(0),

    /// Which wait after frames at interval 0 takes a signal more. By
    /// then a signal of theirs has come if it was going to (the
    /// display takes a frame within a refresh), and a run of frames
    /// that long is output, not a key and its echo.
    pub const recount_after = 5;

    /// How long that wait waits for the signal: a refresh at 60 Hz
    /// and a little. A run that is not behind has none coming, so
    /// this is what one frame of it is held by (and by as much more
    /// as the system's timer makes a wait of this length: 26 ms was
    /// seen). On a display slower than 55 Hz it can end before the
    /// signal of a run that is behind, which then stays behind.
    pub const recount_ms = 18;

    /// The longest the wait for one signal lasts. A signal that does not come within
    /// it is not coming (nothing takes frames while the display is off
    /// or the session is locked), and the frames that go on being drawn
    /// then are this far apart. It is not what paces a frame in the
    /// ordinary case, where the signal comes within a refresh.
    pub const cap_ms = 100;

    /// The most left-over signals one wait takes. The handle holds few;
    /// this only keeps a handle that stayed signalled from holding the
    /// thread.
    const leftover_max = 64;

    /// A frame was presented at `interval`.
    pub fn presented(self: *DisplayWait, interval: api.UINT) void {
        if (interval != 0) {
            _ = self.owed.fetchAdd(1, .monotonic);
        } else {
            self.recount_in.store(recount_after, .monotonic);
        }
    }

    /// A new chain: nothing is owed on its handle.
    pub fn reset(self: *DisplayWait) void {
        self.owed.store(0, .monotonic);
        self.recount_in.store(0, .monotonic);
    }

    /// Wait until the display has taken every frame owed a signal.
    /// `signal.take(ms)` waits up to `ms` for a signal and takes it,
    /// and says whether there was one. Returns whether it did take
    /// them all, and false if it gave up on one at `cap_ms`.
    pub fn wait(self: *DisplayWait, signal: anytype) bool {
        const taken = taken: {
            while (self.owed.load(.monotonic) > 0) {
                if (!signal.take(cap_ms)) {
                    // Given up on. A Present on another thread between
                    // the load and here is forgotten with the rest,
                    // which costs one frame its wait.
                    self.owed.store(0, .monotonic);
                    break :taken false;
                }
                _ = self.owed.fetchSub(1, .monotonic);
            }
            break :taken true;
        };

        // A run of frames that took a signal of a frame presented at
        // interval 0 as its own has one frame queued here that
        // nothing is owed for: this waits for the display to take
        // it. A Present at interval 0 on another thread meanwhile
        // starts the count again. A wait that gave up is not one of
        // the run: the display is taking no frames, and that wait has
        // lasted long enough.
        const left = self.recount_in.load(.monotonic);
        if (taken and left > 0 and self.recount_in.cmpxchgStrong(
            left,
            left - 1,
            .monotonic,
            .monotonic,
        ) == null and left == 1) {
            _ = signal.take(recount_ms);
        }

        for (0..leftover_max) |_| {
            if (!signal.take(0)) break;
        }
        return taken;
    }
};

/// `frame_signal` as `DisplayWait.wait` takes it.
const FrameSignal = struct {
    handle: api.HANDLE,

    pub fn take(self: FrameSignal, ms: u32) bool {
        const kernel32 = internal_os.windows.exp.kernel32;
        return kernel32.WaitForSingleObject(self.handle, ms) == internal_os.windows.WAIT_OBJECT_0;
    }
};

/// Choose whether the frame the render thread is about to draw waits
/// for the display, and say so. Under the draw mutex, before the
/// terminal is read; `waitForDisplay` follows, outside it, if this
/// returns true. A chain that does not wait for the display (`window-
/// vsync = false`), or none, has nothing to wait for; nor has a lost
/// device, whose chain takes no frames and gives no signal.
pub fn paceFrame(self: *D3D11) bool {
    return self.paceFrameAt(awakeNow());
}

fn paceFrameAt(self: *D3D11, now: std.Io.Timestamp) bool {
    if (self.lost or self.frame_signal == null) return false;
    const interval = self.pacing.interval(now);
    self.paced = interval;
    return interval != 0;
}

/// Wait for the display to take the frames it was given (see
/// `DisplayWait`). On the render thread, without the draw mutex.
pub fn waitForDisplay(self: *D3D11) void {
    _ = self.waitForSignals();
}

/// `waitForDisplay`, saying whether every frame owed a signal got one
/// (see `DisplayWait.wait`).
fn waitForSignals(self: *D3D11) bool {
    self.signal_lock.lockUncancelable(global.io());
    defer self.signal_lock.unlock(global.io());
    const handle = self.frame_signal orelse return true;
    return self.display_wait.wait(FrameSignal{ .handle = handle });
}

/// The time on the clock the renderer paces its frames by: time awake,
/// which never steps back.
fn awakeNow() std.Io.Timestamp {
    return .now(global.io(), .awake);
}

/// Whether an adapter is the Microsoft Basic Render Driver, the software
/// rasterizer behind both the WARP driver type and a hardware request
/// made while no GPU driver is loaded.
fn isSoftwareAdapter(desc: *const api.DXGI_ADAPTER_DESC) bool {
    return desc.VendorId == 0x1414 and desc.DeviceId == 0x8c;
}

/// The device is the app's, which holds nothing for Direct3D 11, see
/// `Device`: the renderer creates its own device for its window.
pub fn init(
    alloc: Allocator,
    device: *const Device,
    opts: rendererpkg.Options,
) !D3D11 {
    comptime switch (builtin.target.os.tag) {
        .windows => {},
        else => @compileError("unsupported platform for Direct3D 11"),
    };

    _ = alloc;
    _ = device;

    switch (apprt.runtime) {
        apprt.windows => return initSurface(opts.rt_surface, opts.config.vsync, opts.config.blending),
        // A host owns its window and Ghostty cannot know what its frame
        // draws, so an embedded surface keeps the HWND chain.
        apprt.embedded => {
            const hwnd: api.HWND = switch (opts.rt_surface.platform) {
                .windows => |v| v.hwnd,
                // Platform.init refuses these tags on Windows.
                .macos, .ios => unreachable,
            };
            return initWindow(hwnd, try loadCompiler(), opts.config.vsync, opts.config.blending, .hwnd);
        },
        else => @compileError("unsupported apprt for Direct3D 11"),
    }
}

/// `init` for a terminal of this apprt: its render window, with a
/// composition chain if it was made for a transparent frame.
fn initSurface(surface: *apprt.Surface, vsync: bool, blending: configpkg.Config.AlphaBlending) !D3D11 {
    const target = surface.takeRenderTarget();
    var self = try initWindow(target.hwnd, try loadCompiler(), vsync, blending, if (target.alpha) .composition else .hwnd);
    self.rt_surface = surface;
    self.render_changes = target.changes;
    return self;
}

/// For the apprt's tests: a renderer for `surface`, as `init` makes one
/// with the default config, but with no core to bring it a config.
pub fn testInit(surface: *apprt.Surface) !D3D11 {
    if (comptime !builtin.is_test or RtSurface == void) @compileError("for the Windows apprt's tests");
    return initSurface(surface, true, .native);
}

/// `init` once the window and its chain are known. A composition chain
/// that cannot be made or shown falls back to an HWND chain, with a
/// warning: the terminal then presents opaque, which `presentsAlpha` says
/// from the start, rather than not at all. Its window's frame stays
/// transparent, as do the window's other terminals.
fn initWindow(
    hwnd: api.HWND,
    compile: api.D3DCompileFn,
    vsync: bool,
    blending: configpkg.Config.AlphaBlending,
    chain: Chain,
) !D3D11 {
    var self: D3D11 = .{
        .hwnd = hwnd,
        .compile = compile,
        .vsync = vsync,
        .chain = chain,
        .blending = blending,
        // Set by adopt.
        .device = undefined,
        .context = undefined,
        .swap_chain = undefined,
        .feature_level = undefined,
        .default_sampler = undefined,
        .sync_interval = undefined,
        .present_flags = undefined,
    };
    const gpu = createGpu(hwnd, vsync, chain) catch |err| switch (err) {
        error.D3D11CompositionFailed => gpu: {
            log.warn("no composition swap chain for hwnd={x}; presenting through an HWND chain, opaque", .{@intFromPtr(hwnd)});
            self.chain = .hwnd;
            break :gpu try createGpu(hwnd, vsync, .hwnd);
        },
        else => |e| return e,
    };
    self.adopt(gpu);
    return self;
}

/// The objects that live and die with one device. `init` creates them,
/// and `recoverDevice` creates them again after the device was lost.
const Gpu = struct {
    device: *api.ID3D11Device,
    context: *api.ID3D11DeviceContext,
    swap_chain: *api.IDXGISwapChain1,
    feature_level: api.D3D_FEATURE_LEVEL,
    default_sampler: Sampler,
    sync_interval: api.UINT,
    present_flags: api.UINT,
    info_queue: ?*api.ID3D11InfoQueue,
    software_factory: ?*api.IDXGIFactory2,
    composition: ?Composition,
    frame_signal: ?api.HANDLE,
};

fn adopt(self: *D3D11, gpu: Gpu) void {
    self.device = gpu.device;
    self.context = gpu.context;
    self.swap_chain = gpu.swap_chain;
    self.feature_level = gpu.feature_level;
    self.default_sampler = gpu.default_sampler;
    self.sync_interval = gpu.sync_interval;
    self.present_flags = gpu.present_flags;
    self.info_queue = gpu.info_queue;
    self.software_factory = gpu.software_factory;
    self.composition = gpu.composition;
    {
        self.signal_lock.lockUncancelable(global.io());
        defer self.signal_lock.unlock(global.io());
        assert(self.frame_signal == null);
        self.frame_signal = gpu.frame_signal;
    }
    self.display_wait.reset();
    self.paced = null;
    self.released = false;
    self.chain_hwnd = self.hwnd;
}

/// A device and its immediate context, from `createDevice`.
pub const CreatedDevice = struct {
    device: *api.ID3D11Device,
    context: *api.ID3D11DeviceContext,
    level: api.D3D_FEATURE_LEVEL,
    /// Made on WARP after the hardware adapter failed.
    warp: bool,
    /// The flags it was made with: those asked for, less the debug layer
    /// when that is not installed.
    flags: api.UINT,
};

/// A device at feature level 11_0 on the hardware adapter, or on WARP
/// when that fails, with `flags`. The renderer's and the inspector's
/// windows each make their own.
pub fn createDevice(flags_in: api.UINT) error{D3D11DeviceFailed}!CreatedDevice {
    var flags = flags_in;

    // Only 11_0: asking for 11_1 on an 11.0 runtime fails device creation
    // outright instead of falling back.
    const levels = [_]api.D3D_FEATURE_LEVEL{.@"11_0"};

    var device_ptr: ?*api.ID3D11Device = null;
    var context_ptr: ?*api.ID3D11DeviceContext = null;
    var level: api.D3D_FEATURE_LEVEL = undefined;
    var warp = false;
    var hr = win32.D3D11CreateDevice(
        null,
        .HARDWARE,
        null,
        flags,
        &levels,
        levels.len,
        api.D3D11_SDK_VERSION,
        &device_ptr,
        &level,
        &context_ptr,
    );
    // The debug layer needs the Graphics Tools optional feature; without
    // it device creation reports the SDK component missing, and the device
    // is created again without the layer.
    if (hr == api.DXGI_ERROR_SDK_COMPONENT_MISSING and
        flags & api.D3D11_CREATE_DEVICE_DEBUG != 0)
    {
        log.info("D3D11 debug layer unavailable (Graphics Tools not installed); creating the device without it", .{});
        flags &= ~api.D3D11_CREATE_DEVICE_DEBUG;
        hr = win32.D3D11CreateDevice(
            null,
            .HARDWARE,
            null,
            flags,
            &levels,
            levels.len,
            api.D3D11_SDK_VERSION,
            &device_ptr,
            &level,
            &context_ptr,
        );
    }
    // A driver that stops short of feature level 11_0, or no adapter at
    // all: WARP, the software rasterizer every supported Windows ships,
    // does 11_0. Slow, but a window is drawn rather than none, and the
    // renderer's adapter line then names the Microsoft Basic Render
    // Driver.
    if (api.failed(hr)) {
        log.warn("D3D11CreateDevice on the hardware adapter failed hr=0x{x}; trying WARP", .{@as(u32, @bitCast(hr))});
        warp = true;
        hr = win32.D3D11CreateDevice(
            null,
            .WARP,
            null,
            flags,
            &levels,
            levels.len,
            api.D3D11_SDK_VERSION,
            &device_ptr,
            &level,
            &context_ptr,
        );
    }
    if (api.failed(hr)) {
        log.err("D3D11CreateDevice failed hr=0x{x}", .{@as(u32, @bitCast(hr))});
        return error.D3D11DeviceFailed;
    }
    const device = device_ptr orelse return error.D3D11DeviceFailed;
    errdefer api.release(device);
    const context = context_ptr orelse return error.D3D11DeviceFailed;
    return .{ .device = device, .context = context, .level = level, .warp = warp, .flags = flags };
}

/// Create the device, its immediate context and a swap chain of the kind
/// `chain` names for the window, plus the sampler and debug queue that go
/// with them. Failing to make or show a composition chain is
/// error.D3D11CompositionFailed, after everything made so far is released.
fn createGpu(hwnd: api.HWND, vsync: bool, chain: Chain) !Gpu {
    // BGRA support is required for the B8G8R8A8 swap chain format. Debug
    // builds ask for the debug layer, which `createDevice` drops when it
    // is not installed.
    const made = try createDevice(api.D3D11_CREATE_DEVICE_BGRA_SUPPORT |
        if (builtin.mode == .debug) api.D3D11_CREATE_DEVICE_DEBUG else 0);
    const device = made.device;
    errdefer api.release(device);
    const context = made.context;
    errdefer api.release(context);
    const flags = made.flags;
    const level = made.level;
    const warp = made.warp;
    var hr: api.HRESULT = undefined;

    // The debug layer queues its messages; drainDebugMessages logs them.
    const info_queue: ?*api.ID3D11InfoQueue = if (flags & api.D3D11_CREATE_DEVICE_DEBUG != 0)
        api.queryInterface(device, api.ID3D11InfoQueue) catch null
    else
        null;
    errdefer if (info_queue) |q| api.release(q);

    // The factory that made the adapter that made the device is the one
    // that may create swap chains for it: device -> adapter -> factory.
    const dxgi_device = api.queryInterface(device, api.IDXGIDevice) catch {
        log.err("D3D11 device has no IDXGIDevice interface", .{});
        return error.D3D11DeviceFailed;
    };
    defer api.release(dxgi_device);

    // DXGI lets a device queue up to three frames by default, so a
    // chain that does not wait for the display blocks in Present only
    // once three are queued, and each one shown is a snapshot up to
    // three vblanks old. A latency of one keeps a single frame ahead of
    // the display. The limit belongs to the device, so a recreated
    // device sets it again. A chain that waits for the display sets its
    // own limit (IDXGISwapChain2::SetMaximumFrameLatency, below).
    if (api.queryInterface(dxgi_device, api.IDXGIDevice1)) |dxgi_device1| {
        defer api.release(dxgi_device1);
        hr = dxgi_device1.vtable.SetMaximumFrameLatency(dxgi_device1, 1);
        if (api.failed(hr)) {
            log.warn("SetMaximumFrameLatency failed hr=0x{x}", .{@as(u32, @bitCast(hr))});
        }
    } else |_| {
        log.warn("D3D11 device has no IDXGIDevice1 interface; frame latency stays at the default", .{});
    }

    var adapter_ptr: ?*api.IDXGIAdapter = null;
    hr = dxgi_device.vtable.GetAdapter(dxgi_device, &adapter_ptr);
    const adapter = if (api.succeeded(hr)) adapter_ptr else null;
    const adapter_obj = adapter orelse {
        log.err("IDXGIDevice::GetAdapter failed hr=0x{x}", .{@as(u32, @bitCast(hr))});
        return error.D3D11DeviceFailed;
    };
    defer api.release(adapter_obj);
    var adapter_desc: api.DXGI_ADAPTER_DESC = undefined;
    const described = api.succeeded(adapter_obj.vtable.GetDesc(adapter_obj, &adapter_desc));
    logAdapter(if (described) &adapter_desc else null, level);

    const factory = adapter_obj.getParent(api.IDXGIFactory2) catch {
        log.err("adapter has no IDXGIFactory2 parent; DXGI 1.2 is required", .{});
        return error.D3D11DeviceFailed;
    };

    // A software device may only be standing in for a GPU whose driver is
    // being replaced, and it is never removed when that driver returns.
    // Its factory is kept to ask, every frame, whether the adapters have
    // changed since (see `drawFrameStart`); any other device lets it go.
    const software = warp or (described and isSoftwareAdapter(&adapter_desc));
    const software_factory: ?*api.IDXGIFactory2 = if (software) factory else null;
    defer if (!software) api.release(factory);
    errdefer if (software_factory) |f| api.release(f);

    // The linear, clamping state the other backends give their image
    // textures. Created before the swap chain; see below.
    const default_sampler = try Sampler.init(.{
        .device = device,
        .filter = .MIN_MAG_MIP_LINEAR,
        .address = .CLAMP,
    });
    errdefer default_sampler.deinit();

    // `window-vsync = false` presents without waiting for a vblank. In
    // windowed flip model only tearing unlocks the rate, and DXGI must
    // be asked whether it can tear; without it interval 0 still presents
    // as soon as the queue has room. A composition chain does not ask:
    // tearing shows only when DWM hands a chain the display (independent
    // flip), and a chain it blends with what is behind the window is
    // never handed it.
    const sync_interval: api.UINT = if (vsync) 1 else 0;
    var swap_chain_flags: api.UINT = 0;
    var present_flags: api.UINT = 0;
    // A chain that waits for the display tells when through a handle,
    // and its Present does not wait (see `DisplayWait`).
    if (vsync) swap_chain_flags |= api.DXGI_SWAP_CHAIN_FLAG_FRAME_LATENCY_WAITABLE_OBJECT;
    if (!vsync and chain == .hwnd) tearing: {
        const factory5 = api.queryInterface(factory, api.IDXGIFactory5) catch break :tearing;
        defer api.release(factory5);
        var allow: api.BOOL = 0;
        const check = factory5.vtable.CheckFeatureSupport(
            factory5,
            .PRESENT_ALLOW_TEARING,
            @ptrCast(&allow),
            @sizeOf(api.BOOL),
        );
        if (api.failed(check) or allow == 0) break :tearing;
        swap_chain_flags |= api.DXGI_SWAP_CHAIN_FLAG_ALLOW_TEARING;
        present_flags |= api.DXGI_PRESENT_ALLOW_TEARING;
    }

    var swap_chain_ptr: ?*api.IDXGISwapChain1 = null;
    switch (chain) {
        .hwnd => {
            // Width and height 0 size the chain to the client area. The
            // format is the same either way: the target texture carries
            // the sRGB view when blending is linear and its bytes are
            // copied over as they are.
            const desc: api.DXGI_SWAP_CHAIN_DESC1 = .{
                .Width = 0,
                .Height = 0,
                .Format = .B8G8R8A8_UNORM,
                .Stereo = 0,
                .SampleDesc = .{ .Count = 1, .Quality = 0 },
                .BufferUsage = api.DXGI_USAGE_RENDER_TARGET_OUTPUT,
                .BufferCount = 2,
                .Scaling = .NONE,
                .SwapEffect = .FLIP_DISCARD,
                .AlphaMode = .IGNORE,
                .Flags = swap_chain_flags,
            };
            hr = factory.vtable.CreateSwapChainForHwnd(
                factory,
                api.unknown(device),
                hwnd,
                &desc,
                null,
                null,
                &swap_chain_ptr,
            );
            if (api.failed(hr)) {
                log.err("CreateSwapChainForHwnd failed hwnd={x} hr=0x{x}", .{
                    @intFromPtr(hwnd),
                    @as(u32, @bitCast(hr)),
                });
                return error.D3D11SwapChainFailed;
            }
        },
        .composition => {
            // A composition chain has no window to take its size from:
            // it starts at the client area's (at least 1x1, which DXGI
            // requires) and `present` resizes it to each target, as it
            // does an HWND chain. FLIP_SEQUENTIAL and STRETCH are what
            // CreateSwapChainForComposition accepts on Windows 8. The
            // target's colours are premultiplied, which is what DWM is
            // told here.
            var rc: win32.RECT = undefined;
            const sized = win32.GetClientRect(hwnd, &rc).toBool();
            const desc: api.DXGI_SWAP_CHAIN_DESC1 = .{
                .Width = if (sized) @intCast(@max(1, rc.right - rc.left)) else 1,
                .Height = if (sized) @intCast(@max(1, rc.bottom - rc.top)) else 1,
                .Format = .B8G8R8A8_UNORM,
                .Stereo = 0,
                .SampleDesc = .{ .Count = 1, .Quality = 0 },
                .BufferUsage = api.DXGI_USAGE_RENDER_TARGET_OUTPUT,
                .BufferCount = 2,
                .Scaling = .STRETCH,
                .SwapEffect = .FLIP_SEQUENTIAL,
                .AlphaMode = .PREMULTIPLIED,
                .Flags = swap_chain_flags,
            };
            hr = factory.vtable.CreateSwapChainForComposition(
                factory,
                api.unknown(device),
                &desc,
                null,
                &swap_chain_ptr,
            );
            if (api.failed(hr)) {
                log.warn("CreateSwapChainForComposition failed hwnd={x} {d}x{d} hr=0x{x}", .{
                    @intFromPtr(hwnd),
                    desc.Width,
                    desc.Height,
                    @as(u32, @bitCast(hr)),
                });
                return error.D3D11CompositionFailed;
            }
        },
    }
    const swap_chain = swap_chain_ptr orelse return error.D3D11SwapChainFailed;
    // The chain was made a moment ago and can still be released here,
    // until DXGI is told of the window below.
    errdefer api.release(swap_chain);

    // The handle `waitForDisplay` waits on, and one frame queued at
    // most, which for a chain made with this flag is the chain's to
    // say and not the device's. Without the handle nothing would pace
    // the chain, so it is not kept. IDXGISwapChain2 is there on every
    // Windows from 8.1.
    const frame_signal: ?api.HANDLE = if (vsync) signal: {
        const chain2 = api.queryInterface(swap_chain, api.IDXGISwapChain2) catch {
            log.warn("swap chain has no IDXGISwapChain2 interface", .{});
            return error.D3D11SwapChainFailed;
        };
        defer api.release(chain2);
        hr = chain2.vtable.SetMaximumFrameLatency(chain2, 1);
        if (api.failed(hr)) {
            log.warn("IDXGISwapChain2::SetMaximumFrameLatency failed hr=0x{x}", .{@as(u32, @bitCast(hr))});
        }
        break :signal chain2.vtable.GetFrameLatencyWaitableObject(chain2) orelse {
            log.warn("swap chain has no frame latency handle", .{});
            return error.D3D11SwapChainFailed;
        };
    } else null;
    errdefer if (frame_signal) |h| {
        _ = internal_os.windows.exp.kernel32.CloseHandle(h);
    };

    // A composition chain is shown by binding it to the window. It has no
    // window of its own, so DXGI never takes it full-screen.
    const composition: ?Composition = switch (chain) {
        .hwnd => null,
        .composition => try Composition.bind(dxgi_device, hwnd, swap_chain),
    };
    // Nothing after this may fail: DXGI may already have taken an HWND
    // chain full-screen, and only `releaseGpu` releases one safely.
    errdefer comptime unreachable;

    // DXGI would otherwise watch the window for Alt+Enter and window
    // changes on the app's behalf; the apprt or the host handles those.
    hr = factory.makeWindowAssociation(
        hwnd,
        api.DXGI_MWA_NO_ALT_ENTER | api.DXGI_MWA_NO_WINDOW_CHANGES,
    );
    if (api.failed(hr)) {
        log.warn("MakeWindowAssociation failed hr=0x{x}", .{@as(u32, @bitCast(hr))});
    }

    switch (chain) {
        .hwnd => log.info("D3D11 swap chain created hwnd={x} format=B8G8R8A8_UNORM buffers=2 flip_discard sync_interval={d} tearing={}", .{
            @intFromPtr(hwnd),
            sync_interval,
            present_flags & api.DXGI_PRESENT_ALLOW_TEARING != 0,
        }),
        .composition => log.info("D3D11 composition swap chain created hwnd={x} format=B8G8R8A8_UNORM buffers=2 flip_sequential premultiplied sync_interval={d}", .{
            @intFromPtr(hwnd),
            sync_interval,
        }),
    }

    return .{
        .device = device,
        .context = context,
        .swap_chain = swap_chain,
        .feature_level = level,
        .default_sampler = default_sampler,
        .sync_interval = sync_interval,
        .present_flags = present_flags,
        .info_queue = info_queue,
        .software_factory = software_factory,
        .composition = composition,
        .frame_signal = frame_signal,
    };
}

/// The DirectComposition objects that show a composition chain on its
/// window: a device on the D3D device's DXGI device, a target on the
/// window, above its child windows, and one visual whose content is the
/// chain. A window takes one target of each kind, so `releaseGpu` releases
/// these before `recoverDevice` binds a new chain.
const Composition = struct {
    device: *api.IDCompositionDevice,
    target: *api.IDCompositionTarget,
    visual: *api.IDCompositionVisual,

    fn release(self: Composition) void {
        api.release(self.visual);
        api.release(self.target);
        api.release(self.device);
    }

    /// dcomp.dll is loaded like d3dcompiler_47.dll (see `loadCompiler`),
    /// but only for a composition chain, and every failure is the
    /// fallback's error rather than surface creation's. Loaded at every
    /// bind, a new chain's or a recovered device's, as the compiler is at
    /// every init: after the first, LoadLibraryExW finds the module loaded
    /// and raises its reference count, which nothing lowers.
    fn bind(
        dxgi_device: *api.IDXGIDevice,
        hwnd: api.HWND,
        swap_chain: *api.IDXGISwapChain1,
    ) error{D3D11CompositionFailed}!Composition {
        const name = std.unicode.utf8ToUtf16LeStringLiteral("dcomp.dll");
        const module = internal_os.windows.exp.kernel32.LoadLibraryExW(
            name,
            null,
            internal_os.windows.LOAD_LIBRARY_SEARCH_SYSTEM32,
        ) orelse {
            log.warn("dcomp.dll could not be loaded err={}", .{std.os.windows.GetLastError()});
            return error.D3D11CompositionFailed;
        };
        const proc = internal_os.windows.exp.kernel32.GetProcAddress(module, "DCompositionCreateDevice") orelse {
            log.warn("dcomp.dll has no DCompositionCreateDevice export err={}", .{std.os.windows.GetLastError()});
            return error.D3D11CompositionFailed;
        };
        const create: api.DCompositionCreateDeviceFn = @ptrCast(@alignCast(proc));

        var device_ptr: ?*anyopaque = null;
        var hr = create(dxgi_device, &api.IDCompositionDevice.IID, &device_ptr);
        if (api.failed(hr) or device_ptr == null) {
            log.warn("DCompositionCreateDevice failed hr=0x{x}", .{@as(u32, @bitCast(hr))});
            return error.D3D11CompositionFailed;
        }
        const device: *api.IDCompositionDevice = @ptrCast(@alignCast(device_ptr.?));
        errdefer api.release(device);

        var target_ptr: ?*api.IDCompositionTarget = null;
        hr = device.vtable.CreateTargetForHwnd(device, hwnd, 1, &target_ptr);
        const target = (if (api.succeeded(hr)) target_ptr else null) orelse {
            log.warn("IDCompositionDevice::CreateTargetForHwnd failed hwnd={x} hr=0x{x}", .{ @intFromPtr(hwnd), @as(u32, @bitCast(hr)) });
            return error.D3D11CompositionFailed;
        };
        errdefer api.release(target);

        var visual_ptr: ?*api.IDCompositionVisual = null;
        hr = device.vtable.CreateVisual(device, &visual_ptr);
        const visual = (if (api.succeeded(hr)) visual_ptr else null) orelse {
            log.warn("IDCompositionDevice::CreateVisual failed hr=0x{x}", .{@as(u32, @bitCast(hr))});
            return error.D3D11CompositionFailed;
        };
        errdefer api.release(visual);

        hr = visual.vtable.SetContent(visual, api.unknown(swap_chain));
        if (api.failed(hr)) {
            log.warn("IDCompositionVisual::SetContent failed hr=0x{x}", .{@as(u32, @bitCast(hr))});
            return error.D3D11CompositionFailed;
        }
        hr = target.vtable.SetRoot(target, visual);
        if (api.failed(hr)) {
            log.warn("IDCompositionTarget::SetRoot failed hr=0x{x}", .{@as(u32, @bitCast(hr))});
            return error.D3D11CompositionFailed;
        }
        hr = device.vtable.Commit(device);
        if (api.failed(hr)) {
            log.warn("IDCompositionDevice::Commit failed hr=0x{x}", .{@as(u32, @bitCast(hr))});
            return error.D3D11CompositionFailed;
        }
        return .{ .device = device, .target = target, .visual = visual };
    }
};

/// d3dcompiler_47.dll is loaded by hand rather than linked so that its
/// absence is an error this function can report. It is searched for in
/// System32 only, with its dependencies: it is not a KnownDLL, so a bare
/// name would search the application directory first, and in an embedding
/// host that is the host's directory. A module of that name the process
/// already loaded is used as it is, wherever it came from; a WinUI 3 host
/// loads one before the first surface (see ghostty_platform_windows_s in
/// ghostty.h). The module is never freed: LoadLibrary counts references,
/// and every surface in the process shares it, as does the inspector's
/// ImGui backend (apprt/windows/imgui.zig).
pub fn loadCompiler() error{D3DCompilerMissing}!api.D3DCompileFn {
    const name = std.unicode.utf8ToUtf16LeStringLiteral("d3dcompiler_47.dll");
    const module = internal_os.windows.exp.kernel32.LoadLibraryExW(
        name,
        null,
        internal_os.windows.LOAD_LIBRARY_SEARCH_SYSTEM32,
    ) orelse {
        log.err("d3dcompiler_47.dll could not be loaded err={}", .{std.os.windows.GetLastError()});
        return error.D3DCompilerMissing;
    };
    const proc = internal_os.windows.exp.kernel32.GetProcAddress(module, "D3DCompile") orelse {
        log.err("d3dcompiler_47.dll has no D3DCompile export err={}", .{std.os.windows.GetLastError()});
        return error.D3DCompilerMissing;
    };
    return @ptrCast(@alignCast(proc));
}

fn logAdapter(adapter_desc: ?*const api.DXGI_ADAPTER_DESC, level: api.D3D_FEATURE_LEVEL) void {
    const desc = adapter_desc orelse {
        log.info("D3D11 device feature_level=0x{x} (adapter description unavailable)", .{@backingInt(level)});
        return;
    };
    const len = std.mem.indexOfScalar(u16, &desc.Description, 0) orelse desc.Description.len;
    var name_buf: [desc.Description.len * 3]u8 = undefined;
    const name: []const u8 = if (std.unicode.utf16LeToUtf8(&name_buf, desc.Description[0..len])) |n|
        name_buf[0..n]
    else |_|
        "(undecodable)";
    log.info("D3D11 adapter={s} vendor=0x{x} device=0x{x} feature_level=0x{x} dedicated_vram={d}MiB", .{
        name,
        desc.VendorId,
        desc.DeviceId,
        @backingInt(level),
        desc.DedicatedVideoMemory / (1024 * 1024),
    });
}

/// Main thread, after the render thread has been joined and has released
/// every GPU resource. Nothing waits on the draw mutex any more, so a
/// chain in full-screen leaves it here.
pub fn deinit(self: *D3D11) void {
    self.releaseGpu();
    self.drawFrameUnlocked();
}

/// Release the device and everything created with it. The handle a
/// frame waits on is closed first, under `signal_lock`, so a wait on it
/// ends before the chain goes. Then the composition objects (the visual
/// holds the chain), then the swap chain, then the context and device; nothing else references the back buffer
/// at this point. A chain in full-screen is kept instead, see
/// `fullscreen_chain`. Nothing to do when a failed recovery already
/// released them.
fn releaseGpu(self: *D3D11) void {
    if (self.released) return;
    self.released = true;
    self.context.vtable.ClearState(self.context);
    self.context.vtable.Flush(self.context);
    self.default_sampler.deinit();
    {
        // The handle is the chain's signal and goes with it; a wait on
        // it ends first (`signal_lock`), which is not long (see
        // `DisplayWait.cap_ms` and `recount_ms`).
        self.signal_lock.lockUncancelable(global.io());
        defer self.signal_lock.unlock(global.io());
        if (self.frame_signal) |h| _ = internal_os.windows.exp.kernel32.CloseHandle(h);
        self.frame_signal = null;
    }
    if (self.composition) |c| c.release();
    self.composition = null;
    if (isFullscreen(self.swap_chain)) {
        assert(self.fullscreen_chain == null);
        self.fullscreen_chain = self.swap_chain;
    } else {
        api.release(self.swap_chain);
        self.chain_hwnd = null;
    }
    api.release(self.context);
    if (self.info_queue) |q| api.release(q);
    if (self.software_factory) |f| api.release(f);
    api.release(self.device);
}

/// Called by the generic renderer under the draw mutex after it released
/// the surface's GPU resources, as it does when the surface is hidden.
/// The immediate context still binds the last frame's target, buffers
/// and views, which keeps them alive, and D3D11 destroys a released
/// object only at the next flush ("Deferred Destruction Issues with Flip
/// Presentation Swap Chains" in the ID3D11DeviceContext::Flush docs). A
/// hidden surface draws nothing, so without this the memory stays
/// allocated until it is shown again. Unbind everything and flush, as
/// `releaseGpu` does, so it is freed now. Between the two, a hidden
/// window's swap chain gives up its buffers as well (`shrinkHiddenChain`).
/// Nothing to do when the device is already released.
pub fn gpuResourcesReleased(self: *D3D11) void {
    if (self.released) return;
    self.context.vtable.ClearState(self.context);
    self.shrinkHiddenChain();
    self.context.vtable.Flush(self.context);
}

/// The width and height a hidden window's swap chain is resized to.
const hidden_chain_size: api.UINT = 1;

/// Resize the swap chain of a hidden window to one pixel, so that the
/// caller's flush frees its buffers. A flip model chain holds two the
/// size of the window, and nothing draws to those of a hidden window or
/// shows them: the Win32 runtime hides the terminals of every tab but the
/// selected one, those a zoomed split covers, and the frame of a quick
/// terminal that is put away. The caller cleared the pipeline state, so
/// nothing holds a back buffer, which ResizeBuffers requires. `present`
/// resizes the chain to each frame's target, so the first frame after
/// the window is shown brings the buffers back.
///
/// The resized chain is not presented. The window then keeps showing the
/// frame it was last given until its next one, as it does with the
/// buffers kept; presenting would leave it blank until then.
///
/// Only a hidden window. The generic renderer also releases its resources
/// for a surface that cannot be seen though its window is shown (a
/// minimized or cloaked frame, a locked session), and the system goes on
/// drawing such a window, in a thumbnail for one, so those keep their
/// buffers. A chain DXGI has in full-screen is not resized either: the
/// renderer never asks for that state and only gets out of it
/// (`fullscreen_chain`).
///
/// A lost device is left to recovery, which makes a new chain.
fn shrinkHiddenChain(self: *D3D11) void {
    if (self.lost) return;
    const hwnd = self.chain_hwnd orelse return;
    if (win32.IsWindowVisible(hwnd).toBool()) return;
    if (isFullscreen(self.swap_chain)) return;

    var desc: api.DXGI_SWAP_CHAIN_DESC1 = undefined;
    if (api.failed(self.swap_chain.getDesc1(&desc))) return;
    if (desc.Width == hidden_chain_size and desc.Height == hidden_chain_size) return;

    if (builtin.is_test) test_hidden_resizes += 1;
    const hr = self.swap_chain.resizeBuffers(0, hidden_chain_size, hidden_chain_size, .UNKNOWN, desc.Flags);
    if (api.failed(hr)) {
        // The chain keeps its buffers, and the next frame's present
        // resizes it as usual. A device that was removed is found by
        // that frame.
        log.warn("ResizeBuffers of a hidden window's chain failed hwnd={x} hr=0x{x}", .{
            @intFromPtr(hwnd), @as(u32, @bitCast(hr)),
        });
        return;
    }
    log.debug("swap chain of hidden window hwnd={x} resized from {d}x{d} to {d}x{d}", .{
        @intFromPtr(hwnd), desc.Width, desc.Height, hidden_chain_size, hidden_chain_size,
    });
}

/// For tests: the times `shrinkHiddenChain` asked for a chain to be
/// resized.
var test_hidden_resizes: usize = 0;

/// Whether DXGI has the chain in full-screen. A state that cannot be read
/// is taken as windowed. This only reads the state; it sends the window
/// no messages.
fn isFullscreen(swap_chain: *api.IDXGISwapChain1) bool {
    var fullscreen: api.BOOL = 0;
    if (api.failed(swap_chain.getFullscreenState(&fullscreen))) return false;
    return fullscreen != 0;
}

/// Leave full-screen and release the chain `releaseGpu` kept, if any.
/// Called by the generic renderer after every frame the render thread
/// drew, once the draw mutex is released, and by `deinit`. A chain that
/// cannot leave full-screen is kept, and recovery waits for it.
pub fn drawFrameUnlocked(self: *D3D11) void {
    // An interval chosen for a frame that was not presented (nothing to
    // redraw, a stale size) is not the next frame's.
    self.paced = null;
    const swap_chain = self.fullscreen_chain orelse return;
    const hr = swap_chain.setFullscreenState(0);
    if (api.failed(hr) or isFullscreen(swap_chain)) {
        log.warn("SetFullscreenState(FALSE) failed hr=0x{x}; retrying in {d}ms", .{
            @as(u32, @bitCast(hr)),
            recovery_retry_ms,
        });
        self.recovery.failed(.now(global.io(), .awake));
        return;
    }
    api.release(swap_chain);
    self.fullscreen_chain = null;
    self.chain_hwnd = null;
}

/// Follow the terminal to the render window and kind of chain it now
/// asks for (`Surface.renderTarget`): a terminal whose frame turns
/// transparent gets a new render window, since the one it has kept the
/// HWND chain's last frame (RenderWindow.zig), and one turning opaque
/// keeps its window and changes the chain. Either way the device is
/// treated as lost, so the next frame releases everything and
/// `recoverDevice` builds it again for the new target, the path a GPU
/// reset takes. generic.zig calls this from `changeConfig`, which the
/// terminal sends after it changed the target, before it asks
/// `presentsAlpha`; and `drawFrameStart` when the target changed with
/// no config to bring it. Under the draw mutex.
pub fn followWindow(self: *D3D11) void {
    if (comptime RtSurface == void) return;
    const surface = self.rt_surface orelse return;
    // The target is as it was at the last follow: keep the chain, one
    // that fell back to an HWND chain too (`recoverDevice`). A
    // composition chain made later on the window that chain presented
    // to would show its last frame (RenderWindow.zig), so only a new
    // target, which a turn to transparent makes on a new window, ends
    // the fallback.
    if (surface.render_changes.load(.acquire) == self.render_changes) return;
    const target = surface.takeRenderTarget();
    self.render_changes = target.changes;
    self.follow(target.hwnd, if (target.alpha) .composition else .hwnd);
}

/// `followWindow` once the target is known.
fn follow(self: *D3D11, hwnd: api.HWND, chain: Chain) void {
    if (hwnd == self.hwnd and chain == self.chain) return;
    if (hwnd != self.hwnd) {
        // The window left holds the live chain while `left` still waits
        // on a hand-back the terminal could not take: try that one again
        // first, to free the slot.
        if (self.left != null and self.chain_hwnd == self.hwnd) self.handBackLeft();
        if (self.left == null) {
            // The old chain is on this one until recovery releases it.
            self.left = self.hwnd;
        } else if (self.chain_hwnd == self.hwnd) {
            // Still taken, and handing this one back would have the
            // terminal destroy it under the chain: kept by its terminal
            // until it closes.
            log.warn("a render window holding the chain stays until its terminal closes hwnd={x}", .{@intFromPtr(self.hwnd)});
        } else if (!self.handBack(self.hwnd)) {
            // Followed twice before a frame: this one, between the two,
            // never had a chain. Kept by its terminal until it closes if
            // the terminal cannot be told, with `left` taken.
            log.warn("a render window stays until its terminal closes hwnd={x}", .{@intFromPtr(self.hwnd)});
        }
    }
    log.info("following the terminal old_hwnd={x} hwnd={x} old_chain={t} chain={t}", .{
        @intFromPtr(self.hwnd), @intFromPtr(hwnd), self.chain, chain,
    });
    self.hwnd = hwnd;
    self.chain = chain;
    self.following = true;
    self.lost = true;
    // Not a failure to wait out: the next frame rebuilds.
    self.recovery.succeeded();
}

/// Give a render window this renderer left back to its terminal to
/// destroy (`Surface.renderLeft`); whether the terminal was told. The
/// tests' bare windows are recorded in `test_handed_back` instead, and
/// refused while `test_hand_back_fails`, or when `test_hand_back_refused`.
fn handBack(self: *D3D11, old: api.HWND) bool {
    if (comptime RtSurface != void) if (self.rt_surface) |surface| return surface.renderLeft(old);
    if (builtin.is_test) {
        if (test_hand_back_fails or test_hand_back_refused == old) return false;
        test_handed_back = old;
    }
    return true;
}

var test_handed_back: ?api.HWND = null;
var test_hand_back_fails = false;
var test_hand_back_refused: ?api.HWND = null;

/// Whether the device was lost since the last frame. The generic renderer
/// asks at the start of every frame and, when so, releases everything it
/// created on the device before calling `recoverDevice`.
pub fn deviceLost(self: *const D3D11) bool {
    return self.lost;
}

/// Milliseconds until `recoverDevice` would try to replace a lost device,
/// zero if the next frame would, or null while the device is healthy. The
/// generic renderer's animationWake schedules a frame by it, since nothing
/// else draws an idle surface. That runs on the render thread without the
/// draw mutex, which a frame drawn on another thread holds while it writes
/// this state; a stale answer only moves one wake.
pub fn recoveryDelayMs(self: *const D3D11) ?u64 {
    if (!self.lost) return null;
    return self.recovery.delayMs(.now(global.io(), .awake));
}

/// Replace a lost device: release it with everything created on it, and
/// create them again for the window and kind of chain kept, the same as
/// before unless `followWindow` changed them. Under the draw mutex, on
/// the thread drawing the frame, after the generic renderer released its
/// own resources. On failure the device stays lost, the caller draws
/// nothing, and the first frame after `recovery_retry_ms` tries again.
/// A composition chain that cannot be made is such a failure after a
/// device loss, which may be passing, but falls back to an HWND chain
/// after `followWindow`, as at init; generic.zig asks `presentsAlpha`
/// again after a recovery either way.
pub fn recoverDevice(self: *D3D11) !void {
    assert(self.lost);
    self.releaseGpu();
    const now: std.Io.Timestamp = .now(global.io(), .awake);
    if (self.recovery.delayMs(now) > 0) return error.DeviceLost;
    if (self.fullscreen_chain != null) return error.DeviceLost;
    const gpu = createGpu(self.hwnd, self.vsync, self.chain) catch |first| gpu: {
        var err = first;
        if (err == error.D3D11CompositionFailed and self.following) {
            log.warn("no composition swap chain for hwnd={x}; presenting through an HWND chain, opaque", .{@intFromPtr(self.hwnd)});
            self.chain = .hwnd;
            if (createGpu(self.hwnd, self.vsync, .hwnd)) |g| break :gpu g else |e| err = e;
        }
        self.recovery.failed(now);
        // Retried, so a warning: a test that drives this path would fail
        // on an error-level line.
        log.warn("D3D11 device recovery failed err={}; retrying in {d}ms", .{ err, recovery_retry_ms });
        return err;
    };
    self.adopt(gpu);

    // An Alt+Enter dispatched before createGpu made the window
    // association took this chain full-screen. Give it up for the
    // generic renderer to leave full-screen after the draw mutex, and
    // create the next one on the following frame.
    if (isFullscreen(self.swap_chain)) {
        log.warn("new D3D11 swap chain is in full-screen; creating another hwnd={x}", .{@intFromPtr(self.hwnd)});
        self.releaseGpu();
        return error.DeviceLost;
    }

    self.recovery.succeeded();
    self.lost = false;
    self.following = false;
    log.info("D3D11 device recovered hwnd={x}", .{@intFromPtr(self.hwnd)});

    // The old chain was released with the old device: the window it
    // was on can go.
    self.handBackLeft();
}

/// Hand `left` back (`handBack`), keeping it to try again at the next
/// frame if the terminal cannot be told.
fn handBackLeft(self: *D3D11) void {
    const old = self.left orelse return;
    if (self.handBack(old)) self.left = null;
}

/// A device on the software rasterizer is given up once the adapters
/// change, so that the generic renderer, which asks `deviceLost` next,
/// replaces it with one on the GPU that arrived. If none did, the
/// replacement is software again and its own factory is current.
pub fn drawFrameStart(self: *D3D11) void {
    // A terminal whose target changed with no config to say so (one
    // that failed to reach the renderer) is followed all the same.
    if (comptime RtSurface != void) if (self.rt_surface) |surface| {
        if (surface.render_changes.load(.acquire) != self.render_changes) self.followWindow();
    };
    if (self.lost) return;
    // A window the terminal could not be told of at the recovery.
    self.handBackLeft();
    const factory = self.software_factory orelse return;
    if (factory.isCurrent()) return;
    log.info("graphics adapters changed; replacing the software device hwnd={x}", .{@intFromPtr(self.hwnd)});
    self.lost = true;
}

/// A removed device fails every object created on it, so a frame that
/// had to create one (a resize, a larger buffer, a new atlas) fails
/// before `present` can see the removal. Ask the device itself at the end
/// of every frame, however it ended, so the next one recovers.
pub fn drawFrameEnd(self: *D3D11) void {
    if (self.lost) return;
    const reason = self.device.vtable.GetDeviceRemovedReason(self.device);
    if (api.succeeded(reason)) return;
    log.err("D3D11 device lost reason=0x{x}", .{@as(u32, @bitCast(reason))});
    self.lost = true;
}

/// The `.resize` message is the only way the apprt's size reaches this
/// backend, so it is cached here and answered by `surfaceSize`. Sizing
/// frames from the client rectangle instead would let a frame disagree with
/// the grid the core laid out for the last `.resize`; `present` reads it only
/// to drop frames that no longer match.
pub fn setViewport(self: *D3D11, width: u32, height: u32) void {
    self.size = .{ .width = width, .height = height };
}

/// The cached `.resize` size, except that a client area collapsed to zero
/// width or height answers 0x0 so the generic renderer skips the frame
/// before any work, as Metal does by reading its layer's bounds. Zero-size
/// reports never arrive as a `.resize` (they would reflow the grid), so the
/// collapse is read live; like `present`, this runs under the draw mutex on
/// whichever thread draws, and GetClientRect only reads window state.
pub fn surfaceSize(self: *const D3D11) !struct { width: u32, height: u32 } {
    var rc: win32.RECT = undefined;
    if (win32.GetClientRect(self.hwnd, &rc).toBool() and
        (rc.right <= rc.left or rc.bottom <= rc.top))
    {
        return .{ .width = 0, .height = 0 };
    }
    return .{
        .width = @min(self.size.width, max_texture_dimension),
        .height = @min(self.size.height, max_texture_dimension),
    };
}

pub fn initShaders(
    self: *const D3D11,
    alloc: Allocator,
    custom_shaders: []const [:0]const u8,
) !shaders.Shaders {
    return try shaders.Shaders.init(
        alloc,
        self.device,
        self.compile,
        &ShaderCache.process,
        custom_shaders,
        self.targetFormat(),
    );
}

/// An `_SRGB` render target view makes the GPU gamma encode after
/// blending, which is what linear alpha blending needs; the bytes it stores
/// are then presented as they are.
fn targetFormat(self: *const D3D11) api.DXGI_FORMAT {
    return if (self.blending.isLinear())
        .B8G8R8A8_UNORM_SRGB
    else
        .B8G8R8A8_UNORM;
}

pub fn initTarget(self: *const D3D11, width: usize, height: usize) !Target {
    return Target.init(.{
        .device = self.device,
        .format = self.targetFormat(),
        .width = width,
        .height = height,
    });
}

pub const PresentError = error{
    /// The device was removed or reset; the frame is unhealthy.
    DeviceLost,
    /// Any other failure. The frame itself was fine.
    PresentFailed,
    /// The client area has another size than the frame, which was dropped.
    StaleSize,
};

/// A copy of a frame, asked for and then made.
const Wanted = struct {
    alloc: Allocator,
    /// Its size as a part of the frame's, at most 1.
    scale: f32,
    /// Whether the frame is presented as well.
    show: bool,
    copy: ?ExportedFrame = null,
};

/// Have the next frame the render thread draws copied, for `takeExport`.
/// It is presented only if `show`: presenting one for a hidden window
/// would give its chain the buffers back that `shrinkHiddenChain` took.
pub fn exportNext(self: *D3D11, alloc: Allocator, scale: f32, show: bool) void {
    assert(self.wanted == null);
    self.wanted = .{ .alloc = alloc, .scale = scale, .show = show };
}

/// The copy, which is the caller's to free, and an end to asking for it.
/// Null if no frame was drawn, or it could not be copied.
pub fn takeExport(self: *D3D11) ?ExportedFrame {
    defer self.wanted = null;
    return (self.wanted orelse return null).copy;
}

/// Copy a finished target to the back buffer and present it, from
/// `Frame.complete` under the draw mutex: usually on the render thread,
/// but on the apprt's or host's thread when it draws through
/// `Surface.draw`.
///
/// Frames rendered at a size the client area no longer has are dropped, as
/// Metal does: during a drag the client rectangle runs ahead of the
/// renderer's `.resize` message, and stretching the old frame would show a
/// smeared grid. Under the Win32 runtime the WM_SIZE that made the sizes
/// differ already queued a `.resize` and a wakeup, so a matching frame
/// follows. Under the embedded runtime nothing in ghostty sees WM_SIZE: the
/// host must report the new size with ghostty_surface_set_size, and if it
/// never does every frame is dropped, so a long run of drops is logged once
/// as a warning. A client area of zero width or height needs no report, so
/// its drops do not count toward that run. `StaleFrames.frame` makes these
/// calls. GetClientRect only reads window state, so it is safe from
/// whichever thread draws, including while the window's thread sits in a
/// modal size loop.
///
/// The swap chain follows the target's size here rather than in
/// `setViewport`, so every reference to a back buffer lives inside this
/// function and ResizeBuffers never finds one outstanding.
///
/// `background` is the terminal's background colour, red, green and blue,
/// which an HWND chain is given to fill the window with wherever its
/// buffers do not reach (`matchBackground`).
///
/// `sync` is true for a frame drawn outside the render thread's loop,
/// which no interval was chosen for (`paceFrame`).
pub fn present(self: *D3D11, target: Target, background: [3]u8, sync: bool) PresentError!void {
    if (self.lost) return error.DeviceLost;

    // A sync frame is drawn for the window, maybe on another thread, so
    // the copy is left to the one it was asked for. One that cannot be
    // made is only missing: if the device is lost, `drawFrameEnd` finds out.
    if (!sync) if (self.wanted) |*wanted| {
        if (ExportedFrame.init(wanted.alloc, .{
            .device = self.device,
            .context = self.context,
            .target = target,
            .scale = wanted.scale,
            .behind = if (self.presentsAlpha()) .{
                .color = .{ background[2], background[1], background[0] },
                .linear = self.blending.isLinear(),
            } else null,
        })) |copy| {
            if (wanted.copy) |*old| old.deinit();
            wanted.copy = copy;
        } else |err| log.warn("cannot copy a frame hwnd={x} err={}", .{ @intFromPtr(self.hwnd), err });
        if (!wanted.show) return self.drainDebugMessages();
    };

    // Targets are at most max_texture_dimension on a side. A client area
    // that cannot be read is taken to match the target.
    const tw: i64 = @intCast(target.width);
    const th: i64 = @intCast(target.height);
    var rc: win32.RECT = undefined;
    const cw: i64, const ch: i64 = if (win32.GetClientRect(self.hwnd, &rc).toBool())
        .{ rc.right - rc.left, rc.bottom - rc.top }
    else
        .{ tw, th };
    switch (self.stale.frame(cw, ch, tw, th)) {
        .present => {},
        .drop => return error.StaleSize,
        .drop_warn => {
            log.warn(
                "present hwnd={x}: {d} frames in a row rendered at {d}x{d} for a {d}x{d} client area were dropped; an embedding host must report the client size with ghostty_surface_set_size",
                .{ @intFromPtr(self.hwnd), stale_warn_after, target.width, target.height, cw, ch },
            );
            return error.StaleSize;
        },
    }

    const w: api.UINT = @intCast(target.width);
    const h: api.UINT = @intCast(target.height);

    var desc: api.DXGI_SWAP_CHAIN_DESC1 = undefined;
    if (api.succeeded(self.swap_chain.getDesc1(&desc)) and
        (desc.Width != w or desc.Height != h))
    {
        // The pipeline state may still name the previous back buffer's
        // views; the pass that follows binds its own.
        self.context.vtable.ClearState(self.context);
        const hr = self.swap_chain.resizeBuffers(0, w, h, .UNKNOWN, desc.Flags);
        if (api.failed(hr)) {
            log.warn("ResizeBuffers to {d}x{d} failed hr=0x{x}", .{ w, h, @as(u32, @bitCast(hr)) });
            return self.presentError(hr);
        }
        log.debug("swap chain resized to {d}x{d}", .{ w, h });
    }

    if (self.chain == .hwnd) self.matchBackground(background);

    const back = self.swap_chain.getBuffer(0, api.ID3D11Texture2D) catch {
        log.warn("swap chain back buffer unavailable", .{});
        return error.PresentFailed;
    };
    defer api.release(back);

    // A whole-resource copy between two B8G8R8A8 textures; the sRGB view
    // on the target changes nothing about the bytes.
    self.context.vtable.CopyResource(self.context, back.resource(), target.texture.resource());

    // With vsync on, the render thread's frame goes out at the interval
    // `paceFrame` chose for it, having waited for the display already
    // if that is 1: Present itself returns at once on such a chain. A
    // frame nothing chose an interval for (a sync one, which may be on
    // another thread while the render thread waits with its own choice
    // made) has not waited, so it takes the place of a queued frame
    // rather than queue behind it. With vsync off none waits.
    const chosen: ?api.UINT = chosen: {
        if (sync) break :chosen null;
        defer self.paced = null;
        break :chosen self.paced;
    };
    const interval: api.UINT = if (self.sync_interval == 0) 0 else chosen orelse 0;
    const hr = self.swap_chain.present(interval, self.present_flags);
    if (self.sync_interval != 0) {
        // A Present that failed queued no frame, so no signal follows.
        if (api.succeeded(hr)) self.display_wait.presented(interval);
        self.pacing.presented(awakeNow(), chosen);
    }
    self.drainDebugMessages();
    self.present_count += 1;
    if (self.present_count == 1) {
        log.info("first present hwnd={x} {d}x{d}", .{ @intFromPtr(self.hwnd), w, h });
    }
    if (api.failed(hr)) {
        log.warn("Present failed hwnd={x} hr=0x{x}", .{ @intFromPtr(self.hwnd), @as(u32, @bitCast(hr)) });
        return self.presentError(hr);
    }
}

/// The chain's background colour, as bytes; null if DXGI will not say.
fn chainBackground(self: *const D3D11) ?[3]u8 {
    var c: api.DXGI_RGBA = undefined;
    if (api.failed(self.swap_chain.getBackgroundColor(&c))) return null;
    var rgb: [3]u8 = undefined;
    for (&rgb, [_]f32{ c.r, c.g, c.b }) |*byte, channel| {
        byte.* = @intFromFloat(@round(std.math.clamp(channel, 0, 1) * 255));
    }
    return rgb;
}

/// Give an HWND chain `rgb` as its background colour unless it has it.
///
/// An HWND chain is not scaled (DXGI_SCALING_NONE), so where the window
/// is larger than the chain's buffers DXGI fills it with the chain's
/// background colour, which is black until one is set (Learn:
/// IDXGISwapChain1::SetBackgroundColor). A window being dragged larger
/// is in that state at its growing edge after every step, until a frame
/// at the new size is presented: measured in a Windows 11 VM, a strip 8
/// to 24 pixels wide in 174 of 180 screen grabs taken during a grow in
/// steps of 8 pixels, black beside a terminal of any other colour.
///
/// The chain is asked for its colour rather than the last one set being
/// kept, so that a chain made anew (`recoverDevice`, `followWindow`)
/// needs nothing done for it. A failure costs only the strip its colour
/// and would repeat with every frame, hence the debug level.
///
/// A composition chain is stretched over the window instead, and what
/// lies behind it must stay visible, so it gets none.
fn matchBackground(self: *D3D11, rgb: [3]u8) void {
    if (self.chainBackground()) |have| {
        if (std.mem.eql(u8, &have, &rgb)) return;
    }
    const color: api.DXGI_RGBA = .{
        .r = @as(f32, @floatFromInt(rgb[0])) / 255,
        .g = @as(f32, @floatFromInt(rgb[1])) / 255,
        .b = @as(f32, @floatFromInt(rgb[2])) / 255,
        .a = 1,
    };
    const hr = self.swap_chain.setBackgroundColor(&color);
    if (api.failed(hr)) {
        log.debug("SetBackgroundColor failed hwnd={x} hr=0x{x}", .{ @intFromPtr(self.hwnd), @as(u32, @bitCast(hr)) });
    }
}

fn presentError(self: *D3D11, hr: api.HRESULT) PresentError {
    if (hr == api.DXGI_ERROR_DEVICE_REMOVED or hr == api.DXGI_ERROR_DEVICE_RESET) {
        const reason = self.device.vtable.GetDeviceRemovedReason(self.device);
        log.err("D3D11 device lost hr=0x{x} reason=0x{x}", .{
            @as(u32, @bitCast(hr)),
            @as(u32, @bitCast(reason)),
        });
        self.lost = true;
        return error.DeviceLost;
    }
    return error.PresentFailed;
}

/// Log what the debug layer queued since the last drain. Debug builds
/// only: `info_queue` is null otherwise. Corruption and errors log as
/// errors, warnings as warnings, the rest at debug level.
fn drainDebugMessages(self: *D3D11) void {
    const queue = self.info_queue orelse return;
    const count = queue.vtable.GetNumStoredMessages(queue);
    if (count == 0) return;
    defer queue.vtable.ClearStoredMessages(queue);

    // A message is the struct followed by its text in one allocation.
    var buf: [4096]u8 align(@alignOf(api.D3D11_MESSAGE)) = undefined;
    var i: api.UINT64 = 0;
    while (i < count) : (i += 1) {
        var len: api.SIZE_T = 0;
        if (api.failed(queue.vtable.GetMessage(queue, i, null, &len))) continue;
        if (len > buf.len) {
            log.warn("debug layer message #{d} is {d} bytes, too long to log", .{ i, len });
            continue;
        }
        if (api.failed(queue.vtable.GetMessage(queue, i, @ptrCast(&buf), &len))) continue;
        const msg: *const api.D3D11_MESSAGE = @ptrCast(&buf);
        const text: []const u8 = if (msg.pDescription) |d| std.mem.sliceTo(d, 0) else "";
        switch (msg.Severity) {
            .CORRUPTION, .ERROR => log.err("debug layer: {s}", .{text}),
            .WARNING => log.warn("debug layer: {s}", .{text}),
            else => log.debug("debug layer: {s}", .{text}),
        }
    }
}

fn bufferOptions(self: D3D11, kind: bufferpkg.Kind) bufferpkg.Options {
    return .{
        .device = self.device,
        .context = self.context,
        .kind = kind,
    };
}

/// Uniforms are a constant buffer.
pub fn uniformBufferOptions(self: D3D11) bufferpkg.Options {
    return self.bufferOptions(.constant);
}

/// Cell text is the instance buffer of the text pipeline.
pub fn fgBufferOptions(self: D3D11) bufferpkg.Options {
    return self.bufferOptions(.vertex);
}

/// Cell backgrounds are read as a structured buffer by every cell pipeline.
pub fn bgBufferOptions(self: D3D11) bufferpkg.Options {
    return self.bufferOptions(.structured);
}

pub fn bgImageBufferOptions(self: D3D11) bufferpkg.Options {
    return self.bufferOptions(.vertex);
}

pub fn imageBufferOptions(self: D3D11) bufferpkg.Options {
    return self.bufferOptions(.vertex);
}

pub const instanceBufferOptions = fgBufferOptions;

/// Options for the custom-shader textures, which are both render targets
/// and sampled inputs.
pub fn textureOptions(self: D3D11) Texture.Options {
    return .{
        .device = self.device,
        .context = self.context,
        .format = self.targetFormat(),
        .bind = .{ .shader_resource = true, .render_target = true },
    };
}

/// Matches Shadertoy's sampling.
pub fn samplerOptions(self: D3D11) Sampler.Options {
    return .{
        .device = self.device,
        .filter = .MIN_MAG_MIP_LINEAR,
        .address = .CLAMP,
    };
}

pub const ImageTextureFormat = enum {
    /// 1 byte per pixel grayscale.
    gray,
    /// 4 bytes per pixel RGBA.
    rgba,
    /// 4 bytes per pixel BGRA.
    bgra,

    /// DXGI has no sRGB single-channel format, so gray ignores `srgb`.
    fn toDxgi(self: ImageTextureFormat, srgb: bool) api.DXGI_FORMAT {
        return switch (self) {
            .gray => .R8_UNORM,
            .rgba => if (srgb) .R8G8B8A8_UNORM_SRGB else .R8G8B8A8_UNORM,
            .bgra => if (srgb) .B8G8R8A8_UNORM_SRGB else .B8G8R8A8_UNORM,
        };
    }
};

pub fn imageTextureOptions(
    self: D3D11,
    format: ImageTextureFormat,
    srgb: bool,
) Texture.Options {
    return .{
        .device = self.device,
        .context = self.context,
        .format = format.toDxgi(srgb),
        .bind = .{ .shader_resource = true },
    };
}

/// The format of the texture a font atlas is uploaded to.
pub fn atlasFormat(format: font.Atlas.Format) api.DXGI_FORMAT {
    return switch (format) {
        .grayscale => .R8_UNORM,
        // The DirectWrite face draws and decodes color glyphs to
        // premultiplied BGRA with sRGB bytes, and FreeType's
        // FT_PIXEL_MODE_BGRA is the same. Direct3D decodes an sRGB
        // format as if the alpha were not multiplied in, which is
        // wrong for these, so the bytes go up as they are and
        // cell_text.ps.hlsl decodes them. Metal and OpenGL do the same.
        .bgra => .B8G8R8A8_UNORM,
        else => @panic("unsupported atlas format for Direct3D 11 texture"),
    };
}

/// The largest width or height of a texture, which is the largest
/// font atlas `initAtlasTexture` can make a texture of.
pub fn maxTextureSize(self: *const D3D11) u32 {
    _ = self;
    return max_texture_dimension;
}

pub fn initAtlasTexture(
    self: *const D3D11,
    atlas: *const font.Atlas,
) Texture.Error!Texture {
    return try Texture.init(
        .{
            .device = self.device,
            .context = self.context,
            .format = atlasFormat(atlas.format),
            .bind = .{ .shader_resource = true },
        },
        atlas.size,
        atlas.size,
        null,
    );
}

pub fn beginFrame(
    self: *const D3D11,
    renderer: *Renderer,
    target: *Target,
) !Frame {
    return try Frame.begin(.{
        .context = self.context,
        .default_sampler = self.default_sampler.sampler,
    }, renderer, target);
}

/// A hidden 64x48 popup window, whose client area is the whole window,
/// for the tests that make a real device and chain.
fn testWindow() !api.HWND {
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    return win32.CreateWindowExW(0, L("STATIC"), L(""), win32.WS_POPUP, 0, 0, 64, 48, null, null, null, null) orelse
        error.TestWindowFailed;
}

/// The chain's alpha mode and size, and that a frame reaches it.
fn expectPresents(r: *D3D11, alpha: api.DXGI_ALPHA_MODE) !void {
    const testing = std.testing;
    var desc: api.DXGI_SWAP_CHAIN_DESC1 = undefined;
    try testing.expect(api.succeeded(r.swap_chain.getDesc1(&desc)));
    try testing.expectEqual(alpha, desc.AlphaMode);
    try testing.expectEqual(@as(api.UINT, 64), desc.Width);
    try testing.expectEqual(@as(api.UINT, 48), desc.Height);
    var target = try r.initTarget(64, 48);
    defer target.deinit();
    try r.present(target, .{ 0, 0, 0 }, false);
}

test "d3d11: a transparent window presents through a composition chain, again after a lost device" {
    const testing = std.testing;
    const hwnd = try testWindow();
    defer _ = win32.DestroyWindow(hwnd);

    // `window-vsync = false` is the case that would ask DXGI about
    // tearing; a composition chain never asks.
    for ([_]bool{ true, false }) |vsync| {
        var r = try initWindow(hwnd, try loadCompiler(), vsync, .native, .composition);
        defer r.deinit();
        try testing.expect(r.presentsAlpha());
        try testing.expect(r.composition != null);
        try testing.expectEqual(@as(api.UINT, 0), r.present_flags & api.DXGI_PRESENT_ALLOW_TEARING);
        try expectPresents(&r, .PREMULTIPLIED);

        // The window takes one composition target, so this also needs the
        // old one released before the new chain is bound.
        r.lost = true;
        try r.recoverDevice();
        try testing.expect(!r.lost);
        try testing.expect(r.presentsAlpha());
        try testing.expect(r.composition != null);
        try testing.expectEqual(@as(api.UINT, 0), r.present_flags & api.DXGI_PRESENT_ALLOW_TEARING);
        try expectPresents(&r, .PREMULTIPLIED);
    }
}

test "d3d11: a composition chain made on the window's thread is recovered on another" {
    // As the renderer runs: `init` on the thread that owns the window, the
    // apprt's, and `recoverDevice` on the render thread, which binds a new
    // composition target to that window. DirectComposition objects are not
    // thread bound, and a target asks only that the window be the calling
    // process's (Learn: DirectComposition "Basic concepts" and
    // CreateTargetForHwnd); this holds Windows to it.
    const testing = std.testing;
    const hwnd = try testWindow();
    defer _ = win32.DestroyWindow(hwnd);

    var r = try initWindow(hwnd, try loadCompiler(), true, .native, .composition);
    defer r.deinit();
    const Render = struct {
        fn run(renderer: *D3D11, result: *anyerror!void) void {
            result.* = recover(renderer);
        }

        fn recover(renderer: *D3D11) !void {
            renderer.lost = true;
            try renderer.recoverDevice();
            try expectPresents(renderer, .PREMULTIPLIED);
        }
    };
    var result: anyerror!void = {};
    const thread = try std.Thread.spawn(.{}, Render.run, .{ &r, &result });
    thread.join();
    try result;
    try testing.expect(!r.lost);
    try testing.expect(r.presentsAlpha());
    try testing.expect(r.composition != null);
}

/// The width and height of the chain's buffers.
fn chainSize(r: *D3D11) ![2]api.UINT {
    var desc: api.DXGI_SWAP_CHAIN_DESC1 = undefined;
    if (api.failed(r.swap_chain.getDesc1(&desc))) return error.NoChainDescription;
    return .{ desc.Width, desc.Height };
}

test "d3d11: a hidden window's chain gives up its buffers until the next frame" {
    const testing = std.testing;
    const hwnd = try testWindow();
    defer _ = win32.DestroyWindow(hwnd);
    const full: [2]api.UINT = .{ 64, 48 };
    const small: [2]api.UINT = .{ hidden_chain_size, hidden_chain_size };

    const kinds = [_]struct { chain: Chain, alpha: api.DXGI_ALPHA_MODE }{
        .{ .chain = .hwnd, .alpha = .IGNORE },
        .{ .chain = .composition, .alpha = .PREMULTIPLIED },
    };
    for (kinds) |kind| {
        _ = win32.ShowWindow(hwnd, win32.SW_HIDE);
        var r = try initWindow(hwnd, try loadCompiler(), true, .native, kind.chain);
        defer r.deinit();
        try expectPresents(&r, kind.alpha);

        // What the generic renderer calls when the surface is hidden.
        test_hidden_resizes = 0;
        defer test_hidden_resizes = 0;
        r.gpuResourcesReleased();
        try testing.expectEqual(small, try chainSize(&r));
        try testing.expectEqual(1, test_hidden_resizes);
        // Again while still hidden, as when two releases follow each
        // other: the chain is small already and is not resized again.
        r.gpuResourcesReleased();
        try testing.expectEqual(small, try chainSize(&r));
        try testing.expectEqual(1, test_hidden_resizes);

        // The first frame after it is shown has its buffers again, and
        // the frames after that present as before.
        var target = try r.initTarget(full[0], full[1]);
        defer target.deinit();
        try r.present(target, .{ 0, 0, 0 }, false);
        try testing.expectEqual(full, try chainSize(&r));
        try expectPresents(&r, kind.alpha);

        // A window that is shown keeps its buffers: the surface may be
        // unseen for another reason, and the system still draws it.
        _ = win32.ShowWindow(hwnd, win32.SW_SHOWNOACTIVATE);
        r.gpuResourcesReleased();
        try testing.expectEqual(full, try chainSize(&r));
        try expectPresents(&r, kind.alpha);

        // A lost device's chain is recovery's to replace, hidden or not.
        _ = win32.ShowWindow(hwnd, win32.SW_HIDE);
        r.lost = true;
        r.gpuResourcesReleased();
        try testing.expectEqual(full, try chainSize(&r));
        try r.recoverDevice();
        try expectPresents(&r, kind.alpha);
        r.gpuResourcesReleased();
        try testing.expectEqual(small, try chainSize(&r));
        // Neither the shown window's chain nor the lost device's was
        // asked to resize.
        try testing.expectEqual(2, test_hidden_resizes);
    }
}

/// Draw `pixels` as a frame of 64x48.
fn drawn(r: *D3D11, pixels: *const [64 * 48][4]u8) !Target {
    const target = try r.initTarget(64, 48);
    r.context.vtable.UpdateSubresource(r.context, target.texture.resource(), 0, null, pixels, 64 * 4, 0);
    return target;
}

test "d3d11: a frame's copy has its light and is opaque, whatever its size" {
    // The left half black and white in turn, the right half one colour.
    // A quarter of the size takes a half by the GPU, which is to average
    // light, whichever view of its bytes the frame has; at two thirds
    // nothing but shrink.zig is at work, and at its own size the copy is
    // the frame.
    const testing = std.testing;
    const alloc = testing.allocator;
    const hwnd = try testWindow();
    defer _ = win32.DestroyWindow(hwnd);
    const through = [4]u8{ 20, 40, 60, 51 };
    var pixels: [64 * 48][4]u8 = undefined;
    for (&pixels, 0..) |*p, i| {
        const x = i % 64;
        p.* = if (x >= 32) through else if ((x + i / 64) % 2 == 0) .{ 0, 0, 0, 255 } else .{ 255, 255, 255, 255 };
    }

    const Kind = struct { chain: Chain, blending: configpkg.Config.AlphaBlending };
    for ([_]Kind{
        .{ .chain = .hwnd, .blending = .native },
        .{ .chain = .hwnd, .blending = .linear },
        .{ .chain = .composition, .blending = .native },
        .{ .chain = .composition, .blending = .linear },
    }) |kind| {
        var r = try initWindow(hwnd, try loadCompiler(), true, kind.blending, kind.chain);
        defer r.deinit();
        var target = try drawn(&r, &pixels);
        defer target.deinit();
        // Red 10, green 100 and blue 200 behind a frame that shows them:
        // four fifths of each, and what the frame has, in light or as
        // bytes, as the frame was blended.
        const side: [4]u8 = if (kind.chain == .hwnd)
            .{ 20, 40, 60, 255 }
        else if (kind.blending == .linear) .{ 182, 98, 62, 255 } else .{ 180, 120, 68, 255 };

        for ([_]struct { f32, u32, u32 }{ .{ 0.25, 16, 12 }, .{ 2.0 / 3.0, 43, 32 }, .{ 1, 64, 48 } }) |c| {
            const scale, const width, const height = c;
            r.exportNext(alloc, scale, false);
            try r.present(target, .{ 10, 100, 200 }, false);
            var copy = r.takeExport() orelse return error.TestUnexpectedResult;
            defer copy.deinit();
            try testing.expectEqual([2]u32{ width, height }, [2]u32{ copy.width, copy.height });
            errdefer std.debug.print("{} at {d}\n", .{ kind, scale });
            for (0..height) |y| for (0..width) |x| {
                const p = copy.pixels[y * width + x];
                try testing.expectEqual(255, p[3]);
                // A pixel from where the halves meet, which one of the
                // copy may lie across.
                if (x > width / 2) {
                    for (p, side) |got, expected| try testing.expect(@abs(@as(i32, got) - expected) <= 1);
                } else if (scale == 0.25 and x + 1 < width / 2) {
                    for (p[0..3]) |got| try testing.expect(@abs(@as(i32, got) - 188) <= 1);
                } else if (scale == 1 and x < 32) {
                    try testing.expectEqual(pixels[y * 64 + x], p);
                }
            };
        }
    }
}

test "d3d11: a frame's copy shows what is behind it in the same way at any size" {
    // Fine white and nothing in turn, of which the background is to be
    // seen through the nothing: a quarter of the size has the average of
    // the light of the two, however the frame was blended. Averaged
    // first, the frame would be one that lets half of it through
    // everywhere, which as bytes is another colour.
    const testing = std.testing;
    const alloc = testing.allocator;
    const hwnd = try testWindow();
    defer _ = win32.DestroyWindow(hwnd);
    var pixels: [64 * 48][4]u8 = undefined;
    for (&pixels, 0..) |*p, i| p.* = if ((i % 64 + i / 64) % 2 == 0) @splat(0) else @splat(255);
    for ([_]configpkg.Config.AlphaBlending{ .native, .linear }) |blending| {
        var r = try initWindow(hwnd, try loadCompiler(), true, blending, .composition);
        defer r.deinit();
        var target = try drawn(&r, &pixels);
        defer target.deinit();
        for ([_]f32{ 0.25, 0.5 }) |scale| {
            errdefer std.debug.print("{} at {d}\n", .{ blending, scale });
            r.exportNext(alloc, scale, false);
            try r.present(target, .{ 188, 188, 188 }, false);
            var copy = r.takeExport() orelse return error.TestUnexpectedResult;
            defer copy.deinit();
            // Half the light of white and half of what 188 has, about
            // half of white's: three quarters of white's.
            for (copy.pixels) |p| for (p[0..3]) |got| {
                try testing.expect(@abs(@as(i32, got) - 225) <= 1);
            };
        }
    }
}

test "d3d11: a frame's copy without the memory for it leaves none taken" {
    const testing = std.testing;
    const hwnd = try testWindow();
    defer _ = win32.DestroyWindow(hwnd);
    var r = try initWindow(hwnd, try loadCompiler(), true, .native, .hwnd);
    defer r.deinit();
    var pixels: [64 * 48][4]u8 = @splat(.{ 1, 2, 3, 255 });
    var target = try drawn(&r, &pixels);
    defer target.deinit();
    const copied = struct {
        fn f(alloc: Allocator, of: *D3D11, frame: Target) !void {
            var copy: ExportedFrame = try .init(alloc, .{
                .device = of.device,
                .context = of.context,
                .target = frame,
                .scale = 0.5,
                .behind = null,
            });
            copy.deinit();
        }
    }.f;
    try testing.checkAllAllocationFailures(testing.allocator, copied, .{ &r, target });
}

test "d3d11: a frame copied for a terminal that is not shown is not presented" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const hwnd = try testWindow();
    defer _ = win32.DestroyWindow(hwnd);
    var r = try initWindow(hwnd, try loadCompiler(), true, .native, .hwnd);
    defer r.deinit();
    r.gpuResourcesReleased();
    const small: [2]api.UINT = .{ hidden_chain_size, hidden_chain_size };
    try testing.expectEqual(small, try chainSize(&r));
    var pixels: [64 * 48][4]u8 = @splat(.{ 1, 2, 3, 255 });
    var target = try drawn(&r, &pixels);
    defer target.deinit();

    // Its chain stays as small as it was made.
    r.exportNext(alloc, 0.5, false);
    try r.present(target, .{ 0, 0, 0 }, false);
    var copy = r.takeExport() orelse return error.TestUnexpectedResult;
    defer copy.deinit();
    try testing.expectEqual([4]u8{ 1, 2, 3, 255 }, copy.pixels[0]);
    try testing.expectEqual(0, r.present_count);
    try testing.expectEqual(small, try chainSize(&r));
    try testing.expect(r.takeExport() == null);

    // Asked for with no frame drawn, there is none, and the next frame is
    // presented as ever.
    r.exportNext(alloc, 0.5, false);
    try testing.expect(r.takeExport() == null);
    try r.present(target, .{ 0, 0, 0 }, false);
    try testing.expectEqual(1, r.present_count);
    try testing.expect(r.takeExport() == null);

    // A terminal that is shown has its frame copied and presented.
    r.exportNext(alloc, 0.5, true);
    try r.present(target, .{ 0, 0, 0 }, false);
    try testing.expectEqual(2, r.present_count);
    var other = r.takeExport() orelse return error.TestUnexpectedResult;
    defer other.deinit();
    try testing.expectEqual(copy.pixels.len, other.pixels.len);

    // A frame drawn for the window meanwhile is presented, and leaves the
    // copy to the next.
    r.exportNext(alloc, 0.5, false);
    try r.present(target, .{ 0, 0, 0 }, true);
    try testing.expectEqual(3, r.present_count);
    try r.present(target, .{ 0, 0, 0 }, false);
    try testing.expectEqual(3, r.present_count);
    var third = r.takeExport() orelse return error.TestUnexpectedResult;
    third.deinit();

    // A lost device draws none.
    r.exportNext(alloc, 0.5, false);
    r.lost = true;
    try testing.expectError(error.DeviceLost, r.present(target, .{ 0, 0, 0 }, false));
    try testing.expect(r.takeExport() == null);
    r.lost = false;

    // Without memory for it, a frame that is to be shown still is.
    r.exportNext(testing.failing_allocator, 0.5, true);
    try r.present(target, .{ 0, 0, 0 }, false);
    try testing.expectEqual(4, r.present_count);
    try testing.expect(r.takeExport() == null);
}

test "d3d11: a frame of another size than the window is not taken for shown" {
    const testing = std.testing;
    const hwnd = try testWindow();
    defer _ = win32.DestroyWindow(hwnd);
    var r = try initWindow(hwnd, try loadCompiler(), true, .native, .hwnd);
    defer r.deinit();

    // Narrower and wider than the window, as in a drag. The run is long
    // enough for the frame that is warned about, which is dropped too.
    for ([_]usize{ 32, 96 }) |width| {
        var target = try r.initTarget(width, 48);
        defer target.deinit();
        for (0..stale_warn_after) |_| {
            try testing.expectError(error.StaleSize, r.present(target, .{ 0, 0, 0 }, false));
        }
        try expectPresents(&r, .IGNORE);
    }
}

test "d3d11: an HWND chain takes each frame's background colour, a composition chain none" {
    const testing = std.testing;
    const hwnd = try testWindow();
    defer _ = win32.DestroyWindow(hwnd);

    {
        var r = try initWindow(hwnd, try loadCompiler(), true, .native, .hwnd);
        defer r.deinit();
        var target = try r.initTarget(64, 48);
        defer target.deinit();

        const green: [3]u8 = .{ 0x20, 0xc0, 0x40 };
        const white: [3]u8 = .{ 0xff, 0xff, 0xff };
        try testing.expect(!std.mem.eql(u8, &green, &(r.chainBackground() orelse return error.NoChainBackground)));
        try r.present(target, green, false);
        try testing.expectEqual(@as(?[3]u8, green), r.chainBackground());
        // A colour a program or a new configuration set later.
        try r.present(target, white, false);
        try testing.expectEqual(@as(?[3]u8, white), r.chainBackground());

        // The chain made for a new device starts without it.
        r.lost = true;
        try r.recoverDevice();
        try testing.expect(!std.mem.eql(u8, &white, &(r.chainBackground() orelse return error.NoChainBackground)));
        var again = try r.initTarget(64, 48);
        defer again.deinit();
        try r.present(again, white, false);
        try testing.expectEqual(@as(?[3]u8, white), r.chainBackground());
    }

    var r = try initWindow(hwnd, try loadCompiler(), true, .native, .composition);
    defer r.deinit();
    var target = try r.initTarget(64, 48);
    defer target.deinit();
    const before = r.chainBackground();
    try r.present(target, .{ 0x20, 0xc0, 0x40 }, false);
    try testing.expectEqual(before, r.chainBackground());
}

test "d3d11: an opaque window presents through an HWND chain, again after a lost device" {
    const testing = std.testing;
    const hwnd = try testWindow();
    defer _ = win32.DestroyWindow(hwnd);

    var r = try initWindow(hwnd, try loadCompiler(), true, .native, .hwnd);
    defer r.deinit();
    try testing.expect(!r.presentsAlpha());
    try testing.expect(r.composition == null);
    try expectPresents(&r, .IGNORE);

    // A frame the display still owes a signal for and an interval
    // chosen for a frame not yet drawn, when the device is lost: both
    // were the old chain's, and the new one has a handle of its own.
    const soon = r.pacing.presented_at.?.addDuration(.fromNanoseconds(std.time.ns_per_ms));
    for (0..3) |_| {
        _ = r.paceFrameAt(soon);
        try expectPresents(&r, .IGNORE);
    }
    try testing.expect(r.paceFrameAt(soon));
    try testing.expectEqual(1, r.display_wait.owed.load(.monotonic));
    try testing.expectEqual(@as(?api.UINT, 1), r.paced);

    // A lost device's chain is not waited on.
    r.lost = true;
    try testing.expect(!r.paceFrameAt(soon));
    try r.recoverDevice();
    try testing.expect(r.frame_signal != null);
    try testing.expectEqual(0, r.display_wait.owed.load(.monotonic));
    try testing.expect(r.paced == null);
    try testing.expect(!r.presentsAlpha());
    try testing.expect(r.composition == null);
    try expectPresents(&r, .IGNORE);
}

test "d3d11: a window whose composition target is taken gets an opaque HWND chain at init" {
    const testing = std.testing;
    const hwnd = try testWindow();
    defer _ = win32.DestroyWindow(hwnd);
    const compile = try loadCompiler();

    var first = try initWindow(hwnd, compile, true, .native, .composition);
    defer first.deinit();

    // The binding fails after the chain was made, and everything made
    // for it is released (the debug layer, where installed, reports a
    // leak at the device's release as an error, which fails the test).
    try testing.expectError(error.D3D11CompositionFailed, createGpu(hwnd, true, .composition));

    var second = try initWindow(hwnd, compile, true, .native, .composition);
    defer second.deinit();
    try testing.expect(!second.presentsAlpha());
    try testing.expect(second.composition == null);
    try testing.expectEqual(Chain.hwnd, second.chain);
}

test "d3d11: a renderer follows its terminal to a new window and chain" {
    // As a window turns transparent and back: from an HWND chain to a
    // composition chain on another window, then to an HWND chain on that
    // one, each through the next frame's recovery. The window left is
    // handed back only once its chain is gone.
    const testing = std.testing;
    const a = try testWindow();
    defer _ = win32.DestroyWindow(a);
    const b = try testWindow();
    defer _ = win32.DestroyWindow(b);
    test_handed_back = null;
    defer test_handed_back = null;

    var r = try initWindow(a, try loadCompiler(), true, .native, .hwnd);
    defer r.deinit();
    r.follow(a, .hwnd);
    try testing.expect(!r.lost);

    r.follow(b, .composition);
    try testing.expect(r.lost);
    try testing.expect(r.presentsAlpha());
    try testing.expect(test_handed_back == null);
    try r.recoverDevice();
    try testing.expect(!r.lost);
    try testing.expect(r.hwnd == b);
    try testing.expect(r.presentsAlpha());
    try testing.expect(r.composition != null);
    try testing.expect(test_handed_back == a);
    try testing.expect(!r.following);
    try expectPresents(&r, .PREMULTIPLIED);

    test_handed_back = null;
    r.follow(b, .hwnd);
    try testing.expect(!r.presentsAlpha());
    try r.recoverDevice();
    try testing.expect(r.composition == null);
    try testing.expect(test_handed_back == null);
    try expectPresents(&r, .IGNORE);
}

test "d3d11: a renderer followed twice before a frame hands back the window between" {
    const testing = std.testing;
    const a = try testWindow();
    defer _ = win32.DestroyWindow(a);
    const b = try testWindow();
    defer _ = win32.DestroyWindow(b);
    const c = try testWindow();
    defer _ = win32.DestroyWindow(c);
    test_handed_back = null;
    defer test_handed_back = null;

    var r = try initWindow(a, try loadCompiler(), true, .native, .hwnd);
    defer r.deinit();
    r.follow(b, .composition);
    try testing.expect(test_handed_back == null);
    r.follow(c, .composition);
    try testing.expect(test_handed_back == b);
    try r.recoverDevice();
    try testing.expect(r.hwnd == c);
    try testing.expect(test_handed_back == a);
    try expectPresents(&r, .PREMULTIPLIED);
}

test "d3d11: a renderer keeps a window the terminal cannot be told of until a later frame" {
    // Until it is, the renderer keeps it: dropped, it would stay a child
    // of the terminal, unseen, until the terminal closes.
    const testing = std.testing;
    const a = try testWindow();
    defer _ = win32.DestroyWindow(a);
    const b = try testWindow();
    defer _ = win32.DestroyWindow(b);
    test_handed_back = null;
    defer test_handed_back = null;
    defer test_hand_back_fails = false;

    var r = try initWindow(a, try loadCompiler(), true, .native, .hwnd);
    defer r.deinit();
    r.follow(b, .composition);
    test_hand_back_fails = true;
    try r.recoverDevice();
    try testing.expect(r.left == a);
    r.drawFrameStart();
    r.drawFrameEnd();
    try testing.expect(r.left == a);
    test_hand_back_fails = false;
    r.drawFrameStart();
    r.drawFrameEnd();
    try testing.expect(r.left == null);
    try testing.expect(test_handed_back == a);
}

test "d3d11: a renderer never hands back the window its chain is on" {
    // Followed again while a window it left still waits to be handed
    // back, the window it leaves now holds the live chain: the one
    // waiting goes first, and the chain's window takes its place.
    const testing = std.testing;
    const a = try testWindow();
    defer _ = win32.DestroyWindow(a);
    const b = try testWindow();
    defer _ = win32.DestroyWindow(b);
    const c = try testWindow();
    defer _ = win32.DestroyWindow(c);
    const d = try testWindow();
    defer _ = win32.DestroyWindow(d);
    test_handed_back = null;
    defer test_handed_back = null;
    defer test_hand_back_fails = false;

    var r = try initWindow(a, try loadCompiler(), true, .native, .hwnd);
    defer r.deinit();
    r.follow(b, .composition);
    test_hand_back_fails = true;
    try r.recoverDevice();
    try testing.expect(r.chain_hwnd == b);
    try testing.expect(r.left == a);

    // The terminal can be told again.
    test_hand_back_fails = false;
    r.follow(c, .composition);
    try testing.expect(test_handed_back == a);
    try testing.expect(r.left == b);
    try r.recoverDevice();
    try testing.expect(r.chain_hwnd == c);
    try testing.expect(test_handed_back == b);
    try testing.expect(r.left == null);

    // Only the one waiting is refused: the chain's window is not handed
    // back in its place but stays with its terminal, and the one waiting
    // keeps waiting.
    test_handed_back = null;
    test_hand_back_refused = c;
    defer test_hand_back_refused = null;
    r.follow(a, .composition);
    try r.recoverDevice();
    try testing.expect(r.left == c);
    r.follow(d, .composition);
    try testing.expect(test_handed_back == null);
    try testing.expect(r.left == c);
    try r.recoverDevice();
    try testing.expect(r.chain_hwnd == d);
    test_hand_back_refused = null;
    r.drawFrameStart();
    r.drawFrameEnd();
    try testing.expect(test_handed_back == c);
    try testing.expect(r.left == null);
}

test "d3d11: a renderer followed to a window whose composition target is taken presents opaque" {
    // As at init: drawn opaque rather than not at all, and generic.zig
    // asks `presentsAlpha` again after the recovery.
    const testing = std.testing;
    const a = try testWindow();
    defer _ = win32.DestroyWindow(a);
    const b = try testWindow();
    defer _ = win32.DestroyWindow(b);
    const compile = try loadCompiler();
    test_handed_back = null;
    defer test_handed_back = null;

    var holder = try initWindow(b, compile, true, .native, .composition);
    defer holder.deinit();
    var r = try initWindow(a, compile, true, .native, .hwnd);
    defer r.deinit();
    r.follow(b, .composition);
    try r.recoverDevice();
    try testing.expect(!r.lost);
    try testing.expect(!r.presentsAlpha());
    try testing.expect(r.composition == null);
    try testing.expect(test_handed_back == a);
    try expectPresents(&r, .IGNORE);
}

test "d3d11: a renderer keeps a composition chain it cannot make yet after a plain device loss" {
    // Only following the terminal falls back to an HWND chain, opaque:
    // a GPU reset whose composition binding fails retries the same kind
    // later rather than leave a transparent terminal opaque for good.
    // After a follow that succeeded too.
    const testing = std.testing;
    const a = try testWindow();
    defer _ = win32.DestroyWindow(a);
    const b = try testWindow();
    defer _ = win32.DestroyWindow(b);
    const compile = try loadCompiler();
    test_handed_back = null;
    defer test_handed_back = null;

    var r = try initWindow(a, compile, true, .native, .hwnd);
    defer r.deinit();
    r.follow(b, .composition);
    try r.recoverDevice();
    try testing.expect(r.presentsAlpha());

    r.lost = true;
    r.releaseGpu();
    // Its composition target, taken while it has none.
    var holder = try initWindow(b, compile, true, .native, .composition);
    defer holder.deinit();
    try testing.expect(holder.presentsAlpha());
    try testing.expectError(error.D3D11CompositionFailed, r.recoverDevice());
    try testing.expect(r.lost);
    try testing.expect(r.presentsAlpha());
    try testing.expectEqual(Chain.composition, r.chain);
    try testing.expect(r.recovery.delayMs(.now(global.io(), .awake)) > 0);
}

test "d3d11: only a composition chain keeps the background's opacity" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const hwnd = try testWindow();
    defer _ = win32.DestroyWindow(hwnd);
    const compile = try loadCompiler();

    var config = try configpkg.Config.default(alloc);
    defer config.deinit();
    config.@"background-opacity" = 0.5;

    // The bg_color uniform's alpha and the cell background multiply both
    // read this, so an HWND chain gets 1, which keeps #ffffff from
    // presenting as #808080.
    {
        var derived = try Renderer.DerivedConfig.init(alloc, &config);
        defer derived.deinit();
        var r = try initWindow(hwnd, compile, true, .native, .hwnd);
        defer r.deinit();
        Renderer.opaqueUnlessPresentsAlpha(&r, &derived);
        try testing.expectEqual(@as(f64, 1), derived.background_opacity);
    }
    {
        var derived = try Renderer.DerivedConfig.init(alloc, &config);
        defer derived.deinit();
        var r = try initWindow(hwnd, compile, true, .native, .composition);
        defer r.deinit();
        Renderer.opaqueUnlessPresentsAlpha(&r, &derived);
        try testing.expectEqual(@as(f64, 0.5), derived.background_opacity);
    }
}

test "d3d11: zero-size client area does not count as stale" {
    const testing = std.testing;

    // A collapsed client area, which the host need not report, never warns.
    var stale: StaleFrames = .{};
    for (0..stale_warn_after * 2) |_| {
        try testing.expectEqual(.drop, stale.frame(800, 0, 640, 480));
        try testing.expectEqual(.drop, stale.frame(0, 600, 640, 480));
    }

    // Nor does it add to a run of real stale frames: it ends the run.
    for (0..stale_warn_after - 1) |_| {
        try testing.expectEqual(.drop, stale.frame(800, 600, 640, 480));
    }
    try testing.expectEqual(.drop, stale.frame(0, 600, 640, 480));
    for (0..stale_warn_after - 1) |_| {
        try testing.expectEqual(.drop, stale.frame(800, 600, 640, 480));
    }

    // A full run warns, once.
    try testing.expectEqual(.drop_warn, stale.frame(800, 600, 640, 480));
    for (0..stale_warn_after * 2) |_| {
        try testing.expectEqual(.drop, stale.frame(800, 600, 640, 480));
    }
}

test "d3d11: stale frames warn only when dropped in a row" {
    const testing = std.testing;

    // A drag drops a few frames at a time, each run ended by a frame that
    // matches the client area, so however many it drops in all it never
    // warns.
    var stale: StaleFrames = .{};
    for (0..stale_warn_after * 2) |_| {
        for (0..stale_warn_after - 1) |_| {
            try testing.expectEqual(.drop, stale.frame(800, 600, 640, 480));
        }
        try testing.expectEqual(.present, stale.frame(800, 600, 800, 600));
    }

    // One unbroken run does.
    for (0..stale_warn_after - 1) |_| {
        try testing.expectEqual(.drop, stale.frame(800, 600, 640, 480));
    }
    try testing.expectEqual(.drop_warn, stale.frame(800, 600, 640, 480));
}

test "d3d11: a client area larger than a texture matches the clamped target" {
    const testing = std.testing;

    // surfaceSize clamps the target to the largest texture, so a frame
    // drawn at that size is current, however often it comes.
    var stale: StaleFrames = .{};
    for (0..stale_warn_after * 2) |_| {
        try testing.expectEqual(.present, stale.frame(20000, 600, max_texture_dimension, 600));
        try testing.expectEqual(.present, stale.frame(800, 20000, 800, max_texture_dimension));
    }
}

test "d3d11: a failed recovery waits for time to pass, not for frames" {
    const testing = std.testing;
    const ms = std.time.ns_per_ms;
    const t0: std.Io.Timestamp = .fromNanoseconds(5_000 * ms);

    // The first attempt runs at once.
    var recovery: Recovery = .{};
    try testing.expectEqual(0, recovery.delayMs(t0));

    // After a failure, however many frames ask, the next attempt waits
    // for the clock, and the wait shrinks as it runs.
    recovery.failed(t0);
    for (0..100) |_| try testing.expectEqual(@as(u64, recovery_retry_ms), recovery.delayMs(t0));
    try testing.expectEqual(600, recovery.delayMs(.fromNanoseconds(5_400 * ms)));
    try testing.expectEqual(1, recovery.delayMs(.fromNanoseconds(5_999 * ms + 1)));
    try testing.expectEqual(0, recovery.delayMs(.fromNanoseconds(6_000 * ms)));
    try testing.expectEqual(0, recovery.delayMs(.fromNanoseconds(60_000 * ms)));

    // A success forgets the deadline.
    recovery.failed(t0);
    recovery.succeeded();
    try testing.expectEqual(0, recovery.delayMs(t0));
}

test "d3d11: a key and its echo are presented without waiting" {
    const testing = std.testing;
    const ms = std.time.ns_per_ms;
    const at = struct {
        fn at(t: i96) std.Io.Timestamp {
            return .fromNanoseconds(t);
        }
    }.at;

    // After a pause the frame for a key and the frame for its echo, a
    // fraction of a millisecond apart, both go out at once. A third
    // frame in the same refresh waits, and returns at the next one.
    var pacing: PresentPacing = .{};
    try testing.expectEqual(0, pacing.interval(at(1_000 * ms)));
    pacing.presented(at(1_000 * ms + 50_000), 0);
    try testing.expectEqual(0, pacing.interval(at(1_000 * ms + 150_000)));
    pacing.presented(at(1_000 * ms + 200_000), 0);
    try testing.expectEqual(1, pacing.interval(at(1_000 * ms + 300_000)));
    pacing.presented(at(1_017 * ms), 1);

    // The frame that waited may still be queued for a refresh after
    // that: a key 33 ms after the first finds no burst ready, where one
    // a millisecond later does.
    var early = pacing;
    try testing.expectEqual(1, early.interval(at(1_033 * ms)));
    var late = pacing;
    try testing.expectEqual(0, late.interval(at(1_034 * ms)));
    late.presented(at(1_034 * ms + 50_000), 0);
    try testing.expectEqual(0, late.interval(at(1_034 * ms + 150_000)));

    // A held key repeats every 33 ms at the fastest. While each repeat
    // draws its two frames, every repeat has both of them again.
    pacing = .{};
    for (0..50) |i| {
        const t: i96 = (2_000 + 33 * @as(i96, @intCast(i))) * ms;
        try testing.expectEqual(0, pacing.interval(at(t)));
        pacing.presented(at(t + 50_000), 0);
        try testing.expectEqual(0, pacing.interval(at(t + 150_000)));
        pacing.presented(at(t + 200_000), 0);
    }
}

test "d3d11: a busy terminal's frames wait for the display after the burst" {
    const testing = std.testing;
    const ms = std.time.ns_per_ms;

    // A display and the clock that goes with it. A frame that waits is
    // presented at the next refresh, as `waitForDisplay` has it; one
    // that does not is presented at once.
    const Display = struct {
        /// How many of a thousand frames did not wait, each ready
        /// `draw` after the last was presented.
        fn run(hz: i96, draw: i96) usize {
            const refresh = @divFloor(std.time.ns_per_s, hz);
            var t: i96 = 5_000 * ms;
            var unpaced: usize = 0;
            var pacing: PresentPacing = .{};
            for (0..1000) |_| {
                // The interval is chosen before the wait.
                const interval = pacing.interval(.fromNanoseconds(t));
                if (interval == 0) {
                    unpaced += 1;
                } else {
                    t = (@divFloor(t, refresh) + 1) * refresh;
                }
                pacing.presented(.fromNanoseconds(t), interval);
                t += draw;
            }
            return unpaced;
        }
    };

    // Frames that follow each other in less than a refresh at 60 Hz:
    // after the first burst every one waits. The slower the display,
    // the longer the wait and the further apart the Presents are, which
    // must not count as a pause.
    for ([_]i96{ 30, 50, 60, 144 }) |hz| {
        for ([_]i96{ ms / 4, 3 * ms, 10 * ms, 16 * ms }) |draw| {
            try testing.expectEqual(PresentPacing.burst, Display.run(hz, draw));
        }
    }

    // Frames a refresh or more apart have nothing queued ahead of them:
    // none waits.
    try testing.expectEqual(1000, Display.run(60, 17 * ms));
    try testing.expectEqual(1000, Display.run(60, 600 * ms));

    // The pause is a refresh at 60 Hz whatever the display, so on a
    // slower one frames less than a refresh apart do not wait either
    // (see `pause_ns`).
    try testing.expectEqual(1000, Display.run(30, 20 * ms));
}

/// A swap chain's frame-latency handle and the display behind it, as
/// measured (see `DisplayWait`): the display takes one queued frame a
/// refresh and signals for it; a frame at interval 0 is signalled or
/// not, as the test says.
const TestSignal = struct {
    /// Frames presented at interval 1 that the display has not taken.
    queued: u32 = 0,
    /// Signals on the handle. It starts with one.
    signals: u32 = 1,
    /// Whether the display takes frames at all.
    on: bool = true,
    /// When a frame at interval 0 leaves a signal: `.late` is when
    /// the display takes it, which the test says (`arrive`).
    unpaced: Unpaced = .never,
    /// Signals of such frames yet to come.
    coming: u32 = 0,

    refreshes: usize = 0,
    deepest: u32 = 0,
    gave_up: usize = 0,

    const refresh_ms = 16;

    const Unpaced = enum { never, at_once, late };

    /// The display takes the frames presented at interval 0, between
    /// two refreshes.
    fn arrive(self: *TestSignal) void {
        self.signals += self.coming;
        self.coming = 0;
    }

    fn refresh(self: *TestSignal) void {
        self.refreshes += 1;
        if (self.on and self.queued > 0) {
            self.queued -= 1;
            self.signals += 1;
        }
    }

    pub fn take(self: *TestSignal, wait_ms: u32) bool {
        var waited: u32 = 0;
        while (self.signals == 0) : (waited += refresh_ms) {
            if (waited >= wait_ms) {
                if (wait_ms >= DisplayWait.cap_ms) self.gave_up += 1;
                return false;
            }
            self.refresh();
        }
        self.signals -= 1;
        return true;
    }

    fn present(self: *TestSignal, wait: *DisplayWait, interval: api.UINT) void {
        if (interval == 0) {
            switch (self.unpaced) {
                .never => {},
                .at_once => self.signals += 1,
                .late => self.coming += 1,
            }
        } else {
            self.queued += 1;
            self.deepest = @max(self.deepest, self.queued);
        }
        wait.presented(interval);
    }
};

test "d3d11: frames that wait for the display queue one deep, one a refresh" {
    const testing = std.testing;
    var signal: TestSignal = .{};
    var wait: DisplayWait = .{};

    // The signal the handle starts with is not the first frame's.
    for (0..1000) |_| {
        try testing.expect(wait.wait(&signal));
        signal.present(&wait, 1);
    }
    try testing.expectEqual(1, signal.deepest);
    try testing.expectEqual(999, signal.refreshes);
    try testing.expectEqual(0, signal.gave_up);
}

test "d3d11: frames that did not wait are owed no signal, and theirs are not kept" {
    const testing = std.testing;

    // A key and its echo at interval 0, then output: whether or not the
    // two leave signals, no wait runs out and no frame queues behind
    // another. One wait of the ten takes a signal more, and none comes:
    // that lasts two refreshes of this display.
    for ([_]TestSignal.Unpaced{ .never, .at_once }) |unpaced| {
        var signal: TestSignal = .{ .unpaced = unpaced };
        var wait: DisplayWait = .{};
        for (0..50) |_| {
            signal.present(&wait, 0);
            signal.present(&wait, 0);
            const before = signal.refreshes;
            for (0..10) |_| {
                try testing.expect(wait.wait(&signal));
                signal.present(&wait, 1);
            }
            try testing.expectEqual(9 + 2, signal.refreshes - before);
            // The display catches up while nothing is typed.
            signal.refresh();
        }
        try testing.expectEqual(1, signal.deepest);
        try testing.expectEqual(0, signal.gave_up);
    }
}

test "d3d11: frames that took a late signal as their own stop queueing two deep" {
    const testing = std.testing;

    // A key and its echo at interval 0, then output at once, and the
    // display takes the echo's frame, or the key's too, while the
    // first frame of the output is drawn: after the wait before it,
    // which would have taken the signals as left over.
    for ([_]TestSignal.Unpaced{ .never, .late }) |first| {
        var signal: TestSignal = .{ .unpaced = first };
        var wait: DisplayWait = .{};
        signal.present(&wait, 0);
        signal.unpaced = .late;
        signal.present(&wait, 0);
        try testing.expect(wait.wait(&signal));
        signal.arrive();
        signal.present(&wait, 1);

        // The frames after it take a signal each without the display
        // having taken a frame for it, and queue two deep, until the
        // wait that takes one more. (Of two signals the wait after
        // takes one as its frame's and the other as left over.)
        for (1..DisplayWait.recount_after) |_| {
            try testing.expect(wait.wait(&signal));
            signal.present(&wait, 1);
        }
        try testing.expectEqual(2, signal.deepest);
        signal.deepest = 0;
        for (0..100) |_| {
            try testing.expect(wait.wait(&signal));
            signal.present(&wait, 1);
        }
        try testing.expectEqual(1, signal.deepest);
        try testing.expectEqual(0, signal.gave_up);

        // A new chain has no such wait, whatever the old one was
        // presented.
        signal.present(&wait, 0);
        wait.reset();
        const before = signal.refreshes;
        for (0..10) |_| {
            try testing.expect(wait.wait(&signal));
            signal.present(&wait, 1);
        }
        try testing.expectEqual(9, signal.refreshes - before);
    }
}

test "d3d11: a key held down has no wait longer than the display takes a frame" {
    const testing = std.testing;

    // Frames at interval 0 with fewer waits between them than it
    // takes to come to the wait that takes a signal more: whether
    // those frames leave signals or not, and when, no wait is for
    // anything but the frame before it. A wait for their signals
    // here is what cost a key held down its frames at interval 0.
    for (std.enums.values(TestSignal.Unpaced)) |unpaced| {
        var signal: TestSignal = .{ .unpaced = unpaced };
        var wait: DisplayWait = .{};
        for (0..50) |_| {
            signal.present(&wait, 0);
            signal.present(&wait, 0);
            for (1..DisplayWait.recount_after) |_| {
                const before = signal.refreshes;
                try testing.expect(wait.wait(&signal));
                try testing.expect(signal.refreshes - before <= 1);
                signal.arrive();
                signal.present(&wait, 1);
            }
            signal.refresh();
        }
        try testing.expectEqual(0, signal.gave_up);
    }
}

test "d3d11: frames presented without a wait between them are all waited for" {
    const testing = std.testing;
    var signal: TestSignal = .{ .signals = 0 };
    var wait: DisplayWait = .{};

    // Three frames at interval 1 with no wait between them (it takes
    // another thread to do that): the next wait lasts until the display
    // has taken all three.
    for (0..3) |_| signal.present(&wait, 1);
    try testing.expect(wait.wait(&signal));
    try testing.expectEqual(0, signal.queued);
    try testing.expectEqual(3, signal.refreshes);
    try testing.expectEqual(0, signal.gave_up);
}

test "d3d11: a display that takes no frames holds each wait to the cap" {
    const testing = std.testing;
    var signal: TestSignal = .{ .on = false };
    var wait: DisplayWait = .{};

    // The first frame has nothing to wait for; each one after gives up
    // once, and is not waited for again by the next.
    for (0..5) |i| {
        try testing.expectEqual(i == 0, wait.wait(&signal));
        signal.present(&wait, 1);
    }
    try testing.expectEqual(4, signal.gave_up);
    try testing.expectEqual(1, wait.owed.load(.monotonic));
    const cap_refreshes = DisplayWait.cap_ms / TestSignal.refresh_ms + 1;

    // A handle that stays signalled does not hold the thread either.
    const Stuck = struct {
        taken: usize = 0,
        pub fn take(self: *@This(), _: u32) bool {
            self.taken += 1;
            return true;
        }
    };
    // Nor is a wait that gave up made longer by being the one that
    // would take a signal more.
    signal.present(&wait, 0);
    for (0..DisplayWait.recount_after + 1) |_| {
        const before = signal.refreshes;
        _ = wait.wait(&signal);
        try testing.expect(signal.refreshes - before <= cap_refreshes);
        signal.present(&wait, 1);
    }

    var stuck: Stuck = .{};
    try testing.expect(wait.wait(&stuck));
    try testing.expectEqual(1 + DisplayWait.leftover_max, stuck.taken);
}

test "d3d11: present paces a chain that waits for the display, and no other" {
    const testing = std.testing;

    for ([_]Chain{ .hwnd, .composition }) |chain| {
        for ([_]bool{ true, false }) |vsync| {
            const hwnd = try testWindow();
            defer _ = win32.DestroyWindow(hwnd);
            var r = try initWindow(hwnd, try loadCompiler(), vsync, .native, chain);
            defer r.deinit();
            try testing.expectEqual(chain, r.chain);
            try expectPresents(&r, if (chain == .composition) .PREMULTIPLIED else .IGNORE);

            // Only a chain that waits for the display is made to signal
            // when a frame is taken.
            var desc: api.DXGI_SWAP_CHAIN_DESC1 = undefined;
            try testing.expect(api.succeeded(r.swap_chain.getDesc1(&desc)));
            try testing.expectEqual(vsync, desc.Flags & api.DXGI_SWAP_CHAIN_FLAG_FRAME_LATENCY_WAITABLE_OBJECT != 0);

            if (!vsync) {
                // `window-vsync = false`: no frame waits, so there is
                // nothing to pace and no handle to wait on.
                try testing.expect(r.frame_signal == null);
                try testing.expect(!r.paceFrame());
                try testing.expect(r.paced == null);
                try testing.expectEqual(PresentPacing.burst, r.pacing.ready);
                try testing.expect(r.pacing.presented_at == null);
                continue;
            }

            // That frame had no interval chosen for it: it did not wait
            // and is owed nothing, but the next pause is counted from
            // it all the same.
            try testing.expect(r.frame_signal != null);
            try testing.expectEqual(0, r.display_wait.owed.load(.monotonic));
            try testing.expectEqual(PresentPacing.burst, r.pacing.ready);
            const first = r.pacing.presented_at.?;

            // Frames that follow at once: two go without waiting, the
            // third waits, and is owed a signal once presented.
            const soon = first.addDuration(.fromNanoseconds(std.time.ns_per_ms));
            var target = try r.initTarget(64, 48);
            defer target.deinit();
            for ([_]bool{ false, false, true }) |waits| {
                try testing.expectEqual(waits, r.paceFrameAt(soon));
                try testing.expectEqual(@as(?api.UINT, @intFromBool(waits)), r.paced);
                if (waits) r.waitForDisplay();
                try r.present(target, .{ 0, 0, 0 }, false);
                try testing.expect(r.paced == null);
                try testing.expectEqual(@as(u32, @intFromBool(waits)), r.display_wait.owed.load(.monotonic));
            }

            // A frame drawn on another thread while the render thread
            // has an interval chosen leaves that choice alone, does not
            // wait, and takes none of the burst.
            const later = r.pacing.presented_at.?.addDuration(.fromNanoseconds(PresentPacing.pause_ns));
            try testing.expect(!r.paceFrameAt(later));
            try r.present(target, .{ 0, 0, 0 }, true);
            try testing.expectEqual(@as(?api.UINT, 0), r.paced);
            try testing.expectEqual(PresentPacing.burst, r.pacing.ready);
            try testing.expectEqual(1, r.display_wait.owed.load(.monotonic));

            // A frame that had an interval chosen and then had nothing
            // to present gives the choice up, and its place in the
            // burst is still there for the next.
            r.drawFrameUnlocked();
            try testing.expect(r.paced == null);
            try testing.expectEqual(PresentPacing.burst, r.pacing.ready);
            try testing.expect(!r.paceFrameAt(later));
            try r.present(target, .{ 0, 0, 0 }, false);
            try testing.expectEqual(PresentPacing.burst - 1, r.pacing.ready);

            // The wait for that frame ends by its signal, not at the
            // cap, though the window is hidden (in a Windows 11 guest
            // 12 of 12 such frames were signalled, within 35 ms), with
            // nothing owed; and the handle goes with the chain.
            try testing.expect(r.waitForSignals());
            try testing.expectEqual(0, r.display_wait.owed.load(.monotonic));
            r.releaseGpu();
            try testing.expect(r.frame_signal == null);
            try testing.expect(!r.paceFrame());
        }
    }
}

test "d3d11: only the Basic Render Driver is a software adapter" {
    const testing = std.testing;
    var desc = std.mem.zeroes(api.DXGI_ADAPTER_DESC);

    desc.VendorId = 0x1414;
    desc.DeviceId = 0x8c;
    try testing.expect(isSoftwareAdapter(&desc));

    // Another Microsoft device is not, nor is another vendor's.
    desc.DeviceId = 0x8d;
    try testing.expect(!isSoftwareAdapter(&desc));
    desc.VendorId = 0x10de;
    desc.DeviceId = 0x8c;
    try testing.expect(!isSoftwareAdapter(&desc));
}
