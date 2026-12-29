//! Direct2D declarations for the window's own controls (Chrome.zig): what
//! draws the tab bar on a swap chain with DirectWrite's text.
//!
//! The COM interfaces are vtable structs in the order of the mingw headers
//! Zig ships (d2d1.h, d2d1_1.h, dcommon.h), as renderer/d3d11/api.zig and
//! font/directwrite/api.zig declare theirs: only the methods the controls
//! call are typed, every other slot is an untyped pointer, and a derived
//! interface embeds its parent's vtable as its first field. A MinGW Windows
//! test build compares every vtable and struct with translate-c's reading of
//! the headers (com_abi_test.zig); the tests here pin slot counts, the typed
//! slots' indices and struct sizes on any host.
//!
//! The methods that return a struct by value (GetSize, GetPixelFormat,
//! GetColor and the like) are left untyped on purpose: the C and the C++
//! calling conventions differ on them, and the header only describes C's.
const std = @import("std");

const com = @import("../../os/com.zig");
const dwrite = @import("../../font/directwrite/api.zig");
const dxgi = @import("../../renderer/d3d11/api.zig");

const cc = com.cc;
const FLOAT = f32;
const GUID = com.GUID;
const HRESULT = com.HRESULT;
const IUnknown = com.IUnknown;
const Slot = com.Slot;
const UINT = u32;
const WCHAR = u16;

/// The device behind a target is gone or was replaced: everything made with
/// it is to be made again. EndDraw returns it, or a DXGI device-removed
/// error.
pub const D2DERR_RECREATE_TARGET: HRESULT = @bitCast(@as(u32, 0x8899000C));

pub const D2D1_TAG = u64;

pub const D2D1_FACTORY_TYPE = enum(c_int) {
    SINGLE_THREADED = 0,
    MULTI_THREADED = 1,
    _,
};

pub const D2D1_DEBUG_LEVEL = enum(c_int) {
    NONE = 0,
    ERROR = 1,
    WARNING = 2,
    INFORMATION = 3,
    _,
};

pub const D2D1_ALPHA_MODE = enum(c_int) {
    UNKNOWN = 0,
    PREMULTIPLIED = 1,
    STRAIGHT = 2,
    IGNORE = 3,
    _,
};

pub const D2D1_TEXT_ANTIALIAS_MODE = enum(c_int) {
    /// The system's own setting, where the target allows it.
    DEFAULT = 0,
    CLEARTYPE = 1,
    GRAYSCALE = 2,
    ALIASED = 3,
    _,
};

pub const D2D1_ANTIALIAS_MODE = enum(c_int) {
    PER_PRIMITIVE = 0,
    /// Whole pixels, for an edge that lies on them.
    ALIASED = 1,
    _,
};

pub const D2D1_CAP_STYLE = enum(c_int) {
    FLAT = 0,
    SQUARE = 1,
    ROUND = 2,
    TRIANGLE = 3,
    _,
};

pub const D2D1_LINE_JOIN = enum(c_int) {
    MITER = 0,
    BEVEL = 1,
    ROUND = 2,
    MITER_OR_BEVEL = 3,
    _,
};

pub const D2D1_DASH_STYLE = enum(c_int) {
    SOLID = 0,
    DASH = 1,
    DOT = 2,
    DASH_DOT = 3,
    DASH_DOT_DOT = 4,
    CUSTOM = 5,
    _,
};

/// How a bitmap brush colours a pixel that is not one of the bitmap's.
pub const D2D1_BITMAP_INTERPOLATION_MODE = enum(c_int) {
    NEAREST_NEIGHBOR = 0,
    LINEAR = 1,
    _,
};

/// A flag set in the header, passed as a C int.
pub const D2D1_DRAW_TEXT_OPTIONS = UINT;
pub const D2D1_DRAW_TEXT_OPTIONS_NONE: D2D1_DRAW_TEXT_OPTIONS = 0;
/// Text ends at the layout rectangle.
pub const D2D1_DRAW_TEXT_OPTIONS_CLIP: D2D1_DRAW_TEXT_OPTIONS = 2;
/// A color font's glyphs (emoji) keep their colors, from Windows 8.1.
pub const D2D1_DRAW_TEXT_OPTIONS_ENABLE_COLOR_FONT: D2D1_DRAW_TEXT_OPTIONS = 4;

/// A flag set in the header, passed as a C int.
pub const D2D1_BITMAP_OPTIONS = UINT;
/// The bitmap can be a device context's target.
pub const D2D1_BITMAP_OPTIONS_TARGET: D2D1_BITMAP_OPTIONS = 1;
/// The bitmap cannot be drawn from, which a swap chain's buffer, made to be
/// a render target only, must say.
pub const D2D1_BITMAP_OPTIONS_CANNOT_DRAW: D2D1_BITMAP_OPTIONS = 2;

/// A flag set in the header, passed as a C int.
pub const D2D1_DEVICE_CONTEXT_OPTIONS = UINT;
pub const D2D1_DEVICE_CONTEXT_OPTIONS_NONE: D2D1_DEVICE_CONTEXT_OPTIONS = 0;

pub const D2D1_FACTORY_OPTIONS = extern struct {
    debugLevel: D2D1_DEBUG_LEVEL = .NONE,
};

/// Straight alpha, in sRGB's own encoding: what a GDI color holds, over 255.
pub const D2D1_COLOR_F = extern struct {
    r: FLOAT,
    g: FLOAT,
    b: FLOAT,
    a: FLOAT,
};

pub const D2D1_POINT_2F = extern struct {
    x: FLOAT,
    y: FLOAT,
};

pub const D2D1_RECT_F = extern struct {
    left: FLOAT,
    top: FLOAT,
    right: FLOAT,
    bottom: FLOAT,
};

pub const D2D1_ROUNDED_RECT = extern struct {
    rect: D2D1_RECT_F,
    radiusX: FLOAT,
    radiusY: FLOAT,
};

pub const D2D1_ELLIPSE = extern struct {
    point: D2D1_POINT_2F,
    radiusX: FLOAT,
    radiusY: FLOAT,
};

pub const D2D1_STROKE_STYLE_PROPERTIES = extern struct {
    startCap: D2D1_CAP_STYLE,
    endCap: D2D1_CAP_STYLE,
    dashCap: D2D1_CAP_STYLE,
    lineJoin: D2D1_LINE_JOIN,
    miterLimit: FLOAT,
    dashStyle: D2D1_DASH_STYLE,
    dashOffset: FLOAT,
};

pub const D2D1_PIXEL_FORMAT = extern struct {
    format: dxgi.DXGI_FORMAT,
    alphaMode: D2D1_ALPHA_MODE,
};

pub const D2D1_SIZE_U = extern struct {
    width: UINT,
    height: UINT,
};

/// Rows of x's part, y's part and what is added: a point is
/// `x * m[0] + y * m[1] + m[2]`.
pub const D2D1_MATRIX_3X2_F = extern struct {
    m: [3][2]FLOAT,
};

pub const D2D1_BITMAP_PROPERTIES = extern struct {
    pixelFormat: D2D1_PIXEL_FORMAT,
    /// 96 makes a unit of drawing a pixel.
    dpiX: FLOAT,
    dpiY: FLOAT,
};

pub const D2D1_BITMAP_PROPERTIES1 = extern struct {
    pixelFormat: D2D1_PIXEL_FORMAT,
    /// 96 makes a unit of drawing a pixel.
    dpiX: FLOAT,
    dpiY: FLOAT,
    bitmapOptions: D2D1_BITMAP_OPTIONS,
    /// None: sRGB.
    colorContext: ?*ID2D1ColorContext,
};

pub const ID2D1ColorContext = opaque {};

// ---------------------------------------------------------------------------
// Interfaces

pub const ID2D1Resource = extern struct {
    vtable: *const VTable,

    pub const VTable = extern struct {
        base: IUnknown.VTable,
        GetFactory: Slot,
    };
};

pub const ID2D1Image = extern struct {
    vtable: *const VTable,

    pub const VTable = extern struct {
        base: ID2D1Resource.VTable,
    };
};

pub const ID2D1Bitmap = extern struct {
    vtable: *const VTable,

    pub const VTable = extern struct {
        base: ID2D1Image.VTable,
        GetSize: Slot,
        GetPixelSize: Slot,
        GetPixelFormat: Slot,
        GetDpi: Slot,
        CopyFromBitmap: Slot,
        CopyFromRenderTarget: Slot,
        CopyFromMemory: Slot,
    };
};

pub const ID2D1Bitmap1 = extern struct {
    vtable: *const VTable,

    pub const VTable = extern struct {
        base: ID2D1Bitmap.VTable,
        GetColorContext: Slot,
        GetOptions: Slot,
        GetSurface: Slot,
        Map: Slot,
        Unmap: Slot,
    };

    pub inline fn image(self: *ID2D1Bitmap1) *ID2D1Image {
        return @ptrCast(self);
    }
};

pub const ID2D1Brush = extern struct {
    vtable: *const VTable,

    pub const VTable = extern struct {
        base: ID2D1Resource.VTable,
        SetOpacity: Slot,
        SetTransform: *const fn (*ID2D1Brush, *const D2D1_MATRIX_3X2_F) callconv(cc) void,
        GetOpacity: Slot,
        GetTransform: Slot,
    };
};

pub const ID2D1BitmapBrush = extern struct {
    vtable: *const VTable,

    pub const VTable = extern struct {
        base: ID2D1Brush.VTable,
        SetExtendModeX: Slot,
        SetExtendModeY: Slot,
        SetInterpolationMode: *const fn (*ID2D1BitmapBrush, D2D1_BITMAP_INTERPOLATION_MODE) callconv(cc) void,
        SetBitmap: Slot,
        GetExtendModeX: Slot,
        GetExtendModeY: Slot,
        GetInterpolationMode: Slot,
        GetBitmap: Slot,
    };

    pub inline fn brush(self: *ID2D1BitmapBrush) *ID2D1Brush {
        return @ptrCast(self);
    }
};

pub const ID2D1SolidColorBrush = extern struct {
    vtable: *const VTable,

    pub const VTable = extern struct {
        base: ID2D1Brush.VTable,
        SetColor: *const fn (*ID2D1SolidColorBrush, *const D2D1_COLOR_F) callconv(cc) void,
        GetColor: Slot,
    };

    pub inline fn brush(self: *ID2D1SolidColorBrush) *ID2D1Brush {
        return @ptrCast(self);
    }

    pub fn setColor(self: *ID2D1SolidColorBrush, color: D2D1_COLOR_F) void {
        self.vtable.SetColor(self, &color);
    }
};

pub const ID2D1StrokeStyle = extern struct {
    vtable: *const VTable,

    pub const VTable = extern struct {
        base: ID2D1Resource.VTable,
        GetStartCap: Slot,
        GetEndCap: Slot,
        GetDashCap: Slot,
        GetMiterLimit: Slot,
        GetLineJoin: Slot,
        GetDashOffset: Slot,
        GetDashStyle: Slot,
        GetDashesCount: Slot,
        GetDashes: Slot,
    };
};

pub const ID2D1RenderTarget = extern struct {
    vtable: *const VTable,

    pub const VTable = extern struct {
        base: ID2D1Resource.VTable,
        CreateBitmap: *const fn (
            *ID2D1RenderTarget,
            D2D1_SIZE_U,
            /// The pixels, copied, and the bytes from one row to the next.
            ?*const anyopaque,
            UINT,
            *const D2D1_BITMAP_PROPERTIES,
            *?*ID2D1Bitmap,
        ) callconv(cc) HRESULT,
        CreateBitmapFromWicBitmap: Slot,
        CreateSharedBitmap: Slot,
        CreateBitmapBrush: *const fn (
            *ID2D1RenderTarget,
            ?*ID2D1Bitmap,
            /// What lies beside the bitmap and between its pixels; null
            /// for its edge's colours, and LINEAR.
            ?*const anyopaque,
            /// Opacity and transform; null for 1 and none.
            ?*const anyopaque,
            *?*ID2D1BitmapBrush,
        ) callconv(cc) HRESULT,
        CreateSolidColorBrush: *const fn (
            *ID2D1RenderTarget,
            *const D2D1_COLOR_F,
            /// Opacity and transform; null for 1 and none.
            ?*const anyopaque,
            *?*ID2D1SolidColorBrush,
        ) callconv(cc) HRESULT,
        CreateGradientStopCollection: Slot,
        CreateLinearGradientBrush: Slot,
        CreateRadialGradientBrush: Slot,
        CreateCompatibleRenderTarget: Slot,
        CreateLayer: Slot,
        CreateMesh: Slot,
        DrawLine: *const fn (
            *ID2D1RenderTarget,
            D2D1_POINT_2F,
            D2D1_POINT_2F,
            *ID2D1Brush,
            /// The line's width.
            FLOAT,
            ?*ID2D1StrokeStyle,
        ) callconv(cc) void,
        DrawRectangle: Slot,
        FillRectangle: *const fn (*ID2D1RenderTarget, *const D2D1_RECT_F, *ID2D1Brush) callconv(cc) void,
        DrawRoundedRectangle: Slot,
        FillRoundedRectangle: *const fn (*ID2D1RenderTarget, *const D2D1_ROUNDED_RECT, *ID2D1Brush) callconv(cc) void,
        DrawEllipse: Slot,
        FillEllipse: *const fn (*ID2D1RenderTarget, *const D2D1_ELLIPSE, *ID2D1Brush) callconv(cc) void,
        DrawGeometry: Slot,
        FillGeometry: Slot,
        FillMesh: Slot,
        FillOpacityMask: Slot,
        DrawBitmap: Slot,
        DrawText: *const fn (
            *ID2D1RenderTarget,
            [*]const WCHAR,
            UINT,
            *dwrite.IDWriteTextFormat,
            *const D2D1_RECT_F,
            *ID2D1Brush,
            D2D1_DRAW_TEXT_OPTIONS,
            dwrite.DWRITE_MEASURING_MODE,
        ) callconv(cc) void,
        /// Where the layout's box begins.
        DrawTextLayout: *const fn (
            *ID2D1RenderTarget,
            D2D1_POINT_2F,
            *dwrite.IDWriteTextLayout,
            *ID2D1Brush,
            D2D1_DRAW_TEXT_OPTIONS,
        ) callconv(cc) void,
        DrawGlyphRun: Slot,
        SetTransform: Slot,
        GetTransform: Slot,
        SetAntialiasMode: Slot,
        GetAntialiasMode: Slot,
        SetTextAntialiasMode: *const fn (*ID2D1RenderTarget, D2D1_TEXT_ANTIALIAS_MODE) callconv(cc) void,
        GetTextAntialiasMode: Slot,
        SetTextRenderingParams: Slot,
        GetTextRenderingParams: Slot,
        SetTags: Slot,
        GetTags: Slot,
        PushLayer: Slot,
        PopLayer: Slot,
        Flush: Slot,
        SaveDrawingState: Slot,
        RestoreDrawingState: Slot,
        PushAxisAlignedClip: *const fn (*ID2D1RenderTarget, *const D2D1_RECT_F, D2D1_ANTIALIAS_MODE) callconv(cc) void,
        PopAxisAlignedClip: *const fn (*ID2D1RenderTarget) callconv(cc) void,
        Clear: *const fn (*ID2D1RenderTarget, ?*const D2D1_COLOR_F) callconv(cc) void,
        BeginDraw: *const fn (*ID2D1RenderTarget) callconv(cc) void,
        EndDraw: *const fn (*ID2D1RenderTarget, ?*D2D1_TAG, ?*D2D1_TAG) callconv(cc) HRESULT,
        GetPixelFormat: Slot,
        SetDpi: Slot,
        GetDpi: Slot,
        GetSize: Slot,
        GetPixelSize: Slot,
        GetMaximumBitmapSize: Slot,
        IsSupported: Slot,
    };
};

pub const ID2D1DeviceContext = extern struct {
    vtable: *const VTable,

    pub const VTable = extern struct {
        base: ID2D1RenderTarget.VTable,
        CreateBitmap: Slot,
        CreateBitmapFromWicBitmap: Slot,
        CreateColorContext: Slot,
        CreateColorContextFromFilename: Slot,
        CreateColorContextFromWicColorContext: Slot,
        CreateBitmapFromDxgiSurface: *const fn (
            *ID2D1DeviceContext,
            *dxgi.IDXGISurface,
            ?*const D2D1_BITMAP_PROPERTIES1,
            *?*ID2D1Bitmap1,
        ) callconv(cc) HRESULT,
        CreateEffect: Slot,
        CreateGradientStopCollection: Slot,
        CreateImageBrush: Slot,
        CreateBitmapBrush: Slot,
        CreateCommandList: Slot,
        IsDxgiFormatSupported: Slot,
        IsBufferPrecisionSupported: Slot,
        GetImageLocalBounds: Slot,
        GetImageWorldBounds: Slot,
        GetGlyphRunWorldBounds: Slot,
        GetDevice: Slot,
        SetTarget: *const fn (*ID2D1DeviceContext, ?*ID2D1Image) callconv(cc) void,
        GetTarget: Slot,
        SetRenderingControls: Slot,
        GetRenderingControls: Slot,
        SetPrimitiveBlend: Slot,
        GetPrimitiveBlend: Slot,
        SetUnitMode: Slot,
        GetUnitMode: Slot,
        DrawGlyphRun: Slot,
        DrawImage: Slot,
        DrawGdiMetafile: Slot,
        DrawBitmap: Slot,
        PushLayer: Slot,
        InvalidateEffectInputRectangle: Slot,
        GetEffectInvalidRectangleCount: Slot,
        GetEffectInvalidRectangles: Slot,
        GetEffectRequiredInputRectangles: Slot,
        FillOpacityMask: Slot,
    };

    pub inline fn target(self: *ID2D1DeviceContext) *ID2D1RenderTarget {
        return @ptrCast(self);
    }
};

pub const ID2D1Device = extern struct {
    vtable: *const VTable,

    pub const VTable = extern struct {
        base: ID2D1Resource.VTable,
        CreateDeviceContext: *const fn (*ID2D1Device, D2D1_DEVICE_CONTEXT_OPTIONS, *?*ID2D1DeviceContext) callconv(cc) HRESULT,
        CreatePrintControl: Slot,
        SetMaximumTextureMemory: Slot,
        GetMaximumTextureMemory: Slot,
        ClearResources: Slot,
    };
};

pub const ID2D1Factory = extern struct {
    vtable: *const VTable,

    pub const IID: GUID = GUID.parse("{06152247-6f50-465a-9245-118bfd3b6007}");

    pub const VTable = extern struct {
        base: IUnknown.VTable,
        ReloadSystemMetrics: Slot,
        GetDesktopDpi: Slot,
        CreateRectangleGeometry: Slot,
        CreateRoundedRectangleGeometry: Slot,
        CreateEllipseGeometry: Slot,
        CreateGeometryGroup: Slot,
        CreateTransformedGeometry: Slot,
        CreatePathGeometry: Slot,
        CreateStrokeStyle: *const fn (
            *ID2D1Factory,
            *const D2D1_STROKE_STYLE_PROPERTIES,
            /// The dashes of a CUSTOM style, and how many.
            ?[*]const FLOAT,
            UINT,
            *?*ID2D1StrokeStyle,
        ) callconv(cc) HRESULT,
        CreateDrawingStateBlock: Slot,
        CreateWicBitmapRenderTarget: Slot,
        CreateHwndRenderTarget: Slot,
        CreateDxgiSurfaceRenderTarget: Slot,
        CreateDCRenderTarget: Slot,
    };
};

pub const ID2D1Factory1 = extern struct {
    vtable: *const VTable,

    pub const IID: GUID = GUID.parse("{bb12d362-daee-4b9a-aa1d-14ba401cfa1f}");

    pub const VTable = extern struct {
        base: ID2D1Factory.VTable,
        CreateDevice: *const fn (*ID2D1Factory1, *dxgi.IDXGIDevice, *?*ID2D1Device) callconv(cc) HRESULT,
        CreateStrokeStyle: Slot,
        CreatePathGeometry: Slot,
        CreateDrawingStateBlock: Slot,
        CreateGdiMetafile: Slot,
        RegisterEffectFromStream: Slot,
        RegisterEffectFromString: Slot,
        UnregisterEffect: Slot,
        GetRegisteredEffects: Slot,
        GetEffectProperties: Slot,
    };

    pub inline fn factory(self: *ID2D1Factory1) *ID2D1Factory {
        return @ptrCast(self);
    }
};

/// D2D1CreateFactory from d2d1.dll, resolved at run time like
/// DCompositionCreateDevice: only a window that shows a control needs it.
pub const D2D1CreateFactoryFn = *const fn (
    factory_type: D2D1_FACTORY_TYPE,
    iid: com.REFIID,
    options: ?*const D2D1_FACTORY_OPTIONS,
    factory: *?*anyopaque,
) callconv(cc) HRESULT;

test "d2d1: vtable slot counts" {
    const testing = std.testing;
    const p = @sizeOf(usize);
    try testing.expectEqual(4 * p, @sizeOf(ID2D1Resource.VTable));
    try testing.expectEqual(4 * p, @sizeOf(ID2D1Image.VTable));
    try testing.expectEqual(11 * p, @sizeOf(ID2D1Bitmap.VTable));
    try testing.expectEqual(16 * p, @sizeOf(ID2D1Bitmap1.VTable));
    try testing.expectEqual(8 * p, @sizeOf(ID2D1Brush.VTable));
    try testing.expectEqual(16 * p, @sizeOf(ID2D1BitmapBrush.VTable));
    try testing.expectEqual(10 * p, @sizeOf(ID2D1SolidColorBrush.VTable));
    try testing.expectEqual(13 * p, @sizeOf(ID2D1StrokeStyle.VTable));
    try testing.expectEqual(57 * p, @sizeOf(ID2D1RenderTarget.VTable));
    try testing.expectEqual(92 * p, @sizeOf(ID2D1DeviceContext.VTable));
    try testing.expectEqual(9 * p, @sizeOf(ID2D1Device.VTable));
    try testing.expectEqual(17 * p, @sizeOf(ID2D1Factory.VTable));
    try testing.expectEqual(27 * p, @sizeOf(ID2D1Factory1.VTable));
}

test "d2d1: typed slot indices" {
    // A typed slot that drifted by one would still pass the size test.
    const testing = std.testing;
    const p = @sizeOf(usize);
    try testing.expectEqual(5 * p, @offsetOf(ID2D1Brush.VTable, "SetTransform"));
    try testing.expectEqual(10 * p, @offsetOf(ID2D1BitmapBrush.VTable, "SetInterpolationMode"));
    try testing.expectEqual(8 * p, @offsetOf(ID2D1SolidColorBrush.VTable, "SetColor"));
    try testing.expectEqual(4 * p, @offsetOf(ID2D1RenderTarget.VTable, "CreateBitmap"));
    try testing.expectEqual(7 * p, @offsetOf(ID2D1RenderTarget.VTable, "CreateBitmapBrush"));
    try testing.expectEqual(8 * p, @offsetOf(ID2D1RenderTarget.VTable, "CreateSolidColorBrush"));
    try testing.expectEqual(15 * p, @offsetOf(ID2D1RenderTarget.VTable, "DrawLine"));
    try testing.expectEqual(17 * p, @offsetOf(ID2D1RenderTarget.VTable, "FillRectangle"));
    try testing.expectEqual(19 * p, @offsetOf(ID2D1RenderTarget.VTable, "FillRoundedRectangle"));
    try testing.expectEqual(21 * p, @offsetOf(ID2D1RenderTarget.VTable, "FillEllipse"));
    try testing.expectEqual(27 * p, @offsetOf(ID2D1RenderTarget.VTable, "DrawText"));
    try testing.expectEqual(28 * p, @offsetOf(ID2D1RenderTarget.VTable, "DrawTextLayout"));
    try testing.expectEqual(34 * p, @offsetOf(ID2D1RenderTarget.VTable, "SetTextAntialiasMode"));
    try testing.expectEqual(45 * p, @offsetOf(ID2D1RenderTarget.VTable, "PushAxisAlignedClip"));
    try testing.expectEqual(46 * p, @offsetOf(ID2D1RenderTarget.VTable, "PopAxisAlignedClip"));
    try testing.expectEqual(47 * p, @offsetOf(ID2D1RenderTarget.VTable, "Clear"));
    try testing.expectEqual(48 * p, @offsetOf(ID2D1RenderTarget.VTable, "BeginDraw"));
    try testing.expectEqual(49 * p, @offsetOf(ID2D1RenderTarget.VTable, "EndDraw"));
    try testing.expectEqual(62 * p, @offsetOf(ID2D1DeviceContext.VTable, "CreateBitmapFromDxgiSurface"));
    try testing.expectEqual(74 * p, @offsetOf(ID2D1DeviceContext.VTable, "SetTarget"));
    try testing.expectEqual(4 * p, @offsetOf(ID2D1Device.VTable, "CreateDeviceContext"));
    try testing.expectEqual(11 * p, @offsetOf(ID2D1Factory.VTable, "CreateStrokeStyle"));
    try testing.expectEqual(17 * p, @offsetOf(ID2D1Factory1.VTable, "CreateDevice"));
}

test "d2d1: struct sizes" {
    const testing = std.testing;
    try testing.expectEqual(4, @sizeOf(D2D1_FACTORY_OPTIONS));
    try testing.expectEqual(16, @sizeOf(D2D1_COLOR_F));
    try testing.expectEqual(16, @sizeOf(D2D1_RECT_F));
    try testing.expectEqual(24, @sizeOf(D2D1_ROUNDED_RECT));
    try testing.expectEqual(16, @sizeOf(D2D1_ELLIPSE));
    try testing.expectEqual(28, @sizeOf(D2D1_STROKE_STYLE_PROPERTIES));
    try testing.expectEqual(8, @sizeOf(D2D1_SIZE_U));
    try testing.expectEqual(24, @sizeOf(D2D1_MATRIX_3X2_F));
    try testing.expectEqual(16, @sizeOf(D2D1_BITMAP_PROPERTIES));
    try testing.expectEqual(24 + @sizeOf(usize), @sizeOf(D2D1_BITMAP_PROPERTIES1));
}
