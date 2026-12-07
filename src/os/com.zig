//! The part of COM that every hand-written binding in this tree repeats:
//! HRESULT and its common values, IUnknown, and the helpers that reach an
//! object through it. The D3D11 renderer's bindings (renderer/d3d11/api.zig)
//! and the DirectWrite font backend's (font/directwrite/api.zig) re-export
//! these under the names they had when each held its own copy, so a caller
//! of either still writes `api.release(x)`.
//!
//! Nothing here calls into Windows by name: these are types, constants and
//! calls through an object's own vtable, so the file compiles and its
//! layout can be checked on any host (src/os/com_abi.zig).

const std = @import("std");
const builtin = @import("builtin");

/// The calling convention of every COM method: the platform convention on
/// Windows (stdcall on x86, the C convention on x86_64 and aarch64). On
/// other hosts the Windows convention is not compilable, so the C
/// convention stands in: the layout tests analyze these types there, and
/// tests call their fakes through it.
pub const cc: std.lang.CallingConvention = if (builtin.target.os.tag == .windows) .winapi else .c;

pub const ULONG = u32;
pub const GUID = std.os.windows.GUID;
pub const REFIID = *const GUID;

/// A Windows LONG, 32 bits on every Windows target. Spelled as i32 rather
/// than c_long so the constants below mean the same thing when the tests
/// run on a host where c_long is 64 bits.
pub const HRESULT = i32;

pub inline fn succeeded(hr: HRESULT) bool {
    return hr >= 0;
}

pub inline fn failed(hr: HRESULT) bool {
    return hr < 0;
}

pub const S_OK: HRESULT = 0;
pub const S_FALSE: HRESULT = 1;
pub const E_FAIL: HRESULT = @bitCast(@as(u32, 0x80004005));
pub const E_INVALIDARG: HRESULT = @bitCast(@as(u32, 0x80070057));
pub const E_NOTIMPL: HRESULT = @bitCast(@as(u32, 0x80004001));

/// The one GUID every COM header agrees on.
pub const IID_IUnknown: GUID = GUID.parse("{00000000-0000-0000-C000-000000000046}");

/// Any COM object pointer viewed through its IUnknown prefix.
pub inline fn unknown(obj: anytype) *IUnknown {
    return @ptrCast(obj);
}

/// Drops one reference. COM returns the remaining count, which nothing
/// here needs.
pub fn release(obj: anytype) void {
    const u = unknown(obj);
    _ = u.vtable.Release(u);
}

/// Takes one reference, for a pointer that is stored beyond the call that
/// produced it.
pub fn addRef(obj: anytype) void {
    const u = unknown(obj);
    _ = u.vtable.AddRef(u);
}

pub const QueryInterfaceError = error{QueryInterfaceFailed};

/// QueryInterface for `T`, which must carry its IID as `T.IID`. The
/// returned reference is owned by the caller.
pub fn queryInterface(obj: anytype, comptime T: type) QueryInterfaceError!*T {
    const u = unknown(obj);
    var out: ?*anyopaque = null;
    if (failed(u.vtable.QueryInterface(u, &T.IID, &out))) return error.QueryInterfaceFailed;
    return @ptrCast(@alignCast(out orelse return error.QueryInterfaceFailed));
}

/// An untyped vtable slot: a method the bindings never call, which has to
/// be there so the slots after it keep their index.
pub const Slot = *const anyopaque;

pub const IUnknown = extern struct {
    vtable: *const VTable,

    pub const IID = IID_IUnknown;

    pub const VTable = extern struct {
        QueryInterface: *const fn (*IUnknown, REFIID, *?*anyopaque) callconv(cc) HRESULT,
        AddRef: *const fn (*IUnknown) callconv(cc) ULONG,
        Release: *const fn (*IUnknown) callconv(cc) ULONG,
    };
};
