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
const internal_os = @import("../../os/main.zig");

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
    return self.compileClaimed(key, compile, name, source, target);
}

/// One shader to compile ahead of its first use.
pub const Job = struct {
    name: []const u8,
    source: [:0]const u8,
    target: [:0]const u8,
};

/// The most threads `warm` compiles on. Measured on 8 processors, a
/// third thread brought the first frame no earlier than two and made
/// the first window and the shell start later: the threads that make
/// the window run at the same time. Set to 1, the shaders warm one
/// after another as before.
pub const max_warm_threads = 2;

/// How many threads to warm on with `cpus` processors: one is left to
/// the main thread and one to the thread that starts the shell.
pub fn warmThreads(cpus: usize) usize {
    return std.math.clamp(cpus -| 2, 1, max_warm_threads);
}

/// Compile `source` into the cache unless it is there or a thread is
/// compiling it. Never waits for another thread, so threads that only
/// call this cannot wait for each other.
pub fn prefetch(
    self: *ShaderCache,
    compile: api.D3DCompileFn,
    name: []const u8,
    source: [:0]const u8,
    target: [:0]const u8,
) Error!void {
    const key = keyOf(source, target);
    if (!try self.claimFree(key)) return;
    _ = try self.compileClaimed(key, compile, name, source, target);
}

/// Compile `jobs`, in their order, on up to `threads` threads, this one
/// included. Returns when every job is compiled, has failed (logged, and
/// left to whoever asks for it next), or is being compiled by a thread
/// that is not one of these. The threads started here have ended by then.
pub fn warm(
    self: *ShaderCache,
    compile: api.D3DCompileFn,
    jobs: []const Job,
    threads: usize,
) void {
    var work: Warm = .{ .cache = self, .compile = compile, .jobs = jobs };
    var handles: [max_warm_threads - 1]std.Thread = undefined;
    var spawned: usize = 0;
    // `work` is on this stack: no thread may outlive this call.
    defer for (handles[0..spawned]) |t| t.join();

    const wanted = @min(threads, max_warm_threads, jobs.len);
    for (&handles) |*handle| {
        if (spawned + 1 >= wanted) break;
        handle.* = std.Thread.spawn(
            internal_os.thread_config,
            Warm.run,
            .{&work},
        ) catch |err| {
            // Fewer threads, never fewer jobs: this one does the rest.
            log.warn("shader warmup thread failed to start err={}", .{err});
            break;
        };
        handle.setName(global.io(), "shader-warmup") catch {};
        spawned += 1;
    }
    work.run();
}

const Warm = struct {
    cache: *ShaderCache,
    compile: api.D3DCompileFn,
    jobs: []const Job,
    next: std.atomic.Value(usize) = .init(0),

    fn run(self: *Warm) void {
        while (true) {
            const i = self.next.fetchAdd(1, .monotonic);
            if (i >= self.jobs.len) return;
            const job = self.jobs[i];
            self.cache.prefetch(self.compile, job.name, job.source, job.target) catch |err|
                log.warn("shader warmup {s} ({s}) failed err={}", .{ job.name, job.target, err });
        }
    }
};

/// Compile the source of an entry this thread has claimed. The entry is
/// settled on every path out of here: a thread that waits for it must not
/// wait for a compile that nobody runs.
fn compileClaimed(
    self: *ShaderCache,
    key: Key,
    compile: api.D3DCompileFn,
    name: []const u8,
    source: [:0]const u8,
    target: [:0]const u8,
) Error![]const u8 {
    var bytes: ?[]const u8 = null;
    defer self.settle(key, bytes);

    const blob = try compileShader(compile, name, source, target);
    defer api.release(blob);
    bytes = try self.alloc.dupe(u8, blob.bytes());
    return bytes.?;
}

/// Claims `key` if nobody has it or is compiling it: true when the entry
/// is now `compiling` and the caller's, who must call `settle`.
fn claimFree(self: *ShaderCache, key: Key) Allocator.Error!bool {
    const io = global.io();
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);

    const entry = try self.entries.getOrPut(self.alloc, key);
    if (entry.found_existing) return false;
    entry.value_ptr.* = .compiling;
    return true;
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

/// What a release build compiles with.
pub const release_flags: api.UINT = api.D3DCOMPILE_ENABLE_STRICTNESS |
    api.D3DCOMPILE_OPTIMIZATION_LEVEL3;

/// What this build compiles with. Debug builds keep the shader
/// debuggable; the debug information holds the time of the compile and
/// an id made for it, so their bytes differ from one compile to the next.
const build_flags: api.UINT = if (builtin.mode == .debug)
    api.D3DCOMPILE_ENABLE_STRICTNESS | api.D3DCOMPILE_DEBUG |
        api.D3DCOMPILE_SKIP_OPTIMIZATION
else
    release_flags;

/// Compile one shader stage with this build's flags.
fn compileShader(
    compile: api.D3DCompileFn,
    name: []const u8,
    source: [:0]const u8,
    target: [:0]const u8,
) error{ShaderCompileFailed}!*api.ID3DBlob {
    return compileWithFlags(compile, name, source, target, build_flags);
}

/// Compile one shader stage. The compiler's messages go to the log:
/// at warn level when it failed, as the caller decides what a
/// failure means (shaders.zig's initPostPipelines leaves a custom shader
/// out at warn; its PipelineDescription.initPipeline logs a built-in one's
/// failure as an error), and at debug level otherwise.
pub fn compileWithFlags(
    compile: api.D3DCompileFn,
    name: []const u8,
    source: [:0]const u8,
    target: [:0]const u8,
    flags: api.UINT,
) error{ShaderCompileFailed}!*api.ID3DBlob {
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

/// For tests: `warm` run on a thread of its own.
const TestWarm = struct {
    cache: *ShaderCache,
    jobs: []const Job,
    threads: usize,
    thread: ?std.Thread = null,

    fn start(self: *TestWarm) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *TestWarm) void {
        self.cache.warm(&FakeCompiler.compile, self.jobs, self.threads);
    }

    fn finish(self: *TestWarm) void {
        FakeCompiler.let_go.set(std.testing.io);
        if (self.thread) |t| t.join();
        self.thread = null;
    }
};

fn testJob(source: [:0]const u8) Job {
    return .{ .name = "test", .source = source, .target = "ps_5_0" };
}

test "d3d11 shader cache: thread count for the warmup" {
    const testing = std.testing;
    try testing.expectEqual(@as(usize, 1), warmThreads(0));
    try testing.expectEqual(@as(usize, 1), warmThreads(1));
    try testing.expectEqual(@as(usize, 1), warmThreads(3));
    try testing.expectEqual(@as(usize, 2), warmThreads(4));
    try testing.expectEqual(@as(usize, max_warm_threads), warmThreads(5));
    try testing.expectEqual(@as(usize, max_warm_threads), warmThreads(64));
}

test "d3d11 shader cache: the warmup compiles on several threads, each job once" {
    const testing = std.testing;
    FakeCompiler.reset();
    FakeCompiler.gate_at = max_warm_threads;
    var cache: ShaderCache = .init(testing.allocator);
    defer cache.deinit();

    const jobs = [_]Job{
        testJob("slow a"), testJob("slow b"), testJob("slow c"),
        testJob("slow d"), testJob("slow e"),
    };
    // More threads asked for than the cap.
    var warm_run: TestWarm = .{ .cache = &cache, .jobs = &jobs, .threads = 8 };
    defer warm_run.finish();
    try warm_run.start();

    const together = FakeCompiler.at_gate.waitTimeout(testing.io, FakeCompiler.timeout);
    warm_run.finish();
    try together;

    try testing.expectEqual(@as(u32, max_warm_threads), FakeCompiler.max_in_flight.load(.monotonic));
    try testing.expectEqual(@as(u32, jobs.len), FakeCompiler.compiles.load(.monotonic));
    try testing.expectEqual(@as(usize, jobs.len), cache.entries.count());
    try testing.expectEqual(@as(i32, 0), FakeCompiler.live_blobs.load(.monotonic));
}

test "d3d11 shader cache: the warmup starts with the first job of the list" {
    const testing = std.testing;
    FakeCompiler.reset();
    var cache: ShaderCache = .init(testing.allocator);
    defer cache.deinit();

    const jobs = [_]Job{ testJob("slow a"), testJob("b"), testJob("c") };
    var warm_run: TestWarm = .{ .cache = &cache, .jobs = &jobs, .threads = 1 };
    defer warm_run.finish();
    try warm_run.start();

    // Inside the first job, and nothing else compiled yet.
    const inside = FakeCompiler.at_gate.waitTimeout(testing.io, FakeCompiler.timeout);
    const before = FakeCompiler.compiles.load(.monotonic);
    warm_run.finish();
    try inside;
    try testing.expectEqual(@as(u32, 1), before);
    try testing.expectEqual(@as(u32, 3), FakeCompiler.compiles.load(.monotonic));
}

/// For tests: what a renderer does while the warmup runs. It compiles
/// the jobs nobody has started, without waiting, then asks for each.
const TestSteal = struct {
    cache: *ShaderCache,
    jobs: []const Job,
    passed: std.Io.Event = .unset,
    failed: bool = false,
    thread: ?std.Thread = null,

    fn start(self: *TestSteal) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *TestSteal) void {
        const fake = &FakeCompiler.compile;
        for (self.jobs) |job| self.cache.prefetch(fake, job.name, job.source, job.target) catch {
            self.failed = true;
        };
        self.passed.set(std.testing.io);
        for (self.jobs) |job| _ = self.cache.bytecode(fake, job.name, job.source, job.target) catch {
            self.failed = true;
        };
    }

    fn finish(self: *TestSteal) void {
        FakeCompiler.let_go.set(std.testing.io);
        if (self.thread) |t| t.join();
        self.thread = null;
    }
};

test "d3d11 shader cache: an asker compiles what the warmup has not started" {
    const testing = std.testing;
    FakeCompiler.reset();
    var cache: ShaderCache = .init(testing.allocator);
    defer cache.deinit();

    // One warmup thread, held inside the first job.
    const jobs = [_]Job{ testJob("slow a"), testJob("b"), testJob("c"), testJob("d") };
    var warm_run: TestWarm = .{ .cache = &cache, .jobs = &jobs, .threads = 1 };
    var steal: TestSteal = .{ .cache = &cache, .jobs = &jobs };
    defer warm_run.finish();
    defer steal.finish();
    try warm_run.start();
    try FakeCompiler.at_gate.waitTimeout(testing.io, FakeCompiler.timeout);

    // The asker gets through its pass while the first job is held: it
    // compiled the other three itself and waited for nothing. Then it
    // asks for the first and waits for the warmup's compile of it.
    try steal.start();
    const passed = steal.passed.waitTimeout(testing.io, FakeCompiler.timeout);
    const during = FakeCompiler.compiles.load(.monotonic);
    const waiting = expectWaiters(&cache, 1);
    warm_run.finish();
    steal.finish();
    try passed;
    try waiting;

    try testing.expectEqual(@as(u32, jobs.len), during);
    try testing.expect(!steal.failed);
    try testing.expectEqual(@as(u32, jobs.len), FakeCompiler.compiles.load(.monotonic));
    try testing.expectEqual(@as(usize, jobs.len), cache.entries.count());
    try testing.expectEqual(@as(i32, 0), FakeCompiler.live_blobs.load(.monotonic));
}

test "d3d11 shader cache: warmup and askers together compile each job once" {
    // A guard that depends on timing: it cannot fail on correct code,
    // and a race in the claim shows as a second compile in some round.
    const testing = std.testing;
    const jobs = [_]Job{
        testJob("a"), testJob("b"), testJob("c"), testJob("d"), testJob("e"),
        testJob("f"), testJob("g"), testJob("h"), testJob("i"), testJob("j"),
    };
    for (0..50) |_| {
        FakeCompiler.reset();
        var cache: ShaderCache = .init(testing.allocator);
        defer cache.deinit();

        var steals: [2]TestSteal = @splat(.{ .cache = &cache, .jobs = &jobs });
        defer for (&steals) |*s| s.finish();
        for (&steals) |*s| try s.start();
        cache.warm(&FakeCompiler.compile, &jobs, max_warm_threads);
        for (&steals) |*s| s.finish();

        for (&steals) |*s| try testing.expect(!s.failed);
        try testing.expectEqual(@as(u32, jobs.len), FakeCompiler.compiles.load(.monotonic));
        try testing.expectEqual(@as(usize, jobs.len), cache.entries.count());
        try testing.expectEqual(@as(i32, 0), FakeCompiler.live_blobs.load(.monotonic));
    }
}
