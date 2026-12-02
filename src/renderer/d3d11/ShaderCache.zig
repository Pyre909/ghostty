//! Compiled shader bytecode, shared by every surface of the process.
//!
//! D3DCompile is the costly part of a surface's start: the built-in
//! pipelines take about 100 ms of it on each new window, tab or split
//! (ReleaseFast, arm64), and every surface compiles the same sources. DXBC
//! does not depend on the device it is created on, so a source compiles
//! once per process and every later surface creates its shaders from the
//! bytecode kept here.
//!
//! An entry is keyed by the SHA-256 of the target and the source. The
//! compile flags are not in the key: they are fixed by the build mode, and
//! the cache lives only as long as the process. A cache kept on disk would
//! need them in the key, and the compiler's version too.
//!
//! A compiled entry is never removed: the built-in sources are a fixed
//! set, and a custom shader adds one entry per distinct source the
//! process loads. A source that fails to compile is removed, so the next
//! ask compiles it again.
const ShaderCache = @This();

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

const api = @import("api.zig");
const global = @import("../../global.zig");

const log = std.log.scoped(.d3d11);

/// The process's cache, which every surface uses. It is never freed: like
/// the compiler module it fronts, it belongs to the process.
pub var process: ShaderCache = .init(std.heap.smp_allocator);

alloc: Allocator,

/// Guards `entries` and `waiters`. It is not held while a source
/// compiles: the entry says that a thread is compiling it, so surfaces
/// created together (a restored session's windows) still compile a source
/// once, while different sources compile at the same time on the threads
/// that ask for them. Neither D3DCompile nor the log runs under it.
mutex: std.Io.Mutex = .init,

/// Woken, all waiters, whenever a `compiling` entry is settled: made
/// `ready`, or removed because the compile failed.
settled: std.Io.Condition = .init,

entries: std.AutoHashMapUnmanaged(Key, Entry) = .empty,

/// How many threads wait on `settled`. Only the tests read it, to know
/// that a thread has reached its wait.
waiters: u32 = 0,

const Key = [Sha256.digest_length]u8;

const Entry = union(enum) {
    /// One thread is compiling it, without the lock; that thread alone
    /// settles the entry. Whoever else asks for it waits on `settled`.
    compiling,

    /// The bytecode. Written once, and freed only by `deinit`.
    ready: []const u8,
};

pub const Error = error{ ShaderCompileFailed, OutOfMemory };

pub fn init(alloc: Allocator) ShaderCache {
    return .{ .alloc = alloc };
}

pub fn deinit(self: *ShaderCache) void {
    var it = self.entries.valueIterator();
    while (it.next()) |entry| switch (entry.*) {
        // A thread still inside `bytecode` would settle a freed cache.
        .compiling => unreachable,
        .ready => |bytes| self.alloc.free(bytes),
    };
    self.entries.deinit(self.alloc);
    self.* = undefined;
}

/// The bytecode of `source` compiled for `target` (entry point `main`),
/// compiled with `compile` unless the cache holds it. The slice lives as
/// long as the cache. A source that fails to compile is not kept: its
/// errors are logged each time it is asked for, as before the cache.
///
/// Safe to call from several threads. A source another thread is
/// compiling is waited for, not compiled again; if that compile fails,
/// each thread that waited compiles it in turn and gets its own error.
pub fn bytecode(
    self: *ShaderCache,
    compile: api.D3DCompileFn,
    name: []const u8,
    source: [:0]const u8,
    target: [:0]const u8,
) Error![]const u8 {
    const key = keyOf(source, target);
    if (try self.claim(key)) |bytes| return bytes;

    // The entry is ours to settle, and is settled on every path out of
    // here: a thread that waits for it must not wait for a compile that
    // nobody runs.
    var bytes: ?[]const u8 = null;
    defer self.settle(key, bytes);

    const blob = try compileShader(compile, name, source, target);
    defer api.release(blob);
    bytes = try self.alloc.dupe(u8, blob.bytes());
    return bytes.?;
}

/// The bytecode under `key` once it is there, waiting while another
/// thread compiles it. Null when nobody has it or is compiling it: the
/// entry is then `compiling` and the caller's, who must call `settle`.
fn claim(self: *ShaderCache, key: Key) Allocator.Error!?[]const u8 {
    const io = global.io();
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);

    while (true) {
        const entry = try self.entries.getOrPut(self.alloc, key);
        if (!entry.found_existing) {
            entry.value_ptr.* = .compiling;
            return null;
        }
        switch (entry.value_ptr.*) {
            .ready => |bytes| return bytes,
            .compiling => {
                // The wait gives the lock up, and the map can grow or
                // lose this entry meanwhile, so `entry` is dead after
                // it: the loop looks the key up again.
                self.waiters += 1;
                defer self.waiters -= 1;
                self.settled.waitUncancelable(io, &self.mutex);
            },
        }
    }
}

/// Ends a claim: the entry becomes `bytes`, or goes when there are none
/// (the compile failed), so that the next thread to ask compiles it.
fn settle(self: *ShaderCache, key: Key, bytes: ?[]const u8) void {
    const io = global.io();
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);

    if (bytes) |b| {
        self.entries.getPtr(key).?.* = .{ .ready = b };
    } else {
        const removed = self.entries.remove(key);
        std.debug.assert(removed);
    }
    self.settled.broadcast(io);
}

fn keyOf(source: []const u8, target: []const u8) Key {
    var h: Sha256 = .init(.{});
    // The target's NUL separates it from the source: "ps_5_0" ++ "x" is
    // not "ps_5_0x" ++ "".
    h.update(target);
    h.update(&.{0});
    h.update(source);
    return h.finalResult();
}

/// Compile one shader stage. Debug builds keep the shader debuggable;
/// release builds optimize fully. The compiler's messages go to the log in
/// both cases: at warn level when it failed, as the caller decides what a
/// failure means (shaders.zig's initPostPipelines leaves a custom shader
/// out at warn; its PipelineDescription.initPipeline logs a built-in one's
/// failure as an error), and at debug level otherwise.
fn compileShader(
    compile: api.D3DCompileFn,
    name: []const u8,
    source: [:0]const u8,
    target: [:0]const u8,
) error{ShaderCompileFailed}!*api.ID3DBlob {
    const flags: api.UINT = api.D3DCOMPILE_ENABLE_STRICTNESS |
        if (comptime builtin.mode == .debug)
            api.D3DCOMPILE_DEBUG | api.D3DCOMPILE_SKIP_OPTIMIZATION
        else
            api.D3DCOMPILE_OPTIMIZATION_LEVEL3;

    var shader: ?*api.ID3DBlob = null;
    var messages: ?*api.ID3DBlob = null;
    const hr = compile(
        source.ptr,
        source.len,
        null,
        null,
        null,
        "main",
        target.ptr,
        flags,
        0,
        &shader,
        &messages,
    );
    defer if (messages) |m| api.release(m);

    if (api.failed(hr)) {
        if (shader) |s| api.release(s);
        log.warn("D3DCompile {s} ({s}) failed hr=0x{x}: {s}", .{
            name,
            target,
            @as(u32, @bitCast(hr)),
            if (messages) |m| trimMessages(m.bytes()) else "(no compiler output)",
        });
        return error.ShaderCompileFailed;
    }
    if (messages) |m| {
        const text = trimMessages(m.bytes());
        if (text.len > 0) log.debug("D3DCompile {s} ({s}): {s}", .{ name, target, text });
    }

    return shader orelse error.ShaderCompileFailed;
}

/// The compiler's text is NUL-terminated and ends with a newline.
fn trimMessages(text: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, text, 0) orelse text.len;
    return std.mem.trimEnd(u8, text[0..end], "\r\n ");
}

/// For tests: a D3DCompile that counts its calls and returns a blob of the
/// target and the source, or fails for a source that starts with "bad" or
/// "slowbad". A blob's bytes are overwritten when it is released, so
/// bytecode kept past the blob's life shows up as wrong bytes.
///
/// A source that starts with "slow" stays inside the compiler until a
/// test sets `let_go`, so that a test decides what happens while a
/// compile is under way. `at_gate` is set once `gate_at` such compiles
/// are inside at the same time. Both waits have a timeout: a test of
/// code that never gets there fails instead of hanging.
pub const FakeCompiler = struct {
    pub var compiles: std.atomic.Value(u32) = .init(0);
    pub var live_blobs: std.atomic.Value(i32) = .init(0);
    pub var in_flight: std.atomic.Value(u32) = .init(0);
    pub var max_in_flight: std.atomic.Value(u32) = .init(0);
    pub var gate_at: u32 = 1;
    pub var at_gate: std.Io.Event = .unset;
    pub var let_go: std.Io.Event = .unset;

    pub const timeout: std.Io.Timeout = .{ .duration = .{
        .raw = .fromSeconds(5),
        .clock = .awake,
    } };

    const Blob = struct {
        blob: api.ID3DBlob = .{ .vtable = &vtable },
        data: []u8,

        const vtable: api.ID3DBlob.VTable = .{
            .base = .{ .QueryInterface = queryInterface, .AddRef = addRef, .Release = release },
            .GetBufferPointer = bufferPointer,
            .GetBufferSize = bufferSize,
        };

        fn of(u: anytype) *Blob {
            const b: *api.ID3DBlob = @ptrCast(@alignCast(u));
            return @fieldParentPtr("blob", b);
        }
        fn queryInterface(_: *api.IUnknown, _: api.REFIID, out: *?*anyopaque) callconv(api.cc) api.HRESULT {
            out.* = null;
            return api.E_FAIL;
        }
        fn addRef(_: *api.IUnknown) callconv(api.cc) api.ULONG {
            unreachable; // the cache never shares a blob
        }
        fn release(u: *api.IUnknown) callconv(api.cc) api.ULONG {
            const self = of(u);
            @memset(self.data, 0xAA);
            std.testing.allocator.free(self.data);
            std.testing.allocator.destroy(self);
            _ = live_blobs.fetchSub(1, .monotonic);
            return 0;
        }
        fn bufferPointer(b: *api.ID3DBlob) callconv(api.cc) *anyopaque {
            return of(b).data.ptr;
        }
        fn bufferSize(b: *api.ID3DBlob) callconv(api.cc) api.SIZE_T {
            return of(b).data.len;
        }

        fn create(parts: []const []const u8) ?*api.ID3DBlob {
            const data = std.mem.concat(std.testing.allocator, u8, parts) catch return null;
            const self = std.testing.allocator.create(Blob) catch {
                std.testing.allocator.free(data);
                return null;
            };
            self.* = .{ .data = data };
            _ = live_blobs.fetchAdd(1, .monotonic);
            return &self.blob;
        }
    };

    pub fn reset() void {
        compiles.store(0, .monotonic);
        live_blobs.store(0, .monotonic);
        in_flight.store(0, .monotonic);
        max_in_flight.store(0, .monotonic);
        gate_at = 1;
        at_gate = .unset;
        let_go = .unset;
    }

    pub fn compile(
        data: *const anyopaque,
        data_size: api.SIZE_T,
        _: ?api.LPCSTR,
        _: ?[*]const api.D3D_SHADER_MACRO,
        _: ?*api.ID3DInclude,
        _: ?api.LPCSTR,
        target: api.LPCSTR,
        _: api.UINT,
        _: api.UINT,
        shader: *?*api.ID3DBlob,
        messages: ?*?*api.ID3DBlob,
    ) callconv(api.cc) api.HRESULT {
        _ = compiles.fetchAdd(1, .monotonic);
        const source = @as([*]const u8, @ptrCast(data))[0..data_size];
        if (std.mem.startsWith(u8, source, "slow")) {
            const io = std.testing.io;
            const n = in_flight.fetchAdd(1, .monotonic) + 1;
            _ = max_in_flight.fetchMax(n, .monotonic);
            if (n >= gate_at) at_gate.set(io);
            let_go.waitTimeout(io, timeout) catch {};
            _ = in_flight.fetchSub(1, .monotonic);
        }
        if (std.mem.startsWith(u8, source, "bad") or
            std.mem.startsWith(u8, source, "slowbad"))
        {
            shader.* = null;
            if (messages) |m| m.* = Blob.create(&.{"error X3000: bad source\n\x00"});
            return api.E_FAIL;
        }
        shader.* = Blob.create(&.{ std.mem.span(target), ":", source }) orelse return api.E_FAIL;
        if (messages) |m| m.* = null;
        return api.S_OK;
    }
};

test "d3d11 shader cache: a source compiles once per target, from then on from the cache" {
    const testing = std.testing;
    FakeCompiler.reset();
    var cache: ShaderCache = .init(testing.allocator);
    defer cache.deinit();
    const fake = &FakeCompiler.compile;

    const ps = try cache.bytecode(fake, "a", "float4 main()", "ps_5_0");
    try testing.expectEqualStrings("ps_5_0:float4 main()", ps);
    try testing.expectEqual(@as(u32, 1), FakeCompiler.compiles.load(.monotonic));
    // The blob is released; the bytes are the cache's own copy.
    try testing.expectEqual(@as(i32, 0), FakeCompiler.live_blobs.load(.monotonic));

    // The same source and target, under another pipeline's name: a hit,
    // the very bytes of the first.
    const again = try cache.bytecode(fake, "b", "float4 main()", "ps_5_0");
    try testing.expectEqual(@as(u32, 1), FakeCompiler.compiles.load(.monotonic));
    try testing.expectEqual(ps.ptr, again.ptr);

    // Another target, or another source: a compile each.
    const vs = try cache.bytecode(fake, "a", "float4 main()", "vs_5_0");
    try testing.expectEqualStrings("vs_5_0:float4 main()", vs);
    const other = try cache.bytecode(fake, "a", "float4 main() ", "ps_5_0");
    try testing.expectEqualStrings("ps_5_0:float4 main() ", other);
    try testing.expectEqual(@as(u32, 3), FakeCompiler.compiles.load(.monotonic));
    try testing.expectEqual(@as(usize, 3), cache.entries.count());

    // The first entries are untouched by the later ones.
    try testing.expectEqualStrings("ps_5_0:float4 main()", ps);
}

test "d3d11 shader cache: a source that fails to compile is not kept" {
    const testing = std.testing;
    FakeCompiler.reset();
    var cache: ShaderCache = .init(testing.allocator);
    defer cache.deinit();
    const fake = &FakeCompiler.compile;

    try testing.expectError(error.ShaderCompileFailed, cache.bytecode(fake, "custom shader", "bad", "ps_5_0"));
    try testing.expectError(error.ShaderCompileFailed, cache.bytecode(fake, "custom shader", "bad", "ps_5_0"));
    // Compiled, and failed, each time: no entry stands for the failure.
    try testing.expectEqual(@as(u32, 2), FakeCompiler.compiles.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), cache.entries.count());
    // The error blobs are released.
    try testing.expectEqual(@as(i32, 0), FakeCompiler.live_blobs.load(.monotonic));

    // A good source after a failure is kept as usual.
    _ = try cache.bytecode(fake, "a", "good", "ps_5_0");
    _ = try cache.bytecode(fake, "a", "good", "ps_5_0");
    try testing.expectEqual(@as(u32, 3), FakeCompiler.compiles.load(.monotonic));
}

test "d3d11 shader cache: the target is part of the key, not part of the source" {
    // "ps_5_0" with "x..." and "ps_5_0x" with "..." hash different bytes.
    const testing = std.testing;
    try testing.expect(!std.mem.eql(u8, &keyOf("x", "ps_5_0"), &keyOf("", "ps_5_0x")));
    try testing.expect(!std.mem.eql(u8, &keyOf("a", "ps_5_0"), &keyOf("a", "vs_5_0")));
    try testing.expectEqualSlices(u8, &keyOf("a", "ps_5_0"), &keyOf("a", "ps_5_0"));
}

/// For tests: one ask of the cache, run on a thread of its own.
const TestAsk = struct {
    cache: *ShaderCache,
    source: [:0]const u8,
    result: Error![]const u8 = error.ShaderCompileFailed,
    thread: ?std.Thread = null,

    fn start(self: *TestAsk) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *TestAsk) void {
        self.result = self.cache.bytecode(&FakeCompiler.compile, "test", self.source, "ps_5_0");
    }

    /// Lets every compile go and waits for the thread, if it started.
    fn finish(self: *TestAsk) void {
        FakeCompiler.let_go.set(std.testing.io);
        if (self.thread) |t| t.join();
        self.thread = null;
    }
};

test "d3d11 shader cache: different sources compile at the same time" {
    const testing = std.testing;
    FakeCompiler.reset();
    FakeCompiler.gate_at = 2;
    var cache: ShaderCache = .init(testing.allocator);
    defer cache.deinit();

    var a: TestAsk = .{ .cache = &cache, .source = "slow a" };
    var b: TestAsk = .{ .cache = &cache, .source = "slow b" };
    defer a.finish();
    defer b.finish();
    try a.start();
    try b.start();

    // Both are inside the compiler before either is let out of it.
    const both = FakeCompiler.at_gate.waitTimeout(testing.io, FakeCompiler.timeout);
    a.finish();
    b.finish();
    try both;

    try testing.expectEqual(@as(u32, 2), FakeCompiler.max_in_flight.load(.monotonic));
    try testing.expectEqual(@as(u32, 2), FakeCompiler.compiles.load(.monotonic));
    try testing.expectEqualStrings("ps_5_0:slow a", try a.result);
    try testing.expectEqualStrings("ps_5_0:slow b", try b.result);
    try testing.expectEqual(@as(i32, 0), FakeCompiler.live_blobs.load(.monotonic));
}

/// For tests: the testing allocator, but for one allocation that fails.
/// (std.testing.FailingAllocator fails every allocation from its index
/// on, and here the thread that waited has to get its bytes.) The counter
/// is not atomic: the tests allocate from one thread at a time.
const FailOnce = struct {
    fail_at: usize,
    allocations: usize = 0,

    fn allocator(self: *FailOnce) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *FailOnce = @ptrCast(@alignCast(ctx));
        defer self.allocations += 1;
        if (self.allocations == self.fail_at) return null;
        return std.testing.allocator.rawAlloc(len, alignment, ra);
    }
    fn resize(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        return std.testing.allocator.rawResize(memory, alignment, new_len, ra);
    }
    fn remap(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        return std.testing.allocator.rawRemap(memory, alignment, new_len, ra);
    }
    fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        std.testing.allocator.rawFree(memory, alignment, ra);
    }
};

/// For tests: waits until `n` threads wait in the cache for a compile.
fn expectWaiters(cache: *ShaderCache, n: u32) !void {
    const io = std.testing.io;
    for (0..5000) |_| {
        cache.mutex.lockUncancelable(io);
        const waiters = cache.waiters;
        cache.mutex.unlock(io);
        if (waiters == n) return;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    return error.TestExpectedWaiters;
}

test "d3d11 shader cache: a source asked for by many threads compiles once" {
    const testing = std.testing;
    FakeCompiler.reset();
    var cache: ShaderCache = .init(testing.allocator);
    defer cache.deinit();

    var asks: [8]TestAsk = @splat(.{ .cache = &cache, .source = "slow a" });
    defer for (&asks) |*ask| ask.finish();

    // One thread is inside the compiler, then the rest ask.
    try asks[0].start();
    try FakeCompiler.at_gate.waitTimeout(testing.io, FakeCompiler.timeout);
    for (asks[1..]) |*ask| try ask.start();
    try expectWaiters(&cache, asks.len - 1);
    for (&asks) |*ask| ask.finish();

    try testing.expectEqual(@as(u32, 1), FakeCompiler.compiles.load(.monotonic));
    try testing.expectEqual(@as(i32, 0), FakeCompiler.live_blobs.load(.monotonic));
    const first = try asks[0].result;
    try testing.expectEqualStrings("ps_5_0:slow a", first);
    for (asks[1..]) |*ask| try testing.expectEqual(first.ptr, (try ask.result).ptr);
}

test "d3d11 shader cache: a failed compile is tried again by the thread that waited" {
    const testing = std.testing;
    FakeCompiler.reset();
    var cache: ShaderCache = .init(testing.allocator);
    defer cache.deinit();

    var a: TestAsk = .{ .cache = &cache, .source = "slowbad" };
    var b: TestAsk = .{ .cache = &cache, .source = "slowbad" };
    defer a.finish();
    defer b.finish();

    try a.start();
    try FakeCompiler.at_gate.waitTimeout(testing.io, FakeCompiler.timeout);
    try b.start();
    try expectWaiters(&cache, 1);
    a.finish();
    b.finish();

    // Each got the compiler's failure from a compile of its own, and no
    // entry stands for either.
    try testing.expectError(error.ShaderCompileFailed, a.result);
    try testing.expectError(error.ShaderCompileFailed, b.result);
    try testing.expectEqual(@as(u32, 2), FakeCompiler.compiles.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), cache.entries.count());
    try testing.expectEqual(@as(i32, 0), FakeCompiler.live_blobs.load(.monotonic));
}

test "d3d11 shader cache: out of memory for the bytes leaves the source to the next thread" {
    const testing = std.testing;
    FakeCompiler.reset();
    // The first allocation is the map's, the second the first compile's
    // bytes. The waiting thread allocates nothing until its own bytes.
    var failing: FailOnce = .{ .fail_at = 1 };
    var cache: ShaderCache = .init(failing.allocator());
    defer cache.deinit();

    var a: TestAsk = .{ .cache = &cache, .source = "slow a" };
    var b: TestAsk = .{ .cache = &cache, .source = "slow a" };
    defer a.finish();
    defer b.finish();

    try a.start();
    try FakeCompiler.at_gate.waitTimeout(testing.io, FakeCompiler.timeout);
    try b.start();
    try expectWaiters(&cache, 1);
    a.finish();
    b.finish();

    try testing.expectError(error.OutOfMemory, a.result);
    try testing.expectEqualStrings("ps_5_0:slow a", try b.result);
    try testing.expectEqual(@as(u32, 2), FakeCompiler.compiles.load(.monotonic));
    try testing.expectEqual(@as(usize, 1), cache.entries.count());
    try testing.expectEqual(@as(i32, 0), FakeCompiler.live_blobs.load(.monotonic));
    try testing.expectEqual(@as(usize, 3), failing.allocations);
}
