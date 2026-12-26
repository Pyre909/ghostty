const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const glslang = @import("glslang");
const spvcross = @import("spirv_cross");
const configpkg = @import("../config.zig");
const compat_file = @import("../lib/compat/file.zig");
const global = @import("../global.zig");

const log = std.log.scoped(.shadertoy);

/// The uniform struct used for shadertoy shaders.
pub const Uniforms = extern struct {
    resolution: [3]f32 align(16),
    time: f32 align(4),
    time_delta: f32 align(4),
    frame_rate: f32 align(4),
    frame: i32 align(4),
    channel_time: [4][4]f32 align(16),
    channel_resolution: [4][4]f32 align(16),
    mouse: [4]f32 align(16),
    date: [4]f32 align(16),
    sample_rate: f32 align(4),
    current_cursor: [4]f32 align(16),
    previous_cursor: [4]f32 align(16),
    current_cursor_color: [4]f32 align(16),
    previous_cursor_color: [4]f32 align(16),
    current_cursor_style: i32 align(4),
    previous_cursor_style: i32 align(4),
    cursor_visible: i32 align(4),
    cursor_change_time: f32 align(4),
    time_focus: f32 align(4),
    focus: i32 align(4),
    palette: [256][4]f32 align(16),
    background_color: [4]f32 align(16),
    foreground_color: [4]f32 align(16),
    cursor_color: [4]f32 align(16),
    cursor_text: [4]f32 align(16),
    // The prefix declares the foreground first; see the layout test.
    selection_foreground_color: [4]f32 align(16),
    selection_background_color: [4]f32 align(16),
};

/// The target to load shaders for.
pub const Target = enum { glsl, msl, hlsl };

/// The shaders of `loadFromFiles`.
pub const Loaded = struct {
    /// Each in the target language, in the order of the paths.
    shaders: []const [:0]const u8,

    /// Whether any of them reads a uniform that changes from one frame
    /// to the next by itself (see `readsClock`).
    reads_clock: bool,
};

/// Load a set of shaders from files and convert them to the target
/// format. The shader order is preserved.
pub fn loadFromFiles(
    alloc_gpa: Allocator,
    paths: configpkg.RepeatablePath,
    target: Target,
) !Loaded {
    var list: std.ArrayList([:0]const u8) = .empty;
    defer list.deinit(alloc_gpa);
    errdefer for (list.items) |shader| alloc_gpa.free(shader);

    var reads_clock: bool = false;
    for (paths.value.items) |item| {
        const path, const optional = switch (item) {
            .optional => |path| .{ path, true },
            .required => |path| .{ path, false },
        };

        const shader, const shader_reads_clock = loadFromFile(
            alloc_gpa,
            path,
            target,
        ) catch |err| {
            if (err == error.FileNotFound and optional) {
                continue;
            }

            return err;
        };
        log.info("loaded custom shader path={s}", .{path});
        try list.append(alloc_gpa, shader);
        reads_clock = reads_clock or shader_reads_clock;
    }

    return .{
        .shaders = try list.toOwnedSlice(alloc_gpa),
        .reads_clock = reads_clock,
    };
}

/// Load a single shader from a file and convert it to the target language
/// ready to be used with renderers. The bool is whether it reads the clock
/// (see `readsClock`).
pub fn loadFromFile(
    alloc_gpa: Allocator,
    path: []const u8,
    target: Target,
) !struct { [:0]const u8, bool } {
    var arena = ArenaAllocator.init(alloc_gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    // Read it all into memory -- we don't expect shaders to be large.
    const src = src: {
        // Load the shader file
        const cwd = std.Io.Dir.cwd();
        const file = try cwd.openFile(global.io(), path, .{});
        defer file.close(global.io());
        break :src try compat_file.readToEndAlloc(
            file,
            alloc,
            4 * 1024 * 1024, // 4MB
        );
    };

    // Convert to full GLSL
    const glsl: [:0]const u8 = glsl: {
        var stream: std.Io.Writer.Allocating = .init(alloc);
        try glslFromShader(&stream.writer, src);
        try stream.writer.writeByte(0);
        break :glsl stream.written()[0 .. stream.written().len - 1 :0];
    };

    // Convert to SPIR-V
    const spirv: []const u8 = spirv: {
        var stream: std.Io.Writer.Allocating = .init(alloc);
        var errlog: SpirvLog = .{ .alloc = alloc };
        defer errlog.deinit();
        spirvFromGlsl(&stream.writer, &errlog, glsl) catch |err| {
            if (errlog.info.len > 0 or errlog.debug.len > 0) {
                log.warn("spirv error path={s} info={s} debug={s}", .{
                    path,
                    errlog.info,
                    errlog.debug,
                });
            }

            return err;
        };

        // SpirV pointer must be aligned to 4 bytes since we expect
        // a slice of words.
        var list: std.array_list.Aligned(u8, .of(u32)) = .empty;
        try list.appendSlice(alloc, stream.written());
        break :spirv list.items;
    };

    // Convert to the target language
    const shader = switch (target) {
        // Important: using the alloc_gpa here on purpose because this
        // is the final result that will be returned to the caller.
        .glsl => try glslFromSpv(alloc_gpa, spirv),
        .msl => try mslFromSpv(alloc_gpa, spirv),
        .hlsl => try hlslFromSpv(alloc_gpa, spirv),
    };
    return .{ shader, readsClock(path, spirv) };
}

/// Convert a ShaderToy shader into valid GLSL.
///
/// ShaderToy shaders aren't full shaders, they're just implementing a
/// mainImage function and don't define any of the uniforms. This function
/// will convert the ShaderToy shader into a valid GLSL shader that can be
/// compiled and linked.
pub fn glslFromShader(writer: *std.Io.Writer, src: []const u8) !void {
    const prefix = @embedFile("shaders/shadertoy_prefix.glsl");
    try writer.writeAll(prefix);
    try writer.writeAll("\n\n");
    try writer.writeAll(src);
}

/// Convert a GLSL shader into SPIR-V assembly.
pub fn spirvFromGlsl(
    writer: *std.Io.Writer,
    errlog: ?*SpirvLog,
    src: [:0]const u8,
) !void {
    // So we can run unit tests without fear.
    if (builtin.is_test) try glslang.testing.ensureInit();

    const c = glslang.c;
    const input: c.glslang_input_t = .{
        .language = c.GLSLANG_SOURCE_GLSL,
        .stage = c.GLSLANG_STAGE_FRAGMENT,
        .client = c.GLSLANG_CLIENT_VULKAN,
        .client_version = c.GLSLANG_TARGET_VULKAN_1_2,
        .target_language = c.GLSLANG_TARGET_SPV,
        .target_language_version = c.GLSLANG_TARGET_SPV_1_5,
        .code = src.ptr,
        .default_version = 100,
        .default_profile = c.GLSLANG_NO_PROFILE,
        .force_default_version_and_profile = 0,
        .forward_compatible = 0,
        .messages = c.GLSLANG_MSG_DEFAULT_BIT,
        .resource = c.glslang_default_resource(),
    };

    const shader = try glslang.Shader.create(&input);
    defer shader.delete();

    shader.preprocess(&input) catch |err| {
        if (errlog) |ptr| ptr.fromShader(shader) catch {};
        return err;
    };
    shader.parse(&input) catch |err| {
        if (errlog) |ptr| ptr.fromShader(shader) catch {};
        return err;
    };

    const program = try glslang.Program.create();
    defer program.delete();
    program.addShader(shader);
    program.link(
        c.GLSLANG_MSG_SPV_RULES_BIT |
            c.GLSLANG_MSG_VULKAN_RULES_BIT,
    ) catch |err| {
        if (errlog) |ptr| ptr.fromProgram(program) catch {};
        return err;
    };
    program.spirvGenerate(c.GLSLANG_STAGE_FRAGMENT);
    const size = program.spirvGetSize();
    const ptr = try program.spirvGetPtr();
    const ptr_u8: [*]u8 = @ptrCast(ptr);
    const slice_u8: []u8 = ptr_u8[0 .. size * 4];
    try writer.writeAll(slice_u8);
}

/// Retrieve errors from spirv compilation.
pub const SpirvLog = struct {
    alloc: Allocator,
    info: [:0]const u8 = "",
    debug: [:0]const u8 = "",

    pub fn deinit(self: *const SpirvLog) void {
        if (self.info.len > 0) self.alloc.free(self.info);
        if (self.debug.len > 0) self.alloc.free(self.debug);
    }

    fn fromShader(self: *SpirvLog, shader: *glslang.Shader) !void {
        const info = try shader.getInfoLog();
        const debug = try shader.getDebugInfoLog();
        self.info = "";
        self.debug = "";
        if (info.len > 0) self.info = try self.alloc.dupeSentinel(u8, info, 0);
        if (debug.len > 0) self.debug = try self.alloc.dupeSentinel(u8, debug, 0);
    }

    fn fromProgram(self: *SpirvLog, program: *glslang.Program) !void {
        const info = try program.getInfoLog();
        const debug = try program.getDebugInfoLog();
        self.info = "";
        self.debug = "";
        if (info.len > 0) self.info = try self.alloc.dupeSentinel(u8, info, 0);
        if (debug.len > 0) self.debug = try self.alloc.dupeSentinel(u8, debug, 0);
    }
};

/// Convert SPIR-V binary to MSL.
pub fn mslFromSpv(alloc: Allocator, spv: []const u8) ![:0]const u8 {
    const c = spvcross.c;
    return try spvCross(alloc, spvcross.c.SPVC_BACKEND_MSL, spv, (struct {
        fn setOptions(options: c.spvc_compiler_options) error{SpvcFailed}!void {
            // We enable decoration binding, because we need this
            // to properly locate the uniform block to index 1.
            if (c.spvc_compiler_options_set_bool(
                options,
                c.SPVC_COMPILER_OPTION_MSL_ENABLE_DECORATION_BINDING,
                c.SPVC_TRUE,
            ) != c.SPVC_SUCCESS) {
                return error.SpvcFailed;
            }
        }
    }).setOptions);
}

/// Convert SPIR-V binary to HLSL for shader model 5.0, which is what the
/// Direct3D 11 backend compiles at runtime. The bindings carry over as
/// registers: the Globals block is b1, iChannel0 is t0 with its sampler
/// at s0, which is how that backend's render pass binds them.
pub fn hlslFromSpv(alloc: Allocator, spv: []const u8) ![:0]const u8 {
    const c = spvcross.c;
    return try spvCross(alloc, c.SPVC_BACKEND_HLSL, spv, (struct {
        fn setOptions(options: c.spvc_compiler_options) error{SpvcFailed}!void {
            if (c.spvc_compiler_options_set_uint(
                options,
                c.SPVC_COMPILER_OPTION_HLSL_SHADER_MODEL,
                50,
            ) != c.SPVC_SUCCESS) {
                return error.SpvcFailed;
            }
        }
    }).setOptions);
}

/// Convert SPIR-V binary to GLSL.
pub fn glslFromSpv(alloc: Allocator, spv: []const u8) ![:0]const u8 {
    const GLSL_VERSION = 430;

    const c = spvcross.c;
    return try spvCross(alloc, c.SPVC_BACKEND_GLSL, spv, (struct {
        fn setOptions(options: c.spvc_compiler_options) error{SpvcFailed}!void {
            if (c.spvc_compiler_options_set_uint(
                options,
                c.SPVC_COMPILER_OPTION_GLSL_VERSION,
                GLSL_VERSION,
            ) != c.SPVC_SUCCESS) {
                return error.SpvcFailed;
            }
        }
    }).setOptions);
}

fn spvCross(
    alloc: Allocator,
    backend: spvcross.c.spvc_backend,
    spv: []const u8,
    comptime optionsFn_: ?*const fn (c: spvcross.c.spvc_compiler_options) error{SpvcFailed}!void,
) ![:0]const u8 {
    // Compiler context
    const c = spvcross.c;
    var ctx: c.spvc_context = undefined;
    if (c.spvc_context_create(&ctx) != c.SPVC_SUCCESS) return error.SpvcFailed;
    defer c.spvc_context_destroy(ctx);

    const compiler = try spvcCompiler(ctx, backend, spv);

    // Setup our options if we have any
    if (optionsFn_) |optionsFn| {
        var options: c.spvc_compiler_options = undefined;
        if (c.spvc_compiler_create_compiler_options(compiler, &options) != c.SPVC_SUCCESS) {
            return error.SpvcFailed;
        }

        try optionsFn(options);

        if (c.spvc_compiler_install_compiler_options(compiler, options) != c.SPVC_SUCCESS) {
            return error.SpvcFailed;
        }
    }

    // Compile the resulting string. This string pointer is owned by the
    // context so we don't need to free it.
    var result: [*:0]const u8 = undefined;
    if (c.spvc_compiler_compile(compiler, @ptrCast(&result)) != c.SPVC_SUCCESS) {
        return error.SpvcFailed;
    }

    return try alloc.dupeSentinel(u8, std.mem.sliceTo(result, 0), 0);
}

/// A compiler for `spv`, owned by `ctx`.
fn spvcCompiler(
    ctx: spvcross.c.spvc_context,
    backend: spvcross.c.spvc_backend,
    spv: []const u8,
) error{ SpirvInvalid, SpvcFailed }!spvcross.c.spvc_compiler {
    // Spir-V is always a multiple of 4 because it is written as a series of words
    if (@mod(spv.len, 4) != 0) return error.SpirvInvalid;

    // It would be better to get this out into an output parameter to
    // show users but for now we can just log it.
    const c = spvcross.c;
    c.spvc_context_set_error_callback(ctx, @ptrCast(&(struct {
        fn callback(_: ?*anyopaque, msg_ptr: [*c]const u8) callconv(.c) void {
            const msg = std.mem.sliceTo(msg_ptr, 0);
            std.log.warn("spirv-cross error message={s}", .{msg});
        }
    }).callback), null);

    // Parse the Spir-V binary to an IR
    var ir: c.spvc_parsed_ir = undefined;
    if (c.spvc_context_parse_spirv(
        ctx,
        @ptrCast(@alignCast(spv.ptr)),
        spv.len / 4,
        &ir,
    ) != c.SPVC_SUCCESS) {
        return error.SpvcFailed;
    }

    // Build our compiler to GLSL
    var compiler: c.spvc_compiler = undefined;
    if (c.spvc_context_create_compiler(
        ctx,
        backend,
        ir,
        c.SPVC_CAPTURE_MODE_TAKE_OWNERSHIP,
        &compiler,
    ) != c.SPVC_SUCCESS) {
        return error.SpvcFailed;
    }

    return compiler;
}

/// The uniforms the renderer changes for every frame it draws, whatever
/// the terminal does. Every other uniform changes only with something
/// that draws a frame anyway: the terminal's cells, its colors, its
/// size, the focus.
const clock_uniforms: []const []const u8 = &.{ "time", "time_delta", "frame" };

/// Whether a shader, as SPIR-V, reads one of `clock_uniforms`. A shader
/// that reads none draws the same picture from the same terminal: its
/// only other input is the terminal's own image, and no pass reads what
/// an earlier frame drew. The renderer then has nothing to animate.
///
/// This is what the shader's code reaches from its entry point, not
/// what it reads at run time, so a read behind a condition that is never
/// true counts. If the shader cannot be inspected the answer is true:
/// the renderer then draws it all the time, and no shader that animates
/// is left standing still. `path` is for the log.
fn readsClock(path: []const u8, spv: []const u8) bool {
    return readsClockInner(spv) catch |err| {
        log.warn(
            "custom shader could not be inspected, assuming it animates path={s} err={}",
            .{ path, err },
        );
        return true;
    };
}

fn readsClockInner(spv: []const u8) error{ SpirvInvalid, SpvcFailed }!bool {
    const c = spvcross.c;
    var ctx: c.spvc_context = undefined;
    if (c.spvc_context_create(&ctx) != c.SPVC_SUCCESS) return error.SpvcFailed;
    defer c.spvc_context_destroy(ctx);

    // No target language: this compiler only answers questions.
    const compiler = try spvcCompiler(ctx, c.SPVC_BACKEND_NONE, spv);

    var resources: c.spvc_resources = undefined;
    if (c.spvc_compiler_create_shader_resources(
        compiler,
        &resources,
    ) != c.SPVC_SUCCESS) return error.SpvcFailed;

    // The prefix declares one uniform block. A shader that reads none of
    // it may be left without the block, which is no clock either.
    var blocks: [*c]const c.spvc_reflected_resource = undefined;
    var block_count: usize = 0;
    if (c.spvc_resources_get_resource_list_for_type(
        resources,
        c.SPVC_RESOURCE_TYPE_UNIFORM_BUFFER,
        &blocks,
        &block_count,
    ) != c.SPVC_SUCCESS) return error.SpvcFailed;

    for (0..block_count) |i| {
        // One range for each member of the block that code reachable
        // from the entry point reads.
        var ranges: [*c]const c.spvc_buffer_range = undefined;
        var range_count: usize = 0;
        if (c.spvc_compiler_get_active_buffer_ranges(
            compiler,
            blocks[i].id,
            &ranges,
            &range_count,
        ) != c.SPVC_SUCCESS) return error.SpvcFailed;

        for (0..range_count) |r| {
            inline for (clock_uniforms) |name| {
                if (ranges[r].offset == @offsetOf(Uniforms, name)) return true;
            }
        }
    }

    return false;
}

/// Convert ShaderToy shader to null-terminated glsl for testing.
fn testGlslZ(alloc: Allocator, src: []const u8) ![:0]const u8 {
    var buf: std.Io.Writer.Allocating = .init(alloc);
    defer buf.deinit();
    try glslFromShader(&buf.writer, src);
    return try buf.toOwnedSliceSentinel(0);
}

test "custom shader selection uniform layout matches compiled GLSL" {
    const testing = std.testing;
    const c = spvcross.c;
    const src = try testGlslZ(testing.allocator,
        \\void mainImage(out vec4 color, in vec2 pixel) {
        \\    color = vec4(iSelectionForegroundColor + iSelectionBackgroundColor, 1.0);
        \\}
    );
    defer testing.allocator.free(src);

    var buf: [4096 * 4]u8 align(4) = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try spirvFromGlsl(&writer, null, src);

    var ctx: c.spvc_context = undefined;
    try testing.expectEqual(c.SPVC_SUCCESS, c.spvc_context_create(&ctx));
    defer c.spvc_context_destroy(ctx);
    var ir: c.spvc_parsed_ir = undefined;
    try testing.expectEqual(c.SPVC_SUCCESS, c.spvc_context_parse_spirv(
        ctx,
        @ptrCast(&buf),
        writer.buffered().len / 4,
        &ir,
    ));
    var compiler: c.spvc_compiler = undefined;
    try testing.expectEqual(c.SPVC_SUCCESS, c.spvc_context_create_compiler(
        ctx,
        c.SPVC_BACKEND_NONE,
        ir,
        c.SPVC_CAPTURE_MODE_TAKE_OWNERSHIP,
        &compiler,
    ));
    var resources: c.spvc_resources = undefined;
    try testing.expectEqual(c.SPVC_SUCCESS, c.spvc_compiler_create_shader_resources(compiler, &resources));
    var blocks: [*c]const c.spvc_reflected_resource = undefined;
    var count: usize = 0;
    try testing.expectEqual(c.SPVC_SUCCESS, c.spvc_resources_get_resource_list_for_type(
        resources,
        c.SPVC_RESOURCE_TYPE_UNIFORM_BUFFER,
        &blocks,
        &count,
    ));
    try testing.expectEqual(@as(usize, 1), count);
    const id = blocks[0].base_type_id;
    const typ = c.spvc_compiler_get_type_handle(compiler, id);

    inline for (.{
        .{ "selection_foreground_color", "iSelectionForegroundColor" },
        .{ "selection_background_color", "iSelectionBackgroundColor" },
    }) |field| {
        var found = false;
        for (0..c.spvc_type_get_num_member_types(typ)) |i| {
            const index: c_uint = @intCast(i);
            const name = std.mem.span(c.spvc_compiler_get_member_name(compiler, id, index));
            if (!std.mem.eql(u8, field[1], name)) continue;
            var offset: c_uint = 0;
            try testing.expectEqual(c.SPVC_SUCCESS, c.spvc_compiler_type_struct_member_offset(compiler, typ, index, &offset));
            try testing.expectEqual(@offsetOf(Uniforms, field[0]), offset);
            found = true;
            break;
        }
        try testing.expect(found);
    }
}

test "spirv" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const src = try testGlslZ(alloc, test_crt);
    defer alloc.free(src);

    var buf: [4096 * 4]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try spirvFromGlsl(&writer, null, src);
}

test "spirv invalid" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const src = try testGlslZ(alloc, test_invalid);
    defer alloc.free(src);

    var buf: [4096 * 4]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);

    var errlog: SpirvLog = .{ .alloc = alloc };
    defer errlog.deinit();
    try testing.expectError(error.GlslangFailed, spirvFromGlsl(&writer, &errlog, src));
    try testing.expect(errlog.info.len > 0);
}

test "shadertoy to msl" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const src = try testGlslZ(alloc, test_crt);
    defer alloc.free(src);

    var buf: std.Io.Writer.Allocating = .init(alloc);
    defer buf.deinit();
    try spirvFromGlsl(&buf.writer, null, src);

    // TODO: Replace this with an aligned version of Writer.Allocating
    var spvlist: std.array_list.Aligned(u8, .of(u32)) = .empty;
    defer spvlist.deinit(alloc);
    try spvlist.appendSlice(alloc, buf.written());

    const msl = try mslFromSpv(alloc, spvlist.items);
    defer alloc.free(msl);
}

test "shadertoy to glsl" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const src = try testGlslZ(alloc, test_crt);
    defer alloc.free(src);

    var buf: std.Io.Writer.Allocating = .init(alloc);
    defer buf.deinit();
    try spirvFromGlsl(&buf.writer, null, src);

    // TODO: Replace this with an aligned version of Writer.Allocating
    var spvlist: std.array_list.Aligned(u8, .of(u32)) = .empty;
    defer spvlist.deinit(alloc);
    try spvlist.appendSlice(alloc, buf.written());

    const glsl = try glslFromSpv(alloc, spvlist.items);
    defer alloc.free(glsl);

    // log.warn("glsl={s}", .{glsl});
}

test "shadertoy to hlsl" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const src = try testGlslZ(alloc, test_crt);
    defer alloc.free(src);

    var buf: std.Io.Writer.Allocating = .init(alloc);
    defer buf.deinit();
    try spirvFromGlsl(&buf.writer, null, src);

    var spvlist: std.array_list.Aligned(u8, .of(u32)) = .empty;
    defer spvlist.deinit(alloc);
    try spvlist.appendSlice(alloc, buf.written());

    const hlsl = try hlslFromSpv(alloc, spvlist.items);
    defer alloc.free(hlsl);

    // The Direct3D 11 render pass binds the uniforms at b1 and the
    // source texture with its sampler at t0 and s0.
    try testing.expect(std.mem.indexOf(u8, hlsl, "register(b1)") != null);
    try testing.expect(std.mem.indexOf(u8, hlsl, "register(t0)") != null);
    try testing.expect(std.mem.indexOf(u8, hlsl, "register(s0)") != null);
}

/// Whether a ShaderToy shader reads the clock, for testing.
fn testReadsClock(src_shader: []const u8) !bool {
    const testing = std.testing;
    const alloc = testing.allocator;

    const src = try testGlslZ(alloc, src_shader);
    defer alloc.free(src);

    var buf: std.Io.Writer.Allocating = .init(alloc);
    defer buf.deinit();
    try spirvFromGlsl(&buf.writer, null, src);

    var spvlist: std.array_list.Aligned(u8, .of(u32)) = .empty;
    defer spvlist.deinit(alloc);
    try spvlist.appendSlice(alloc, buf.written());

    return try readsClockInner(spvlist.items);
}

test "shadertoy: a shader that reads no clock uniform does not read the clock" {
    const testing = std.testing;

    // Only its input and the size.
    try testing.expect(!try testReadsClock(
        \\void mainImage(out vec4 color, in vec2 pixel) {
        \\    color = texture(iChannel0, pixel / iResolution.xy);
        \\}
    ));

    // Uniforms that change only with the terminal or the focus.
    try testing.expect(!try testReadsClock(
        \\void mainImage(out vec4 color, in vec2 pixel) {
        \\    color = texture(iChannel0, pixel / iResolution.xy);
        \\    color.rgb *= iFocus > 0 ? 1.0 : 0.5;
        \\    color.rgb += iTimeFocus + iTimeCursorChange + iCurrentCursor.x;
        \\    color.rgb += iPalette[3] + iBackgroundColor;
        \\}
    ));

    // The clock in a function nothing calls. The conversion to SPIR-V
    // already leaves such a function out.
    try testing.expect(!try testReadsClock(
        \\float unused() { return iTime; }
        \\void mainImage(out vec4 color, in vec2 pixel) {
        \\    color = texture(iChannel0, pixel / iResolution.xy);
        \\}
    ));
}

test "shadertoy: a shader that reads iTime, iTimeDelta or iFrame reads the clock" {
    const testing = std.testing;

    try testing.expect(try testReadsClock(
        \\void mainImage(out vec4 color, in vec2 pixel) {
        \\    color = vec4(sin(iTime));
        \\}
    ));
    try testing.expect(try testReadsClock(
        \\void mainImage(out vec4 color, in vec2 pixel) {
        \\    color = vec4(iTimeDelta);
        \\}
    ));
    try testing.expect(try testReadsClock(
        \\void mainImage(out vec4 color, in vec2 pixel) {
        \\    color = vec4(float(iFrame % 2));
        \\}
    ));

    // In a function called from the entry point.
    try testing.expect(try testReadsClock(
        \\float wave() { return sin(iTime); }
        \\void mainImage(out vec4 color, in vec2 pixel) {
        \\    color = vec4(wave());
        \\}
    ));

    // Behind a condition, whether or not it is ever true.
    try testing.expect(try testReadsClock(
        \\void mainImage(out vec4 color, in vec2 pixel) {
        \\    color = texture(iChannel0, pixel / iResolution.xy);
        \\    if (iFocus > 1) color = vec4(iTime);
        \\}
    ));

    // The shaders these tests convert.
    try testing.expect(try testReadsClock(test_crt));
    try testing.expect(try testReadsClock(test_focus));
}

test "shadertoy: a shader that cannot be inspected reads the clock" {
    const testing = std.testing;
    // Not a whole number of words, and a word that is not SPIR-V.
    const word: [4]u8 align(@alignOf(u32)) = @splat(0);
    try testing.expect(readsClock("test", word[0..3]));
    try testing.expect(readsClock("test", &word));
}

test "shadertoy: a set reads the clock if any of its shaders does" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "clock.glsl", .data =
        \\void mainImage(out vec4 color, in vec2 pixel) {
        \\    color = vec4(iTime);
        \\}
    });
    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "still.glsl", .data =
        \\void mainImage(out vec4 color, in vec2 pixel) {
        \\    color = texture(iChannel0, pixel / iResolution.xy);
        \\}
    });

    const dir = try tmp_dir.dir.realPathFileAlloc(testing.io, ".", alloc);
    defer alloc.free(dir);
    var arena = ArenaAllocator.init(alloc);
    defer arena.deinit();
    const join = std.fs.path.joinZ;
    const clock: configpkg.Path = .{ .required = try join(arena.allocator(), &.{ dir, "clock.glsl" }) };
    const still: configpkg.Path = .{ .required = try join(arena.allocator(), &.{ dir, "still.glsl" }) };
    const missing: configpkg.Path = .{ .optional = try join(arena.allocator(), &.{ dir, "missing.glsl" }) };

    const cases = [_]struct { paths: []const configpkg.Path, shaders: usize, reads_clock: bool }{
        .{ .paths = &.{}, .shaders = 0, .reads_clock = false },
        .{ .paths = &.{still}, .shaders = 1, .reads_clock = false },
        // Whichever comes last.
        .{ .paths = &.{ clock, still }, .shaders = 2, .reads_clock = true },
        .{ .paths = &.{ still, clock }, .shaders = 2, .reads_clock = true },
        // A file that is left out changes nothing.
        .{ .paths = &.{ still, missing }, .shaders = 1, .reads_clock = false },
        .{ .paths = &.{ clock, missing }, .shaders = 1, .reads_clock = true },
    };
    for (cases) |case| {
        var paths: configpkg.RepeatablePath = .{};
        try paths.value.appendSlice(arena.allocator(), case.paths);
        const loaded = try loadFromFiles(alloc, paths, .glsl);
        defer {
            for (loaded.shaders) |shader| alloc.free(shader);
            alloc.free(loaded.shaders);
        }
        try testing.expectEqual(case.shaders, loaded.shaders.len);
        try testing.expectEqual(case.reads_clock, loaded.reads_clock);
    }
}

const test_crt = @embedFile("shaders/test_shadertoy_crt.glsl");
const test_invalid = @embedFile("shaders/test_shadertoy_invalid.glsl");
const test_focus = @embedFile("shaders/test_shadertoy_focus.glsl");

test "shadertoy uniforms match the prefix block layout" {
    // shaders/shadertoy_prefix.glsl declares the std140 block that the
    // converted shaders read, and `Uniforms` must match it member for
    // member. These are the block's offsets, derived by hand from that
    // declaration: a vec3 takes a 16-byte register and the scalar that
    // follows packs into its fourth component, arrays have a 16-byte
    // stride, and iPalette[256] runs from 304 to 4400.
    const testing = std.testing;
    try testing.expectEqual(0, @offsetOf(Uniforms, "resolution"));
    try testing.expectEqual(12, @offsetOf(Uniforms, "time"));
    try testing.expectEqual(32, @offsetOf(Uniforms, "channel_time"));
    try testing.expectEqual(192, @offsetOf(Uniforms, "sample_rate"));
    try testing.expectEqual(208, @offsetOf(Uniforms, "current_cursor"));
    try testing.expectEqual(304, @offsetOf(Uniforms, "palette"));
    try testing.expectEqual(4400, @offsetOf(Uniforms, "background_color"));
    try testing.expectEqual(4416, @offsetOf(Uniforms, "foreground_color"));
    try testing.expectEqual(4432, @offsetOf(Uniforms, "cursor_color"));
    try testing.expectEqual(4448, @offsetOf(Uniforms, "cursor_text"));
    try testing.expectEqual(4464, @offsetOf(Uniforms, "selection_foreground_color"));
    try testing.expectEqual(4480, @offsetOf(Uniforms, "selection_background_color"));
    try testing.expectEqual(4496, @sizeOf(Uniforms));
}
