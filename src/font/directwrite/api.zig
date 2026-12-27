//! DirectWrite declarations for the DirectWrite font backends.
//!
//! The COM interfaces are vtable structs in the order of the mingw headers
//! Zig ships (lib/libc/include/any-windows-any: dwrite.h, dwrite_1.h,
//! dwrite_2.h, dwrite_3.h, dcommon.h, windef.h, winerror.h), the same
//! headers the C compiler would read. Only the methods the backend calls
//! are typed; every other slot is an untyped pointer, so a vtable keeps its
//! size and each typed slot keeps its index. A derived interface embeds its
//! parent's vtable as its first field, which is how COM lays them out.
//! Interfaces the backend implements itself (the text analysis source, the
//! font file stream) have every slot typed.
//!
//! The interfaces the backend calls have a Zig method for each call, so
//! that no HRESULT or BOOL leaves this file: a failed HRESULT becomes
//! Error with the call and the HRESULT in the log, an out pointer becomes
//! the result, and a BOOL becomes a bool.
//!
//! The tests here pin slot counts, the typed slots' indices and struct
//! sizes on any host, which catches a dropped slot but not two swapped.
//! A MinGW Windows test build also compares every vtable and struct with
//! translate-c's reading of the headers, slot by slot and field by field
//! (the last test here, and src/os/com_abi.zig), so a shuffled slot or a
//! wrong signature fails to compile instead of calling the wrong function
//! in a Windows run. No extern function lives here so that the host tests link
//! everywhere; directwrite/main.zig declares DWriteCreateFactory.
//!
//! This mirrors src/renderer/d3d11/api.zig. Both take HRESULT, IUnknown
//! and the release and queryInterface helpers from src/os/com.zig, so the
//! font package does not depend on the renderer.
//!
//! The last section is the Windows app's: the text of its window controls.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const windows = std.os.windows;
const com = @import("../../os/com.zig");

/// The calling convention of every COM method (`com.cc`).
pub const cc = com.cc;

pub const UINT = u32;
pub const INT = i32;
/// 32 bits on every Windows target, so not c_long; see `com.HRESULT`.
pub const LONG = i32;
pub const ULONG = com.ULONG;
pub const UINT8 = u8;
pub const UINT16 = u16;
pub const INT16 = i16;
pub const INT32 = i32;
pub const UINT32 = u32;
pub const UINT64 = u64;
pub const SIZE_T = usize;
pub const FLOAT = f32;
/// WINBOOL in the headers: a C int.
pub const BOOL = i32;
pub const WCHAR = u16;
pub const GUID = windows.GUID;
pub const REFIID = *const GUID;

pub const HRESULT = com.HRESULT;

pub const succeeded = com.succeeded;
pub const failed = com.failed;

pub const S_OK = com.S_OK;
pub const S_FALSE = com.S_FALSE;
pub const E_FAIL = com.E_FAIL;
pub const E_INVALIDARG = com.E_INVALIDARG;
pub const E_NOTIMPL = com.E_NOTIMPL;

const log = std.log.scoped(.directwrite);

pub const Error = error{
    /// DirectWrite could not be initialized, or a call on it failed. The
    /// HRESULT is in the log.
    DirectWriteFailed,
};

/// The one place a failed HRESULT becomes an error: the call and its
/// HRESULT are logged, which the error cannot carry.
///
/// This logs at warn, not err: most callers recover, skipping a font that
/// will not open during discovery or giving up on a fallback, and an err
/// for each of those would bury the real ones. A caller that cannot
/// recover returns the error to whoever reports it.
fn check(comptime call: []const u8, hr: HRESULT) Error!void {
    if (succeeded(hr)) return;
    log.warn(call ++ " failed hr=0x{x}", .{@as(u32, @bitCast(hr))});
    return error.DirectWriteFailed;
}

// IUnknown's IID is the one GUID every COM header agrees on; the rest come
// from the DEFINE_GUID lines of the headers named above.
pub const IID_IUnknown = com.IID_IUnknown;

// ---------------------------------------------------------------------------
// COM helpers

// Shared with the other COM bindings in the tree (src/os/com.zig).
pub const unknown = com.unknown;
pub const release = com.release;
pub const addRef = com.addRef;
pub const QueryInterfaceError = com.QueryInterfaceError;
pub const queryInterface = com.queryInterface;
pub const Slot = com.Slot;

pub const IUnknown = com.IUnknown;

// ---------------------------------------------------------------------------
// Interfaces
//
// Parameter names follow the headers. Interfaces that the backend only ever
// receives as opaque pointers are declared opaque.

// ---------------------------------------------------------------------------
// Factories: IDWriteFactory (dwrite.h), IDWriteFactory1 (dwrite_1.h) and
// IDWriteFactory2 (dwrite_2.h), with the enums their typed methods take.

pub const IID_IDWriteFactory: GUID = GUID.parse("{b859ee5a-d838-4b5b-a2e8-1adc7d93db48}");
pub const IID_IDWriteFactory1: GUID = GUID.parse("{30572f99-dac6-41db-a16e-0486307e606a}");
pub const IID_IDWriteFactory2: GUID = GUID.parse("{0439fc60-ca44-4994-8dee-3a9af7b732ec}");

pub const DWRITE_FACTORY_TYPE = enum(c_int) {
    SHARED = 0,
    ISOLATED = 1,
    _,
};

pub const DWRITE_FONT_FILE_TYPE = enum(c_int) {
    UNKNOWN = 0,
    CFF = 1,
    TRUETYPE = 2,
    OPENTYPE_COLLECTION = 3,
    TYPE1_PFM = 4,
    TYPE1_PFB = 5,
    VECTOR = 6,
    BITMAP = 7,
    _,

    /// The header's second name for OPENTYPE_COLLECTION. A Zig enum cannot
    /// hold two tags with one value, so the alias is a declaration.
    pub const TRUETYPE_COLLECTION: DWRITE_FONT_FILE_TYPE = .OPENTYPE_COLLECTION;
};

pub const DWRITE_FONT_FACE_TYPE = enum(c_int) {
    CFF = 0,
    TRUETYPE = 1,
    OPENTYPE_COLLECTION = 2,
    TYPE1 = 3,
    VECTOR = 4,
    BITMAP = 5,
    UNKNOWN = 6,
    RAW_CFF = 7,
    _,

    /// The header's second name for OPENTYPE_COLLECTION; see
    /// DWRITE_FONT_FILE_TYPE.TRUETYPE_COLLECTION.
    pub const TRUETYPE_COLLECTION: DWRITE_FONT_FACE_TYPE = .OPENTYPE_COLLECTION;
};

// DWRITE_FONT_SIMULATIONS is an enum in the header with
// DEFINE_ENUM_FLAG_OPERATORS, that is a flag set passed as a C int; UINT has
// the same size and the same argument passing.
pub const DWRITE_FONT_SIMULATIONS_NONE: UINT = 0;
pub const DWRITE_FONT_SIMULATIONS_BOLD: UINT = 1;
pub const DWRITE_FONT_SIMULATIONS_OBLIQUE: UINT = 2;

pub const IDWriteFactory = extern struct {
    vtable: *const VTable,

    pub const IID = IID_IDWriteFactory;

    pub const VTable = extern struct {
        base: IUnknown.VTable,
        GetSystemFontCollection: *const fn (*IDWriteFactory, *?*IDWriteFontCollection, BOOL) callconv(cc) HRESULT,
        CreateCustomFontCollection: Slot,
        RegisterFontCollectionLoader: Slot,
        UnregisterFontCollectionLoader: Slot,
        CreateFontFileReference: Slot,
        /// The key is an opaque blob that the loader knows how to read.
        CreateCustomFontFileReference: *const fn (
            *IDWriteFactory,
            *const anyopaque,
            UINT,
            *IDWriteFontFileLoader,
            *?*IDWriteFontFile,
        ) callconv(cc) HRESULT,
        /// The UINT after the files is the face's index in them, the one
        /// after that a set of DWRITE_FONT_SIMULATIONS_* flags.
        CreateFontFace: *const fn (
            *IDWriteFactory,
            DWRITE_FONT_FACE_TYPE,
            UINT,
            [*]const *IDWriteFontFile,
            UINT,
            UINT,
            *?*IDWriteFontFace,
        ) callconv(cc) HRESULT,
        CreateRenderingParams: Slot,
        CreateMonitorRenderingParams: Slot,
        CreateCustomRenderingParams: Slot,
        RegisterFontFileLoader: *const fn (*IDWriteFactory, *IDWriteFontFileLoader) callconv(cc) HRESULT,
        UnregisterFontFileLoader: *const fn (*IDWriteFactory, *IDWriteFontFileLoader) callconv(cc) HRESULT,
        /// The family's name, in the collection (null: the system's), and
        /// after the size the locale's, both null-terminated.
        CreateTextFormat: *const fn (
            *IDWriteFactory,
            [*:0]const WCHAR,
            ?*IDWriteFontCollection,
            DWRITE_FONT_WEIGHT,
            DWRITE_FONT_STYLE,
            DWRITE_FONT_STRETCH,
            FLOAT,
            [*:0]const WCHAR,
            *?*IDWriteTextFormat,
        ) callconv(cc) HRESULT,
        CreateTypography: Slot,
        GetGdiInterop: *const fn (*IDWriteFactory, *?*IDWriteGdiInterop) callconv(cc) HRESULT,
        /// The text, its length, and the box's width and height.
        CreateTextLayout: *const fn (
            *IDWriteFactory,
            [*]const WCHAR,
            UINT,
            *IDWriteTextFormat,
            FLOAT,
            FLOAT,
            *?*IDWriteTextLayout,
        ) callconv(cc) HRESULT,
        CreateGdiCompatibleTextLayout: Slot,
        CreateEllipsisTrimmingSign: *const fn (
            *IDWriteFactory,
            *IDWriteTextFormat,
            *?*IDWriteInlineObject,
        ) callconv(cc) HRESULT,
        CreateTextAnalyzer: Slot,
        CreateNumberSubstitution: Slot,
        CreateGlyphRunAnalysis: Slot,
    };

    /// A reference the caller owns.
    pub fn getSystemFontCollection(
        self: *IDWriteFactory,
        checkForUpdates: bool,
    ) Error!*IDWriteFontCollection {
        var out: ?*IDWriteFontCollection = null;
        try check("IDWriteFactory.GetSystemFontCollection", self.vtable.GetSystemFontCollection(
            self,
            &out,
            @intFromBool(checkForUpdates),
        ));
        return out orelse error.DirectWriteFailed;
    }

    /// A reference the caller owns.
    pub fn createCustomFontFileReference(
        self: *IDWriteFactory,
        key: []const u8,
        loader: *IDWriteFontFileLoader,
    ) Error!*IDWriteFontFile {
        var out: ?*IDWriteFontFile = null;
        try check("IDWriteFactory.CreateCustomFontFileReference", self.vtable.CreateCustomFontFileReference(
            self,
            key.ptr,
            @intCast(key.len),
            loader,
            &out,
        ));
        return out orelse error.DirectWriteFailed;
    }

    /// A reference the caller owns. `simulations` is a set of
    /// DWRITE_FONT_SIMULATIONS_* flags.
    pub fn createFontFace(
        self: *IDWriteFactory,
        face_type: DWRITE_FONT_FACE_TYPE,
        files: []const *IDWriteFontFile,
        index: UINT,
        simulations: UINT,
    ) Error!*IDWriteFontFace {
        var out: ?*IDWriteFontFace = null;
        try check("IDWriteFactory.CreateFontFace", self.vtable.CreateFontFace(
            self,
            face_type,
            @intCast(files.len),
            files.ptr,
            index,
            simulations,
            &out,
        ));
        return out orelse error.DirectWriteFailed;
    }

    /// A font as text is laid out in it, `size` units high, of the
    /// system's collection. A reference the caller owns.
    pub fn createTextFormat(
        self: *IDWriteFactory,
        family: [:0]const WCHAR,
        weight: DWRITE_FONT_WEIGHT,
        style: DWRITE_FONT_STYLE,
        stretch: DWRITE_FONT_STRETCH,
        size: FLOAT,
        locale: [:0]const WCHAR,
    ) Error!*IDWriteTextFormat {
        var out: ?*IDWriteTextFormat = null;
        try check("IDWriteFactory.CreateTextFormat", self.vtable.CreateTextFormat(
            self,
            family.ptr,
            null,
            weight,
            style,
            stretch,
            size,
            locale.ptr,
            &out,
        ));
        return out orelse error.DirectWriteFailed;
    }

    /// A reference the caller owns.
    pub fn getGdiInterop(self: *IDWriteFactory) Error!*IDWriteGdiInterop {
        var out: ?*IDWriteGdiInterop = null;
        try check("IDWriteFactory.GetGdiInterop", self.vtable.GetGdiInterop(self, &out));
        return out orelse error.DirectWriteFailed;
    }

    /// The three dots that stand for text cut off, in `format`'s font. A
    /// reference the caller owns.
    /// `text` in `format`, laid out in a box from which it is cut off. A
    /// reference the caller owns.
    pub fn createTextLayout(
        self: *IDWriteFactory,
        text: []const WCHAR,
        format: *IDWriteTextFormat,
        width: FLOAT,
        height: FLOAT,
    ) Error!*IDWriteTextLayout {
        var out: ?*IDWriteTextLayout = null;
        try check("IDWriteFactory.CreateTextLayout", self.vtable.CreateTextLayout(
            self,
            text.ptr,
            @intCast(text.len),
            format,
            width,
            height,
            &out,
        ));
        return out orelse error.DirectWriteFailed;
    }

    pub fn createEllipsisTrimmingSign(
        self: *IDWriteFactory,
        format: *IDWriteTextFormat,
    ) Error!*IDWriteInlineObject {
        var out: ?*IDWriteInlineObject = null;
        try check("IDWriteFactory.CreateEllipsisTrimmingSign", self.vtable.CreateEllipsisTrimmingSign(
            self,
            format,
            &out,
        ));
        return out orelse error.DirectWriteFailed;
    }

    pub fn registerFontFileLoader(
        self: *IDWriteFactory,
        loader: *IDWriteFontFileLoader,
    ) Error!void {
        try check(
            "IDWriteFactory.RegisterFontFileLoader",
            self.vtable.RegisterFontFileLoader(self, loader),
        );
    }
};

pub const IDWriteFactory1 = extern struct {
    vtable: *const VTable,

    pub const IID = IID_IDWriteFactory1;

    pub const VTable = extern struct {
        base: IDWriteFactory.VTable,
        GetEudcFontCollection: Slot,
        /// An overload of IDWriteFactory's method of the same name; the
        /// header's C vtable spells it
        /// IDWriteFactory1_CreateCustomRenderingParams.
        CreateCustomRenderingParams: Slot,
    };
};

pub const IDWriteFactory2 = extern struct {
    vtable: *const VTable,

    pub const IID = IID_IDWriteFactory2;

    pub const VTable = extern struct {
        base: IDWriteFactory1.VTable,
        GetSystemFontFallback: *const fn (*IDWriteFactory2, *?*IDWriteFontFallback) callconv(cc) HRESULT,
        CreateFontFallbackBuilder: Slot,
        /// The layers of a color glyph run, each a run of one color, to
        /// draw in order. DWRITE_E_NOCOLOR when no glyph of the run has
        /// any. The two FLOATs are the origin of the run's baseline; the
        /// description may be null.
        TranslateColorGlyphRun: *const fn (
            *IDWriteFactory2,
            FLOAT,
            FLOAT,
            *const DWRITE_GLYPH_RUN,
            ?*const anyopaque,
            DWRITE_MEASURING_MODE,
            ?*const DWRITE_MATRIX,
            UINT32,
            *?*IDWriteColorGlyphRunEnumerator,
        ) callconv(cc) HRESULT,
        /// Overloads; the header's C vtable spells these two
        /// IDWriteFactory2_CreateCustomRenderingParams and
        /// IDWriteFactory2_CreateGlyphRunAnalysis.
        CreateCustomRenderingParams: Slot,
        /// The two FLOATs are the origin of the run's baseline, in the
        /// space the transform maps from. Unlike IDWriteFactory's method
        /// this one takes no pixels per DIP: the scale is the transform's.
        CreateGlyphRunAnalysis: *const fn (
            *IDWriteFactory2,
            *const DWRITE_GLYPH_RUN,
            ?*const DWRITE_MATRIX,
            DWRITE_RENDERING_MODE,
            DWRITE_MEASURING_MODE,
            DWRITE_GRID_FIT_MODE,
            DWRITE_TEXT_ANTIALIAS_MODE,
            FLOAT,
            FLOAT,
            *?*IDWriteGlyphRunAnalysis,
        ) callconv(cc) HRESULT,
    };

    /// The factory viewed as the IDWriteFactory it derives from.
    pub inline fn factory(self: *IDWriteFactory2) *IDWriteFactory {
        return @ptrCast(self);
    }

    /// A reference the caller owns.
    pub fn getSystemFontFallback(self: *IDWriteFactory2) Error!*IDWriteFontFallback {
        var out: ?*IDWriteFontFallback = null;
        try check(
            "IDWriteFactory2.GetSystemFontFallback",
            self.vtable.GetSystemFontFallback(self, &out),
        );
        return out orelse error.DirectWriteFailed;
    }

    /// The layers of a color glyph run, a reference the caller owns, or
    /// null when no glyph of the run has any (DWRITE_E_NOCOLOR), which is
    /// not a failure.
    pub fn translateColorGlyphRun(
        self: *IDWriteFactory2,
        baselineOriginX: FLOAT,
        baselineOriginY: FLOAT,
        run: *const DWRITE_GLYPH_RUN,
        runDescription: ?*const anyopaque,
        measuringMode: DWRITE_MEASURING_MODE,
        worldToDeviceTransform: ?*const DWRITE_MATRIX,
        colorPaletteIndex: UINT32,
    ) Error!?*IDWriteColorGlyphRunEnumerator {
        var out: ?*IDWriteColorGlyphRunEnumerator = null;
        const hr = self.vtable.TranslateColorGlyphRun(
            self,
            baselineOriginX,
            baselineOriginY,
            run,
            runDescription,
            measuringMode,
            worldToDeviceTransform,
            colorPaletteIndex,
            &out,
        );
        if (hr == DWRITE_E_NOCOLOR) {
            if (out) |e| release(e);
            return null;
        }
        try check("IDWriteFactory2.TranslateColorGlyphRun", hr);
        return out orelse error.DirectWriteFailed;
    }

    /// A reference the caller owns.
    pub fn createGlyphRunAnalysis(
        self: *IDWriteFactory2,
        run: *const DWRITE_GLYPH_RUN,
        transform: ?*const DWRITE_MATRIX,
        renderingMode: DWRITE_RENDERING_MODE,
        measuringMode: DWRITE_MEASURING_MODE,
        gridFitMode: DWRITE_GRID_FIT_MODE,
        antialiasMode: DWRITE_TEXT_ANTIALIAS_MODE,
        originX: FLOAT,
        originY: FLOAT,
    ) Error!*IDWriteGlyphRunAnalysis {
        var out: ?*IDWriteGlyphRunAnalysis = null;
        try check("IDWriteFactory2.CreateGlyphRunAnalysis", self.vtable.CreateGlyphRunAnalysis(
            self,
            run,
            transform,
            renderingMode,
            measuringMode,
            gridFitMode,
            antialiasMode,
            originX,
            originY,
            &out,
        ));
        return out orelse error.DirectWriteFailed;
    }
};

test "directwrite api: factory vtable slot counts" {
    const testing = std.testing;
    const p = @sizeOf(usize);
    try testing.expectEqual(24 * p, @sizeOf(IDWriteFactory.VTable));
    try testing.expectEqual(26 * p, @sizeOf(IDWriteFactory1.VTable));
    try testing.expectEqual(31 * p, @sizeOf(IDWriteFactory2.VTable));
}

test "directwrite api: factory typed slot indices" {
    const testing = std.testing;
    const p = @sizeOf(usize);
    try testing.expectEqual(3 * p, @offsetOf(IDWriteFactory.VTable, "GetSystemFontCollection"));
    try testing.expectEqual(8 * p, @offsetOf(IDWriteFactory.VTable, "CreateCustomFontFileReference"));
    try testing.expectEqual(9 * p, @offsetOf(IDWriteFactory.VTable, "CreateFontFace"));
    try testing.expectEqual(13 * p, @offsetOf(IDWriteFactory.VTable, "RegisterFontFileLoader"));
    try testing.expectEqual(14 * p, @offsetOf(IDWriteFactory.VTable, "UnregisterFontFileLoader"));
    try testing.expectEqual(15 * p, @offsetOf(IDWriteFactory.VTable, "CreateTextFormat"));
    try testing.expectEqual(17 * p, @offsetOf(IDWriteFactory.VTable, "GetGdiInterop"));
    try testing.expectEqual(18 * p, @offsetOf(IDWriteFactory.VTable, "CreateTextLayout"));
    try testing.expectEqual(20 * p, @offsetOf(IDWriteFactory.VTable, "CreateEllipsisTrimmingSign"));
    try testing.expectEqual(24 * p, @offsetOf(IDWriteFactory1.VTable, "GetEudcFontCollection"));
    try testing.expectEqual(23 * p, @offsetOf(IDWriteFactory.VTable, "CreateGlyphRunAnalysis"));
    try testing.expectEqual(26 * p, @offsetOf(IDWriteFactory2.VTable, "GetSystemFontFallback"));
    try testing.expectEqual(30 * p, @offsetOf(IDWriteFactory2.VTable, "CreateGlyphRunAnalysis"));
}

test "directwrite api: factory enums" {
    const testing = std.testing;
    try testing.expectEqual(@sizeOf(c_int), @sizeOf(DWRITE_FACTORY_TYPE));
    try testing.expectEqual(@sizeOf(c_int), @sizeOf(DWRITE_FONT_FACE_TYPE));
    try testing.expectEqual(2, @backingInt(DWRITE_FONT_FACE_TYPE.TRUETYPE_COLLECTION));
    try testing.expectEqual(3, @backingInt(DWRITE_FONT_FILE_TYPE.TRUETYPE_COLLECTION));
    // The simulations are a C enum in the header, passed as the UINT here.
    try testing.expectEqual(@sizeOf(c_int), @sizeOf(@TypeOf(DWRITE_FONT_SIMULATIONS_NONE)));
    try testing.expectEqual(0, DWRITE_FONT_SIMULATIONS_NONE);
    try testing.expectEqual(1, DWRITE_FONT_SIMULATIONS_BOLD);
    try testing.expectEqual(2, DWRITE_FONT_SIMULATIONS_OBLIQUE);
}

test "directwrite api: factory iids" {
    const testing = std.testing;
    try testing.expectEqual(0xb859ee5a, IID_IDWriteFactory.Data1);
    try testing.expectEqual(0xd838, IID_IDWriteFactory.Data2);
    try testing.expectEqual(0x48, IID_IDWriteFactory.Data4[7]);
    try testing.expectEqual(0x30572f99, IID_IDWriteFactory1.Data1);
    try testing.expectEqual(0xdac6, IID_IDWriteFactory1.Data2);
    try testing.expectEqual(0x6a, IID_IDWriteFactory1.Data4[7]);
    try testing.expectEqual(0x0439fc60, IID_IDWriteFactory2.Data1);
    try testing.expectEqual(0xca44, IID_IDWriteFactory2.Data2);
    try testing.expectEqual(0xec, IID_IDWriteFactory2.Data4[7]);
}

// ---------------------------------------------------------------------------
// Fonts: collections, families, fonts and their localized strings, from
// dwrite.h, dwrite_1.h (IDWriteFont1) and dwrite_2.h (IDWriteFont2).

// IID_IDWriteFont1 is IID_IDWriteFont with the last byte one higher; that is
// what the headers say, not a typo. IID_IDWriteFont2 is unrelated to both.
pub const IID_IDWriteFontCollection: GUID = GUID.parse("{a84cee02-3eea-4eee-a827-87c1a02a0fcc}");
pub const IID_IDWriteFontList: GUID = GUID.parse("{1a0d8438-1d97-4ec1-aef9-a2fb86ed6acb}");
pub const IID_IDWriteFontFamily: GUID = GUID.parse("{da20d8ef-812a-4c43-9802-62ec4abd7add}");
pub const IID_IDWriteFont: GUID = GUID.parse("{acd16696-8c14-4f5d-877e-fe3fc1d32737}");
pub const IID_IDWriteFont1: GUID = GUID.parse("{acd16696-8c14-4f5d-877e-fe3fc1d32738}");
pub const IID_IDWriteFont2: GUID = GUID.parse("{29748ed6-8c9c-4a6a-be0b-d912e8538944}");
pub const IID_IDWriteLocalizedStrings: GUID = GUID.parse("{08256209-099a-4b34-b86d-c22b110e7771}");

/// Non-exhaustive: a font can report any weight from 1 to 999, not only the
/// named ones. The header's synonyms share a value, which a Zig enum cannot
/// have twice, so they are declarations that alias the first name.
pub const DWRITE_FONT_WEIGHT = enum(c_int) {
    THIN = 100,
    EXTRA_LIGHT = 200,
    LIGHT = 300,
    SEMI_LIGHT = 350,
    NORMAL = 400,
    MEDIUM = 500,
    DEMI_BOLD = 600,
    BOLD = 700,
    EXTRA_BOLD = 800,
    BLACK = 900,
    EXTRA_BLACK = 950,
    _,

    pub const ULTRA_LIGHT: DWRITE_FONT_WEIGHT = .EXTRA_LIGHT;
    pub const REGULAR: DWRITE_FONT_WEIGHT = .NORMAL;
    pub const SEMI_BOLD: DWRITE_FONT_WEIGHT = .DEMI_BOLD;
    pub const ULTRA_BOLD: DWRITE_FONT_WEIGHT = .EXTRA_BOLD;
    pub const HEAVY: DWRITE_FONT_WEIGHT = .BLACK;
    pub const ULTRA_BLACK: DWRITE_FONT_WEIGHT = .EXTRA_BLACK;
};

pub const DWRITE_FONT_STRETCH = enum(c_int) {
    UNDEFINED = 0,
    ULTRA_CONDENSED = 1,
    EXTRA_CONDENSED = 2,
    CONDENSED = 3,
    SEMI_CONDENSED = 4,
    NORMAL = 5,
    SEMI_EXPANDED = 6,
    EXPANDED = 7,
    EXTRA_EXPANDED = 8,
    ULTRA_EXPANDED = 9,
    _,

    pub const MEDIUM: DWRITE_FONT_STRETCH = .NORMAL;
};

pub const DWRITE_FONT_STYLE = enum(c_int) {
    NORMAL = 0,
    OBLIQUE = 1,
    ITALIC = 2,
    _,
};

/// The header's members are DWRITE_INFORMATIONAL_STRING_<name>, without the
/// _ID of the type name.
pub const DWRITE_INFORMATIONAL_STRING_ID = enum(c_int) {
    NONE = 0,
    COPYRIGHT_NOTICE = 1,
    VERSION_STRINGS = 2,
    TRADEMARK = 3,
    MANUFACTURER = 4,
    DESIGNER = 5,
    DESIGNER_URL = 6,
    DESCRIPTION = 7,
    FONT_VENDOR_URL = 8,
    LICENSE_DESCRIPTION = 9,
    LICENSE_INFO_URL = 10,
    WIN32_FAMILY_NAMES = 11,
    WIN32_SUBFAMILY_NAMES = 12,
    TYPOGRAPHIC_FAMILY_NAMES = 13,
    TYPOGRAPHIC_SUBFAMILY_NAMES = 14,
    SAMPLE_TEXT = 15,
    FULL_NAME = 16,
    POSTSCRIPT_NAME = 17,
    POSTSCRIPT_CID_NAME = 18,
    WEIGHT_STRETCH_STYLE_FAMILY_NAME = 19,
    DESIGN_SCRIPT_LANGUAGE_TAG = 20,
    SUPPORTED_SCRIPT_LANGUAGE_TAG = 21,
    _,

    pub const PREFERRED_FAMILY_NAMES: DWRITE_INFORMATIONAL_STRING_ID = .TYPOGRAPHIC_FAMILY_NAMES;
    pub const PREFERRED_SUBFAMILY_NAMES: DWRITE_INFORMATIONAL_STRING_ID = .TYPOGRAPHIC_SUBFAMILY_NAMES;
    pub const WWS_FAMILY_NAME: DWRITE_INFORMATIONAL_STRING_ID = .WEIGHT_STRETCH_STYLE_FAMILY_NAME;
};

/// Everything is in font design units. The INT16 fields are signed in the
/// header: lineGap, underlinePosition and strikethroughPosition.
pub const DWRITE_FONT_METRICS = extern struct {
    designUnitsPerEm: UINT16,
    ascent: UINT16,
    descent: UINT16,
    lineGap: INT16,
    capHeight: UINT16,
    xHeight: UINT16,
    underlinePosition: INT16,
    underlineThickness: UINT16,
    strikethroughPosition: INT16,
    strikethroughThickness: UINT16,
};

pub const IDWriteFontCollection = extern struct {
    vtable: *const VTable,

    pub const IID = IID_IDWriteFontCollection;

    pub const VTable = extern struct {
        base: IUnknown.VTable,
        GetFontFamilyCount: *const fn (*IDWriteFontCollection) callconv(cc) UINT,
        GetFontFamily: *const fn (*IDWriteFontCollection, UINT, *?*IDWriteFontFamily) callconv(cc) HRESULT,
        FindFamilyName: *const fn (*IDWriteFontCollection, [*:0]const WCHAR, *UINT, *BOOL) callconv(cc) HRESULT,
        GetFontFromFontFace: Slot,
    };

    pub fn getFontFamilyCount(self: *IDWriteFontCollection) UINT {
        return self.vtable.GetFontFamilyCount(self);
    }

    /// A reference the caller owns.
    pub fn getFontFamily(self: *IDWriteFontCollection, index: UINT) Error!*IDWriteFontFamily {
        var out: ?*IDWriteFontFamily = null;
        try check(
            "IDWriteFontCollection.GetFontFamily",
            self.vtable.GetFontFamily(self, index, &out),
        );
        return out orelse error.DirectWriteFailed;
    }

    /// The index of the family with this name in any language, or null
    /// when the collection has no such family.
    pub fn findFamilyName(self: *IDWriteFontCollection, name: [:0]const WCHAR) Error!?UINT {
        var index: UINT = 0;
        var exists: BOOL = 0;
        try check(
            "IDWriteFontCollection.FindFamilyName",
            self.vtable.FindFamilyName(self, name.ptr, &index, &exists),
        );
        return if (exists != 0) index else null;
    }
};

pub const IDWriteFontList = extern struct {
    vtable: *const VTable,

    pub const IID = IID_IDWriteFontList;

    pub const VTable = extern struct {
        base: IUnknown.VTable,
        GetFontCollection: Slot,
        GetFontCount: *const fn (*IDWriteFontList) callconv(cc) UINT,
        GetFont: *const fn (*IDWriteFontList, UINT, *?*IDWriteFont) callconv(cc) HRESULT,
    };

    pub fn getFontCount(self: *IDWriteFontList) UINT {
        return self.vtable.GetFontCount(self);
    }

    /// A reference the caller owns.
    pub fn getFont(self: *IDWriteFontList, index: UINT) Error!*IDWriteFont {
        var out: ?*IDWriteFont = null;
        try check("IDWriteFontList.GetFont", self.vtable.GetFont(self, index, &out));
        return out orelse error.DirectWriteFailed;
    }
};

pub const IDWriteFontFamily = extern struct {
    vtable: *const VTable,

    pub const IID = IID_IDWriteFontFamily;

    pub const VTable = extern struct {
        base: IDWriteFontList.VTable,
        GetFamilyNames: *const fn (*IDWriteFontFamily, *?*IDWriteLocalizedStrings) callconv(cc) HRESULT,
        GetFirstMatchingFont: Slot,
        GetMatchingFonts: *const fn (
            *IDWriteFontFamily,
            DWRITE_FONT_WEIGHT,
            DWRITE_FONT_STRETCH,
            DWRITE_FONT_STYLE,
            *?*IDWriteFontList,
        ) callconv(cc) HRESULT,
    };

    /// The family viewed as the list of its fonts, which it derives from.
    pub inline fn fontList(self: *IDWriteFontFamily) *IDWriteFontList {
        return @ptrCast(self);
    }

    /// A reference the caller owns.
    pub fn getFamilyNames(self: *IDWriteFontFamily) Error!*IDWriteLocalizedStrings {
        var out: ?*IDWriteLocalizedStrings = null;
        try check("IDWriteFontFamily.GetFamilyNames", self.vtable.GetFamilyNames(self, &out));
        return out orelse error.DirectWriteFailed;
    }
};

pub const IDWriteFont = extern struct {
    vtable: *const VTable,

    pub const IID = IID_IDWriteFont;

    pub const VTable = extern struct {
        base: IUnknown.VTable,
        GetFontFamily: *const fn (*IDWriteFont, *?*IDWriteFontFamily) callconv(cc) HRESULT,
        GetWeight: *const fn (*IDWriteFont) callconv(cc) DWRITE_FONT_WEIGHT,
        GetStretch: *const fn (*IDWriteFont) callconv(cc) DWRITE_FONT_STRETCH,
        GetStyle: *const fn (*IDWriteFont) callconv(cc) DWRITE_FONT_STYLE,
        IsSymbolFont: Slot,
        GetFaceNames: *const fn (*IDWriteFont, *?*IDWriteLocalizedStrings) callconv(cc) HRESULT,
        GetInformationalStrings: *const fn (
            *IDWriteFont,
            DWRITE_INFORMATIONAL_STRING_ID,
            *?*IDWriteLocalizedStrings,
            *BOOL,
        ) callconv(cc) HRESULT,
        /// A set of DWRITE_FONT_SIMULATIONS_* flags.
        GetSimulations: *const fn (*IDWriteFont) callconv(cc) UINT,
        GetMetrics: Slot,
        HasCharacter: *const fn (*IDWriteFont, UINT, *BOOL) callconv(cc) HRESULT,
        CreateFontFace: *const fn (*IDWriteFont, *?*IDWriteFontFace) callconv(cc) HRESULT,
    };

    /// A reference the caller owns.
    pub fn getFontFamily(self: *IDWriteFont) Error!*IDWriteFontFamily {
        var out: ?*IDWriteFontFamily = null;
        try check("IDWriteFont.GetFontFamily", self.vtable.GetFontFamily(self, &out));
        return out orelse error.DirectWriteFailed;
    }

    pub fn getWeight(self: *IDWriteFont) DWRITE_FONT_WEIGHT {
        return self.vtable.GetWeight(self);
    }

    pub fn getStretch(self: *IDWriteFont) DWRITE_FONT_STRETCH {
        return self.vtable.GetStretch(self);
    }

    pub fn getStyle(self: *IDWriteFont) DWRITE_FONT_STYLE {
        return self.vtable.GetStyle(self);
    }

    /// A reference the caller owns.
    pub fn getFaceNames(self: *IDWriteFont) Error!*IDWriteLocalizedStrings {
        var out: ?*IDWriteLocalizedStrings = null;
        try check("IDWriteFont.GetFaceNames", self.vtable.GetFaceNames(self, &out));
        return out orelse error.DirectWriteFailed;
    }

    /// A reference the caller owns, or null when the font has no such
    /// strings.
    pub fn getInformationalStrings(
        self: *IDWriteFont,
        id: DWRITE_INFORMATIONAL_STRING_ID,
    ) Error!?*IDWriteLocalizedStrings {
        var out: ?*IDWriteLocalizedStrings = null;
        var exists: BOOL = 0;
        try check(
            "IDWriteFont.GetInformationalStrings",
            self.vtable.GetInformationalStrings(self, id, &out, &exists),
        );
        const strings = out orelse return null;
        if (exists == 0) {
            release(strings);
            return null;
        }
        return strings;
    }

    /// A set of DWRITE_FONT_SIMULATIONS_* flags.
    pub fn getSimulations(self: *IDWriteFont) UINT {
        return self.vtable.GetSimulations(self);
    }

    /// Whether the font has a glyph for a codepoint; false when that
    /// cannot be asked either.
    pub fn hasCharacter(self: *IDWriteFont, cp: UINT) bool {
        var exists: BOOL = 0;
        if (failed(self.vtable.HasCharacter(self, cp, &exists))) return false;
        return exists != 0;
    }

    /// A reference the caller owns.
    pub fn createFontFace(self: *IDWriteFont) Error!*IDWriteFontFace {
        var out: ?*IDWriteFontFace = null;
        try check("IDWriteFont.CreateFontFace", self.vtable.CreateFontFace(self, &out));
        return out orelse error.DirectWriteFailed;
    }
};

pub const IDWriteFont1 = extern struct {
    vtable: *const VTable,

    pub const IID = IID_IDWriteFont1;

    pub const VTable = extern struct {
        base: IDWriteFont.VTable,
        /// The header's name for this slot: the C vtable is flat, so the
        /// DWRITE_FONT_METRICS1 overload cannot be a second GetMetrics.
        IDWriteFont1_GetMetrics: Slot,
        GetPanose: Slot,
        GetUnicodeRanges: Slot,
        IsMonospacedFont: *const fn (*IDWriteFont1) callconv(cc) BOOL,
    };

    pub inline fn font(self: *IDWriteFont1) *IDWriteFont {
        return @ptrCast(self);
    }

    pub fn isMonospacedFont(self: *IDWriteFont1) bool {
        return self.vtable.IsMonospacedFont(self) != 0;
    }
};

pub const IDWriteFont2 = extern struct {
    vtable: *const VTable,

    pub const IID = IID_IDWriteFont2;

    pub const VTable = extern struct {
        base: IDWriteFont1.VTable,
        IsColorFont: *const fn (*IDWriteFont2) callconv(cc) BOOL,
    };

    pub inline fn font(self: *IDWriteFont2) *IDWriteFont {
        return @ptrCast(self);
    }

    pub fn isColorFont(self: *IDWriteFont2) bool {
        return self.vtable.IsColorFont(self) != 0;
    }
};

pub const IDWriteLocalizedStrings = extern struct {
    vtable: *const VTable,

    pub const IID = IID_IDWriteLocalizedStrings;

    pub const VTable = extern struct {
        base: IUnknown.VTable,
        GetCount: *const fn (*IDWriteLocalizedStrings) callconv(cc) UINT,
        FindLocaleName: *const fn (*IDWriteLocalizedStrings, [*:0]const WCHAR, *UINT, *BOOL) callconv(cc) HRESULT,
        GetLocaleNameLength: Slot,
        GetLocaleName: Slot,
        /// The length excludes the terminating NUL.
        GetStringLength: *const fn (*IDWriteLocalizedStrings, UINT, *UINT) callconv(cc) HRESULT,
        /// The buffer's length is in WCHARs and has to include room for
        /// the terminating NUL, one more than GetStringLength reports.
        GetString: *const fn (*IDWriteLocalizedStrings, UINT, [*]WCHAR, UINT) callconv(cc) HRESULT,
    };

    pub fn getCount(self: *IDWriteLocalizedStrings) UINT {
        return self.vtable.GetCount(self);
    }

    /// The index of the string in this locale, or null when there is
    /// none in it.
    pub fn findLocaleName(self: *IDWriteLocalizedStrings, locale: [:0]const WCHAR) Error!?UINT {
        var index: UINT = 0;
        var exists: BOOL = 0;
        try check(
            "IDWriteLocalizedStrings.FindLocaleName",
            self.vtable.FindLocaleName(self, locale.ptr, &index, &exists),
        );
        return if (exists != 0) index else null;
    }

    /// The length excludes the terminating NUL.
    pub fn getStringLength(self: *IDWriteLocalizedStrings, index: UINT) Error!UINT {
        var len: UINT = 0;
        try check(
            "IDWriteLocalizedStrings.GetStringLength",
            self.vtable.GetStringLength(self, index, &len),
        );
        return len;
    }

    /// `buf` has to have room for the terminating NUL, one more than
    /// getStringLength reports.
    pub fn getString(self: *IDWriteLocalizedStrings, index: UINT, buf: []WCHAR) Error!void {
        try check(
            "IDWriteLocalizedStrings.GetString",
            self.vtable.GetString(self, index, buf.ptr, @intCast(buf.len)),
        );
    }
};

test "directwrite api: fonts vtable slot counts" {
    const testing = std.testing;
    const p = @sizeOf(usize);
    try testing.expectEqual(7 * p, @sizeOf(IDWriteFontCollection.VTable));
    try testing.expectEqual(6 * p, @sizeOf(IDWriteFontList.VTable));
    try testing.expectEqual(9 * p, @sizeOf(IDWriteFontFamily.VTable));
    try testing.expectEqual(14 * p, @sizeOf(IDWriteFont.VTable));
    try testing.expectEqual(18 * p, @sizeOf(IDWriteFont1.VTable));
    try testing.expectEqual(19 * p, @sizeOf(IDWriteFont2.VTable));
    try testing.expectEqual(9 * p, @sizeOf(IDWriteLocalizedStrings.VTable));
}

test "directwrite api: fonts typed slot indices" {
    const testing = std.testing;
    const p = @sizeOf(usize);
    try testing.expectEqual(3 * p, @offsetOf(IDWriteFontCollection.VTable, "GetFontFamilyCount"));
    try testing.expectEqual(4 * p, @offsetOf(IDWriteFontCollection.VTable, "GetFontFamily"));
    try testing.expectEqual(5 * p, @offsetOf(IDWriteFontCollection.VTable, "FindFamilyName"));
    try testing.expectEqual(4 * p, @offsetOf(IDWriteFontList.VTable, "GetFontCount"));
    try testing.expectEqual(5 * p, @offsetOf(IDWriteFontList.VTable, "GetFont"));
    try testing.expectEqual(6 * p, @offsetOf(IDWriteFontFamily.VTable, "GetFamilyNames"));
    try testing.expectEqual(8 * p, @offsetOf(IDWriteFontFamily.VTable, "GetMatchingFonts"));
    try testing.expectEqual(3 * p, @offsetOf(IDWriteFont.VTable, "GetFontFamily"));
    try testing.expectEqual(4 * p, @offsetOf(IDWriteFont.VTable, "GetWeight"));
    try testing.expectEqual(5 * p, @offsetOf(IDWriteFont.VTable, "GetStretch"));
    try testing.expectEqual(6 * p, @offsetOf(IDWriteFont.VTable, "GetStyle"));
    try testing.expectEqual(8 * p, @offsetOf(IDWriteFont.VTable, "GetFaceNames"));
    try testing.expectEqual(9 * p, @offsetOf(IDWriteFont.VTable, "GetInformationalStrings"));
    try testing.expectEqual(10 * p, @offsetOf(IDWriteFont.VTable, "GetSimulations"));
    try testing.expectEqual(12 * p, @offsetOf(IDWriteFont.VTable, "HasCharacter"));
    try testing.expectEqual(13 * p, @offsetOf(IDWriteFont.VTable, "CreateFontFace"));
    try testing.expectEqual(17 * p, @offsetOf(IDWriteFont1.VTable, "IsMonospacedFont"));
    try testing.expectEqual(18 * p, @offsetOf(IDWriteFont2.VTable, "IsColorFont"));
    try testing.expectEqual(3 * p, @offsetOf(IDWriteLocalizedStrings.VTable, "GetCount"));
    try testing.expectEqual(4 * p, @offsetOf(IDWriteLocalizedStrings.VTable, "FindLocaleName"));
    try testing.expectEqual(7 * p, @offsetOf(IDWriteLocalizedStrings.VTable, "GetStringLength"));
    try testing.expectEqual(8 * p, @offsetOf(IDWriteLocalizedStrings.VTable, "GetString"));
}

test "directwrite api: fonts struct layouts" {
    const testing = std.testing;
    try testing.expectEqual(20, @sizeOf(DWRITE_FONT_METRICS));
    try testing.expectEqual(2, @alignOf(DWRITE_FONT_METRICS));
    try testing.expectEqual(0, @offsetOf(DWRITE_FONT_METRICS, "designUnitsPerEm"));
    try testing.expectEqual(6, @offsetOf(DWRITE_FONT_METRICS, "lineGap"));
    try testing.expectEqual(12, @offsetOf(DWRITE_FONT_METRICS, "underlinePosition"));
    try testing.expectEqual(18, @offsetOf(DWRITE_FONT_METRICS, "strikethroughThickness"));
    // The enums cross the ABI by value, so they have to be int-sized.
    try testing.expectEqual(4, @sizeOf(DWRITE_FONT_WEIGHT));
    try testing.expectEqual(4, @sizeOf(DWRITE_FONT_STRETCH));
    try testing.expectEqual(4, @sizeOf(DWRITE_FONT_STYLE));
    try testing.expectEqual(4, @sizeOf(DWRITE_INFORMATIONAL_STRING_ID));
    try testing.expectEqual(DWRITE_FONT_WEIGHT.NORMAL, DWRITE_FONT_WEIGHT.REGULAR);
    try testing.expectEqual(13, @backingInt(DWRITE_INFORMATIONAL_STRING_ID.PREFERRED_FAMILY_NAMES));
}

test "directwrite api: fonts iids" {
    const testing = std.testing;
    try testing.expectEqual(0xa84cee02, IID_IDWriteFontCollection.Data1);
    try testing.expectEqual(0x3eea, IID_IDWriteFontCollection.Data2);
    try testing.expectEqual(0xcc, IID_IDWriteFontCollection.Data4[7]);
    try testing.expectEqual(0xacd16696, IID_IDWriteFont.Data1);
    try testing.expectEqual(0x8c14, IID_IDWriteFont.Data2);
    try testing.expectEqual(0x37, IID_IDWriteFont.Data4[7]);
    try testing.expectEqual(0xacd16696, IID_IDWriteFont1.Data1);
    try testing.expectEqual(0x38, IID_IDWriteFont1.Data4[7]);
    try testing.expectEqual(0x29748ed6, IID_IDWriteFont2.Data1);
    try testing.expectEqual(0x8c9c, IID_IDWriteFont2.Data2);
    try testing.expectEqual(0x44, IID_IDWriteFont2.Data4[7]);
    try testing.expectEqual(0x08256209, IID_IDWriteLocalizedStrings.Data1);
    try testing.expectEqual(0x71, IID_IDWriteLocalizedStrings.Data4[7]);
}

test "directwrite api: font methods turn BOOL out params into Zig values" {
    const testing = std.testing;

    // A font and a set of strings in memory, through the vtables the
    // methods call: the font hands out the strings for FULL_NAME and
    // says it has none for any other id, while still handing them out,
    // and has a glyph for 'A' only. Slots no method here calls stay
    // undefined.
    const Fake = struct {
        font: IDWriteFont,
        strings: IDWriteLocalizedStrings,
        refs: ULONG = 1,

        fn fromStrings(unk: *IUnknown) *@This() {
            const strings: *IDWriteLocalizedStrings = @ptrCast(@alignCast(unk));
            return @fieldParentPtr("strings", strings);
        }

        fn addRef(unk: *IUnknown) callconv(cc) ULONG {
            const self = fromStrings(unk);
            self.refs += 1;
            return self.refs;
        }

        fn release(unk: *IUnknown) callconv(cc) ULONG {
            const self = fromStrings(unk);
            self.refs -= 1;
            return self.refs;
        }

        fn getInformationalStrings(
            font: *IDWriteFont,
            id: DWRITE_INFORMATIONAL_STRING_ID,
            out: *?*IDWriteLocalizedStrings,
            exists: *BOOL,
        ) callconv(cc) HRESULT {
            const self: *@This() = @fieldParentPtr("font", font);
            self.refs += 1;
            out.* = &self.strings;
            exists.* = @intFromBool(id == .FULL_NAME);
            return S_OK;
        }

        fn hasCharacter(_: *IDWriteFont, cp: UINT, exists: *BOOL) callconv(cc) HRESULT {
            if (cp == 0) {
                // A failure that leaves the out param saying yes.
                exists.* = 1;
                return E_FAIL;
            }
            exists.* = @intFromBool(cp == 'A');
            return S_OK;
        }
    };

    var font_vtable: IDWriteFont.VTable = undefined;
    font_vtable.GetInformationalStrings = &Fake.getInformationalStrings;
    font_vtable.HasCharacter = &Fake.hasCharacter;
    var strings_vtable: IDWriteLocalizedStrings.VTable = undefined;
    strings_vtable.base.AddRef = &Fake.addRef;
    strings_vtable.base.Release = &Fake.release;
    var fake: Fake = .{
        .font = .{ .vtable = &font_vtable },
        .strings = .{ .vtable = &strings_vtable },
    };

    // Strings the font says it does not have are not handed on, and the
    // reference that came with them is given back.
    try testing.expectEqual(null, try fake.font.getInformationalStrings(.COPYRIGHT_NOTICE));
    try testing.expectEqual(1, fake.refs);

    // Strings it has are the caller's, with the reference.
    const strings = (try fake.font.getInformationalStrings(.FULL_NAME)).?;
    try testing.expectEqual(&fake.strings, strings);
    try testing.expectEqual(2, fake.refs);
    release(strings);
    try testing.expectEqual(1, fake.refs);

    try testing.expect(fake.font.hasCharacter('A'));
    try testing.expect(!fake.font.hasCharacter('B'));
    try testing.expect(!fake.font.hasCharacter(0));
}

test "directwrite api: a failed call is an error without an error log" {
    const testing = std.testing;

    // Discovery skips a font whose face will not open, so the failure is
    // an error to the caller but no err in the log; the test runner fails
    // a test that logs one.
    const Fake = struct {
        fn createFontFace(
            _: *IDWriteFont,
            out: *?*IDWriteFontFace,
        ) callconv(cc) HRESULT {
            out.* = null;
            return E_FAIL;
        }
    };

    var vtable: IDWriteFont.VTable = undefined;
    vtable.CreateFontFace = &Fake.createFontFace;
    var font: IDWriteFont = .{ .vtable = &vtable };
    try testing.expectError(error.DirectWriteFailed, font.createFontFace());
}

// ---------------------------------------------------------------------------
// Font faces, font files, file loaders and file streams (dwrite.h), with the
// glyph metrics a face reports.

pub const IID_IDWriteFontFileStream: GUID = GUID.parse("{6d4865fe-0ab8-4d91-8f62-5dd6be34a3e0}");
pub const IID_IDWriteFontFileLoader: GUID = GUID.parse("{727cad4e-d6af-4c9e-8a08-d695b11caa49}");
pub const IID_IDWriteLocalFontFileLoader: GUID = GUID.parse("{b2d9f3ec-c9fe-4a11-a2ec-d86208f7c0a2}");
pub const IID_IDWriteFontFile: GUID = GUID.parse("{739d886a-cef5-47dc-8769-1a8b41bebbb0}");
pub const IID_IDWriteFontFace: GUID = GUID.parse("{5f49804d-7024-4d43-bfa9-d25984f53849}");

/// Everything is in font design units. The advances are unsigned and the
/// bearings signed in the header; a bearing is negative where the ink
/// reaches beyond the advance box. verticalOriginY is the distance from the
/// top of the advance box down to the baseline.
pub const DWRITE_GLYPH_METRICS = extern struct {
    leftSideBearing: INT32,
    advanceWidth: UINT32,
    rightSideBearing: INT32,
    topSideBearing: INT32,
    advanceHeight: UINT32,
    bottomSideBearing: INT32,
    verticalOriginY: INT32,
};

pub const IDWriteFontFileStream = extern struct {
    vtable: *const VTable,

    pub const IID = IID_IDWriteFontFileStream;

    pub const VTable = extern struct {
        base: IUnknown.VTable,
        /// The fragment stays valid until ReleaseFileFragment is called
        /// with the context this hands back.
        ReadFileFragment: *const fn (
            *IDWriteFontFileStream,
            *?*const anyopaque,
            UINT64,
            UINT64,
            *?*anyopaque,
        ) callconv(cc) HRESULT,
        ReleaseFileFragment: *const fn (
            *IDWriteFontFileStream,
            ?*anyopaque,
        ) callconv(cc) void,
        GetFileSize: *const fn (
            *IDWriteFontFileStream,
            *UINT64,
        ) callconv(cc) HRESULT,
        GetLastWriteTime: *const fn (
            *IDWriteFontFileStream,
            *UINT64,
        ) callconv(cc) HRESULT,
    };
};

pub const IDWriteFontFileLoader = extern struct {
    vtable: *const VTable,

    pub const IID = IID_IDWriteFontFileLoader;

    pub const VTable = extern struct {
        base: IUnknown.VTable,
        CreateStreamFromKey: *const fn (
            *IDWriteFontFileLoader,
            *const anyopaque,
            UINT,
            *?*IDWriteFontFileStream,
        ) callconv(cc) HRESULT,
    };
};

pub const IDWriteLocalFontFileLoader = extern struct {
    vtable: *const VTable,

    pub const IID = IID_IDWriteLocalFontFileLoader;

    pub const VTable = extern struct {
        base: IDWriteFontFileLoader.VTable,
        /// The length is in WCHARs and leaves out the terminating NUL.
        GetFilePathLengthFromKey: *const fn (
            *IDWriteLocalFontFileLoader,
            *const anyopaque,
            UINT,
            *UINT,
        ) callconv(cc) HRESULT,
        /// The buffer's length is in WCHARs and has to include room for
        /// the terminating NUL, one more than GetFilePathLengthFromKey
        /// reports.
        GetFilePathFromKey: *const fn (
            *IDWriteLocalFontFileLoader,
            *const anyopaque,
            UINT,
            [*]WCHAR,
            UINT,
        ) callconv(cc) HRESULT,
        GetLastWriteTimeFromKey: Slot,
    };

    /// The length is in WCHARs and leaves out the terminating NUL.
    pub fn getFilePathLengthFromKey(self: *IDWriteLocalFontFileLoader, key: []const u8) Error!UINT {
        var len: UINT = 0;
        try check(
            "IDWriteLocalFontFileLoader.GetFilePathLengthFromKey",
            self.vtable.GetFilePathLengthFromKey(self, key.ptr, @intCast(key.len), &len),
        );
        return len;
    }

    /// `buf` has to have room for the terminating NUL, one more than
    /// getFilePathLengthFromKey reports.
    pub fn getFilePathFromKey(
        self: *IDWriteLocalFontFileLoader,
        key: []const u8,
        buf: []WCHAR,
    ) Error!void {
        try check("IDWriteLocalFontFileLoader.GetFilePathFromKey", self.vtable.GetFilePathFromKey(
            self,
            key.ptr,
            @intCast(key.len),
            buf.ptr,
            @intCast(buf.len),
        ));
    }
};

pub const IDWriteFontFile = extern struct {
    vtable: *const VTable,

    pub const IID = IID_IDWriteFontFile;

    pub const VTable = extern struct {
        base: IUnknown.VTable,
        /// The key is owned by the file and valid for as long as the file
        /// is alive.
        GetReferenceKey: *const fn (
            *IDWriteFontFile,
            *?*const anyopaque,
            *UINT,
        ) callconv(cc) HRESULT,
        GetLoader: *const fn (
            *IDWriteFontFile,
            *?*IDWriteFontFileLoader,
        ) callconv(cc) HRESULT,
        Analyze: *const fn (
            *IDWriteFontFile,
            *BOOL,
            *DWRITE_FONT_FILE_TYPE,
            *DWRITE_FONT_FACE_TYPE,
            *UINT,
        ) callconv(cc) HRESULT,
    };

    /// Owned by the file and valid for as long as the file is alive.
    pub fn getReferenceKey(self: *IDWriteFontFile) Error![]const u8 {
        var key: ?*const anyopaque = null;
        var size: UINT = 0;
        try check("IDWriteFontFile.GetReferenceKey", self.vtable.GetReferenceKey(self, &key, &size));
        const ptr: [*]const u8 = @ptrCast(key orelse return error.DirectWriteFailed);
        return ptr[0..size];
    }

    /// A reference the caller owns.
    pub fn getLoader(self: *IDWriteFontFile) Error!*IDWriteFontFileLoader {
        var out: ?*IDWriteFontFileLoader = null;
        try check("IDWriteFontFile.GetLoader", self.vtable.GetLoader(self, &out));
        return out orelse error.DirectWriteFailed;
    }

    /// What Analyze makes of a file.
    pub const Analysis = struct {
        /// Whether DirectWrite reads the file at all.
        supported: bool,
        file_type: DWRITE_FONT_FILE_TYPE,
        face_type: DWRITE_FONT_FACE_TYPE,
        /// The number of faces in the file.
        faces: UINT,
    };

    pub fn analyze(self: *IDWriteFontFile) Error!Analysis {
        var supported: BOOL = 0;
        var result: Analysis = .{
            .supported = false,
            .file_type = .UNKNOWN,
            .face_type = .UNKNOWN,
            .faces = 0,
        };
        try check("IDWriteFontFile.Analyze", self.vtable.Analyze(
            self,
            &supported,
            &result.file_type,
            &result.face_type,
            &result.faces,
        ));
        result.supported = supported != 0;
        return result;
    }
};

pub const IDWriteFontFace = extern struct {
    vtable: *const VTable,

    pub const IID = IID_IDWriteFontFace;

    pub const VTable = extern struct {
        base: IUnknown.VTable,
        GetType: *const fn (*IDWriteFontFace) callconv(cc) DWRITE_FONT_FACE_TYPE,
        /// Two calls: with a null array it stores the number of files, and
        /// with an array of that many entries it fills the array. Each file
        /// it stores is a reference the caller owns.
        GetFiles: *const fn (
            *IDWriteFontFace,
            *UINT,
            ?[*]?*IDWriteFontFile,
        ) callconv(cc) HRESULT,
        GetIndex: *const fn (*IDWriteFontFace) callconv(cc) UINT,
        /// A set of DWRITE_FONT_SIMULATIONS_* flags.
        GetSimulations: *const fn (*IDWriteFontFace) callconv(cc) UINT,
        IsSymbolFont: Slot,
        GetMetrics: *const fn (
            *IDWriteFontFace,
            *DWRITE_FONT_METRICS,
        ) callconv(cc) void,
        GetGlyphCount: *const fn (*IDWriteFontFace) callconv(cc) UINT16,
        /// One DWRITE_GLYPH_METRICS per glyph index, in design units. The
        /// BOOL asks for the metrics of the glyph set sideways.
        GetDesignGlyphMetrics: *const fn (
            *IDWriteFontFace,
            [*]const UINT16,
            UINT,
            [*]DWRITE_GLYPH_METRICS,
            BOOL,
        ) callconv(cc) HRESULT,
        /// One glyph index per codepoint; a codepoint the face has no glyph
        /// for gets index 0.
        GetGlyphIndices: *const fn (
            *IDWriteFontFace,
            [*]const UINT,
            UINT,
            [*]UINT16,
        ) callconv(cc) HRESULT,
        /// The tag is the table's four characters with the first in the low
        /// byte (DWRITE_MAKE_OPENTYPE_TAG). The data stays valid until
        /// ReleaseFontTable is called with the context this hands back.
        TryGetFontTable: *const fn (
            *IDWriteFontFace,
            UINT,
            *?*const anyopaque,
            *UINT,
            *?*anyopaque,
            *BOOL,
        ) callconv(cc) HRESULT,
        ReleaseFontTable: *const fn (
            *IDWriteFontFace,
            ?*anyopaque,
        ) callconv(cc) void,
        GetGlyphRunOutline: Slot,
        GetRecommendedRenderingMode: Slot,
        GetGdiCompatibleMetrics: Slot,
        GetGdiCompatibleGlyphMetrics: Slot,
    };

    pub fn getType(self: *IDWriteFontFace) DWRITE_FONT_FACE_TYPE {
        return self.vtable.GetType(self);
    }

    /// The number of files the face is read from, which is what
    /// getFiles fills.
    pub fn getFileCount(self: *IDWriteFontFace) Error!UINT {
        var count: UINT = 0;
        try check("IDWriteFontFace.GetFiles", self.vtable.GetFiles(self, &count, null));
        return count;
    }

    /// Fills `files`, which has to be as long as getFileCount says, with
    /// references the caller owns.
    pub fn getFiles(self: *IDWriteFontFace, files: []?*IDWriteFontFile) Error!void {
        var count: UINT = @intCast(files.len);
        try check("IDWriteFontFace.GetFiles", self.vtable.GetFiles(self, &count, files.ptr));
    }

    pub fn getIndex(self: *IDWriteFontFace) UINT {
        return self.vtable.GetIndex(self);
    }

    /// A set of DWRITE_FONT_SIMULATIONS_* flags.
    pub fn getSimulations(self: *IDWriteFontFace) UINT {
        return self.vtable.GetSimulations(self);
    }

    pub fn getMetrics(self: *IDWriteFontFace) DWRITE_FONT_METRICS {
        var metrics: DWRITE_FONT_METRICS = undefined;
        self.vtable.GetMetrics(self, &metrics);
        return metrics;
    }

    pub fn getGlyphCount(self: *IDWriteFontFace) UINT16 {
        return self.vtable.GetGlyphCount(self);
    }

    /// The metrics of each glyph, set upright, in design units.
    pub fn getDesignGlyphMetrics(
        self: *IDWriteFontFace,
        glyphs: []const UINT16,
        metrics: []DWRITE_GLYPH_METRICS,
    ) Error!void {
        assert(glyphs.len == metrics.len);
        try check("IDWriteFontFace.GetDesignGlyphMetrics", self.vtable.GetDesignGlyphMetrics(
            self,
            glyphs.ptr,
            @intCast(glyphs.len),
            metrics.ptr,
            0,
        ));
    }

    /// The glyph index of each codepoint, 0 for one the face has no
    /// glyph for.
    pub fn getGlyphIndices(
        self: *IDWriteFontFace,
        codepoints: []const UINT,
        glyphs: []UINT16,
    ) Error!void {
        assert(codepoints.len == glyphs.len);
        try check("IDWriteFontFace.GetGlyphIndices", self.vtable.GetGlyphIndices(
            self,
            codepoints.ptr,
            @intCast(codepoints.len),
            glyphs.ptr,
        ));
    }

    /// A table of the face, valid until releaseFontTable is called with
    /// its context.
    pub const FontTable = struct {
        data: []const u8,
        context: ?*anyopaque,
    };

    /// The table with this tag (DWRITE_MAKE_OPENTYPE_TAG), or null when
    /// the face has none.
    pub fn tryGetFontTable(self: *IDWriteFontFace, tag: UINT) Error!?FontTable {
        var data: ?*const anyopaque = null;
        var size: UINT = 0;
        var context: ?*anyopaque = null;
        var exists: BOOL = 0;
        try check("IDWriteFontFace.TryGetFontTable", self.vtable.TryGetFontTable(
            self,
            tag,
            &data,
            &size,
            &context,
            &exists,
        ));
        if (exists == 0) return null;
        return .{
            .data = if (data) |ptr| @as([*]const u8, @ptrCast(ptr))[0..size] else &.{},
            .context = context,
        };
    }

    pub fn releaseFontTable(self: *IDWriteFontFace, context: ?*anyopaque) void {
        self.vtable.ReleaseFontTable(self, context);
    }
};

test "directwrite api: face vtable slot counts" {
    const testing = std.testing;
    const p = @sizeOf(usize);
    try testing.expectEqual(7 * p, @sizeOf(IDWriteFontFileStream.VTable));
    try testing.expectEqual(4 * p, @sizeOf(IDWriteFontFileLoader.VTable));
    try testing.expectEqual(7 * p, @sizeOf(IDWriteLocalFontFileLoader.VTable));
    try testing.expectEqual(6 * p, @sizeOf(IDWriteFontFile.VTable));
    try testing.expectEqual(18 * p, @sizeOf(IDWriteFontFace.VTable));
}

test "directwrite api: face typed slot indices" {
    const testing = std.testing;
    const p = @sizeOf(usize);
    try testing.expectEqual(3 * p, @offsetOf(IDWriteFontFileStream.VTable, "ReadFileFragment"));
    try testing.expectEqual(4 * p, @offsetOf(IDWriteFontFileStream.VTable, "ReleaseFileFragment"));
    try testing.expectEqual(5 * p, @offsetOf(IDWriteFontFileStream.VTable, "GetFileSize"));
    try testing.expectEqual(6 * p, @offsetOf(IDWriteFontFileStream.VTable, "GetLastWriteTime"));
    try testing.expectEqual(3 * p, @offsetOf(IDWriteFontFileLoader.VTable, "CreateStreamFromKey"));
    try testing.expectEqual(4 * p, @offsetOf(IDWriteLocalFontFileLoader.VTable, "GetFilePathLengthFromKey"));
    try testing.expectEqual(5 * p, @offsetOf(IDWriteLocalFontFileLoader.VTable, "GetFilePathFromKey"));
    try testing.expectEqual(3 * p, @offsetOf(IDWriteFontFile.VTable, "GetReferenceKey"));
    try testing.expectEqual(4 * p, @offsetOf(IDWriteFontFile.VTable, "GetLoader"));
    try testing.expectEqual(5 * p, @offsetOf(IDWriteFontFile.VTable, "Analyze"));
    try testing.expectEqual(3 * p, @offsetOf(IDWriteFontFace.VTable, "GetType"));
    try testing.expectEqual(4 * p, @offsetOf(IDWriteFontFace.VTable, "GetFiles"));
    try testing.expectEqual(5 * p, @offsetOf(IDWriteFontFace.VTable, "GetIndex"));
    try testing.expectEqual(6 * p, @offsetOf(IDWriteFontFace.VTable, "GetSimulations"));
    try testing.expectEqual(8 * p, @offsetOf(IDWriteFontFace.VTable, "GetMetrics"));
    try testing.expectEqual(9 * p, @offsetOf(IDWriteFontFace.VTable, "GetGlyphCount"));
    try testing.expectEqual(10 * p, @offsetOf(IDWriteFontFace.VTable, "GetDesignGlyphMetrics"));
    try testing.expectEqual(11 * p, @offsetOf(IDWriteFontFace.VTable, "GetGlyphIndices"));
    try testing.expectEqual(12 * p, @offsetOf(IDWriteFontFace.VTable, "TryGetFontTable"));
    try testing.expectEqual(13 * p, @offsetOf(IDWriteFontFace.VTable, "ReleaseFontTable"));
}

test "directwrite api: face struct layouts" {
    const testing = std.testing;
    try testing.expectEqual(28, @sizeOf(DWRITE_GLYPH_METRICS));
    try testing.expectEqual(4, @alignOf(DWRITE_GLYPH_METRICS));
    try testing.expectEqual(0, @offsetOf(DWRITE_GLYPH_METRICS, "leftSideBearing"));
    try testing.expectEqual(4, @offsetOf(DWRITE_GLYPH_METRICS, "advanceWidth"));
    try testing.expectEqual(8, @offsetOf(DWRITE_GLYPH_METRICS, "rightSideBearing"));
    try testing.expectEqual(12, @offsetOf(DWRITE_GLYPH_METRICS, "topSideBearing"));
    try testing.expectEqual(16, @offsetOf(DWRITE_GLYPH_METRICS, "advanceHeight"));
    try testing.expectEqual(20, @offsetOf(DWRITE_GLYPH_METRICS, "bottomSideBearing"));
    try testing.expectEqual(24, @offsetOf(DWRITE_GLYPH_METRICS, "verticalOriginY"));
}

test "directwrite api: face iids" {
    const testing = std.testing;
    try testing.expectEqual(0x5f49804d, IID_IDWriteFontFace.Data1);
    try testing.expectEqual(0x7024, IID_IDWriteFontFace.Data2);
    try testing.expectEqual(0x49, IID_IDWriteFontFace.Data4[7]);
    try testing.expectEqual(0x739d886a, IID_IDWriteFontFile.Data1);
    try testing.expectEqual(0xcef5, IID_IDWriteFontFile.Data2);
    try testing.expectEqual(0xb0, IID_IDWriteFontFile.Data4[7]);
    try testing.expectEqual(0x727cad4e, IID_IDWriteFontFileLoader.Data1);
    try testing.expectEqual(0xd6af, IID_IDWriteFontFileLoader.Data2);
    try testing.expectEqual(0x49, IID_IDWriteFontFileLoader.Data4[7]);
    try testing.expectEqual(0xb2d9f3ec, IID_IDWriteLocalFontFileLoader.Data1);
    try testing.expectEqual(0xc9fe, IID_IDWriteLocalFontFileLoader.Data2);
    try testing.expectEqual(0xa2, IID_IDWriteLocalFontFileLoader.Data4[7]);
    try testing.expectEqual(0x6d4865fe, IID_IDWriteFontFileStream.Data1);
    try testing.expectEqual(0x0ab8, IID_IDWriteFontFileStream.Data2);
    try testing.expectEqual(0xe0, IID_IDWriteFontFileStream.Data4[7]);
}

// ---------------------------------------------------------------------------
// Font fallback: IDWriteFontFallback (dwrite_2.h), the
// IDWriteTextAnalysisSource it reads (dwrite.h), and the HRESULTs of
// winerror.h that the font code tells apart.

// HRESULTs from winerror.h. The DWRITE_E_ values are FACILITY_DWRITE
// (0x898) errors; the header writes them with an L suffix.
pub const E_NOINTERFACE: HRESULT = @bitCast(@as(u32, 0x80004002));
pub const E_POINTER: HRESULT = @bitCast(@as(u32, 0x80004003));
pub const E_OUTOFMEMORY: HRESULT = @bitCast(@as(u32, 0x8007000E));
pub const DWRITE_E_FILEFORMAT: HRESULT = @bitCast(@as(u32, 0x88985000));
pub const DWRITE_E_UNEXPECTED: HRESULT = @bitCast(@as(u32, 0x88985001));
pub const DWRITE_E_NOFONT: HRESULT = @bitCast(@as(u32, 0x88985002));
pub const DWRITE_E_FILENOTFOUND: HRESULT = @bitCast(@as(u32, 0x88985003));
pub const DWRITE_E_FILEACCESS: HRESULT = @bitCast(@as(u32, 0x88985004));
pub const DWRITE_E_FONTCOLLECTIONOBSOLETE: HRESULT = @bitCast(@as(u32, 0x88985005));
pub const DWRITE_E_ALREADYREGISTERED: HRESULT = @bitCast(@as(u32, 0x88985006));
pub const DWRITE_E_NOCOLOR: HRESULT = @bitCast(@as(u32, 0x8898500C));

pub const IID_IDWriteTextAnalysisSource: GUID = GUID.parse("{688e1a58-5094-47c8-adc8-fbcea60ae92b}");
/// Only the IID: no IDWriteTextAnalysisSource1 is declared, so that an
/// IDWriteTextAnalysisSource implemented here can recognize a
/// QueryInterface for it and answer E_NOINTERFACE.
pub const IID_IDWriteTextAnalysisSource1: GUID = GUID.parse("{639cfad8-0fb4-4b21-a58a-067920120009}");
pub const IID_IDWriteFontFallback: GUID = GUID.parse("{efa008f9-f7a1-48bf-b05c-f224713cc0ff}");

pub const DWRITE_READING_DIRECTION = enum(c_int) {
    LEFT_TO_RIGHT = 0,
    RIGHT_TO_LEFT = 1,
    TOP_TO_BOTTOM = 2,
    BOTTOM_TO_TOP = 3,
    _,
};

pub const IDWriteNumberSubstitution = opaque {};

/// The text a font fallback or a text analyzer reads. DirectWrite only
/// consumes this interface; the caller implements it, so every method is
/// typed and the signatures are the header's exactly.
pub const IDWriteTextAnalysisSource = extern struct {
    vtable: *const VTable,

    pub const IID = IID_IDWriteTextAnalysisSource;

    pub const VTable = extern struct {
        base: IUnknown.VTable,
        /// The text is not NUL-terminated: the length that comes back is
        /// what remains of the block from the position on. A null text
        /// marks the end of the text. (From the DirectWrite documentation;
        /// the header carries no annotations.)
        GetTextAtPosition: *const fn (
            *IDWriteTextAnalysisSource,
            UINT,
            *?[*]const WCHAR,
            *UINT,
        ) callconv(cc) HRESULT,
        GetTextBeforePosition: *const fn (
            *IDWriteTextAnalysisSource,
            UINT,
            *?[*]const WCHAR,
            *UINT,
        ) callconv(cc) HRESULT,
        GetParagraphReadingDirection: *const fn (*IDWriteTextAnalysisSource) callconv(cc) DWRITE_READING_DIRECTION,
        /// The locale name is NUL-terminated and has to stay valid until
        /// the next call or until the analysis returns. (From the
        /// DirectWrite documentation.)
        GetLocaleName: *const fn (
            *IDWriteTextAnalysisSource,
            UINT,
            *UINT,
            *?[*:0]const WCHAR,
        ) callconv(cc) HRESULT,
        GetNumberSubstitution: *const fn (
            *IDWriteTextAnalysisSource,
            UINT,
            *UINT,
            *?*IDWriteNumberSubstitution,
        ) callconv(cc) HRESULT,
    };
};

pub const IDWriteFontFallback = extern struct {
    vtable: *const VTable,

    pub const IID = IID_IDWriteFontFallback;

    pub const VTable = extern struct {
        base: IUnknown.VTable,
        /// The base collection and the base family name are optional. The
        /// mapped font comes back null, with S_OK, when no font can render
        /// the text; the mapped length is then the number of characters to
        /// skip. (From the DirectWrite documentation; the header carries no
        /// annotations.)
        MapCharacters: *const fn (
            *IDWriteFontFallback,
            *IDWriteTextAnalysisSource,
            UINT,
            UINT,
            ?*IDWriteFontCollection,
            ?[*:0]const WCHAR,
            DWRITE_FONT_WEIGHT,
            DWRITE_FONT_STYLE,
            DWRITE_FONT_STRETCH,
            *UINT,
            *?*IDWriteFont,
            *FLOAT,
        ) callconv(cc) HRESULT,
    };

    /// What MapCharacters maps the start of a run of text to.
    pub const Mapping = struct {
        /// The number of characters the font covers, or the number to
        /// skip when there is no font.
        length: UINT,
        /// A reference the caller owns, or null when no font can render
        /// the text.
        font: ?*IDWriteFont,
        scale: FLOAT,
    };

    pub fn mapCharacters(
        self: *IDWriteFontFallback,
        source: *IDWriteTextAnalysisSource,
        position: UINT,
        length: UINT,
        basecollection: ?*IDWriteFontCollection,
        baseFamilyName: ?[*:0]const WCHAR,
        baseWeight: DWRITE_FONT_WEIGHT,
        baseStyle: DWRITE_FONT_STYLE,
        baseStretch: DWRITE_FONT_STRETCH,
    ) Error!Mapping {
        var result: Mapping = .{ .length = 0, .font = null, .scale = 1 };
        try check("IDWriteFontFallback.MapCharacters", self.vtable.MapCharacters(
            self,
            source,
            position,
            length,
            basecollection,
            baseFamilyName,
            baseWeight,
            baseStyle,
            baseStretch,
            &result.length,
            &result.font,
            &result.scale,
        ));
        return result;
    }
};

test "directwrite api: fallback vtable slot counts" {
    const testing = std.testing;
    const p = @sizeOf(usize);
    try testing.expectEqual(8 * p, @sizeOf(IDWriteTextAnalysisSource.VTable));
    try testing.expectEqual(4 * p, @sizeOf(IDWriteFontFallback.VTable));
}

test "directwrite api: fallback typed slot indices" {
    const testing = std.testing;
    const p = @sizeOf(usize);
    try testing.expectEqual(3 * p, @offsetOf(IDWriteTextAnalysisSource.VTable, "GetTextAtPosition"));
    try testing.expectEqual(4 * p, @offsetOf(IDWriteTextAnalysisSource.VTable, "GetTextBeforePosition"));
    try testing.expectEqual(5 * p, @offsetOf(IDWriteTextAnalysisSource.VTable, "GetParagraphReadingDirection"));
    try testing.expectEqual(6 * p, @offsetOf(IDWriteTextAnalysisSource.VTable, "GetLocaleName"));
    try testing.expectEqual(7 * p, @offsetOf(IDWriteTextAnalysisSource.VTable, "GetNumberSubstitution"));
    try testing.expectEqual(3 * p, @offsetOf(IDWriteFontFallback.VTable, "MapCharacters"));
}

test "directwrite api: fallback iids" {
    const testing = std.testing;
    try testing.expectEqual(0xefa008f9, IID_IDWriteFontFallback.Data1);
    try testing.expectEqual(0xf7a1, IID_IDWriteFontFallback.Data2);
    try testing.expectEqual(0xff, IID_IDWriteFontFallback.Data4[7]);
    try testing.expectEqual(0x688e1a58, IID_IDWriteTextAnalysisSource.Data1);
    try testing.expectEqual(0x5094, IID_IDWriteTextAnalysisSource.Data2);
    try testing.expectEqual(0x2b, IID_IDWriteTextAnalysisSource.Data4[7]);
    try testing.expectEqual(0x639cfad8, IID_IDWriteTextAnalysisSource1.Data1);
    try testing.expectEqual(0x0fb4, IID_IDWriteTextAnalysisSource1.Data2);
    try testing.expectEqual(0x09, IID_IDWriteTextAnalysisSource1.Data4[7]);

    try testing.expectEqual(4, @sizeOf(DWRITE_READING_DIRECTION));
    try testing.expectEqual(3, @backingInt(DWRITE_READING_DIRECTION.BOTTOM_TO_TOP));

    try testing.expect(failed(E_NOINTERFACE));
    try testing.expect(failed(E_POINTER));
    try testing.expect(failed(E_OUTOFMEMORY));
    try testing.expect(failed(DWRITE_E_FILEFORMAT));
    try testing.expect(failed(DWRITE_E_UNEXPECTED));
    try testing.expect(failed(DWRITE_E_NOFONT));
    try testing.expect(failed(DWRITE_E_FILENOTFOUND));
    try testing.expect(failed(DWRITE_E_FILEACCESS));
    try testing.expect(failed(DWRITE_E_FONTCOLLECTIONOBSOLETE));
    try testing.expect(failed(DWRITE_E_ALREADYREGISTERED));
    try testing.expect(failed(DWRITE_E_NOCOLOR));
}

// ---------------------------------------------------------------------------
// The later font faces, dwrite_1.h to dwrite_3.h. An instance of a variable
// font reports the axis values that make it through IDWriteFontFace5, and
// the IDWriteFontResource (dwrite_3.h) behind it makes further instances.

pub const IID_IDWriteFontFace1: GUID = GUID.parse("{a71efdb4-9fdb-4838-ad90-cfc3be8c3daf}");
pub const IID_IDWriteFontFace2: GUID = GUID.parse("{d8b768ff-64bc-4e66-982b-ec8e87f693f7}");
pub const IID_IDWriteFontFace3: GUID = GUID.parse("{d37d7598-09be-4222-a236-2081341cc1f2}");
pub const IID_IDWriteFontFace4: GUID = GUID.parse("{27f2a904-4eb8-441d-9678-0563f53e3e2f}");
pub const IID_IDWriteFontFace5: GUID = GUID.parse("{98eff3a5-b667-479a-b145-e2fa5b9fdc29}");
pub const IID_IDWriteFontResource: GUID = GUID.parse("{1f803a76-6871-48e8-987f-b975551c50f2}");

// DWRITE_FONT_AXIS_TAG is an enum in the header whose members are the five
// registered axes; a font can have any other tag, so the tag is a UINT here
// and these are the header's values.
pub const DWRITE_FONT_AXIS_TAG_WEIGHT: UINT = 0x74686777;
pub const DWRITE_FONT_AXIS_TAG_WIDTH: UINT = 0x68746477;
pub const DWRITE_FONT_AXIS_TAG_SLANT: UINT = 0x746e6c73;
pub const DWRITE_FONT_AXIS_TAG_OPTICAL_SIZE: UINT = 0x7a73706f;
pub const DWRITE_FONT_AXIS_TAG_ITALIC: UINT = 0x6c617469;

/// An axis of a variable font and a value on it. The tag is a
/// DWRITE_FONT_AXIS_TAG: the axis's four characters with the first in the
/// low byte.
pub const DWRITE_FONT_AXIS_VALUE = extern struct {
    axisTag: UINT,
    value: FLOAT,
};

/// A font file and a face index in it, before any axis values are chosen:
/// what a variable font's instances are made from.
pub const IDWriteFontResource = extern struct {
    vtable: *const VTable,

    pub const IID = IID_IDWriteFontResource;

    pub const VTable = extern struct {
        base: IUnknown.VTable,
        GetFontFile: Slot,
        GetFontFaceIndex: Slot,
        GetFontAxisCount: Slot,
        GetDefaultFontAxisValues: Slot,
        GetFontAxisRanges: Slot,
        GetFontAxisAttributes: Slot,
        GetAxisNames: Slot,
        GetAxisValueNameCount: Slot,
        GetAxisValueNames: Slot,
        HasVariations: Slot,
        /// The UINT after the resource is a set of
        /// DWRITE_FONT_SIMULATIONS_* flags, the one after the values their
        /// count.
        CreateFontFace: *const fn (
            *IDWriteFontResource,
            UINT,
            ?[*]const DWRITE_FONT_AXIS_VALUE,
            UINT,
            *?*IDWriteFontFace5,
        ) callconv(cc) HRESULT,
        CreateFontFaceReference: Slot,
    };

    /// A reference the caller owns. `simulations` is a set of
    /// DWRITE_FONT_SIMULATIONS_* flags.
    pub fn createFontFace(
        self: *IDWriteFontResource,
        simulations: UINT,
        axes: []const DWRITE_FONT_AXIS_VALUE,
    ) Error!*IDWriteFontFace5 {
        var out: ?*IDWriteFontFace5 = null;
        try check("IDWriteFontResource.CreateFontFace", self.vtable.CreateFontFace(
            self,
            simulations,
            axes.ptr,
            @intCast(axes.len),
            &out,
        ));
        return out orelse error.DirectWriteFailed;
    }
};

// Overloads carry the interface's name in the header's C vtables, which
// are flat; the names here are the header's.

pub const IDWriteFontFace1 = extern struct {
    vtable: *const VTable,

    pub const IID = IID_IDWriteFontFace1;

    pub const VTable = extern struct {
        base: IDWriteFontFace.VTable,
        IDWriteFontFace1_GetMetrics: Slot,
        IDWriteFontFace1_GetGdiCompatibleMetrics: Slot,
        GetCaretMetrics: Slot,
        GetUnicodeRanges: Slot,
        IsMonospacedFont: Slot,
        /// One advance per glyph index, in design units. The count comes
        /// before the indices here, unlike in
        /// IDWriteFontFace.GetDesignGlyphMetrics.
        GetDesignGlyphAdvances: *const fn (
            *IDWriteFontFace1,
            UINT,
            [*]const UINT16,
            [*]INT32,
            BOOL,
        ) callconv(cc) HRESULT,
        GetGdiCompatibleGlyphAdvances: Slot,
        GetKerningPairAdjustments: Slot,
        HasKerningPairs: Slot,
        IDWriteFontFace1_GetRecommendedRenderingMode: Slot,
        GetVerticalGlyphVariants: Slot,
        HasVerticalGlyphVariants: Slot,
    };

    pub inline fn face(self: *IDWriteFontFace1) *IDWriteFontFace {
        return @ptrCast(self);
    }

    /// The advance of each glyph, set upright, in design units.
    pub fn getDesignGlyphAdvances(
        self: *IDWriteFontFace1,
        glyphs: []const UINT16,
        advances: []INT32,
    ) Error!void {
        assert(glyphs.len == advances.len);
        try check("IDWriteFontFace1.GetDesignGlyphAdvances", self.vtable.GetDesignGlyphAdvances(
            self,
            @intCast(glyphs.len),
            glyphs.ptr,
            advances.ptr,
            0,
        ));
    }
};

pub const IDWriteFontFace2 = extern struct {
    vtable: *const VTable,

    pub const IID = IID_IDWriteFontFace2;

    pub const VTable = extern struct {
        base: IDWriteFontFace1.VTable,
        /// Whether the font has any source of color glyphs: a COLR
        /// table, which is a color glyph's layers, color bitmaps, or an
        /// SVG table (measured: yes for JuliaMono, which has only that).
        IsColorFont: *const fn (*IDWriteFontFace2) callconv(cc) BOOL,
        GetColorPaletteCount: *const fn (*IDWriteFontFace2) callconv(cc) UINT32,
        GetPaletteEntryCount: *const fn (*IDWriteFontFace2) callconv(cc) UINT32,
        GetPaletteEntries: *const fn (*IDWriteFontFace2, UINT32, UINT32, UINT32, [*]DWRITE_COLOR_F) callconv(cc) HRESULT,
        IDWriteFontFace2_GetRecommendedRenderingMode: Slot,
    };

    pub fn isColorFont(self: *IDWriteFontFace2) bool {
        return self.vtable.IsColorFont(self) != 0;
    }
};

pub const IDWriteFontFace3 = extern struct {
    vtable: *const VTable,

    pub const IID = IID_IDWriteFontFace3;

    pub const VTable = extern struct {
        base: IDWriteFontFace2.VTable,
        GetFontFaceReference: Slot,
        GetPanose: Slot,
        GetWeight: Slot,
        GetStretch: Slot,
        GetStyle: Slot,
        GetFamilyNames: *const fn (*IDWriteFontFace3, *?*IDWriteLocalizedStrings) callconv(cc) HRESULT,
        GetFaceNames: Slot,
        GetInformationalStrings: Slot,
        HasCharacter: Slot,
        IDWriteFontFace3_GetRecommendedRenderingMode: Slot,
        IsCharacterLocal: Slot,
        IsGlyphLocal: Slot,
        AreCharactersLocal: Slot,
        AreGlyphsLocal: Slot,
    };

    pub inline fn face(self: *IDWriteFontFace3) *IDWriteFontFace {
        return @ptrCast(self);
    }

    /// A reference the caller owns.
    pub fn getFamilyNames(self: *IDWriteFontFace3) Error!*IDWriteLocalizedStrings {
        var out: ?*IDWriteLocalizedStrings = null;
        try check("IDWriteFontFace3.GetFamilyNames", self.vtable.GetFamilyNames(self, &out));
        return out orelse error.DirectWriteFailed;
    }
};

pub const IDWriteFontFace4 = extern struct {
    vtable: *const VTable,

    pub const IID = IID_IDWriteFontFace4;

    pub const VTable = extern struct {
        base: IDWriteFontFace3.VTable,
        /// The header's name: the overload that takes one glyph. The
        /// formats the glyph has in the range of pixels per em, first
        /// and last inclusive.
        GetGlyphImageFormats_: *const fn (*IDWriteFontFace4, UINT16, UINT32, UINT32, *DWRITE_GLYPH_IMAGE_FORMATS) callconv(cc) HRESULT,
        /// The formats any glyph of the font has.
        GetGlyphImageFormats: *const fn (*IDWriteFontFace4) callconv(cc) DWRITE_GLYPH_IMAGE_FORMATS,
        /// The image of a glyph in one format, at the size nearest the
        /// pixels per em that are asked for. The context is given back
        /// through ReleaseGlyphImageData, after which the data is gone.
        GetGlyphImageData: *const fn (*IDWriteFontFace4, UINT16, UINT32, DWRITE_GLYPH_IMAGE_FORMATS, *DWRITE_GLYPH_IMAGE_DATA, *?*anyopaque) callconv(cc) HRESULT,
        ReleaseGlyphImageData: *const fn (*IDWriteFontFace4, ?*anyopaque) callconv(cc) void,
    };

    /// The formats any glyph of the font has.
    pub fn getGlyphImageFormats(self: *IDWriteFontFace4) DWRITE_GLYPH_IMAGE_FORMATS {
        return self.vtable.GetGlyphImageFormats(self);
    }

    /// The formats one glyph has in a range of pixels per em, first and
    /// last inclusive.
    pub fn getGlyphImageFormatsOfGlyph(
        self: *IDWriteFontFace4,
        glyph: UINT16,
        pixelsPerEmFirst: UINT32,
        pixelsPerEmLast: UINT32,
    ) Error!DWRITE_GLYPH_IMAGE_FORMATS {
        var formats: DWRITE_GLYPH_IMAGE_FORMATS = DWRITE_GLYPH_IMAGE_FORMATS_NONE;
        try check("IDWriteFontFace4.GetGlyphImageFormats", self.vtable.GetGlyphImageFormats_(
            self,
            glyph,
            pixelsPerEmFirst,
            pixelsPerEmLast,
            &formats,
        ));
        return formats;
    }

    /// A glyph's image, valid until releaseGlyphImageData is called with
    /// its context.
    pub const GlyphImage = struct {
        data: DWRITE_GLYPH_IMAGE_DATA,
        context: ?*anyopaque,
    };

    /// The image of a glyph in one format, at the size nearest the
    /// pixels per em that are asked for.
    pub fn getGlyphImageData(
        self: *IDWriteFontFace4,
        glyph: UINT16,
        pixelsPerEm: UINT32,
        format: DWRITE_GLYPH_IMAGE_FORMATS,
    ) Error!GlyphImage {
        var result: GlyphImage = .{ .data = undefined, .context = null };
        try check("IDWriteFontFace4.GetGlyphImageData", self.vtable.GetGlyphImageData(
            self,
            glyph,
            pixelsPerEm,
            format,
            &result.data,
            &result.context,
        ));
        return result;
    }

    pub fn releaseGlyphImageData(self: *IDWriteFontFace4, context: ?*anyopaque) void {
        self.vtable.ReleaseGlyphImageData(self, context);
    }
};

pub const IDWriteFontFace5 = extern struct {
    vtable: *const VTable,

    pub const IID = IID_IDWriteFontFace5;

    pub const VTable = extern struct {
        base: IDWriteFontFace4.VTable,
        GetFontAxisValueCount: *const fn (*IDWriteFontFace5) callconv(cc) UINT,
        /// Fills as many values as the count says there are; a smaller
        /// buffer is an error.
        GetFontAxisValues: *const fn (*IDWriteFontFace5, [*]DWRITE_FONT_AXIS_VALUE, UINT) callconv(cc) HRESULT,
        /// Whether the font is a variable one. Not whether an axis is
        /// off its default: a variable font answers yes at its defaults,
        /// and a font that is not one answers no while it reports the
        /// values of the axes that every font is given.
        HasVariations: *const fn (*IDWriteFontFace5) callconv(cc) BOOL,
        /// The resource is a reference the caller owns.
        GetFontResource: *const fn (*IDWriteFontFace5, *?*IDWriteFontResource) callconv(cc) HRESULT,
        Equals: Slot,
    };

    pub inline fn face(self: *IDWriteFontFace5) *IDWriteFontFace {
        return @ptrCast(self);
    }

    pub fn getFontAxisValueCount(self: *IDWriteFontFace5) UINT {
        return self.vtable.GetFontAxisValueCount(self);
    }

    /// `values` has to be as long as getFontAxisValueCount says.
    pub fn getFontAxisValues(self: *IDWriteFontFace5, values: []DWRITE_FONT_AXIS_VALUE) Error!void {
        try check(
            "IDWriteFontFace5.GetFontAxisValues",
            self.vtable.GetFontAxisValues(self, values.ptr, @intCast(values.len)),
        );
    }

    /// Whether the font is a variable one; see VTable.HasVariations.
    pub fn hasVariations(self: *IDWriteFontFace5) bool {
        return self.vtable.HasVariations(self) != 0;
    }

    /// A reference the caller owns.
    pub fn getFontResource(self: *IDWriteFontFace5) Error!*IDWriteFontResource {
        var out: ?*IDWriteFontResource = null;
        try check("IDWriteFontFace5.GetFontResource", self.vtable.GetFontResource(self, &out));
        return out orelse error.DirectWriteFailed;
    }
};

test "directwrite api: later faces vtable slot counts" {
    const testing = std.testing;
    const p = @sizeOf(usize);
    try testing.expectEqual(30 * p, @sizeOf(IDWriteFontFace1.VTable));
    try testing.expectEqual(35 * p, @sizeOf(IDWriteFontFace2.VTable));
    try testing.expectEqual(49 * p, @sizeOf(IDWriteFontFace3.VTable));
    try testing.expectEqual(53 * p, @sizeOf(IDWriteFontFace4.VTable));
    try testing.expectEqual(58 * p, @sizeOf(IDWriteFontFace5.VTable));
    try testing.expectEqual(15 * p, @sizeOf(IDWriteFontResource.VTable));
}

test "directwrite api: later faces typed slot indices" {
    const testing = std.testing;
    const p = @sizeOf(usize);
    try testing.expectEqual(18 * p, @offsetOf(IDWriteFontFace1.VTable, "IDWriteFontFace1_GetMetrics"));
    try testing.expectEqual(23 * p, @offsetOf(IDWriteFontFace1.VTable, "GetDesignGlyphAdvances"));
    try testing.expectEqual(30 * p, @offsetOf(IDWriteFontFace2.VTable, "IsColorFont"));
    try testing.expectEqual(35 * p, @offsetOf(IDWriteFontFace3.VTable, "GetFontFaceReference"));
    try testing.expectEqual(40 * p, @offsetOf(IDWriteFontFace3.VTable, "GetFamilyNames"));
    try testing.expectEqual(41 * p, @offsetOf(IDWriteFontFace3.VTable, "GetFaceNames"));
    try testing.expectEqual(42 * p, @offsetOf(IDWriteFontFace3.VTable, "GetInformationalStrings"));
    try testing.expectEqual(43 * p, @offsetOf(IDWriteFontFace3.VTable, "HasCharacter"));
    try testing.expectEqual(49 * p, @offsetOf(IDWriteFontFace4.VTable, "GetGlyphImageFormats_"));
    try testing.expectEqual(53 * p, @offsetOf(IDWriteFontFace5.VTable, "GetFontAxisValueCount"));
    try testing.expectEqual(54 * p, @offsetOf(IDWriteFontFace5.VTable, "GetFontAxisValues"));
    try testing.expectEqual(55 * p, @offsetOf(IDWriteFontFace5.VTable, "HasVariations"));
    try testing.expectEqual(56 * p, @offsetOf(IDWriteFontFace5.VTable, "GetFontResource"));
    try testing.expectEqual(13 * p, @offsetOf(IDWriteFontResource.VTable, "CreateFontFace"));
}

test "directwrite api: later faces struct layouts" {
    const testing = std.testing;
    try testing.expectEqual(8, @sizeOf(DWRITE_FONT_AXIS_VALUE));
    try testing.expectEqual(4, @offsetOf(DWRITE_FONT_AXIS_VALUE, "value"));
    // DWRITE_MAKE_OPENTYPE_TAG: the first character in the low byte.
    try testing.expectEqual(std.mem.readInt(u32, "wght", .little), DWRITE_FONT_AXIS_TAG_WEIGHT);
    try testing.expectEqual(std.mem.readInt(u32, "wdth", .little), DWRITE_FONT_AXIS_TAG_WIDTH);
    try testing.expectEqual(std.mem.readInt(u32, "slnt", .little), DWRITE_FONT_AXIS_TAG_SLANT);
    try testing.expectEqual(std.mem.readInt(u32, "opsz", .little), DWRITE_FONT_AXIS_TAG_OPTICAL_SIZE);
    try testing.expectEqual(std.mem.readInt(u32, "ital", .little), DWRITE_FONT_AXIS_TAG_ITALIC);
}

test "directwrite api: later faces iids" {
    const testing = std.testing;
    try testing.expectEqual(0xa71efdb4, IID_IDWriteFontFace1.Data1);
    try testing.expectEqual(0xaf, IID_IDWriteFontFace1.Data4[7]);
    try testing.expectEqual(0xd8b768ff, IID_IDWriteFontFace2.Data1);
    try testing.expectEqual(0xf7, IID_IDWriteFontFace2.Data4[7]);
    try testing.expectEqual(0xd37d7598, IID_IDWriteFontFace3.Data1);
    try testing.expectEqual(0xf2, IID_IDWriteFontFace3.Data4[7]);
    try testing.expectEqual(0x27f2a904, IID_IDWriteFontFace4.Data1);
    try testing.expectEqual(0x2f, IID_IDWriteFontFace4.Data4[7]);
    try testing.expectEqual(0x98eff3a5, IID_IDWriteFontFace5.Data1);
    try testing.expectEqual(0xb667, IID_IDWriteFontFace5.Data2);
    try testing.expectEqual(0x29, IID_IDWriteFontFace5.Data4[7]);
    try testing.expectEqual(0x1f803a76, IID_IDWriteFontResource.Data1);
    try testing.expectEqual(0x6871, IID_IDWriteFontResource.Data2);
    try testing.expectEqual(0x48e8, IID_IDWriteFontResource.Data3);
    try testing.expectEqual(0xf2, IID_IDWriteFontResource.Data4[7]);
    try testing.expectEqualSlices(
        u8,
        &.{ 0x98, 0x7f, 0xb9, 0x75, 0x55, 0x1c, 0x50, 0xf2 },
        &IID_IDWriteFontResource.Data4,
    );
}

test "directwrite api: later faces typed slot signatures" {
    const testing = std.testing;
    // The slot offsets above cannot see a parameter in the wrong place or
    // a wrong return type, and these are the ones the header makes easy to
    // get wrong: the advances take the count before the indices where the
    // glyph metrics take it after.
    const advances = @typeInfo(@typeInfo(
        @FieldType(IDWriteFontFace1.VTable, "GetDesignGlyphAdvances"),
    ).pointer.child).@"fn";
    try testing.expectEqual(5, advances.param_types.len);
    try testing.expectEqual(UINT, advances.param_types[1].?);
    try testing.expectEqual([*]const UINT16, advances.param_types[2].?);
    try testing.expectEqual([*]INT32, advances.param_types[3].?);
    try testing.expectEqual(HRESULT, advances.return_type.?);

    const metrics = @typeInfo(@typeInfo(
        @FieldType(IDWriteFontFace.VTable, "GetDesignGlyphMetrics"),
    ).pointer.child).@"fn";
    try testing.expectEqual(5, metrics.param_types.len);
    try testing.expectEqual([*]const UINT16, metrics.param_types[1].?);
    try testing.expectEqual(UINT, metrics.param_types[2].?);
    try testing.expectEqual([*]DWRITE_GLYPH_METRICS, metrics.param_types[3].?);

    const count = @typeInfo(@typeInfo(
        @FieldType(IDWriteFontFace.VTable, "GetGlyphCount"),
    ).pointer.child).@"fn";
    try testing.expectEqual(1, count.param_types.len);
    try testing.expectEqual(UINT16, count.return_type.?);

    const create = @typeInfo(@typeInfo(
        @FieldType(IDWriteFontResource.VTable, "CreateFontFace"),
    ).pointer.child).@"fn";
    try testing.expectEqual(5, create.param_types.len);
    try testing.expectEqual(UINT, create.param_types[1].?);
    try testing.expectEqual(UINT, create.param_types[3].?);
    try testing.expectEqual(*?*IDWriteFontFace5, create.param_types[4].?);
}

// ---------------------------------------------------------------------------
// Rasterization: the glyph run and IDWriteGlyphRunAnalysis (dwrite.h), with
// the enums that IDWriteFactory2.CreateGlyphRunAnalysis takes (dwrite.h,
// dcommon.h, dwrite_1.h, dwrite_2.h) and the RECT of windef.h.

pub const IID_IDWriteGlyphRunAnalysis: GUID = GUID.parse("{7d97dbf7-e085-42d4-81e3-6a883bded118}");

pub const DWRITE_RENDERING_MODE = enum(c_int) {
    DEFAULT = 0,
    ALIASED = 1,
    GDI_CLASSIC = 2,
    GDI_NATURAL = 3,
    NATURAL = 4,
    NATURAL_SYMMETRIC = 5,
    OUTLINE = 6,
    _,

    pub const CLEARTYPE_GDI_CLASSIC: DWRITE_RENDERING_MODE = .GDI_CLASSIC;
    pub const CLEARTYPE_GDI_NATURAL: DWRITE_RENDERING_MODE = .GDI_NATURAL;
    pub const CLEARTYPE_NATURAL: DWRITE_RENDERING_MODE = .NATURAL;
    pub const CLEARTYPE_NATURAL_SYMMETRIC: DWRITE_RENDERING_MODE = .NATURAL_SYMMETRIC;
};

pub const DWRITE_MEASURING_MODE = enum(c_int) {
    NATURAL = 0,
    GDI_CLASSIC = 1,
    GDI_NATURAL = 2,
    _,
};

pub const DWRITE_GRID_FIT_MODE = enum(c_int) {
    DEFAULT = 0,
    DISABLED = 1,
    ENABLED = 2,
    _,
};

pub const DWRITE_TEXT_ANTIALIAS_MODE = enum(c_int) {
    CLEARTYPE = 0,
    GRAYSCALE = 1,
    _,
};

/// The header's members are DWRITE_TEXTURE_<name>, without the _TYPE of the
/// type name. ALIASED_1x1 is one byte per pixel, CLEARTYPE_3x1 three.
pub const DWRITE_TEXTURE_TYPE = enum(c_int) {
    ALIASED_1x1 = 0,
    CLEARTYPE_3x1 = 1,
    _,
};

/// windef.h's RECT. The right and bottom edges are exclusive.
pub const RECT = extern struct {
    left: LONG,
    top: LONG,
    right: LONG,
    bottom: LONG,
};

pub const DWRITE_GLYPH_OFFSET = extern struct {
    advanceOffset: FLOAT,
    ascenderOffset: FLOAT,
};

/// A 2x3 affine transform: x' = x*m11 + y*m21 + dx and
/// y' = x*m12 + y*m22 + dy.
pub const DWRITE_MATRIX = extern struct {
    m11: FLOAT,
    m12: FLOAT,
    m21: FLOAT,
    m22: FLOAT,
    dx: FLOAT,
    dy: FLOAT,
};

/// The run borrows everything it points to, the face included: it takes no
/// reference. The advances and the offsets have glyphCount entries each.
pub const DWRITE_GLYPH_RUN = extern struct {
    fontFace: *IDWriteFontFace,
    fontEmSize: FLOAT,
    glyphCount: UINT32,
    glyphIndices: [*]const UINT16,
    glyphAdvances: ?[*]const FLOAT,
    glyphOffsets: ?[*]const DWRITE_GLYPH_OFFSET,
    isSideways: BOOL,
    bidiLevel: UINT32,
};

/// A color, each channel 0 to 1. D3DCOLORVALUE in the headers.
pub const DWRITE_COLOR_F = extern struct {
    r: FLOAT,
    g: FLOAT,
    b: FLOAT,
    a: FLOAT,
};

/// One layer of a color glyph: a glyph run to draw in one color. The
/// palette index is 0xFFFF where the layer takes the text's color.
pub const DWRITE_COLOR_GLYPH_RUN = extern struct {
    glyphRun: DWRITE_GLYPH_RUN,
    glyphRunDescription: ?*anyopaque,
    baselineOriginX: FLOAT,
    baselineOriginY: FLOAT,
    runColor: DWRITE_COLOR_F,
    paletteIndex: UINT16,
};

pub const IDWriteColorGlyphRunEnumerator = extern struct {
    vtable: *const VTable,

    pub const VTable = extern struct {
        base: IUnknown.VTable,
        /// Advances to the next layer; the BOOL says whether there is one.
        MoveNext: *const fn (*IDWriteColorGlyphRunEnumerator, *BOOL) callconv(cc) HRESULT,
        /// The layer, owned by the enumerator, valid until the next move.
        GetCurrentRun: *const fn (*IDWriteColorGlyphRunEnumerator, *?*const DWRITE_COLOR_GLYPH_RUN) callconv(cc) HRESULT,
    };

    /// Advances to the next layer; false when there is none.
    pub fn moveNext(self: *IDWriteColorGlyphRunEnumerator) Error!bool {
        var has: BOOL = 0;
        try check("IDWriteColorGlyphRunEnumerator.MoveNext", self.vtable.MoveNext(self, &has));
        return has != 0;
    }

    /// The layer, owned by the enumerator, valid until the next move.
    pub fn getCurrentRun(self: *IDWriteColorGlyphRunEnumerator) Error!*const DWRITE_COLOR_GLYPH_RUN {
        var out: ?*const DWRITE_COLOR_GLYPH_RUN = null;
        try check(
            "IDWriteColorGlyphRunEnumerator.GetCurrentRun",
            self.vtable.GetCurrentRun(self, &out),
        );
        return out orelse error.DirectWriteFailed;
    }
};

/// The formats a glyph's image can be in: bit flags, dcommon.h.
pub const DWRITE_GLYPH_IMAGE_FORMATS = UINT32;
pub const DWRITE_GLYPH_IMAGE_FORMATS_NONE: DWRITE_GLYPH_IMAGE_FORMATS = 0;
pub const DWRITE_GLYPH_IMAGE_FORMATS_TRUETYPE: DWRITE_GLYPH_IMAGE_FORMATS = 1 << 0;
pub const DWRITE_GLYPH_IMAGE_FORMATS_CFF: DWRITE_GLYPH_IMAGE_FORMATS = 1 << 1;
pub const DWRITE_GLYPH_IMAGE_FORMATS_COLR: DWRITE_GLYPH_IMAGE_FORMATS = 1 << 2;
pub const DWRITE_GLYPH_IMAGE_FORMATS_SVG: DWRITE_GLYPH_IMAGE_FORMATS = 1 << 3;
pub const DWRITE_GLYPH_IMAGE_FORMATS_PNG: DWRITE_GLYPH_IMAGE_FORMATS = 1 << 4;
pub const DWRITE_GLYPH_IMAGE_FORMATS_JPEG: DWRITE_GLYPH_IMAGE_FORMATS = 1 << 5;
pub const DWRITE_GLYPH_IMAGE_FORMATS_TIFF: DWRITE_GLYPH_IMAGE_FORMATS = 1 << 6;
pub const DWRITE_GLYPH_IMAGE_FORMATS_PREMULTIPLIED_B8G8R8A8: DWRITE_GLYPH_IMAGE_FORMATS = 1 << 7;
pub const DWRITE_GLYPH_IMAGE_FORMATS_COLR_PAINT_TREE: DWRITE_GLYPH_IMAGE_FORMATS = 1 << 8;

/// D2D1_SIZE_U.
pub const D2D1_SIZE_U = extern struct {
    width: UINT32,
    height: UINT32,
};

/// POINT, which is D2D1_POINT_2L.
pub const POINT = extern struct {
    x: i32,
    y: i32,
};

/// A glyph's image as IDWriteFontFace4 gives it: the bytes of the image
/// in the format that was asked for, its size in pixels, the pixels per
/// em it was made for, and the glyph's origins in the image's pixels.
pub const DWRITE_GLYPH_IMAGE_DATA = extern struct {
    imageData: ?[*]const u8,
    imageDataSize: UINT32,
    uniqueDataId: UINT32,
    pixelsPerEm: UINT32,
    pixelSize: D2D1_SIZE_U,
    horizontalLeftOrigin: POINT,
    horizontalRightOrigin: POINT,
    verticalTopOrigin: POINT,
    verticalBottomOrigin: POINT,
};

pub const IDWriteGlyphRunAnalysis = extern struct {
    vtable: *const VTable,

    pub const IID = IID_IDWriteGlyphRunAnalysis;

    pub const VTable = extern struct {
        base: IUnknown.VTable,
        GetAlphaTextureBounds: *const fn (
            *IDWriteGlyphRunAnalysis,
            DWRITE_TEXTURE_TYPE,
            *RECT,
        ) callconv(cc) HRESULT,
        /// The UINT is the size of the buffer in bytes.
        CreateAlphaTexture: *const fn (
            *IDWriteGlyphRunAnalysis,
            DWRITE_TEXTURE_TYPE,
            *const RECT,
            [*]UINT8,
            UINT,
        ) callconv(cc) HRESULT,
        GetAlphaBlendParams: Slot,
    };

    pub fn getAlphaTextureBounds(
        self: *IDWriteGlyphRunAnalysis,
        texture: DWRITE_TEXTURE_TYPE,
    ) Error!RECT {
        var bounds: RECT = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
        try check(
            "IDWriteGlyphRunAnalysis.GetAlphaTextureBounds",
            self.vtable.GetAlphaTextureBounds(self, texture, &bounds),
        );
        return bounds;
    }

    /// Fills `buf`, which has to be as large as the bounds hold.
    pub fn createAlphaTexture(
        self: *IDWriteGlyphRunAnalysis,
        texture: DWRITE_TEXTURE_TYPE,
        bounds: *const RECT,
        buf: []UINT8,
    ) Error!void {
        try check("IDWriteGlyphRunAnalysis.CreateAlphaTexture", self.vtable.CreateAlphaTexture(
            self,
            texture,
            bounds,
            buf.ptr,
            @intCast(buf.len),
        ));
    }
};

test "directwrite api: rasterization vtable slot counts" {
    const testing = std.testing;
    const p = @sizeOf(usize);
    try testing.expectEqual(6 * p, @sizeOf(IDWriteGlyphRunAnalysis.VTable));
}

test "directwrite api: rasterization typed slot indices" {
    const testing = std.testing;
    const p = @sizeOf(usize);
    try testing.expectEqual(3 * p, @offsetOf(IDWriteGlyphRunAnalysis.VTable, "GetAlphaTextureBounds"));
    try testing.expectEqual(4 * p, @offsetOf(IDWriteGlyphRunAnalysis.VTable, "CreateAlphaTexture"));
}

test "directwrite api: rasterization typed slot signatures" {
    const testing = std.testing;
    // IDWriteFactory's CreateGlyphRunAnalysis has nine parameters with the
    // pixels per DIP third; this is IDWriteFactory2's, with ten and the two
    // modes it adds between the measuring mode and the origin.
    const analyze = @typeInfo(@typeInfo(
        @FieldType(IDWriteFactory2.VTable, "CreateGlyphRunAnalysis"),
    ).pointer.child).@"fn";
    try testing.expectEqual(10, analyze.param_types.len);
    try testing.expectEqual(*const DWRITE_GLYPH_RUN, analyze.param_types[1].?);
    try testing.expectEqual(?*const DWRITE_MATRIX, analyze.param_types[2].?);
    try testing.expectEqual(DWRITE_RENDERING_MODE, analyze.param_types[3].?);
    try testing.expectEqual(DWRITE_MEASURING_MODE, analyze.param_types[4].?);
    try testing.expectEqual(DWRITE_GRID_FIT_MODE, analyze.param_types[5].?);
    try testing.expectEqual(DWRITE_TEXT_ANTIALIAS_MODE, analyze.param_types[6].?);
    try testing.expectEqual(FLOAT, analyze.param_types[7].?);
    try testing.expectEqual(FLOAT, analyze.param_types[8].?);
    try testing.expectEqual(*?*IDWriteGlyphRunAnalysis, analyze.param_types[9].?);
    try testing.expectEqual(HRESULT, analyze.return_type.?);

    const bounds = @typeInfo(@typeInfo(
        @FieldType(IDWriteGlyphRunAnalysis.VTable, "GetAlphaTextureBounds"),
    ).pointer.child).@"fn";
    try testing.expectEqual(3, bounds.param_types.len);
    try testing.expectEqual(DWRITE_TEXTURE_TYPE, bounds.param_types[1].?);
    try testing.expectEqual(*RECT, bounds.param_types[2].?);

    const texture = @typeInfo(@typeInfo(
        @FieldType(IDWriteGlyphRunAnalysis.VTable, "CreateAlphaTexture"),
    ).pointer.child).@"fn";
    try testing.expectEqual(5, texture.param_types.len);
    try testing.expectEqual(DWRITE_TEXTURE_TYPE, texture.param_types[1].?);
    try testing.expectEqual(*const RECT, texture.param_types[2].?);
    try testing.expectEqual([*]UINT8, texture.param_types[3].?);
    try testing.expectEqual(UINT, texture.param_types[4].?);
}

test "directwrite api: color struct layouts" {
    const testing = std.testing;
    const p = @sizeOf(usize);
    try testing.expectEqual(16, @sizeOf(DWRITE_COLOR_F));
    try testing.expectEqual(8, @offsetOf(DWRITE_COLOR_F, "b"));

    // The color run has the glyph run, a pointer, two FLOATs, the
    // color and a UINT16, padded to the pointer's alignment.
    const run = @sizeOf(DWRITE_GLYPH_RUN);
    try testing.expectEqual(run, @offsetOf(DWRITE_COLOR_GLYPH_RUN, "glyphRunDescription"));
    try testing.expectEqual(run + p, @offsetOf(DWRITE_COLOR_GLYPH_RUN, "baselineOriginX"));
    try testing.expectEqual(run + p + 8, @offsetOf(DWRITE_COLOR_GLYPH_RUN, "runColor"));
    try testing.expectEqual(run + p + 24, @offsetOf(DWRITE_COLOR_GLYPH_RUN, "paletteIndex"));
    try testing.expectEqual(if (p == 8) 88 else 64, @sizeOf(DWRITE_COLOR_GLYPH_RUN));
    try testing.expectEqual(2, @sizeOf(@FieldType(DWRITE_COLOR_GLYPH_RUN, "paletteIndex")));

    try testing.expectEqual(5 * p, @sizeOf(IDWriteColorGlyphRunEnumerator.VTable));
    try testing.expectEqual(3 * p, @offsetOf(IDWriteColorGlyphRunEnumerator.VTable, "MoveNext"));
    try testing.expectEqual(4 * p, @offsetOf(IDWriteColorGlyphRunEnumerator.VTable, "GetCurrentRun"));

    try testing.expectEqual(4, @sizeOf(DWRITE_GLYPH_IMAGE_FORMATS));
    try testing.expectEqual(0x10, DWRITE_GLYPH_IMAGE_FORMATS_PNG);
    try testing.expectEqual(0x100, DWRITE_GLYPH_IMAGE_FORMATS_COLR_PAINT_TREE);
    try testing.expectEqual(8, @sizeOf(D2D1_SIZE_U));
    try testing.expectEqual(8, @sizeOf(POINT));

    // A pointer, three UINT32s, a size and four points; on 64 bits the
    // struct is padded to the pointer's alignment.
    try testing.expectEqual(p, @offsetOf(DWRITE_GLYPH_IMAGE_DATA, "imageDataSize"));
    try testing.expectEqual(p + 8, @offsetOf(DWRITE_GLYPH_IMAGE_DATA, "pixelsPerEm"));
    try testing.expectEqual(p + 12, @offsetOf(DWRITE_GLYPH_IMAGE_DATA, "pixelSize"));
    try testing.expectEqual(p + 20, @offsetOf(DWRITE_GLYPH_IMAGE_DATA, "horizontalLeftOrigin"));
    try testing.expectEqual(p + 44, @offsetOf(DWRITE_GLYPH_IMAGE_DATA, "verticalBottomOrigin"));
    try testing.expectEqual(if (p == 8) 64 else 56, @sizeOf(DWRITE_GLYPH_IMAGE_DATA));

    try testing.expectEqual(28 * p, @offsetOf(IDWriteFactory2.VTable, "TranslateColorGlyphRun"));
    try testing.expectEqual(31 * p, @offsetOf(IDWriteFontFace2.VTable, "GetColorPaletteCount"));
    try testing.expectEqual(33 * p, @offsetOf(IDWriteFontFace2.VTable, "GetPaletteEntries"));
    try testing.expectEqual(50 * p, @offsetOf(IDWriteFontFace4.VTable, "GetGlyphImageFormats"));
    try testing.expectEqual(51 * p, @offsetOf(IDWriteFontFace4.VTable, "GetGlyphImageData"));
    try testing.expectEqual(52 * p, @offsetOf(IDWriteFontFace4.VTable, "ReleaseGlyphImageData"));
}

test "directwrite api: rasterization struct layouts" {
    const testing = std.testing;
    const p = @sizeOf(usize);

    try testing.expectEqual(16, @sizeOf(RECT));
    try testing.expectEqual(0, @offsetOf(RECT, "left"));
    try testing.expectEqual(4, @offsetOf(RECT, "top"));
    try testing.expectEqual(8, @offsetOf(RECT, "right"));
    try testing.expectEqual(12, @offsetOf(RECT, "bottom"));

    try testing.expectEqual(8, @sizeOf(DWRITE_GLYPH_OFFSET));
    try testing.expectEqual(0, @offsetOf(DWRITE_GLYPH_OFFSET, "advanceOffset"));
    try testing.expectEqual(4, @offsetOf(DWRITE_GLYPH_OFFSET, "ascenderOffset"));

    try testing.expectEqual(24, @sizeOf(DWRITE_MATRIX));
    try testing.expectEqual(0, @offsetOf(DWRITE_MATRIX, "m11"));
    try testing.expectEqual(4, @offsetOf(DWRITE_MATRIX, "m12"));
    try testing.expectEqual(8, @offsetOf(DWRITE_MATRIX, "m21"));
    try testing.expectEqual(12, @offsetOf(DWRITE_MATRIX, "m22"));
    try testing.expectEqual(16, @offsetOf(DWRITE_MATRIX, "dx"));
    try testing.expectEqual(20, @offsetOf(DWRITE_MATRIX, "dy"));

    // Four pointers and four 32-bit fields: 48 bytes with 64-bit pointers,
    // 32 with 32-bit ones, and no padding in either.
    try testing.expectEqual(4 * p + 16, @sizeOf(DWRITE_GLYPH_RUN));
    try testing.expectEqual(p, @alignOf(DWRITE_GLYPH_RUN));
    try testing.expectEqual(0, @offsetOf(DWRITE_GLYPH_RUN, "fontFace"));
    try testing.expectEqual(p, @offsetOf(DWRITE_GLYPH_RUN, "fontEmSize"));
    try testing.expectEqual(p + 4, @offsetOf(DWRITE_GLYPH_RUN, "glyphCount"));
    try testing.expectEqual(p + 8, @offsetOf(DWRITE_GLYPH_RUN, "glyphIndices"));
    try testing.expectEqual(2 * p + 8, @offsetOf(DWRITE_GLYPH_RUN, "glyphAdvances"));
    try testing.expectEqual(3 * p + 8, @offsetOf(DWRITE_GLYPH_RUN, "glyphOffsets"));
    try testing.expectEqual(4 * p + 8, @offsetOf(DWRITE_GLYPH_RUN, "isSideways"));
    try testing.expectEqual(4 * p + 12, @offsetOf(DWRITE_GLYPH_RUN, "bidiLevel"));
}

test "directwrite api: rasterization enums" {
    const testing = std.testing;
    // The enums cross the ABI by value, so they have to be int-sized.
    try testing.expectEqual(@sizeOf(c_int), @sizeOf(DWRITE_RENDERING_MODE));
    try testing.expectEqual(@sizeOf(c_int), @sizeOf(DWRITE_MEASURING_MODE));
    try testing.expectEqual(@sizeOf(c_int), @sizeOf(DWRITE_GRID_FIT_MODE));
    try testing.expectEqual(@sizeOf(c_int), @sizeOf(DWRITE_TEXT_ANTIALIAS_MODE));
    try testing.expectEqual(@sizeOf(c_int), @sizeOf(DWRITE_TEXTURE_TYPE));
    try testing.expectEqual(0, @backingInt(DWRITE_RENDERING_MODE.DEFAULT));
    try testing.expectEqual(1, @backingInt(DWRITE_RENDERING_MODE.ALIASED));
    try testing.expectEqual(2, @backingInt(DWRITE_RENDERING_MODE.GDI_CLASSIC));
    try testing.expectEqual(2, @backingInt(DWRITE_RENDERING_MODE.CLEARTYPE_GDI_CLASSIC));
    try testing.expectEqual(3, @backingInt(DWRITE_RENDERING_MODE.GDI_NATURAL));
    try testing.expectEqual(3, @backingInt(DWRITE_RENDERING_MODE.CLEARTYPE_GDI_NATURAL));
    try testing.expectEqual(4, @backingInt(DWRITE_RENDERING_MODE.NATURAL));
    try testing.expectEqual(4, @backingInt(DWRITE_RENDERING_MODE.CLEARTYPE_NATURAL));
    try testing.expectEqual(5, @backingInt(DWRITE_RENDERING_MODE.NATURAL_SYMMETRIC));
    try testing.expectEqual(5, @backingInt(DWRITE_RENDERING_MODE.CLEARTYPE_NATURAL_SYMMETRIC));
    try testing.expectEqual(6, @backingInt(DWRITE_RENDERING_MODE.OUTLINE));
    try testing.expectEqual(0, @backingInt(DWRITE_MEASURING_MODE.NATURAL));
    try testing.expectEqual(1, @backingInt(DWRITE_MEASURING_MODE.GDI_CLASSIC));
    try testing.expectEqual(2, @backingInt(DWRITE_MEASURING_MODE.GDI_NATURAL));
    try testing.expectEqual(0, @backingInt(DWRITE_GRID_FIT_MODE.DEFAULT));
    try testing.expectEqual(1, @backingInt(DWRITE_GRID_FIT_MODE.DISABLED));
    try testing.expectEqual(2, @backingInt(DWRITE_GRID_FIT_MODE.ENABLED));
    try testing.expectEqual(0, @backingInt(DWRITE_TEXT_ANTIALIAS_MODE.CLEARTYPE));
    try testing.expectEqual(1, @backingInt(DWRITE_TEXT_ANTIALIAS_MODE.GRAYSCALE));
    try testing.expectEqual(0, @backingInt(DWRITE_TEXTURE_TYPE.ALIASED_1x1));
    try testing.expectEqual(1, @backingInt(DWRITE_TEXTURE_TYPE.CLEARTYPE_3x1));
}

test "directwrite api: rasterization iids" {
    const testing = std.testing;
    try testing.expectEqual(0x7d97dbf7, IID_IDWriteGlyphRunAnalysis.Data1);
    try testing.expectEqual(0xe085, IID_IDWriteGlyphRunAnalysis.Data2);
    try testing.expectEqual(0x42d4, IID_IDWriteGlyphRunAnalysis.Data3);
    try testing.expectEqual(0x18, IID_IDWriteGlyphRunAnalysis.Data4[7]);
    try testing.expectEqualSlices(
        u8,
        &.{ 0x81, 0xe3, 0x6a, 0x88, 0x3b, 0xde, 0xd1, 0x18 },
        &IID_IDWriteGlyphRunAnalysis.Data4,
    );
}

// ---------------------------------------------------------------------------
// Text for the window's own controls (apprt/windows/Chrome.zig), which
// Direct2D lays out and draws: a format, and what finds the format of a
// GDI font.

pub const DWRITE_TEXT_ALIGNMENT = enum(c_int) {
    LEADING = 0,
    TRAILING = 1,
    CENTER = 2,
    JUSTIFIED = 3,
    _,
};

pub const DWRITE_PARAGRAPH_ALIGNMENT = enum(c_int) {
    NEAR = 0,
    FAR = 1,
    CENTER = 2,
    _,
};

pub const DWRITE_WORD_WRAPPING = enum(c_int) {
    WRAP = 0,
    NO_WRAP = 1,
    EMERGENCY_BREAK = 2,
    WHOLE_WORD = 3,
    CHARACTER = 4,
    _,
};

pub const DWRITE_LINE_SPACING_METHOD = enum(c_int) {
    DEFAULT = 0,
    UNIFORM = 1,
    PROPORTIONAL = 2,
    _,
};

pub const DWRITE_TRIMMING_GRANULARITY = enum(c_int) {
    NONE = 0,
    CHARACTER = 1,
    WORD = 2,
    _,
};

pub const DWRITE_TRIMMING = extern struct {
    granularity: DWRITE_TRIMMING_GRANULARITY,
    /// Characters after which text cut off goes on, as a path's last
    /// part does; 0 for none.
    delimiter: UINT32 = 0,
    delimiterCount: UINT32 = 0,
};

/// What stands for text cut off; only handed on.
pub const IDWriteInlineObject = extern struct {
    vtable: *const VTable,

    pub const VTable = extern struct {
        base: IUnknown.VTable,
        Draw: Slot,
        GetMetrics: Slot,
        GetOverhangMetrics: Slot,
        GetBreakConditions: Slot,
    };
};

/// Text laid out in a box; only handed on.
pub const IDWriteTextLayout = extern struct {
    vtable: *const VTable,

    pub const VTable = extern struct {
        base: IDWriteTextFormat.VTable,
        SetMaxWidth: Slot,
        SetMaxHeight: Slot,
        SetFontCollection: Slot,
        SetFontFamilyName: Slot,
        SetFontWeight: Slot,
        SetFontStyle: Slot,
        SetFontStretch: Slot,
        SetFontSize: Slot,
        SetUnderline: Slot,
        SetStrikethrough: Slot,
        SetDrawingEffect: Slot,
        SetInlineObject: Slot,
        SetTypography: Slot,
        SetLocaleName: Slot,
        GetMaxWidth: Slot,
        GetMaxHeight: Slot,
        IDWriteTextLayout_GetFontCollection: Slot,
        IDWriteTextLayout_GetFontFamilyNameLength: Slot,
        IDWriteTextLayout_GetFontFamilyName: Slot,
        IDWriteTextLayout_GetFontWeight: Slot,
        IDWriteTextLayout_GetFontStyle: Slot,
        IDWriteTextLayout_GetFontStretch: Slot,
        IDWriteTextLayout_GetFontSize: Slot,
        GetUnderline: Slot,
        GetStrikethrough: Slot,
        GetDrawingEffect: Slot,
        GetInlineObject: Slot,
        GetTypography: Slot,
        IDWriteTextLayout_GetLocaleNameLength: Slot,
        IDWriteTextLayout_GetLocaleName: Slot,
        Draw: Slot,
        GetLineMetrics: Slot,
        GetMetrics: Slot,
        GetOverhangMetrics: Slot,
        GetClusterMetrics: Slot,
        DetermineMinWidth: Slot,
        HitTestPoint: Slot,
        HitTestTextPosition: Slot,
        HitTestTextRange: Slot,
    };
};

pub const IDWriteTextFormat = extern struct {
    vtable: *const VTable,

    pub const VTable = extern struct {
        base: IUnknown.VTable,
        SetTextAlignment: *const fn (*IDWriteTextFormat, DWRITE_TEXT_ALIGNMENT) callconv(cc) HRESULT,
        SetParagraphAlignment: *const fn (*IDWriteTextFormat, DWRITE_PARAGRAPH_ALIGNMENT) callconv(cc) HRESULT,
        SetWordWrapping: *const fn (*IDWriteTextFormat, DWRITE_WORD_WRAPPING) callconv(cc) HRESULT,
        SetReadingDirection: Slot,
        SetFlowDirection: Slot,
        SetIncrementalTabStop: Slot,
        SetTrimming: *const fn (*IDWriteTextFormat, *const DWRITE_TRIMMING, ?*IDWriteInlineObject) callconv(cc) HRESULT,
        SetLineSpacing: *const fn (*IDWriteTextFormat, DWRITE_LINE_SPACING_METHOD, FLOAT, FLOAT) callconv(cc) HRESULT,
        GetTextAlignment: Slot,
        GetParagraphAlignment: Slot,
        GetWordWrapping: Slot,
        GetReadingDirection: Slot,
        GetFlowDirection: Slot,
        GetIncrementalTabStop: Slot,
        GetTrimming: Slot,
        GetLineSpacing: Slot,
        GetFontCollection: Slot,
        GetFontFamilyNameLength: Slot,
        GetFontFamilyName: Slot,
        GetFontWeight: Slot,
        GetFontStyle: Slot,
        GetFontStretch: Slot,
        GetFontSize: Slot,
        GetLocaleNameLength: Slot,
        GetLocaleName: Slot,
    };

    pub fn setTextAlignment(self: *IDWriteTextFormat, to: DWRITE_TEXT_ALIGNMENT) Error!void {
        try check("IDWriteTextFormat.SetTextAlignment", self.vtable.SetTextAlignment(self, to));
    }

    pub fn setParagraphAlignment(self: *IDWriteTextFormat, to: DWRITE_PARAGRAPH_ALIGNMENT) Error!void {
        try check("IDWriteTextFormat.SetParagraphAlignment", self.vtable.SetParagraphAlignment(self, to));
    }

    pub fn setWordWrapping(self: *IDWriteTextFormat, to: DWRITE_WORD_WRAPPING) Error!void {
        try check("IDWriteTextFormat.SetWordWrapping", self.vtable.SetWordWrapping(self, to));
    }

    /// The format holds a reference to `sign`.
    pub fn setTrimming(
        self: *IDWriteTextFormat,
        trimming: DWRITE_TRIMMING,
        sign: ?*IDWriteInlineObject,
    ) Error!void {
        try check("IDWriteTextFormat.SetTrimming", self.vtable.SetTrimming(self, &trimming, sign));
    }

    /// Every line `height` high with its baseline `baseline` below its top,
    /// whatever fonts it takes.
    pub fn setUniformLine(self: *IDWriteTextFormat, height: FLOAT, baseline: FLOAT) Error!void {
        try check("IDWriteTextFormat.SetLineSpacing", self.vtable.SetLineSpacing(self, .UNIFORM, height, baseline));
    }
};

pub const IDWriteGdiInterop = extern struct {
    vtable: *const VTable,

    pub const VTable = extern struct {
        base: IUnknown.VTable,
        /// The first parameter is a LOGFONTW.
        CreateFontFromLOGFONT: *const fn (*IDWriteGdiInterop, *const anyopaque, *?*IDWriteFont) callconv(cc) HRESULT,
        ConvertFontToLOGFONT: Slot,
        ConvertFontFaceToLOGFONT: Slot,
        CreateFontFaceFromHdc: Slot,
        CreateBitmapRenderTarget: Slot,
    };

    /// The font GDI's `logfont`, a LOGFONTW, names, or an error when no
    /// font of the system has that name: GDI takes another in its place,
    /// DirectWrite does not. A reference the caller owns.
    pub fn createFontFromLogfont(
        self: *IDWriteGdiInterop,
        logfont: *const anyopaque,
    ) Error!*IDWriteFont {
        var out: ?*IDWriteFont = null;
        try check("IDWriteGdiInterop.CreateFontFromLOGFONT", self.vtable.CreateFontFromLOGFONT(self, logfont, &out));
        return out orelse error.DirectWriteFailed;
    }
};

test "directwrite api: text format vtable slot counts" {
    const testing = std.testing;
    const p = @sizeOf(usize);
    try testing.expectEqual(7 * p, @sizeOf(IDWriteInlineObject.VTable));
    try testing.expectEqual(28 * p, @sizeOf(IDWriteTextFormat.VTable));
    try testing.expectEqual(8 * p, @sizeOf(IDWriteGdiInterop.VTable));
    try testing.expectEqual(12, @sizeOf(DWRITE_TRIMMING));
}

test "directwrite api: text format typed slot indices" {
    const testing = std.testing;
    const p = @sizeOf(usize);
    try testing.expectEqual(3 * p, @offsetOf(IDWriteTextFormat.VTable, "SetTextAlignment"));
    try testing.expectEqual(4 * p, @offsetOf(IDWriteTextFormat.VTable, "SetParagraphAlignment"));
    try testing.expectEqual(5 * p, @offsetOf(IDWriteTextFormat.VTable, "SetWordWrapping"));
    try testing.expectEqual(9 * p, @offsetOf(IDWriteTextFormat.VTable, "SetTrimming"));
    try testing.expectEqual(10 * p, @offsetOf(IDWriteTextFormat.VTable, "SetLineSpacing"));
    try testing.expectEqual(3 * p, @offsetOf(IDWriteGdiInterop.VTable, "CreateFontFromLOGFONT"));
}

test "directwrite api: declarations match the Windows headers" {
    if (comptime !builtin.target.isMinGW()) return error.SkipZigTest;
    const com_abi = @import("../../os/com_abi.zig");
    com_abi.expectMatch(com_abi.entriesOf(@This(), &.{}));
}
