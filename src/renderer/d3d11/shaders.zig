//! The shader set of the Direct3D 11 backend and the data types the
//! generic renderer writes for it.
//!
//! The data layouts are the OpenGL ones: HLSL constant buffers pack scalars
//! into 32-bit slots like std140, and shader model 5 has no 8- or 16-bit
//! scalars, so the u32-packed bit fields are what the shaders will read.
//!
//! The HLSL sources under shaders/hlsl/ are embedded at build time with
//! their `#include`s expanded and compiled at runtime by D3DCompile, once
//! per process (ShaderCache.zig). A pipeline built without sources stays a
//! placeholder that render steps skip.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const assert = @import("../../quirks.zig").inlineAssert;
const math = @import("../../math.zig");

const api = @import("api.zig");
const Pipeline = @import("Pipeline.zig");
const ShaderCache = @import("ShaderCache.zig");
const RenderPass = @import("RenderPass.zig");

const log = std.log.scoped(.d3d11);

/// The vertex shader of every full-screen pipeline, the custom shader
/// pipelines included.
const full_screen_vertex = loadShaderCode("../shaders/hlsl/full_screen.vs.hlsl");

const pipeline_descs: []const struct { [:0]const u8, PipelineDescription } =
    &.{
        .{ "bg_color", .{
            .vertex_fn = full_screen_vertex,
            .fragment_fn = loadShaderCode("../shaders/hlsl/bg_color.ps.hlsl"),
            .blending_enabled = false,
        } },
        // One quad per cell from the vertex and instance ids alone, drawn
        // as D3D11.cellBgDraw says.
        .{ "cell_bg", .{
            .vertex_fn = loadShaderCode("../shaders/hlsl/cell_bg.vs.hlsl"),
            .fragment_fn = loadShaderCode("../shaders/hlsl/cell_bg.ps.hlsl"),
            .blending_enabled = true,
        } },
        .{ "cell_text", .{
            .vertex_attributes = CellText,
            .vertex_fn = loadShaderCode("../shaders/hlsl/cell_text.vs.hlsl"),
            .fragment_fn = loadShaderCode("../shaders/hlsl/cell_text.ps.hlsl"),
            .blending_enabled = true,
        } },
        .{ "image", .{
            .vertex_attributes = Image,
            .vertex_fn = loadShaderCode("../shaders/hlsl/image.vs.hlsl"),
            .fragment_fn = loadShaderCode("../shaders/hlsl/image.ps.hlsl"),
            .blending_enabled = true,
        } },
        .{ "bg_image", .{
            .vertex_attributes = BgImage,
            .vertex_fn = loadShaderCode("../shaders/hlsl/bg_image.vs.hlsl"),
            .fragment_fn = loadShaderCode("../shaders/hlsl/bg_image.ps.hlsl"),
            .blending_enabled = true,
        } },
    };

const Stage = enum { vertex, pixel };

/// The built-in pipelines' shaders in the order they are compiled ahead
/// of their first use (see `warmCache`): the full-screen vertex shader,
/// then the others, the one that takes longest to compile first, so that
/// with several threads the longest starts at once and the short ones
/// fill in around it. A stale order costs time and nothing else; a
/// shader left out does not compile.
const warm_order: []const struct { []const u8, Stage } = &.{
    .{ "bg_color", .vertex },
    .{ "cell_text", .vertex },
    .{ "cell_text", .pixel },
    .{ "bg_image", .vertex },
    .{ "cell_bg", .vertex },
    .{ "bg_color", .pixel },
    .{ "bg_image", .pixel },
    .{ "image", .vertex },
    .{ "image", .pixel },
    .{ "cell_bg", .pixel },
};

/// `warm_order` as jobs for the cache.
const warm_jobs: [warm_order.len]ShaderCache.Job = jobs: {
    @setEvalBranchQuota(200_000);
    var list: [warm_order.len]ShaderCache.Job = undefined;
    for (warm_order, &list, 0..) |entry, *job, i| {
        job.* = warmJob(entry[0], entry[1]) orelse
            @compileError("warm_order names no shader: " ++ entry[0]);
        for (list[0..i]) |earlier| if (sameJob(earlier, job.*))
            @compileError("warm_order names a shader twice: " ++ entry[0]);
    }
    for (pipeline_descs) |pipeline| for (std.enums.values(Stage)) |stage| {
        const want = warmJob(pipeline[0], stage) orelse continue;
        const listed = for (list) |job| {
            if (sameJob(job, want)) break true;
        } else false;
        if (!listed) @compileError("warm_order lacks a shader of " ++ pipeline[0]);
    };
    break :jobs list;
};

fn warmJob(comptime name: []const u8, comptime stage: Stage) ?ShaderCache.Job {
    for (pipeline_descs) |pipeline| {
        if (!std.mem.eql(u8, pipeline[0], name)) continue;
        return .{
            .name = pipeline[0],
            .source = switch (stage) {
                .vertex => pipeline[1].vertex_fn,
                .pixel => pipeline[1].fragment_fn,
            } orelse return null,
            .target = switch (stage) {
                .vertex => Pipeline.vertex_target,
                .pixel => Pipeline.pixel_target,
            },
        };
    }
    return null;
}

/// Whether two jobs are one entry of the cache.
fn sameJob(a: ShaderCache.Job, b: ShaderCache.Job) bool {
    return std.mem.eql(u8, a.target, b.target) and
        a.source.len == b.source.len and
        (a.source.ptr == b.source.ptr or std.mem.eql(u8, a.source, b.source));
}

/// All the comptime-known info about a pipeline, so that
/// we can define them ahead-of-time in an ergonomic way.
const PipelineDescription = struct {
    vertex_attributes: ?type = null,
    /// HLSL sources; a pipeline without them is a placeholder.
    vertex_fn: ?[:0]const u8 = null,
    fragment_fn: ?[:0]const u8 = null,
    blending_enabled: bool,

    fn initPipeline(
        self: PipelineDescription,
        name: []const u8,
        device: *api.ID3D11Device,
        compile: api.D3DCompileFn,
        cache: *ShaderCache,
        format: api.DXGI_FORMAT,
    ) !Pipeline {
        // A built-in pipeline that fails leaves the surface blank, which
        // is an error; the cache logged the compiler's text at warn.
        return Pipeline.init(self.vertex_attributes, .{
            .device = device,
            .compile = compile,
            .cache = cache,
            .format = format,
            .name = name,
            .vertex_source = self.vertex_fn,
            .fragment_source = self.fragment_fn,
            .blending_enabled = self.blending_enabled,
        }) catch |err| {
            log.err("pipeline {s} init failed err={}", .{ name, err });
            return err;
        };
    }
};

/// We create a type for the pipeline collection based on our desc array.
const PipelineCollection = t: {
    var names: [pipeline_descs.len][]const u8 = undefined;
    var types: [pipeline_descs.len]type = @splat(Pipeline);
    var attrs: [pipeline_descs.len]std.lang.Type.Struct.FieldAttributes = @splat(.{
        .@"align" = @alignOf(Pipeline),
    });

    for (pipeline_descs, &names) |pipeline, *name| {
        name.* = pipeline[0];
    }
    break :t @Struct(.auto, null, &names, &types, &attrs);
};

/// This contains the state for the shaders used by the Direct3D 11 renderer.
pub const Shaders = struct {
    /// Collection of available render pipelines.
    pipelines: PipelineCollection,

    /// Custom shaders to run against the final drawable texture. Each
    /// shader is run in sequence against the output of the previous one.
    post_pipelines: []const Pipeline,

    /// Set to true when deinited, if you try to deinit a defunct set
    /// of shaders it will just be ignored, to prevent double-free.
    defunct: bool = false,

    pub const uninit: Shaders = .{
        .pipelines = undefined,
        .post_pipelines = &.{},
        .defunct = true,
    };

    /// Initialize our shader set.
    ///
    /// "post_shaders" is an optional list of postprocess shaders to run
    /// against the final drawable texture. This is an array of shader source
    /// code, not file paths.
    pub fn init(
        alloc: Allocator,
        device: *api.ID3D11Device,
        compile: api.D3DCompileFn,
        cache: *ShaderCache,
        post_shaders: []const [:0]const u8,
        format: api.DXGI_FORMAT,
    ) !Shaders {
        // The pipelines below ask for their shaders one at a time and
        // wait for each. Before that, compile here every shader the
        // warmup has not started, so that this thread works beside the
        // warmup's instead of waiting behind them.
        prefetch(compile, cache);

        var pipelines: PipelineCollection = undefined;
        var initialized_pipelines: usize = 0;

        errdefer inline for (pipeline_descs, 0..) |pipeline, i| {
            if (i < initialized_pipelines) {
                @field(pipelines, pipeline[0]).deinit();
            }
        };

        inline for (pipeline_descs) |pipeline| {
            @field(pipelines, pipeline[0]) = try pipeline[1].initPipeline(
                pipeline[0],
                device,
                compile,
                cache,
                format,
            );
            initialized_pipelines += 1;
        }

        const post_pipelines: []const Pipeline = try initPostPipelines(
            alloc,
            device,
            compile,
            cache,
            post_shaders,
            format,
        );
        errdefer if (post_pipelines.len > 0) {
            for (post_pipelines) |pipeline| pipeline.deinit();
            alloc.free(post_pipelines);
        };

        return .{
            .pipelines = pipelines,
            .post_pipelines = post_pipelines,
        };
    }

    pub fn deinit(self: *Shaders, alloc: Allocator) void {
        if (self.defunct) return;
        self.defunct = true;

        inline for (pipeline_descs) |pipeline| {
            @field(self.pipelines, pipeline[0]).deinit();
        }

        if (self.post_pipelines.len > 0) {
            for (self.post_pipelines) |pipeline| pipeline.deinit();
            alloc.free(self.post_pipelines);
        }
    }
};

/// Compile the built-in pipelines' shaders into `cache`, without a device,
/// on up to `threads` threads: App.create's warmup thread does it while
/// the first window is being made, so that window's renderer finds them
/// compiled or being compiled. A failure is logged and left for the
/// renderer, which compiles it again and fails. Returns when the threads
/// it started have ended.
pub fn warmCache(compile: api.D3DCompileFn, cache: *ShaderCache, threads: usize) void {
    compileFirst(compile, cache) catch |err|
        log.warn("shader warmup {s} ({s}) failed err={}", .{ warm_jobs[0].name, warm_jobs[0].target, err });
    cache.warm(compile, warm_jobs[1..], threads);
}

/// The first job, waited for if another thread is compiling it. Every
/// user of the cache starts with it, so the first call into the compiler
/// that goes through the cache runs alone: whether the compiler sets
/// itself up safely when its first calls come at the same time is not
/// documented, and the shader takes about 3 ms, less than all but one.
fn compileFirst(compile: api.D3DCompileFn, cache: *ShaderCache) ShaderCache.Error!void {
    const job = warm_jobs[0];
    _ = try cache.bytecode(compile, job.name, job.source, job.target);
}

/// Compile every built-in shader that is not compiled and that no thread
/// is compiling. It waits for the first one if another thread is
/// compiling it (see `compileFirst`) and for none of the others. An
/// error ends it: the pipeline that needs the shader compiles it again
/// and reports it.
fn prefetch(compile: api.D3DCompileFn, cache: *ShaderCache) void {
    compileFirst(compile, cache) catch return;
    for (warm_jobs[1..]) |job|
        cache.prefetch(compile, job.name, job.source, job.target) catch return;
}

/// Initialize our custom shader pipelines: each one runs the full-screen
/// vertex shader with a converted shadertoy shader as its pixel shader,
/// without blending, as on Metal.
///
/// A shader the HLSL compiler rejects is logged and left out rather than
/// failing every shader: glslang has accepted it by now, so what remains
/// is a construct this backend's compiler does not take, and the terminal
/// stays usable without that effect.
///
/// The shaders argument is a set of shader source code, not file paths.
fn initPostPipelines(
    alloc: Allocator,
    device: *api.ID3D11Device,
    compile: api.D3DCompileFn,
    cache: *ShaderCache,
    shaders: []const [:0]const u8,
    format: api.DXGI_FORMAT,
) ![]const Pipeline {
    // If we have no shaders, do nothing.
    if (shaders.len == 0) return &.{};

    // Keeps track of how many pipelines we successfully built, so
    // that an error undoes exactly those.
    var i: usize = 0;
    var pipelines = try alloc.alloc(Pipeline, shaders.len);
    errdefer {
        for (pipelines[0..i]) |pipeline| pipeline.deinit();
        alloc.free(pipelines);
    }

    for (shaders, 0..) |source, n| {
        pipelines[i] = Pipeline.init(null, .{
            .device = device,
            .compile = compile,
            .cache = cache,
            .format = format,
            .name = "custom shader",
            .vertex_source = full_screen_vertex,
            .fragment_source = source,
            .blending_enabled = false,
        }) catch |err| switch (err) {
            error.ShaderCompileFailed => {
                log.warn("custom shader {d} skipped: it did not compile", .{n});
                continue;
            },
            else => return err,
        };
        i += 1;
    }

    // Shrunk to the ones that compiled; an empty result frees the
    // allocation, and deinit frees nothing for an empty slice.
    return try alloc.realloc(pipelines, i);
}

/// The uniforms that are passed to our shaders.
pub const Uniforms = extern struct {
    /// The projection matrix for turning world coordinates to normalized.
    /// This is calculated based on the size of the screen.
    projection_matrix: [4][4]f32 align(16),

    /// Size of the screen (render target) in pixels.
    screen_size: [2]f32 align(8),

    /// Size of a single cell in pixels, unscaled.
    cell_size: [2]f32 align(8),

    /// Size of the grid in columns and rows.
    grid_size: [2]u16 align(4),

    /// The padding around the terminal grid in pixels. In order:
    /// top, right, bottom, left.
    grid_padding: [4]f32 align(16),

    /// Bit mask defining which directions to
    /// extend cell colors in to the padding.
    /// Order, LSB first: left, right, up, down
    padding_extend: PaddingExtend align(4),

    /// The minimum contrast ratio for text. The contrast ratio is calculated
    /// according to the WCAG 2.0 spec.
    min_contrast: f32 align(4),

    /// The cursor position and color.
    cursor_pos: [2]u16 align(4),
    cursor_color: [4]u8 align(4),

    /// The background color for the whole surface.
    bg_color: [4]u8 align(4),

    /// Various booleans, in a packed struct for space efficiency.
    bools: Bools align(4),

    const Bools = packed struct(u32) {
        /// Whether the cursor is 2 cells wide.
        cursor_wide: bool,

        /// Indicates that colors provided to the shader are already in
        /// the P3 color space, so they don't need to be converted from
        /// sRGB.
        use_display_p3: bool,

        /// Indicates that the color attachments for the shaders have
        /// an `*_srgb` format, which means the shaders need to output
        /// linear RGB colors rather than gamma encoded colors, since
        /// blending will be performed in linear space and then the GPU
        /// re-encodes the colors for storage.
        use_linear_blending: bool,

        /// Enables a weight correction step that makes text rendered
        /// with linear alpha blending have a similar apparent weight
        /// (thickness) to gamma-incorrect blending.
        use_linear_correction: bool = false,

        _padding: u28 = 0,
    };

    const PaddingExtend = packed struct(u32) {
        left: bool = false,
        right: bool = false,
        up: bool = false,
        down: bool = false,
        _padding: u28 = 0,
    };
};

/// This is a single parameter for the terminal cell shader.
pub const CellText = extern struct {
    glyph_pos: [2]u32 align(8) = .{ 0, 0 },
    glyph_size: [2]u32 align(8) = .{ 0, 0 },
    bearings: [2]i16 align(4) = .{ 0, 0 },
    grid_pos: [2]u16 align(4),
    color: [4]u8 align(4),
    atlas: Atlas align(1),
    bools: packed struct(u8) {
        no_min_contrast: bool = false,
        is_cursor_glyph: bool = false,
        _padding: u6 = 0,
    } align(1) = .{},

    pub const Atlas = enum(u8) {
        grayscale = 0,
        color = 1,
    };
};

/// This is a single parameter for the cell bg shader.
pub const CellBg = [4]u8;

/// Single parameter for the image shader. See shader for field details.
pub const Image = extern struct {
    grid_pos: [2]f32 align(8),
    cell_offset: [2]f32 align(8),
    source_rect: [4]f32 align(16),
    dest_size: [2]f32 align(8),
};

/// Single parameter for the bg image shader.
pub const BgImage = extern struct {
    opacity: f32 align(4),
    info: Info align(1),

    pub const Info = packed struct(u8) {
        position: Position,
        fit: Fit,
        repeat: bool,
        _padding: u1 = 0,

        pub const Position = enum(u4) {
            tl = 0,
            tc = 1,
            tr = 2,
            ml = 3,
            mc = 4,
            mr = 5,
            bl = 6,
            bc = 7,
            br = 8,
        };

        pub const Fit = enum(u2) {
            contain = 0,
            cover = 1,
            stretch = 2,
            none = 3,
        };
    };
};

/// Load shader code from the target path, processing `#include` directives.
///
/// Comptime only, and as sloppy as its OpenGL twin: it assumes well-formed
/// `#include "file"` lines and file names without quote marks.
fn loadShaderCode(comptime path: []const u8) [:0]const u8 {
    return comptime processIncludes(@embedFile(path), std.fs.path.dirname(path).?);
}

fn processIncludes(contents: [:0]const u8, basedir: []const u8) [:0]const u8 {
    @setEvalBranchQuota(100_000);
    var i: usize = 0;
    while (i < contents.len) {
        if (std.mem.startsWith(u8, contents[i..], "#include")) {
            assert(std.mem.startsWith(u8, contents[i..], "#include \""));
            const start = i + "#include \"".len;
            const end = std.mem.indexOfScalarPos(u8, contents, start, '"').?;
            return std.fmt.comptimePrint(
                "{s}{s}{s}",
                .{
                    contents[0..i],
                    @embedFile(basedir ++ "/" ++ contents[start..end]),
                    processIncludes(contents[end + 1 ..], basedir),
                },
            );
        }
        if (std.mem.indexOfPos(u8, contents, i, "\n#")) |j| {
            i = (j + 1);
        } else {
            break;
        }
    }
    return contents;
}

test "d3d11 shaders: uniform offsets match the cbuffer packoffsets" {
    // common.hlsl pins every field to a register with packoffset; these
    // are the byte offsets those annotations mean (16 bytes per register).
    const testing = std.testing;
    try testing.expectEqual(0, @offsetOf(Uniforms, "projection_matrix"));
    try testing.expectEqual(64, @offsetOf(Uniforms, "screen_size"));
    try testing.expectEqual(72, @offsetOf(Uniforms, "cell_size"));
    try testing.expectEqual(80, @offsetOf(Uniforms, "grid_size"));
    try testing.expectEqual(96, @offsetOf(Uniforms, "grid_padding"));
    try testing.expectEqual(112, @offsetOf(Uniforms, "padding_extend"));
    try testing.expectEqual(116, @offsetOf(Uniforms, "min_contrast"));
    try testing.expectEqual(120, @offsetOf(Uniforms, "cursor_pos"));
    try testing.expectEqual(124, @offsetOf(Uniforms, "cursor_color"));
    try testing.expectEqual(128, @offsetOf(Uniforms, "bg_color"));
    try testing.expectEqual(132, @offsetOf(Uniforms, "bools"));
    try testing.expectEqual(144, @sizeOf(Uniforms));
}

test "d3d11 shaders: data layouts" {
    const testing = std.testing;
    // The instance layout the text pipeline will declare depends on these.
    try testing.expectEqual(32, @sizeOf(CellText));
    try testing.expectEqual(28, @offsetOf(CellText, "atlas"));
    try testing.expectEqual(29, @offsetOf(CellText, "bools"));
    try testing.expectEqual(4, @sizeOf(CellBg));
    // source_rect is 16-byte aligned, so the struct pads to 48 and that
    // is the instance stride the image pipeline will declare.
    try testing.expectEqual(48, @sizeOf(Image));
    try testing.expectEqual(8, @sizeOf(BgImage));
    // Constant buffers are bound in 16-byte slots.
    try testing.expectEqual(0, @sizeOf(Uniforms) % 16);
}

test "d3d11 shaders: input layouts derived from the instance types" {
    // The elements the vertex shaders were written against: the HLSL
    // types of `struct VertexIn` take these formats, and CellText's two
    // trailing bytes are read as one element.
    const testing = std.testing;
    const Expected = struct { [:0]const u8, api.DXGI_FORMAT, u32 };
    const layouts = .{
        .{ CellText, &[_]Expected{
            .{ "GLYPH_POS", .R32G32_UINT, 0 },
            .{ "GLYPH_SIZE", .R32G32_UINT, 8 },
            .{ "BEARINGS", .R16G16_SINT, 16 },
            .{ "GRID_POS", .R16G16_UINT, 20 },
            .{ "COLOR", .R8G8B8A8_UINT, 24 },
            .{ "ATLAS_BOOLS", .R8G8_UINT, 28 },
        } },
        .{ Image, &[_]Expected{
            .{ "GRID_POS", .R32G32_FLOAT, 0 },
            .{ "CELL_OFFSET", .R32G32_FLOAT, 8 },
            .{ "SOURCE_RECT", .R32G32B32A32_FLOAT, 16 },
            .{ "DEST_SIZE", .R32G32_FLOAT, 32 },
        } },
        .{ BgImage, &[_]Expected{
            .{ "OPACITY", .R32_FLOAT, 0 },
            .{ "INFO", .R8_UINT, 4 },
        } },
    };
    inline for (layouts) |layout| {
        const elements = Pipeline.autoInputElements(layout[0]);
        try testing.expectEqual(layout[1].len, elements.len);
        for (layout[1], elements) |want, e| {
            try testing.expectEqualStrings(want[0], std.mem.span(e.SemanticName));
            try testing.expectEqual(want[1], e.Format);
            try testing.expectEqual(want[2], e.AlignedByteOffset);
            try testing.expectEqual(0, e.InputSlot);
            try testing.expectEqual(.PER_INSTANCE_DATA, e.InputSlotClass);
            try testing.expectEqual(1, e.InstanceDataStepRate);
        }
    }
}

/// The embedded source of a named pipeline, for the tests below.
fn testSource(
    comptime name: []const u8,
    comptime stage: enum { vertex, fragment },
) [:0]const u8 {
    return comptime found: {
        for (pipeline_descs) |pipeline| {
            if (std.mem.eql(u8, pipeline[0], name)) break :found switch (stage) {
                .vertex => pipeline[1].vertex_fn.?,
                .fragment => pipeline[1].fragment_fn.?,
            };
        }
        @compileError("no pipeline named " ++ name);
    };
}

test "d3d11 shaders: input layouts match the vertex shader inputs" {
    // CreateInputLayout rejects a layout that lacks an input the vertex
    // shader declares, and a field the shader never names is a stale
    // one, so the `: NAME;` semantics of `struct VertexIn` and the layout
    // derived from the instance type must be the same set. The
    // system-value input (SV_VertexID) is not part of the layout.
    const testing = std.testing;
    inline for (pipeline_descs) |pipeline| {
        const V = pipeline[1].vertex_attributes orelse continue;
        const source = pipeline[1].vertex_fn orelse continue;
        const elements = Pipeline.autoInputElements(V);

        const start = std.mem.indexOf(u8, source, "struct VertexIn {") orelse
            return error.TestUnexpectedResult;
        const end = std.mem.indexOfPos(u8, source, start, "};") orelse
            return error.TestUnexpectedResult;
        const body = source[start..end];

        var declared: usize = 0;
        var lines = std.mem.tokenizeScalar(u8, body, '\n');
        while (lines.next()) |line| {
            const colon = std.mem.indexOf(u8, line, " : ") orelse continue;
            const semi = std.mem.indexOfScalarPos(u8, line, colon, ';') orelse continue;
            const name = line[colon + 3 .. semi];
            if (std.mem.startsWith(u8, name, "SV_")) continue;
            declared += 1;
            var found = false;
            for (elements) |e| {
                if (std.mem.eql(u8, std.mem.span(e.SemanticName), name)) found = true;
            }
            try testing.expect(found);
        }
        try testing.expectEqual(elements.len, declared);
    }
}

test "d3d11 shaders: cbuffer packoffsets match the uniform offsets" {
    // common.hlsl pins every field to a register with packoffset. Each
    // annotation is derived here from the Zig offset and looked up in the
    // embedded source, so an edit to either side fails this test.
    const testing = std.testing;
    const source = testSource("bg_color", .fragment);
    const fields = .{
        .{ "projection_matrix", "projection_matrix" },
        .{ "screen_size", "screen_size" },
        .{ "cell_size", "cell_size" },
        .{ "grid_size", "grid_size_packed_2u16" },
        .{ "grid_padding", "grid_padding" },
        .{ "padding_extend", "padding_extend" },
        .{ "min_contrast", "min_contrast" },
        .{ "cursor_pos", "cursor_pos_packed_2u16" },
        .{ "cursor_color", "cursor_color_packed_4u8" },
        .{ "bg_color", "bg_color_packed_4u8" },
        .{ "bools", "bools" },
    };
    inline for (fields) |f| {
        const off = @offsetOf(Uniforms, f[0]);
        const size = @sizeOf(@FieldType(Uniforms, f[0]));
        // A field that fills whole registers is annotated without a
        // component.
        const needle = if (off % 16 == 0 and size >= 16)
            std.fmt.comptimePrint("{s} : packoffset(c{d});", .{ f[1], off / 16 })
        else
            std.fmt.comptimePrint("{s} : packoffset(c{d}.{c});", .{
                f[1],
                off / 16,
                "xyzw"[(off % 16) / 4],
            });
        try testing.expect(std.mem.indexOf(u8, source, needle) != null);
    }
    // Nothing is declared past the registers the struct covers.
    const past = std.fmt.comptimePrint("packoffset(c{d}", .{@sizeOf(Uniforms) / 16});
    try testing.expect(std.mem.indexOf(u8, source, past) == null);
}

test "d3d11 shaders: bit masks and registers match the Zig side" {
    // The shaders decode the packed structs with literal masks and name
    // the storage buffer register; each literal is derived here from the
    // Zig type or constant and looked up in the embedded source.
    const testing = std.testing;
    const print = std.fmt.comptimePrint;
    const common = testSource("bg_color", .fragment);
    const text = testSource("cell_text", .vertex);
    const cell_bg = testSource("cell_bg", .vertex);
    const bg_image = testSource("bg_image", .vertex);

    const Bools = Uniforms.Bools;
    const Extend = Uniforms.PaddingExtend;
    const GlyphBools = @FieldType(CellText, "bools");
    const Info = BgImage.Info;
    const pos_shift = @bitOffsetOf(Info, "position");
    const fit_shift = @bitOffsetOf(Info, "fit");
    const repeat_shift = @bitOffsetOf(Info, "repeat");

    const masks = .{
        .{ common, "CURSOR_WIDE", print("{d}u", .{@as(u32, @bitCast(Bools{
            .cursor_wide = true,
            .use_display_p3 = false,
            .use_linear_blending = false,
        }))}) },
        .{ common, "USE_DISPLAY_P3", print("{d}u", .{@as(u32, @bitCast(Bools{
            .cursor_wide = false,
            .use_display_p3 = true,
            .use_linear_blending = false,
        }))}) },
        .{ common, "USE_LINEAR_BLENDING", print("{d}u", .{@as(u32, @bitCast(Bools{
            .cursor_wide = false,
            .use_display_p3 = false,
            .use_linear_blending = true,
        }))}) },
        .{ common, "USE_LINEAR_CORRECTION", print("{d}u", .{@as(u32, @bitCast(Bools{
            .cursor_wide = false,
            .use_display_p3 = false,
            .use_linear_blending = false,
            .use_linear_correction = true,
        }))}) },
        .{ common, "EXTEND_LEFT", print("{d}u", .{@as(u32, @bitCast(Extend{ .left = true }))}) },
        .{ common, "EXTEND_RIGHT", print("{d}u", .{@as(u32, @bitCast(Extend{ .right = true }))}) },
        .{ common, "EXTEND_UP", print("{d}u", .{@as(u32, @bitCast(Extend{ .up = true }))}) },
        .{ common, "EXTEND_DOWN", print("{d}u", .{@as(u32, @bitCast(Extend{ .down = true }))}) },
        .{ text, "NO_MIN_CONTRAST", print("{d}u", .{@as(u8, @bitCast(GlyphBools{ .no_min_contrast = true }))}) },
        .{ text, "IS_CURSOR_GLYPH", print("{d}u", .{@as(u8, @bitCast(GlyphBools{ .is_cursor_glyph = true }))}) },
        .{ text, "ATLAS_GRAYSCALE", print("{d}u", .{@backingInt(CellText.Atlas.grayscale)}) },
        .{ text, "ATLAS_COLOR", print("{d}u", .{@backingInt(CellText.Atlas.color)}) },
        .{ bg_image, "BG_IMAGE_POSITION", print("{d}u", .{((1 << @bitSizeOf(Info.Position)) - 1) << pos_shift}) },
        .{ bg_image, "BG_IMAGE_TL", print("{d}u", .{@backingInt(Info.Position.tl) << pos_shift}) },
        .{ bg_image, "BG_IMAGE_TC", print("{d}u", .{@backingInt(Info.Position.tc) << pos_shift}) },
        .{ bg_image, "BG_IMAGE_TR", print("{d}u", .{@backingInt(Info.Position.tr) << pos_shift}) },
        .{ bg_image, "BG_IMAGE_ML", print("{d}u", .{@backingInt(Info.Position.ml) << pos_shift}) },
        .{ bg_image, "BG_IMAGE_MC", print("{d}u", .{@backingInt(Info.Position.mc) << pos_shift}) },
        .{ bg_image, "BG_IMAGE_MR", print("{d}u", .{@backingInt(Info.Position.mr) << pos_shift}) },
        .{ bg_image, "BG_IMAGE_BL", print("{d}u", .{@backingInt(Info.Position.bl) << pos_shift}) },
        .{ bg_image, "BG_IMAGE_BC", print("{d}u", .{@backingInt(Info.Position.bc) << pos_shift}) },
        .{ bg_image, "BG_IMAGE_BR", print("{d}u", .{@backingInt(Info.Position.br) << pos_shift}) },
        .{ bg_image, "BG_IMAGE_FIT", print("{d}u << {d}", .{ (1 << @bitSizeOf(Info.Fit)) - 1, fit_shift }) },
        .{ bg_image, "BG_IMAGE_CONTAIN", print("{d}u << {d}", .{ @backingInt(Info.Fit.contain), fit_shift }) },
        .{ bg_image, "BG_IMAGE_COVER", print("{d}u << {d}", .{ @backingInt(Info.Fit.cover), fit_shift }) },
        .{ bg_image, "BG_IMAGE_STRETCH", print("{d}u << {d}", .{ @backingInt(Info.Fit.stretch), fit_shift }) },
        .{ bg_image, "BG_IMAGE_NO_FIT", print("{d}u << {d}", .{ @backingInt(Info.Fit.none), fit_shift }) },
        .{ bg_image, "BG_IMAGE_REPEAT", print("{d}u << {d}", .{ 1, repeat_shift }) },
    };
    inline for (masks) |m| {
        const needle = print("static const uint {s} = {s};", .{ m[1], m[2] });
        try testing.expect(std.mem.indexOf(u8, m[0], needle) != null);
    }

    // The cell shaders read the cell backgrounds from the first storage
    // register.
    const storage = print("register(t{d})", .{RenderPass.storage_register_base});
    try testing.expect(std.mem.indexOf(u8, text, storage) != null);
    try testing.expect(std.mem.indexOf(u8, cell_bg, storage) != null);
}

test "d3d11 shaders: cell_bg draws the pixels of the one-triangle shader" {
    // cell_bg draws one quad per cell where the GLSL and Metal shaders
    // find the cell of each pixel of one triangle. The two must give the
    // same target, byte for byte: for every set of sides the padding
    // extends to, with and without linear blending, each into the target
    // format the app draws that blending into (D3D11.targetFormat), over
    // a target that was not empty. The reference is the one-triangle
    // shader as HLSL.
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const D3D11 = @import("../D3D11.zig");
    const bufferpkg = @import("buffer.zig");
    const Sampler = @import("Sampler.zig");
    const Target = @import("Target.zig");

    const d = try D3D11.TestDevice.init();
    defer d.deinit();
    const compile = try D3D11.loadCompiler();
    var cache: ShaderCache = .init(testing.allocator);
    defer cache.deinit();

    // A grid that leaves padding of a different size on every side, of
    // cells that are not square.
    const cols = 13;
    const rows = 4;
    const cell_w = 9;
    const cell_h = 17;
    const pad_top = 3;
    const pad_right = 10;
    const pad_bottom = 6;
    const pad_left = 4;
    const width = pad_left + cols * cell_w + pad_right;
    const height = pad_top + rows * cell_h + pad_bottom;

    // Every cell a different colour; some opaque, some partly, and
    // every seventh with none, as a cell without a background has.
    var cells: [cols * rows]CellBg = undefined;
    for (&cells, 0..) |*c, i| c.* = .{
        @intCast((i * 37 + 11) % 256),
        @intCast((i * 91 + 60) % 256),
        @intCast((i * 53 + 200) % 256),
        if (i % 7 == 3) 0 else if (i % 3 == 0) 0x80 else 0xff,
    };
    var cells_buffer = try bufferpkg.Buffer(CellBg).initFill(
        .{ .device = d.device, .context = d.context, .kind = .structured },
        &cells,
    );
    defer cells_buffer.deinit();
    var uniforms_buffer = try bufferpkg.Buffer(Uniforms).init(
        .{ .device = d.device, .context = d.context, .kind = .constant },
        1,
    );
    defer uniforms_buffer.deinit();
    const sampler = try Sampler.init(.{ .device = d.device, .filter = .MIN_MAG_MIP_POINT, .address = .CLAMP });
    defer sampler.deinit();

    var pixels: [2][width * height * 4]u8 = undefined;
    var previous: [width * height * 4]u8 = undefined;
    var differ_from_previous: usize = 0;
    for ([_]bool{ false, true }) |linear| {
        const format: api.DXGI_FORMAT = if (linear) .B8G8R8A8_UNORM_SRGB else .B8G8R8A8_UNORM;

        var s = try Shaders.init(testing.allocator, d.device, compile, &cache, &.{}, format);
        defer s.deinit(testing.allocator);
        const reference = try Pipeline.init(null, .{
            .device = d.device,
            .compile = compile,
            .cache = &cache,
            .format = format,
            .name = "test_cell_bg_reference",
            .vertex_source = full_screen_vertex,
            .fragment_source = comptime loadShaderCode("../shaders/hlsl/test_cell_bg_reference.ps.hlsl"),
            .blending_enabled = true,
        });
        defer reference.deinit();

        var targets: [2]Target = undefined;
        targets[0] = try Target.init(.{ .device = d.device, .format = format, .width = width, .height = height });
        defer targets[0].deinit();
        targets[1] = try Target.init(.{ .device = d.device, .format = format, .width = width, .height = height });
        defer targets[1].deinit();

        // What the targets are read back through.
        const staging_desc: api.D3D11_TEXTURE2D_DESC = .{
            .Width = width,
            .Height = height,
            .MipLevels = 1,
            .ArraySize = 1,
            .Format = format,
            .SampleDesc = .{ .Count = 1, .Quality = 0 },
            .Usage = .STAGING,
            .BindFlags = 0,
            .CPUAccessFlags = api.D3D11_CPU_ACCESS_READ,
            .MiscFlags = 0,
        };
        var staging_ptr: ?*api.ID3D11Texture2D = null;
        if (api.failed(d.device.vtable.CreateTexture2D(d.device, &staging_desc, null, &staging_ptr)))
            return error.D3D11Failed;
        const staging = staging_ptr orelse return error.D3D11Failed;
        defer api.release(staging);

        var extend: u32 = 0;
        while (extend < 16) : (extend += 1) {
            var uniforms = std.mem.zeroes(Uniforms);
            uniforms.screen_size = .{ width, height };
            uniforms.cell_size = .{ cell_w, cell_h };
            uniforms.grid_size = .{ cols, rows };
            uniforms.grid_padding = .{ pad_top, pad_right, pad_bottom, pad_left };
            uniforms.padding_extend = @bitCast(extend);
            uniforms.bools.use_linear_blending = linear;
            try uniforms_buffer.sync(&.{uniforms});

            const draws = [2]struct { Pipeline, RenderPass.Step.Draw }{
                .{ s.pipelines.cell_bg, D3D11.cellBgDraw(.{ .columns = cols, .rows = rows }) },
                .{ reference, .{ .type = .triangle, .vertex_count = 3 } },
            };
            for (draws, targets, &pixels) |draw, target, *out| {
                const pass: RenderPass = .begin(.{
                    .context = d.context,
                    .attachments = &.{.{
                        .target = .{ .target = target },
                        .clear_color = .{ 0.25, 0.5, 0.75, 1.0 },
                    }},
                    .default_sampler = sampler.sampler,
                });
                pass.step(.{
                    .pipeline = draw[0],
                    .uniforms = uniforms_buffer.buffer,
                    .buffers = &.{ null, cells_buffer.buffer },
                    .draw = draw[1],
                });
                pass.complete();

                d.context.vtable.CopyResource(d.context, staging.resource(), target.texture.resource());
                var mapped: api.D3D11_MAPPED_SUBRESOURCE = undefined;
                if (api.failed(d.context.vtable.Map(d.context, staging.resource(), 0, .READ, 0, &mapped)))
                    return error.D3D11Failed;
                defer d.context.vtable.Unmap(d.context, staging.resource(), 0);
                const data: [*]const u8 = @ptrCast(mapped.pData orelse return error.D3D11Failed);
                for (0..height) |y| @memcpy(
                    out[y * width * 4 ..][0 .. width * 4],
                    data[y * mapped.RowPitch ..][0 .. width * 4],
                );
            }
            try testing.expectEqualSlices(u8, &pixels[1], &pixels[0]);

            // The comparison is of pictures that change with the inputs:
            // each differs from the one before it.
            if (extend != 0 or linear) {
                if (!std.mem.eql(u8, &previous, &pixels[0])) differ_from_previous += 1;
            }
            previous = pixels[0];
        }
    }
    try testing.expectEqual(@as(usize, 31), differ_from_previous);

    // No cells is no draw: generic.zig asks with the size of the cells it
    // uploaded, which is 0x0 until the first rebuild.
    try testing.expectEqual(@as(usize, 0), D3D11.cellBgDraw(.{ .columns = 0, .rows = 0 }).instance_count);
}

test "d3d11 shaders: cell_text decodes a color glyph as premultiplied sRGB" {
    // The color atlas holds premultiplied sRGB bytes. Drawn over a
    // background, each texel must give what blending its color at its
    // alpha gives: in linear light when blending is linear, and on the
    // bytes as they are when it is not. The reference is that
    // arithmetic done here, for texels of several colors at alphas
    // from none to all, each into the target format the app draws that
    // blending into.
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const D3D11 = @import("../D3D11.zig");
    const bufferpkg = @import("buffer.zig");
    const Sampler = @import("Sampler.zig");
    const Target = @import("Target.zig");
    const Texture = @import("Texture.zig");

    const d = try D3D11.TestDevice.init();
    defer d.deinit();
    const compile = try D3D11.loadCompiler();
    var cache: ShaderCache = .init(testing.allocator);
    defer cache.deinit();

    // The glyph: a column for each alpha, a row for each color (BGR,
    // before the alpha is multiplied in).
    const alphas = [_]u8{ 0, 1, 2, 64, 128, 200, 254, 255 };
    const colors = [_][3]u8{
        .{ 255, 255, 255 },
        .{ 0, 0, 255 },
        .{ 255, 128, 0 },
        .{ 90, 60, 30 },
        .{ 0, 0, 0 },
    };
    const width = alphas.len;
    const height = colors.len;
    var texels: [width * height * 4]u8 = undefined;
    for (colors, 0..) |color, y| {
        for (alphas, 0..) |alpha, x| {
            const px = texels[(y * width + x) * 4 ..][0..4];
            for (color, px[0..3]) |c, *out| {
                out.* = @intCast((@as(u32, c) * alpha + 127) / 255);
            }
            px[3] = alpha;
        }
    }
    const atlas = try Texture.init(
        .{ .device = d.device, .context = d.context, .format = D3D11.atlasFormat(.bgra) },
        width,
        height,
        &texels,
    );
    defer atlas.deinit();

    // One glyph that covers the whole target, in a grid of one cell
    // with no background of its own.
    var glyph_buffer = try bufferpkg.Buffer(CellText).initFill(
        .{ .device = d.device, .context = d.context, .kind = .vertex },
        &.{.{
            .glyph_pos = .{ 0, 0 },
            .glyph_size = .{ width, height },
            .bearings = .{ 0, height },
            .grid_pos = .{ 0, 0 },
            .color = .{ 0, 0, 0, 255 },
            .atlas = .color,
        }},
    );
    defer glyph_buffer.deinit();
    var cells_buffer = try bufferpkg.Buffer(CellBg).initFill(
        .{ .device = d.device, .context = d.context, .kind = .structured },
        &.{.{ 0, 0, 0, 0 }},
    );
    defer cells_buffer.deinit();
    var uniforms_buffer = try bufferpkg.Buffer(Uniforms).init(
        .{ .device = d.device, .context = d.context, .kind = .constant },
        1,
    );
    defer uniforms_buffer.deinit();
    const sampler = try Sampler.init(.{ .device = d.device, .filter = .MIN_MAG_MIP_POINT, .address = .CLAMP });
    defer sampler.deinit();

    // What the target holds before the glyph, as the clear is given
    // (RGBA) and as the target's bytes are ordered (BGR).
    const clear = [4]f32{ 0.25, 0.5, 0.75, 1.0 };
    const under = [3]f64{ clear[2], clear[1], clear[0] };

    var pictures: [2][width * height * 4]u8 = undefined;
    for ([_]bool{ false, true }, &pictures) |linear, *picture| {
        const format: api.DXGI_FORMAT = if (linear) .B8G8R8A8_UNORM_SRGB else .B8G8R8A8_UNORM;

        var s = try Shaders.init(testing.allocator, d.device, compile, &cache, &.{}, format);
        defer s.deinit(testing.allocator);
        var target = try Target.init(.{ .device = d.device, .format = format, .width = width, .height = height });
        defer target.deinit();

        var uniforms = std.mem.zeroes(Uniforms);
        uniforms.projection_matrix = @bitCast(math.ortho2d(0, width, height, 0));
        uniforms.screen_size = .{ width, height };
        uniforms.cell_size = .{ width, height };
        uniforms.grid_size = .{ 1, 1 };
        uniforms.bools.use_linear_blending = linear;
        try uniforms_buffer.sync(&.{uniforms});

        const pass: RenderPass = .begin(.{
            .context = d.context,
            .attachments = &.{.{
                .target = .{ .target = target },
                .clear_color = clear,
            }},
            .default_sampler = sampler.sampler,
        });
        pass.step(.{
            .pipeline = s.pipelines.cell_text,
            .uniforms = uniforms_buffer.buffer,
            .buffers = &.{ glyph_buffer.buffer, cells_buffer.buffer },
            .textures = &.{ null, atlas },
            .draw = .{ .type = .triangle_strip, .vertex_count = 4, .instance_count = 1 },
        });
        pass.complete();

        try testReadBack(d, target, format, width, height, picture);

        for (0..width * height) |i| {
            const texel = texels[i * 4 ..][0..4];
            const got = picture[i * 4 ..][0..4];
            const alpha = @as(f64, @floatFromInt(texel[3])) / 255.0;
            errdefer std.debug.print(
                "linear={} texel {any} at ({},{}) drew {any}\n",
                .{ linear, texel.*, i % width, i / width, got.* },
            );
            for (texel[0..3], got[0..3], under) |c, have, below| {
                const premultiplied = @as(f64, @floatFromInt(c)) / 255.0;
                const want: f64 = if (!linear)
                    premultiplied + below * (1.0 - alpha)
                else if (texel[3] == 0)
                    testSrgbEncode(below)
                else
                    testSrgbEncode(testSrgbDecode(premultiplied / alpha) * alpha + below * (1.0 - alpha));
                try testing.expectApproxEqAbs(
                    want * 255.0,
                    @as(f64, @floatFromInt(have)),
                    test_color_tolerance,
                );
            }
            try testing.expectEqual(255, got[3]);
        }
    }

    // The two blendings are different pictures.
    try testing.expect(!std.mem.eql(u8, &pictures[0], &pictures[1]));
}

test "d3d11 shaders: the minimum contrast is of the text as it is drawn" {
    // Faint text is drawn over its background at an alpha under one, so
    // what is seen is between the two. The minimum contrast must hold for
    // that color, and text that has it must be drawn as it is. The
    // reference is the rule done here in f64, with the blend where the app
    // does it: in linear light when blending is linear, and on the gamma
    // encoded values when it is not.
    //
    // Text with an alpha of zero is seen as its background, so its contrast
    // is one and it is drawn white or black on every background.
    //
    // The cursor's glyph has an alpha under one where cursor-opacity asks
    // for it. What shows through it is not held against it: it is judged
    // on its premultiplied color alone.
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const D3D11 = @import("../D3D11.zig");
    const bufferpkg = @import("buffer.zig");
    const Sampler = @import("Sampler.zig");
    const Target = @import("Target.zig");
    const Texture = @import("Texture.zig");

    const d = try D3D11.TestDevice.init();
    defer d.deinit();
    const compile = try D3D11.loadCompiler();
    var cache: ShaderCache = .init(testing.allocator);
    defer cache.deinit();

    // A cell for every text color at every alpha on every background,
    // with channels of zero in all of them (RGBA). The first row is text,
    // the second the same glyphs as the cursor's.
    const levels = [_][3]u8{
        .{ 0, 0, 0 },       .{ 64, 64, 64 }, .{ 128, 128, 128 }, .{ 229, 229, 229 },
        .{ 255, 255, 255 }, .{ 0, 96, 0 },   .{ 255, 0, 0 },     .{ 0, 0, 255 },
        .{ 255, 255, 0 },   .{ 40, 44, 52 },
    };
    const alphas = [_]u8{ 255, 200, 128, 64, 1, 0 };
    const cols = levels.len * levels.len * alphas.len;
    const rows = 2;
    var cells: [cols * rows]CellBg = undefined;
    var glyphs: [cols * rows]CellText = undefined;
    for (&cells, &glyphs, 0..) |*cell, *glyph, n| {
        const i = n % cols;
        const row = n / cols;
        const bg = levels[i % levels.len];
        const fg = levels[i / levels.len % levels.len];
        cell.* = bg ++ .{255};
        glyph.* = .{
            .glyph_size = .{ 1, 1 },
            .bearings = .{ 0, 1 },
            .grid_pos = .{ @intCast(i), @intCast(row) },
            .color = fg ++ .{alphas[i / (levels.len * levels.len)]},
            .atlas = .grayscale,
            .bools = .{ .is_cursor_glyph = row == 1 },
        };
    }

    // Every glyph is one covered pixel, and fills its cell.
    const atlas = try Texture.init(
        .{ .device = d.device, .context = d.context, .format = D3D11.atlasFormat(.grayscale) },
        1,
        1,
        &.{255},
    );
    defer atlas.deinit();
    var glyph_buffer = try bufferpkg.Buffer(CellText).initFill(
        .{ .device = d.device, .context = d.context, .kind = .vertex },
        &glyphs,
    );
    defer glyph_buffer.deinit();
    var cells_buffer = try bufferpkg.Buffer(CellBg).initFill(
        .{ .device = d.device, .context = d.context, .kind = .structured },
        &cells,
    );
    defer cells_buffer.deinit();
    var uniforms_buffer = try bufferpkg.Buffer(Uniforms).init(
        .{ .device = d.device, .context = d.context, .kind = .constant },
        1,
    );
    defer uniforms_buffer.deinit();
    const sampler = try Sampler.init(.{ .device = d.device, .filter = .MIN_MAG_MIP_POINT, .address = .CLAMP });
    defer sampler.deinit();

    const min_contrast = 4.5;
    for ([_]bool{ false, true }) |linear| {
        const format: api.DXGI_FORMAT = if (linear) .B8G8R8A8_UNORM_SRGB else .B8G8R8A8_UNORM;
        var s = try Shaders.init(testing.allocator, d.device, compile, &cache, &.{}, format);
        defer s.deinit(testing.allocator);
        var target = try Target.init(.{ .device = d.device, .format = format, .width = cols, .height = rows });
        defer target.deinit();

        var uniforms = std.mem.zeroes(Uniforms);
        uniforms.projection_matrix = @bitCast(math.ortho2d(0, cols, rows, 0));
        uniforms.screen_size = .{ cols, rows };
        uniforms.cell_size = .{ 1, 1 };
        uniforms.grid_size = .{ cols, rows };
        uniforms.min_contrast = min_contrast;
        // No cell is the cursor's, whose text has a color of its own.
        uniforms.cursor_pos = @splat(std.math.maxInt(u16));
        uniforms.bools.use_linear_blending = linear;
        try uniforms_buffer.sync(&.{uniforms});

        const pass: RenderPass = .begin(.{
            .context = d.context,
            .attachments = &.{.{
                .target = .{ .target = target },
                .clear_color = .{ 0, 0, 0, 0 },
            }},
            .default_sampler = sampler.sampler,
        });
        pass.step(.{
            .pipeline = s.pipelines.cell_bg,
            .uniforms = uniforms_buffer.buffer,
            .buffers = &.{ null, cells_buffer.buffer },
            .draw = D3D11.cellBgDraw(.{ .columns = cols, .rows = rows }),
        });
        pass.step(.{
            .pipeline = s.pipelines.cell_text,
            .uniforms = uniforms_buffer.buffer,
            .buffers = &.{ glyph_buffer.buffer, cells_buffer.buffer },
            .textures = &.{ atlas, null },
            .draw = .{ .type = .triangle_strip, .vertex_count = 4, .instance_count = cols * rows },
        });
        pass.complete();

        var picture: [cols * rows * 4]u8 = undefined;
        try testReadBack(d, target, format, cols, rows, &picture);

        // How many see-through cells of each row the rule changed, and how
        // many it left: both must be there for the picture to say anything.
        var changed: [rows]usize = @splat(0);
        var left: [rows]usize = @splat(0);
        for (cells, glyphs, 0..) |cell, glyph, i| {
            const alpha = @as(f64, @floatFromInt(glyph.color[3])) / 255.0;
            const cursor = glyph.bools.is_cursor_glyph;
            var bg: [3]f64 = undefined;
            var seen: [3]f64 = undefined;
            var judged: [3]f64 = undefined;
            for (&bg, &seen, &judged, cell[0..3], glyph.color[0..3]) |*b, *out, *j, bg_code, fg_code| {
                const under = @as(f64, @floatFromInt(bg_code)) / 255.0;
                const over = @as(f64, @floatFromInt(fg_code)) / 255.0;
                b.* = testSrgbDecode(under);
                out.* = if (linear)
                    testSrgbDecode(over) * alpha + b.* * (1.0 - alpha)
                else
                    testSrgbDecode(over * alpha + under * (1.0 - alpha));
                j.* = if (cursor) testSrgbDecode(over) * alpha else out.*;
            }
            const ratio = testContrast(judged, bg);
            // Not a case for either answer to be right by its rounding.
            try testing.expect(@abs(ratio - min_contrast) > 0.01);
            const want: [3]f64 = if (ratio >= min_contrast)
                seen
            else if (testContrast(@splat(1), bg) > testContrast(@splat(0), bg))
                @splat(1)
            else
                @splat(0);
            if (alpha < 1.0) {
                const count = if (ratio < min_contrast) &changed else &left;
                count[i / cols] += 1;
            }

            const got = picture[i * 4 ..][0..4];
            errdefer std.debug.print(
                "linear={} cursor={} glyph {any} on {any} has {d:.2} and drew (BGRA) {any}\n",
                .{ linear, cursor, glyph.color, cell, ratio, got.* },
            );
            for (want, 0..) |w, c| try testing.expectApproxEqAbs(
                testSrgbEncode(w) * 255.0,
                @as(f64, @floatFromInt(got[2 - c])),
                test_color_tolerance,
            );
        }
        for (changed, left) |c, l| try testing.expect(c > 0 and l > 0);
    }
}

/// For tests: how far a drawn channel may be from the arithmetic done
/// in f64, in levels of 255.
const test_color_tolerance = 1.0;

fn testSrgbDecode(v: f64) f64 {
    return if (v <= 0.04045) v / 12.92 else std.math.pow(f64, (v + 0.055) / 1.055, 2.4);
}

fn testSrgbEncode(v: f64) f64 {
    return if (v <= 0.0031308) v * 12.92 else 1.055 * std.math.pow(f64, v, 1.0 / 2.4) - 0.055;
}

/// For tests: the contrast ratio of WCAG 2.0 between two linear colors.
fn testContrast(a: [3]f64, b: [3]f64) f64 {
    const la = 0.2126 * a[0] + 0.7152 * a[1] + 0.0722 * a[2];
    const lb = 0.2126 * b[0] + 0.7152 * b[1] + 0.0722 * b[2];
    return (@max(la, lb) + 0.05) / (@min(la, lb) + 0.05);
}

/// For tests: the bytes of a target, row after row with nothing between.
fn testReadBack(
    d: @import("../D3D11.zig").TestDevice,
    target: @import("Target.zig"),
    format: api.DXGI_FORMAT,
    width: u32,
    height: u32,
    out: []u8,
) !void {
    const staging_desc: api.D3D11_TEXTURE2D_DESC = .{
        .Width = width,
        .Height = height,
        .MipLevels = 1,
        .ArraySize = 1,
        .Format = format,
        .SampleDesc = .{ .Count = 1, .Quality = 0 },
        .Usage = .STAGING,
        .BindFlags = 0,
        .CPUAccessFlags = api.D3D11_CPU_ACCESS_READ,
        .MiscFlags = 0,
    };
    var staging_ptr: ?*api.ID3D11Texture2D = null;
    if (api.failed(d.device.vtable.CreateTexture2D(d.device, &staging_desc, null, &staging_ptr)))
        return error.D3D11Failed;
    const staging = staging_ptr orelse return error.D3D11Failed;
    defer api.release(staging);
    d.context.vtable.CopyResource(d.context, staging.resource(), target.texture.resource());
    var mapped: api.D3D11_MAPPED_SUBRESOURCE = undefined;
    if (api.failed(d.context.vtable.Map(d.context, staging.resource(), 0, .READ, 0, &mapped)))
        return error.D3D11Failed;
    defer d.context.vtable.Unmap(d.context, staging.resource(), 0);
    const data: [*]const u8 = @ptrCast(mapped.pData orelse return error.D3D11Failed);
    for (0..height) |y| @memcpy(
        out[y * width * 4 ..][0 .. width * 4],
        data[y * mapped.RowPitch ..][0 .. width * 4],
    );
}

/// For tests: the real D3DCompile, counting its calls.
const Counting = struct {
    var real: api.D3DCompileFn = undefined;
    var calls: std.atomic.Value(u32) = .init(0);
    fn compile(
        data: *const anyopaque,
        data_size: api.SIZE_T,
        filename: ?api.LPCSTR,
        defines: ?[*]const api.D3D_SHADER_MACRO,
        include: ?*api.ID3DInclude,
        entrypoint: ?api.LPCSTR,
        target: api.LPCSTR,
        sflags: api.UINT,
        eflags: api.UINT,
        shader: *?*api.ID3DBlob,
        messages: ?*?*api.ID3DBlob,
    ) callconv(api.cc) api.HRESULT {
        _ = calls.fetchAdd(1, .monotonic);
        return real(data, data_size, filename, defines, include, entrypoint, target, sflags, eflags, shader, messages);
    }
};

test "d3d11 shaders: a second device's shaders come from the cache, a custom shader's too" {
    // As a second split starts: the same sources on another device. Each
    // distinct source compiles on the first device only; full_screen's
    // vertex shader, shared by bg_color and every custom shader,
    // compiles once even there, so the custom shader adds one compile,
    // not two.
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const D3D11 = @import("../D3D11.zig");

    Counting.real = try D3D11.loadCompiler();
    Counting.calls.store(0, .monotonic);

    // The distinct (source, stage) pairs of the built-in pipelines.
    var distinct: u32 = 0;
    const sources = comptime s: {
        var list: [2 * pipeline_descs.len][:0]const u8 = undefined;
        for (pipeline_descs, 0..) |p, i| {
            list[2 * i] = p[1].vertex_fn.?;
            list[2 * i + 1] = p[1].fragment_fn.?;
        }
        break :s list;
    };
    for (sources, 0..) |s, i| {
        const seen = for (sources[0..i], 0..) |earlier, j| {
            if (j % 2 == i % 2 and std.mem.eql(u8, earlier, s)) break true;
        } else false;
        if (!seen) distinct += 1;
    }

    var cache: ShaderCache = .init(testing.allocator);
    defer cache.deinit();
    const custom: [:0]const u8 = "float4 main() : SV_Target { return float4(1, 0, 0, 1); }";

    const a = try D3D11.TestDevice.init();
    defer a.deinit();
    const b = try D3D11.TestDevice.init();
    defer b.deinit();

    var first = try Shaders.init(testing.allocator, a.device, &Counting.compile, &cache, &.{custom}, .B8G8R8A8_UNORM);
    defer first.deinit(testing.allocator);
    try testing.expectEqual(distinct + 1, Counting.calls.load(.monotonic));

    var second = try Shaders.init(testing.allocator, b.device, &Counting.compile, &cache, &.{custom}, .B8G8R8A8_UNORM);
    defer second.deinit(testing.allocator);
    try testing.expectEqual(distinct + 1, Counting.calls.load(.monotonic));

    // The second device's pipelines are whole: shaders and input layouts
    // made from the cached bytecode.
    inline for (pipeline_descs) |p| {
        const pipeline = @field(second.pipelines, p[0]);
        try testing.expect(pipeline.ready);
        try testing.expect(pipeline.vs != null and pipeline.ps != null);
        try testing.expectEqual(p[1].vertex_attributes != null, pipeline.input_layout != null);
    }
    try testing.expectEqual(@as(usize, 1), second.post_pipelines.len);
    try testing.expect(second.post_pipelines[0].ready);
}

test "d3d11 shaders: the warmup compiles what the first surface asks for" {
    // Shaders.init after warmCache compiles nothing: the warmup compiled
    // every built-in source for the stage Pipeline.init asks it for.
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const D3D11 = @import("../D3D11.zig");
    Counting.real = try D3D11.loadCompiler();
    Counting.calls.store(0, .monotonic);

    var cache: ShaderCache = .init(testing.allocator);
    defer cache.deinit();
    warmCache(&Counting.compile, &cache, ShaderCache.max_warm_threads);
    const warmed = Counting.calls.load(.monotonic);
    try testing.expectEqual(@as(u32, warm_jobs.len), warmed);
    try testing.expectEqual(@as(usize, warmed), cache.entries.count());

    const d = try D3D11.TestDevice.init();
    defer d.deinit();
    var s = try Shaders.init(testing.allocator, d.device, &Counting.compile, &cache, &.{}, .B8G8R8A8_UNORM);
    defer s.deinit(testing.allocator);
    try testing.expectEqual(warmed, Counting.calls.load(.monotonic));
    inline for (pipeline_descs) |p| try testing.expect(@field(s.pipelines, p[0]).ready);
}

/// For tests: a compiler that waits inside one chosen source until it
/// is let go, and counts the compiles that started.
const TestHold = struct {
    var inner: api.D3DCompileFn = undefined;
    var held: [*]const u8 = undefined;
    var started: std.atomic.Value(u32) = .init(0);
    var let_out: std.atomic.Value(bool) = .init(false);
    var inside: std.Io.Event = .unset;
    var let_go: std.Io.Event = .unset;

    fn reset(inner_: api.D3DCompileFn, held_: [:0]const u8) void {
        inner = inner_;
        held = held_.ptr;
        started.store(0, .monotonic);
        let_out.store(false, .monotonic);
        inside = .unset;
        let_go = .unset;
    }

    fn compile(
        data: *const anyopaque,
        data_size: api.SIZE_T,
        filename: ?api.LPCSTR,
        defines: ?[*]const api.D3D_SHADER_MACRO,
        include: ?*api.ID3DInclude,
        entrypoint: ?api.LPCSTR,
        target: api.LPCSTR,
        sflags: api.UINT,
        eflags: api.UINT,
        shader: *?*api.ID3DBlob,
        messages: ?*?*api.ID3DBlob,
    ) callconv(api.cc) api.HRESULT {
        _ = started.fetchAdd(1, .monotonic);
        if (@as([*]const u8, @ptrCast(data)) == held) {
            const io = std.testing.io;
            inside.set(io);
            let_go.waitTimeout(io, ShaderCache.FakeCompiler.timeout) catch {};
            let_out.store(true, .monotonic);
        }
        return inner(data, data_size, filename, defines, include, entrypoint, target, sflags, eflags, shader, messages);
    }

    /// Wait until `n` compiles have started.
    fn expectStarted(n: u32) !void {
        for (0..5000) |_| {
            if (started.load(.monotonic) >= n) return;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        }
        return error.TestExpectedStarted;
    }
};

test "d3d11 shaders: the pass before the pipelines waits for no shader but the first" {
    // The warmup is held inside its second shader. The pass compiles
    // every other shader and returns while that one is still held.
    const testing = std.testing;
    const Fake = ShaderCache.FakeCompiler;
    Fake.reset();
    TestHold.reset(&Fake.compile, warm_jobs[1].source);
    var cache: ShaderCache = .init(testing.allocator);
    defer cache.deinit();

    const warm = try std.Thread.spawn(.{}, warmCache, .{ &TestHold.compile, &cache, 1 });
    var joined = false;
    defer if (!joined) {
        TestHold.let_go.set(testing.io);
        warm.join();
    };
    try TestHold.inside.waitTimeout(testing.io, Fake.timeout);

    prefetch(&TestHold.compile, &cache);
    const held = !TestHold.let_out.load(.monotonic);
    const started = TestHold.started.load(.monotonic);

    TestHold.let_go.set(testing.io);
    warm.join();
    joined = true;

    try testing.expect(held);
    try testing.expectEqual(@as(u32, warm_jobs.len), started);
    try testing.expectEqual(@as(u32, warm_jobs.len), TestHold.started.load(.monotonic));
    try testing.expectEqual(@as(usize, warm_jobs.len), cache.entries.count());
    try testing.expectEqual(@as(i32, 0), Fake.live_blobs.load(.monotonic));
}

/// For tests: `Shaders.init` run on a thread of its own.
const TestInit = struct {
    device: *api.ID3D11Device,
    cache: *ShaderCache,
    result: ?anyerror!Shaders = null,

    fn run(self: *TestInit) void {
        self.result = Shaders.init(
            std.testing.allocator,
            self.device,
            &TestHold.compile,
            self.cache,
            &.{},
            .B8G8R8A8_UNORM,
        );
    }
};

test "d3d11 shaders: a renderer that starts during the warmup compiles beside it" {
    // The warmup is held inside its second shader, which the third
    // pipeline needs. A renderer that starts then compiles every other
    // shader before it waits; asking pipeline by pipeline it would have
    // stopped at the third.
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const D3D11 = @import("../D3D11.zig");
    TestHold.reset(try D3D11.loadCompiler(), warm_jobs[1].source);
    var cache: ShaderCache = .init(testing.allocator);
    defer cache.deinit();
    const d = try D3D11.TestDevice.init();
    defer d.deinit();

    const warm = try std.Thread.spawn(.{}, warmCache, .{ &TestHold.compile, &cache, 1 });
    var renderer: TestInit = .{ .device = d.device, .cache = &cache };
    var init_thread: ?std.Thread = null;
    defer {
        TestHold.let_go.set(testing.io);
        warm.join();
        if (init_thread) |t| t.join();
        if (renderer.result) |*r| if (r.*) |*s| s.deinit(testing.allocator) else |_| {};
    }
    try TestHold.inside.waitTimeout(testing.io, ShaderCache.FakeCompiler.timeout);

    init_thread = try std.Thread.spawn(.{}, TestInit.run, .{&renderer});
    const all_started = TestHold.expectStarted(warm_jobs.len);
    const held = !TestHold.let_out.load(.monotonic);

    TestHold.let_go.set(testing.io);
    init_thread.?.join();
    init_thread = null;

    try all_started;
    try testing.expect(held);
    var s = try renderer.result.?;
    _ = &s;
    try testing.expectEqual(@as(u32, warm_jobs.len), TestHold.started.load(.monotonic));
    inline for (pipeline_descs) |p| try testing.expect(@field(s.pipelines, p[0]).ready);
}

/// For tests: every built-in shader compiled as a release build does,
/// past the cache, whose bytes in a test build are a debug compile's.
const TestRelease = struct {
    compile: api.D3DCompileFn,
    blobs: [warm_jobs.len]?*api.ID3DBlob = @splat(null),
    /// Last job first, so that two of these started together are in
    /// different shaders at the same time.
    reverse: bool = false,

    fn run(self: *TestRelease) void {
        for (0..warm_jobs.len) |n| {
            const i = if (self.reverse) warm_jobs.len - 1 - n else n;
            const job = warm_jobs[i];
            self.blobs[i] = ShaderCache.compileWithFlags(
                self.compile,
                job.name,
                job.source,
                job.target,
                ShaderCache.release_flags,
            ) catch null;
        }
    }

    fn deinit(self: *TestRelease) void {
        for (self.blobs) |blob| if (blob) |b| api.release(b);
    }
};

test "d3d11 shaders: shaders compiled at the same time are the same bytes" {
    // The compiler gives the bytes it gives alone when it runs on two
    // threads at once. With a release build's flags: a debug compile
    // differs from the next one even alone.
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const D3D11 = @import("../D3D11.zig");
    const compile = try D3D11.loadCompiler();

    var alone: TestRelease = .{ .compile = compile };
    defer alone.deinit();
    alone.run();

    for (0..5) |_| {
        var pair: [2]TestRelease = .{
            .{ .compile = compile },
            .{ .compile = compile, .reverse = true },
        };
        defer for (&pair) |*p| p.deinit();
        const thread = try std.Thread.spawn(.{}, TestRelease.run, .{&pair[1]});
        pair[0].run();
        thread.join();

        for (&pair) |*p| for (alone.blobs, p.blobs) |want, got| try testing.expectEqualSlices(
            u8,
            (want orelse return error.ShaderCompileFailed).bytes(),
            (got orelse return error.ShaderCompileFailed).bytes(),
        );
    }
}
