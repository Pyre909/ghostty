//! This structure represents the state required to render a terminal
//! grid using the font subsystem. It is "shared" because it is able to
//! be shared across multiple surfaces.
//!
//! It is desirable for the grid state to be shared because the font
//! configuration for a set of surfaces is almost always the same and
//! font data is relatively memory intensive. Further, the font subsystem
//! should be read-heavy compared to write-heavy, so it handles concurrent
//! reads well. Going even further, the font subsystem should be very rarely
//! read at all since it should only be necessary when the grid actively
//! changes.
//!
//! SharedGrid does NOT support resizing, font-family changes, font removals
//! in collections, etc. Because the Grid is shared this would cause a
//! major disruption in the rendering of multiple surfaces (i.e. increasing
//! the font size in one would increase it in all). In many cases this isn't
//! desirable so to implement configuration changes the grid should be
//! reinitialized and all surfaces should switch over to using that one.
const SharedGrid = @This();

const std = @import("std");
const assert = @import("../quirks.zig").inlineAssert;
const tripwire = @import("../tripwire.zig");
const Allocator = std.mem.Allocator;
const renderer = @import("../renderer.zig");
const font = @import("main.zig");
const Atlas = font.Atlas;
const CodepointResolver = font.CodepointResolver;
const Collection = font.Collection;
const Face = font.Face;
const Glyph = font.Glyph;
const Library = font.Library;
const DeferredFace = font.DeferredFace;
const Metrics = font.Metrics;
const Presentation = font.Presentation;
const Style = font.Style;
const RenderOptions = font.Glyph.RenderOptions;
const global = @import("../global.zig");

const log = std.log.scoped(.font_shared_grid);

/// Source of the unique `id` assigned to each grid in `init`. This is a
/// usize rather than a u64 because not all targets support 64-bit atomics.
var next_id: std.atomic.Value(usize) = .init(1);

/// Identifies this grid instance. It is taken from a process-wide counter
/// (starting at 1) each time a grid is created, so a grid created later at the
/// same memory address as a freed one gets a different value. That makes it
/// usable to decide whether a cache built from one grid is still valid for
/// another. It does not change after `init`.
id: usize,

/// Cache for codepoints to font indexes in a group.
codepoints: std.HashMapUnmanaged(CodepointKey, ?Collection.Index, CodepointKey.Context, 80) = .{},

/// Cache for glyph renders into the atlas.
glyphs: std.HashMapUnmanaged(GlyphKey, Render, GlyphKey.Context, 80) = .{},

/// The texture atlas to store renders in. The Glyph data in the glyphs
/// cache is dependent on the atlas matching.
atlas_grayscale: Atlas,
atlas_color: Atlas,

/// The largest size an atlas grows to. An atlas is uploaded whole as one
/// texture, so every renderer that uses this grid lowers this to the
/// largest texture its graphics API takes (`limitAtlasSize`). Until one
/// does there is no limit.
atlas_max_size: std.atomic.Value(u32) = .init(std.math.maxInt(u32)),

/// Incremented each time the atlases and the glyph cache are emptied
/// because an atlas was full and could not grow (see `renderGlyph`).
/// A `Render` is a position in an atlas, so it is only good for as long
/// as this has the value it had when the render was returned. Anything
/// that keeps renders has to compare this and ask for them again when it
/// has changed.
///
/// This only changes while `lock` is held exclusively, so a reader that
/// holds `lock` shared sees the value that matches the atlas contents.
atlas_generation: std.atomic.Value(usize) = .init(0),

/// The number of renders put in the atlases since they were last empty.
atlas_renders: usize = 0,

/// Glyphs that do not fit in an empty atlas of the largest size, with
/// the empty render that stands for each. These outlive the emptying of
/// the glyph cache, so that such a glyph is tried once and not every
/// time the cache has been emptied.
glyphs_unfit: std.HashMapUnmanaged(GlyphKey, Render, GlyphKey.Context, 80) = .{},

/// The underlying resolver for font data, fallbacks, etc. The shared
/// grid takes ownership of the resolver and will free it.
resolver: CodepointResolver,

/// The currently active grid metrics dictating the layout of the grid.
/// This is calculated based on the resolver and current fonts.
metrics: Metrics,

/// The RwLock used to protect the shared grid. Callers are expected to use
/// this directly if they need to i.e. access the atlas directly. Because
/// callers can use this lock directly, maintainers need to be extra careful
/// to review call sites to ensure they are using the lock correctly.
lock: std.Io.RwLock,

pub const init_tw = tripwire.module(enum {
    codepoints_capacity,
    glyphs_capacity,
    reload_metrics,
}, init);

pub const InitError = std.mem.Allocator.Error || Collection.UpdateMetricsError;

/// The size the atlases start at, in pixels a side.
const atlas_size = 512;

/// The size the color atlas has until its first glyph: small enough to
/// cost nothing, and not a limit of `Atlas`, whose one pixel border
/// needs only a size of 2.
const atlas_color_initial_size = 4;

/// Initialize the grid.
///
/// The resolver must have a collection that supports deferred loading
/// (collection.load_options != null). This is because we need the load
/// options data to determine grid metrics and setup our sprite font.
///
/// SharedGrid always configures the sprite font. This struct is expected to be
/// used with a terminal grid and therefore the sprite font is always
/// necessary for correct rendering.
pub fn init(
    alloc: Allocator,
    resolver: CodepointResolver,
) InitError!SharedGrid {
    const tw = init_tw;

    // We need to support loading options since we use the size data
    assert(resolver.collection.load_options != null);

    var atlas_grayscale = try Atlas.init(alloc, atlas_size, .grayscale);
    errdefer atlas_grayscale.deinit(alloc);
    // Most terminals never draw a color glyph, and a color atlas of
    // `atlas_size` is a megabyte here and as much again in each of the
    // textures every renderer keeps of it (one for each of its frames
    // in flight), so it starts at next to nothing and `renderGlyph`
    // brings it to `atlas_size` for the first color glyph.
    var atlas_color = try Atlas.init(alloc, atlas_color_initial_size, .bgra);
    errdefer atlas_color.deinit(alloc);

    var result: SharedGrid = .{
        .id = next_id.fetchAdd(1, .monotonic),
        .resolver = resolver,
        .atlas_grayscale = atlas_grayscale,
        .atlas_color = atlas_color,
        .lock = .init,
        .metrics = undefined, // Loaded below
    };

    // We set an initial capacity that can fit a good number of characters.
    // This number was picked empirically based on my own terminal usage.
    try tw.check(.codepoints_capacity);
    try result.codepoints.ensureTotalCapacity(alloc, 128);
    errdefer result.codepoints.deinit(alloc);
    try tw.check(.glyphs_capacity);
    try result.glyphs.ensureTotalCapacity(alloc, 128);
    errdefer result.glyphs.deinit(alloc);

    // Initialize our metrics.
    try tw.check(.reload_metrics);
    try result.reloadMetrics();

    return result;
}

/// Deinit. Assumes no concurrent access so no lock is taken.
pub fn deinit(self: *SharedGrid, alloc: Allocator) void {
    self.codepoints.deinit(alloc);
    self.glyphs.deinit(alloc);
    self.glyphs_unfit.deinit(alloc);
    self.atlas_grayscale.deinit(alloc);
    self.atlas_color.deinit(alloc);
    self.resolver.deinit(alloc);
}

fn reloadMetrics(self: *SharedGrid) !void {
    const collection = &self.resolver.collection;
    try collection.updateMetrics();

    self.metrics = collection.metrics.?;

    // Setup our sprite font.
    self.resolver.sprite = .{ .metrics = self.metrics };
}

/// Lower the size the atlases grow to, to the largest texture a renderer
/// can make of one. This never raises the limit: the grid can be shared
/// by renderers and the smallest of their limits is the one that holds.
///
/// An atlas that is already past a newly lowered limit stays as it is.
pub fn limitAtlasSize(self: *SharedGrid, max: u32) void {
    // An atlas starts at `atlas_size`, so the limit is never under that.
    _ = self.atlas_max_size.fetchMin(@max(max, atlas_size), .monotonic);
}

/// Returns the grid cell size.
///
/// This is not thread safe.
pub fn cellSize(self: *SharedGrid) renderer.CellSize {
    return .{
        .width = self.metrics.cell_width,
        .height = self.metrics.cell_height,
    };
}

/// Get the font index for a given codepoint. This is cached.
///
/// This always forces loading any deferred fonts since we assume that if
/// you're looking up an index that the caller plans to use the font. By
/// loading the font in this function we can ensure thread-safety on the
/// load without complicating future calls.
pub fn getIndex(
    self: *SharedGrid,
    alloc: Allocator,
    cp: u32,
    style: Style,
    p: ?Presentation,
) !?Collection.Index {
    const key = CodepointKey.from(.{ .style = style, .codepoint = cp, .presentation = p });

    // Fast path: the cache has the value. This is almost always true and
    // only requires a read lock.
    {
        self.lock.lockSharedUncancelable(global.io());
        defer self.lock.unlockShared(global.io());
        if (self.codepoints.get(key)) |v| return v;
    }

    // Slow path: we need to search this codepoint
    self.lock.lockUncancelable(global.io());
    defer self.lock.unlock(global.io());

    // Try to get it, if it is now in the cache another thread beat us to it.
    const gop = try self.codepoints.getOrPut(alloc, key);
    if (gop.found_existing) return gop.value_ptr.*;
    errdefer self.codepoints.removeByPtr(gop.key_ptr);

    // Load a value and cache it. This even caches negative matches.
    const value = self.resolver.getIndex(alloc, cp, style, p);
    gop.value_ptr.* = value;

    if (value) |idx| preload: {
        // If the font is a sprite font then we don't need to preload
        // because getFace doesn't work with special fonts.
        if (idx.special() != null) break :preload;

        // Load the face in case its deferred. The errors listed below
        // mean the face has no file we can open or read, so it never will
        // load: treat the codepoint as having no font and cache that.
        // Returning the error would make the caller drop everything around
        // this codepoint (the renderer clears the whole row) and retry the
        // same failing load on every frame. Anything else, running out of
        // memory included, is returned and the errdefer above forgets this
        // lookup.
        //
        // The switch is over anyerror because the error set depends on the
        // font backend: the fontconfig errors exist only with fontconfig,
        // FontHasNoFile and FontPathCantDecode only with CoreText, and a
        // prong naming an error outside the set does not compile.
        _ = self.resolver.collection.getFace(idx) catch |err| switch (@as(anyerror, err)) {
            error.FontconfigNoMatch,
            error.FontconfigTypeMismatch,
            error.FontconfigNoId,
            error.FontHasNoFile,
            error.FontPathCantDecode,
            error.CannotOpenResource,
            error.UnknownFileFormat,
            error.InvalidFileFormat,
            => {
                log.warn(
                    "unable to load face for codepoint={X} err={}",
                    .{ cp, err },
                );
                gop.value_ptr.* = null;
                return null;
            },
            else => return err,
        };
    }

    return value;
}

/// Returns true if the given font index has the codepoint and presentation.
pub fn hasCodepoint(
    self: *SharedGrid,
    idx: Collection.Index,
    cp: u32,
    p: ?Presentation,
) bool {
    self.lock.lockSharedUncancelable(global.io());
    defer self.lock.unlockShared(global.io());
    return self.resolver.collection.hasCodepoint(
        idx,
        cp,
        if (p) |v| .{ .explicit = v } else .{ .any = {} },
    );
}

pub const Render = struct {
    glyph: Glyph,
    presentation: Presentation,
};

/// Render a codepoint. This uses the first font index that has the codepoint
/// and matches the presentation requested. If the codepoint cannot be found
/// in any font, an null render is returned.
///
/// See `renderGlyph` for how long the render is good for.
pub fn renderCodepoint(
    self: *SharedGrid,
    alloc: Allocator,
    cp: u32,
    style: Style,
    p: ?Presentation,
    opts: RenderOptions,
) !?Render {
    // Note: we could optimize the below to use way less locking, but
    // at the time of writing this codepath is only called for preedit
    // text which is relatively rare and almost non-existent in multiple
    // surfaces at the same time.

    // Get the font that has the codepoint
    const index = try self.getIndex(alloc, cp, style, p) orelse return null;

    // Get the glyph for the font
    const glyph_index = glyph_index: {
        self.lock.lockSharedUncancelable(global.io());
        defer self.lock.unlockShared(global.io());
        const face = try self.resolver.collection.getFace(index);
        break :glyph_index face.glyphIndex(cp) orelse return null;
    };

    // Render
    return try self.renderGlyph(alloc, index, glyph_index, opts);
}

pub const renderGlyph_tw = tripwire.module(enum {
    get_presentation,
}, renderGlyph);

// FIXME: This gets a massive manual error set for now because there is an
// equally massive call stack in the get_presentation tracepoint. This should
// be consolidated into something better ASAP.
pub const RenderGlyphError = error{
    ArrayTooLarge,
    AtlasFull,
    BadArgument,
    BbxTooBig,
    BitmapHandlingError,
    CMapTableMissing,
    CannotOpenResource,
    CannotOpenStream,
    CannotRenderGlyph,
    CodeOverflow,
    CorruptedFontGlyphs,
    CorruptedFontHeader,
    CouldNotFindContext,
    DebugOpCode,
    DeferredLoadingUnavailable,
    DirectWriteFailed,
    DivideByZero,
    ENDFInExecStream,
    ExecutionTooLong,
    FontHasNoFile,
    FontPathCantDecode,
    FontconfigFailed,
    FontconfigNoId,
    FontconfigNoMatch,
    FontconfigTypeMismatch,
    GlyphResizeFailed,
    HarfbuzzFailed,
    HmtxTableMissing,
    HorizHeaderMissing,
    Ignore,
    IndexOutOfBounds,
    InvalidArgument,
    InvalidAtlasFormat,
    InvalidCacheHandle,
    InvalidCharMapFormat,
    InvalidCharMapHandle,
    InvalidCharacterCode,
    InvalidCodeRange,
    InvalidComposite,
    InvalidDriverHandle,
    InvalidFaceHandle,
    InvalidFileFormat,
    InvalidFrameOperation,
    InvalidFrameRead,
    InvalidGlyphFormat,
    InvalidGlyphIndex,
    InvalidHandle,
    InvalidHeight,
    InvalidHorizMetrics,
    InvalidLibraryHandle,
    InvalidMatrix,
    InvalidOffset,
    InvalidOpcode,
    InvalidOutline,
    InvalidPPem,
    InvalidPixelSize,
    InvalidPostTable,
    InvalidPostTableFormat,
    InvalidReference,
    InvalidSVGTable,
    InvalidSizeHandle,
    InvalidSlotHandle,
    InvalidState,
    InvalidStreamHandle,
    InvalidStreamOperation,
    InvalidStreamRead,
    InvalidStreamSeek,
    InvalidStreamSkip,
    InvalidTable,
    InvalidVersion,
    InvalidVertMetrics,
    InvalidWidth,
    LocationsMissing,
    LowerModuleVersion,
    MathError,
    MissingBbxField,
    MissingCharsField,
    MissingEncodingField,
    MissingFontField,
    MissingFontboundingboxField,
    MissingModule,
    MissingProperty,
    MissingSizeField,
    MissingStartcharField,
    MissingStartfontField,
    NameTableMissing,
    NestedDEFS,
    NestedFrameAccess,
    NoCurrentPoint,
    NoUnicodeGlyphName,
    OutOfMemory,
    PathNotClosed,
    PixelSourceNotPreMultiplied,
    PostTableMissing,
    RasterCorrupted,
    RasterNegativeHeight,
    RasterOverflow,
    RasterUninitialized,
    SpecialHasNoFace,
    StackOverflow,
    StackUnderflow,
    Syntax,
    TableMissing,
    TooFewArguments,
    TooManyCaches,
    TooManyDrivers,
    TooManyExtensions,
    TooManyFunctionDefs,
    TooManyHints,
    TooManyInstructionDefs,
    UnimplementedFeature,
    UnknownFileFormat,
    UnknownFreetypeError,
    UnlistedObject,
    UnsupportedGlyphFormat,
    WrongAtlas,
};

/// Render a glyph index. This automatically determines the correct texture
/// atlas to use and caches the result.
///
/// A call may empty both atlases and the cache to make room, which ends
/// every render returned before it: see `atlas_generation`. A glyph that
/// does not fit an atlas of the largest size gets an empty render.
pub fn renderGlyph(
    self: *SharedGrid,
    alloc: Allocator,
    index: Collection.Index,
    glyph_index: u32,
    opts: RenderOptions,
) RenderGlyphError!Render {
    const tw = renderGlyph_tw;

    const key = GlyphKey.from(.{ .index = index, .glyph = glyph_index, .opts = opts });

    // Fast path: the cache has the value. This is almost always true and
    // only requires a read lock.
    {
        self.lock.lockSharedUncancelable(global.io());
        defer self.lock.unlockShared(global.io());
        if (self.glyphs.get(key)) |v| return v;
    }

    // Slow path: we need to search this codepoint
    self.lock.lockUncancelable(global.io());
    defer self.lock.unlock(global.io());

    // This is a var because emptying the cache below invalidates it.
    var gop = try self.glyphs.getOrPut(alloc, key);
    if (gop.found_existing) return gop.value_ptr.*;
    errdefer self.glyphs.removeByPtr(gop.key_ptr);

    // A glyph we know not to fit keeps its empty render.
    if (self.glyphs_unfit.get(key)) |v| {
        gop.value_ptr.* = v;
        return v;
    }

    // Get the presentation to determine what atlas to use
    try tw.check(.get_presentation);
    const p = try self.resolver.getPresentation(index, glyph_index);
    const atlas: *font.Atlas = switch (p) {
        .text => &self.atlas_grayscale,
        .emoji => &self.atlas_color,
    };

    // The color atlas is not at its size until it is used (`init`).
    if (p == .emoji and atlas.size < atlas_size) {
        try atlas.grow(alloc, atlas_size);
    }

    var render_opts = opts;

    // Always use these constraints for emoji.
    if (p == .emoji) {
        render_opts.constraint = .{
            // Scale emoji to be as large as possible
            // while preserving their aspect ratio.
            .size = .cover,

            // Center the emoji in its cells.
            .align_horizontal = .center,
            .align_vertical = .center,

            // Add a small bit of padding so the emoji
            // doesn't quite touch the edges of the cells.
            .pad_left = 0.025,
            .pad_right = 0.025,
        };
    }

    // Render into the atlas
    const glyph = self.resolver.renderGlyph(
        alloc,
        atlas,
        index,
        glyph_index,
        render_opts,
    ) catch |err| switch (err) {
        // If the atlas is full, we resize it
        error.AtlasFull => blk: {
            if (atlas.size <= self.atlas_max_size.load(.monotonic) / 2) {
                try atlas.grow(alloc, atlas.size * 2);
                break :blk try self.resolver.renderGlyph(
                    alloc,
                    atlas,
                    index,
                    glyph_index,
                    render_opts,
                );
            }

            // The atlas is as large as a texture can be, so we make room
            // by starting over: every render handed out so far is dropped
            // and the generation tells their holders to ask again. With
            // nothing in the atlases that would not help.
            if (self.atlas_renders > 0) {
                self.atlas_grayscale.clear();
                self.atlas_color.clear();
                self.glyphs.clearRetainingCapacity();
                self.atlas_renders = 0;
                const generation = self.atlas_generation.fetchAdd(1, .monotonic) + 1;
                log.info(
                    "atlas full at its largest size, emptied both size={} generation={}",
                    .{ atlas.size, generation },
                );
                gop = self.glyphs.getOrPutAssumeCapacity(key);

                if (self.resolver.renderGlyph(
                    alloc,
                    atlas,
                    index,
                    glyph_index,
                    render_opts,
                )) |v| break :blk v else |retry_err| switch (retry_err) {
                    error.AtlasFull => {},
                    else => return retry_err,
                }
            }

            // The glyph does not fit in an empty atlas of the largest
            // size. It gets an empty render, which draws nothing, and
            // we remember that so it is not tried (and the atlases
            // emptied for it) every time it is asked for.
            log.warn(
                "glyph does not fit an empty atlas size={} index={} glyph={}",
                .{ atlas.size, index, glyph_index },
            );
            const unfit: Render = .{
                .glyph = .{
                    .width = 0,
                    .height = 0,
                    .offset_x = 0,
                    .offset_y = 0,
                    .atlas_x = 0,
                    .atlas_y = 0,
                },
                .presentation = p,
            };
            try self.glyphs_unfit.put(alloc, key, unfit);
            gop.value_ptr.* = unfit;
            return unfit;
        },

        else => return err,
    };

    // Cache and return
    self.atlas_renders += 1;
    gop.value_ptr.* = .{
        .glyph = glyph,
        .presentation = p,
    };

    return gop.value_ptr.*;
}

const CodepointKey = packed struct(u64) {
    codepoint: u32,
    style: Style,
    has_presentation: bool,
    presentation: Presentation,
    _padding: u27 = 0,

    const Context = struct {
        pub fn hash(_: Context, key: CodepointKey) u64 {
            const x: u64 = @bitCast(key);
            return x ^ (x >> 32);
        }

        pub fn eql(_: Context, a: CodepointKey, b: CodepointKey) bool {
            return @as(u64, @bitCast(a)) == @as(u64, @bitCast(b));
        }
    };

    inline fn from(k: struct {
        style: Style,
        codepoint: u32,
        presentation: ?Presentation,
    }) CodepointKey {
        return .{
            .codepoint = k.codepoint,
            .style = k.style,
            .has_presentation = k.presentation != null,
            .presentation = k.presentation orelse .text,
        };
    }
};

/// Cache key for rendered glyphs. Packed to 8 bytes so HashMap stores
/// and compares a u64 instead of a full RenderOptions (metrics,
/// nerd-font constraint, etc. are not part of the identity).
const GlyphKey = packed struct(u64) {
    glyph: u32,
    index: Collection.Index,
    opts: packed struct(u16) {
        cell_width: u2,
        thicken: bool,
        thicken_strength: u8,
        constraint_width: u2,
        _padding: u3 = 0,
    },

    const Context = struct {
        pub fn hash(_: Context, key: GlyphKey) u64 {
            const x: u64 = @bitCast(key);
            return x ^ (x >> 32);
        }

        pub fn eql(_: Context, a: GlyphKey, b: GlyphKey) bool {
            return @as(u64, @bitCast(a)) == @as(u64, @bitCast(b));
        }
    };

    inline fn from(k: struct {
        index: Collection.Index,
        glyph: u32,
        opts: RenderOptions,
    }) GlyphKey {
        return .{
            .glyph = k.glyph,
            .index = k.index,
            .opts = .{
                .cell_width = k.opts.cell_width orelse 0,
                .thicken = k.opts.thicken,
                .thicken_strength = k.opts.thicken_strength,
                .constraint_width = k.opts.constraint_width,
            },
        };
    }
};

const TestMode = enum { normal, emoji };

fn testGrid(mode: TestMode, alloc: Allocator, lib: Library) !SharedGrid {
    const testFont = font.embedded.regular;

    var c = Collection.init();
    c.load_options = .{ .library = lib };

    {
        errdefer c.deinit(alloc);
        _ = try c.add(alloc, try .init(
            lib,
            testFont,
            .{ .size = .{ .points = 12, .xdpi = 96, .ydpi = 96 } },
        ), .{
            .style = .regular,
            .fallback = false,
            .size_adjustment = .none,
        });
        switch (mode) {
            .normal => {},
            .emoji => _ = try c.add(alloc, try .init(
                lib,
                font.embedded.emoji,
                .{ .size = .{ .points = 12, .xdpi = 96, .ydpi = 96 } },
            ), .{
                .style = .regular,
                .fallback = false,
                .size_adjustment = .none,
            }),
        }
    }

    var r: CodepointResolver = .{ .collection = c };
    errdefer r.deinit(alloc);

    return try init(alloc, r);
}

test getIndex {
    const testing = std.testing;
    const alloc = testing.allocator;
    // const testEmoji = @import("test.zig").fontEmoji;

    var lib = try Library.init(alloc);
    defer lib.deinit();

    var grid = try testGrid(.normal, alloc, lib);
    defer grid.deinit(alloc);

    // Visible ASCII.
    for (32..127) |i| {
        const idx = (try grid.getIndex(alloc, @intCast(i), .regular, null)).?;
        try testing.expectEqual(Style.regular, idx.style);
        try testing.expectEqual(@as(Collection.Index.IndexInt, 0), idx.idx);
        try testing.expect(grid.hasCodepoint(idx, @intCast(i), null));
    }

    // Do it again without a resolver set to ensure we only hit the cache
    const old_resolver = grid.resolver;
    grid.resolver = undefined;
    defer grid.resolver = old_resolver;
    for (32..127) |i| {
        const idx = (try grid.getIndex(alloc, @intCast(i), .regular, null)).?;
        try testing.expectEqual(Style.regular, idx.style);
        try testing.expectEqual(@as(Collection.Index.IndexInt, 0), idx.idx);
    }
}

test "getIndex: face that fails to load is treated as no font" {
    // Fontconfig can hand back a match whose charset claims a codepoint but
    // which has no file to load. Choosing that face for the codepoint must
    // not turn into an error: the renderer would drop the whole row and
    // retry the load on every frame.
    if (comptime font.options.backend != .fontconfig_freetype) return error.SkipZigTest;

    const testing = std.testing;
    const alloc = testing.allocator;
    const fontconfig = @import("fontconfig");

    var lib = try Library.init(alloc);
    defer lib.deinit();

    var grid = try testGrid(.normal, alloc, lib);
    defer grid.deinit(alloc);

    // U+1F17C NEGATIVE SQUARED LATIN CAPITAL LETTER M, which the primary
    // font does not have.
    const cp = 0x1F17C;

    const pat = fontconfig.Pattern.create();
    {
        const cs = fontconfig.CharSet.create();
        defer cs.destroy();
        try testing.expect(cs.addChar(cp));
        try testing.expect(pat.add(.charset, .{ .char_set = cs }, false));
    }
    try testing.expect(pat.add(.lang, .{ .string = "en" }, false));
    var deferred: DeferredFace = .{ .fc = .{
        .pattern = pat,
        .charset = (try pat.get(.charset, 0)).char_set,
        .langset = try pat.get(.lang, 0),
        .variations = &.{},
    } };
    _ = grid.resolver.collection.addDeferred(alloc, deferred, .{
        .style = .regular,
        .fallback = true,
        .size_adjustment = .none,
    }) catch |err| {
        deferred.deinit();
        return err;
    };

    try testing.expectEqual(null, try grid.getIndex(alloc, cp, .regular, null));

    // The miss is cached rather than retried.
    const key = CodepointKey.from(.{ .style = .regular, .codepoint = cp, .presentation = null });
    try testing.expectEqual(@as(??Collection.Index, @as(?Collection.Index, null)), grid.codepoints.get(key));
    try testing.expectEqual(null, try grid.getIndex(alloc, cp, .regular, null));
}

test "renderGlyph error after cache insert rolls back cache entry" {
    // This test verifies that when renderGlyph fails after inserting a cache
    // entry (via getOrPut), the errdefer properly removes the entry, preventing
    // corrupted/uninitialized data from remaining in the cache.

    const testing = std.testing;
    const alloc = testing.allocator;

    var lib = try Library.init(alloc);
    defer lib.deinit();

    var grid = try testGrid(.normal, alloc, lib);
    defer grid.deinit(alloc);

    // Get the font index for 'A'
    const idx = (try grid.getIndex(alloc, 'A', .regular, null)).?;

    // Get the glyph index for 'A'
    const glyph_index = glyph_index: {
        grid.lock.lockSharedUncancelable(testing.io);
        defer grid.lock.unlockShared(testing.io);
        const face = try grid.resolver.collection.getFace(idx);
        break :glyph_index face.glyphIndex('A').?;
    };

    const render_opts: RenderOptions = .{ .grid_metrics = grid.metrics };
    const key = GlyphKey.from(.{ .index = idx, .glyph = glyph_index, .opts = render_opts });

    // Verify the cache is empty for this glyph
    try testing.expect(grid.glyphs.get(key) == null);

    // Set up tripwire to fail after cache insert.
    // We use OutOfMemory as it's a valid error in the renderGlyph error set.
    const tw = renderGlyph_tw;
    defer tw.end(.reset) catch {};
    tw.errorAlways(.get_presentation, error.OutOfMemory);

    // This should fail due to the tripwire
    try testing.expectError(
        error.OutOfMemory,
        grid.renderGlyph(alloc, idx, glyph_index, render_opts),
    );

    // The errdefer should have removed the cache entry, leaving the cache clean.
    // Without the errdefer fix, this would contain garbage/uninitialized data.
    try testing.expect(grid.glyphs.get(key) == null);
}

/// Replace the grayscale atlas of a test grid with one of the given size
/// that cannot grow, so that a few glyphs fill it.
fn testSmallAtlas(grid: *SharedGrid, alloc: Allocator, size: u32) !void {
    const atlas = try Atlas.init(alloc, size, .grayscale);
    grid.atlas_grayscale.deinit(alloc);
    grid.atlas_grayscale = atlas;
    grid.atlas_max_size.store(size, .monotonic);
}

test "limitAtlasSize only lowers the limit, and not under the first size" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var lib = try Library.init(alloc);
    defer lib.deinit();
    var grid = try testGrid(.normal, alloc, lib);
    defer grid.deinit(alloc);

    grid.limitAtlasSize(16384);
    try testing.expectEqual(16384, grid.atlas_max_size.load(.monotonic));
    grid.limitAtlasSize(32768);
    try testing.expectEqual(16384, grid.atlas_max_size.load(.monotonic));
    grid.limitAtlasSize(8192);
    try testing.expectEqual(8192, grid.atlas_max_size.load(.monotonic));
    grid.limitAtlasSize(16);
    try testing.expectEqual(atlas_size, grid.atlas_max_size.load(.monotonic));
}

test "an atlas grows up to its limit and no further" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var lib = try Library.init(alloc);
    defer lib.deinit();
    var grid = try testGrid(.normal, alloc, lib);
    defer grid.deinit(alloc);
    const opts: RenderOptions = .{ .grid_metrics = grid.metrics };

    try testSmallAtlas(&grid, alloc, 32);
    grid.atlas_max_size.store(64, .monotonic);

    // Enough distinct glyphs to fill an atlas of 64 several times.
    var cp: u32 = '!';
    while (cp <= '~') : (cp += 1) {
        _ = try grid.renderCodepoint(alloc, cp, .regular, .text, opts);
        try testing.expect(grid.atlas_grayscale.size <= 64);
    }
    try testing.expectEqual(64, grid.atlas_grayscale.size);
    try testing.expect(grid.atlas_generation.load(.monotonic) > 0);
}

test "a full atlas at its limit is emptied and the glyph rendered" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var lib = try Library.init(alloc);
    defer lib.deinit();
    var grid = try testGrid(.normal, alloc, lib);
    defer grid.deinit(alloc);
    const opts: RenderOptions = .{ .grid_metrics = grid.metrics };

    try testSmallAtlas(&grid, alloc, 64);

    // Render until the atlas has been emptied once.
    const first = (try grid.renderCodepoint(alloc, '!', .regular, .text, opts)).?;
    try testing.expect(first.glyph.width > 0);
    const modified = grid.atlas_grayscale.modified.load(.monotonic);
    const color_modified = grid.atlas_color.modified.load(.monotonic);
    var cp: u32 = '"';
    const last = while (cp <= '~') : (cp += 1) {
        const r = (try grid.renderCodepoint(alloc, cp, .regular, .text, opts)).?;
        if (grid.atlas_generation.load(.monotonic) > 0) break r;
    } else return error.TestAtlasNeverFilled;

    // It did not grow, and holds only the glyph that did not fit before.
    try testing.expectEqual(1, grid.atlas_generation.load(.monotonic));
    try testing.expectEqual(64, grid.atlas_grayscale.size);
    try testing.expectEqual(1, grid.glyphs.count());
    try testing.expect(grid.atlas_grayscale.modified.load(.monotonic) > modified);
    try testing.expect(grid.atlas_color.modified.load(.monotonic) > color_modified);
    try testing.expect(last.glyph.width > 0 and last.glyph.height > 0);
    try testing.expect(last.glyph.atlas_x + last.glyph.width < 64);
    try testing.expect(last.glyph.atlas_y + last.glyph.height < 64);

    // The emptied atlas holds that glyph's pixels and no others: every
    // pixel that is set lies inside its region.
    const g = last.glyph;
    var set: usize = 0;
    for (grid.atlas_grayscale.data, 0..) |v, i| {
        if (v == 0) continue;
        set += 1;
        const x = i % 64;
        const y = i / 64;
        try testing.expect(x >= g.atlas_x and x < g.atlas_x + g.width);
        try testing.expect(y >= g.atlas_y and y < g.atlas_y + g.height);
    }
    try testing.expect(set > 0);

    // A glyph from before is rendered again when asked for, not found.
    const again = (try grid.renderCodepoint(alloc, '!', .regular, .text, opts)).?;
    try testing.expectEqual(first.glyph.width, again.glyph.width);
    try testing.expectEqual(first.glyph.height, again.glyph.height);
    try testing.expectEqual(2, grid.glyphs.count());
}

test "a glyph too large for an empty atlas is cached as empty" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var lib = try Library.init(alloc);
    defer lib.deinit();
    var grid = try testGrid(.normal, alloc, lib);
    defer grid.deinit(alloc);
    const opts: RenderOptions = .{ .grid_metrics = grid.metrics };

    // With its border this has room for 2 pixels a side.
    try testSmallAtlas(&grid, alloc, 4);

    const r = (try grid.renderCodepoint(alloc, 'M', .regular, .text, opts)).?;
    try testing.expectEqual(0, r.glyph.width);
    try testing.expectEqual(0, r.glyph.height);
    try testing.expectEqual(4, grid.atlas_grayscale.size);
    try testing.expectEqual(1, grid.glyphs.count());

    // Nothing was emptied for it or for a second one, the first time or
    // when asked again.
    _ = (try grid.renderCodepoint(alloc, 'W', .regular, .text, opts)).?;
    _ = (try grid.renderCodepoint(alloc, 'M', .regular, .text, opts)).?;
    _ = (try grid.renderCodepoint(alloc, 'W', .regular, .text, opts)).?;
    try testing.expectEqual(0, grid.atlas_generation.load(.monotonic));
    try testing.expectEqual(2, grid.glyphs_unfit.count());

    // They keep their empty renders when the atlases are emptied for
    // another glyph. To see that, the atlas is replaced by one with room
    // for glyphs, which other glyphs then fill until it is emptied. One
    // of the large ones would fit now, and is still not tried.
    try testSmallAtlas(&grid, alloc, 64);
    var cp: u32 = '!';
    while (cp <= '~') : (cp += 1) {
        _ = try grid.renderCodepoint(alloc, cp, .regular, .text, opts);
        if (grid.atlas_generation.load(.monotonic) > 0) break;
    } else return error.TestAtlasNeverFilled;
    try testing.expectEqual(1, grid.atlas_generation.load(.monotonic));
    try testing.expectEqual(1, grid.atlas_renders);

    const again = (try grid.renderCodepoint(alloc, 'M', .regular, .text, opts)).?;
    try testing.expectEqual(0, again.glyph.width);
    try testing.expectEqual(2, grid.glyphs_unfit.count());
    try testing.expectEqual(1, grid.atlas_generation.load(.monotonic));
    try testing.expectEqual(1, grid.atlas_renders);
}

test "the color atlas takes its size at the first color glyph" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var lib = try Library.init(alloc);
    defer lib.deinit();

    // CoreText does not read the embedded emoji font's format (as in
    // `CodepointResolver`'s tests), so there only the start is checked.
    const has_emoji = comptime !font.options.backend.hasCoretext();
    var grid = try testGrid(if (has_emoji) .emoji else .normal, alloc, lib);
    defer grid.deinit(alloc);
    const opts: RenderOptions = .{ .grid_metrics = grid.metrics };

    try testing.expectEqual(atlas_size, grid.atlas_grayscale.size);
    try testing.expectEqual(atlas_color_initial_size, grid.atlas_color.size);

    // Text leaves it there.
    const text = (try grid.renderCodepoint(alloc, 'A', .regular, .text, opts)).?;
    try testing.expectEqual(Presentation.text, text.presentation);
    try testing.expectEqual(atlas_color_initial_size, grid.atlas_color.size);

    if (!has_emoji) return;

    // A color glyph has the room it always had, and is in it.
    const resized = grid.atlas_color.resized.load(.monotonic);
    const emoji = (try grid.renderCodepoint(alloc, 0x1F600, .regular, .emoji, opts)).?;
    try testing.expectEqual(Presentation.emoji, emoji.presentation);
    try testing.expectEqual(atlas_size, grid.atlas_color.size);
    try testing.expectEqual(resized + 1, grid.atlas_color.resized.load(.monotonic));
    try testing.expect(emoji.glyph.width > 0 and emoji.glyph.height > 0);
    try testing.expect(emoji.glyph.atlas_x + emoji.glyph.width < atlas_size);
    try testing.expect(emoji.glyph.atlas_y + emoji.glyph.height < atlas_size);

    // The next one does not grow it again.
    _ = (try grid.renderCodepoint(alloc, 0x1F601, .regular, .emoji, opts)).?;
    try testing.expectEqual(atlas_size, grid.atlas_color.size);
    try testing.expectEqual(resized + 1, grid.atlas_color.resized.load(.monotonic));
}

test "init error" {
    // Test every failure point in `init` and ensure that we don't
    // leak memory (testing.allocator verifies) since we're exiting early.
    //
    // BUG: Currently this test will fail because init() is missing errdefer
    // cleanup for codepoints and glyphs when late operations fail
    // (ensureTotalCapacity, reloadMetrics).
    const testing = std.testing;
    const alloc = testing.allocator;

    for (std.meta.tags(init_tw.FailPoint)) |tag| {
        const tw = init_tw;
        defer tw.end(.reset) catch unreachable;
        tw.errorAlways(tag, error.OutOfMemory);

        // Create a resolver for testing - we need to set up a minimal one.
        // The caller is responsible for cleaning up the resolver if init fails.
        var lib = try Library.init(alloc);
        defer lib.deinit();

        var c = Collection.init();
        c.load_options = .{ .library = lib };
        _ = try c.add(alloc, try .init(
            lib,
            font.embedded.regular,
            .{ .size = .{ .points = 12, .xdpi = 96, .ydpi = 96 } },
        ), .{
            .style = .regular,
            .fallback = false,
            .size_adjustment = .none,
        });

        var resolver: CodepointResolver = .{ .collection = c };
        defer resolver.deinit(alloc); // Caller cleans up on init failure

        try testing.expectError(
            error.OutOfMemory,
            init(alloc, resolver),
        );
    }
}
