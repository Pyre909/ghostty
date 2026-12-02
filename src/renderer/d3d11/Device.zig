//! The Direct3D 11 render device of the app.
//!
//! Metal and OpenGL keep here the state that the renderers of every
//! surface share: the MTLDevice, the EGL display and config. Direct3D 11
//! keeps nothing here. Its device and immediate context are the
//! renderer's, one per surface: the immediate context is not safe to use
//! from two threads, and a device that is lost is replaced by the renderer
//! that lost it together with everything it created on it, see
//! `D3D11.recoverDevice`. Sharing one device between surfaces would need
//! deferred contexts and a recovery that reaches every surface, which is
//! a change of its own.
//!
//! What every surface does share is device-independent: the compiled
//! shaders, in the process's ShaderCache, which `warmup` fills before the
//! first window needs them.
const Device = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;

const D3D11 = @import("../D3D11.zig");
const ShaderCache = @import("ShaderCache.zig");
const shaders = @import("shaders.zig");

/// Options used when creating the Direct3D 11 device. There are none:
/// each renderer creates its own device for its window.
pub const Options = struct {};

pub fn init(alloc: Allocator, options: Options) !*Device {
    _ = options;
    const self = try alloc.create(Device);
    self.* = .{};
    return self;
}

pub fn deinit(self: *Device, alloc: Allocator) void {
    alloc.destroy(self);
}

/// Compile the built-in shaders into the process's cache. App.create runs
/// this on a thread of its own, which starts one more for it where there
/// are processors for it (ShaderCache.max_warm_threads), so the
/// compile overlaps the first window's creation instead of delaying its
/// first frame. A renderer that starts before it finishes asks the same
/// cache: it compiles the shaders nobody has started and waits for the
/// rest, and a shader compiles once.
/// Without a compiler there is nothing to warm, and the renderer reports
/// it.
pub fn warmup() void {
    const compile = D3D11.loadCompiler() catch return;
    const cpus = std.Thread.getCpuCount() catch 1;
    shaders.warmCache(compile, &ShaderCache.process, ShaderCache.warmThreads(cpus));
}
