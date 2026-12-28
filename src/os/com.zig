//! The part of COM that every hand-written binding in this tree repeats:
//! HRESULT and its common values, IUnknown, and the helpers that reach an
//! object through it. The D3D11 renderer's bindings (renderer/d3d11/api.zig)
//! and the DirectWrite font backend's (font/directwrite/api.zig) re-export
//! these under the names they had when each held its own copy, so a caller
//! of either still writes `api.release(x)`.
//!
//! Nothing here calls into Windows by name: these are types, constants and
//! calls through an object's own vtable, so the file compiles on any host
//! and the bindings' layout tests analyze it there. The comparison with
//! the Windows headers (src/os/com_abi.zig) runs in a MinGW Windows test
//! build only.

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
pub const E_NOINTERFACE: HRESULT = @bitCast(@as(u32, 0x80004002));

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

/// What every Windows Runtime interface starts with. No binding here calls
/// its own three methods.
pub const IInspectable = extern struct {
    vtable: *const VTable,

    pub const VTable = extern struct {
        base: IUnknown.VTable,
        GetIids: Slot,
        GetRuntimeClassName: Slot,
        GetTrustLevel: Slot,
    };
};

/// A COM object for the tests below: counts its references and answers
/// QueryInterface as `answer` says.
const TestObject = extern struct {
    vtable: *const IUnknown.VTable = &.{
        .QueryInterface = queryInterfaceFn,
        .AddRef = addRefFn,
        .Release = releaseFn,
    },
    refs: ULONG = 1,
    answer: Answer = .itself,
    asked: GUID = std.mem.zeroes(GUID),

    const IID: GUID = GUID.parse("{5b0d3235-4dba-4d44-865e-8f1d0e4fd04d}");

    const Answer = enum(c_int) { itself, fails, succeeds_with_nothing };

    fn queryInterfaceFn(u: *IUnknown, iid: REFIID, out: *?*anyopaque) callconv(cc) HRESULT {
        const self: *TestObject = @ptrCast(u);
        self.asked = iid.*;
        switch (self.answer) {
            .itself => {
                self.refs += 1;
                out.* = self;
                return S_OK;
            },
            // A pointer left behind by a failing call is not an object.
            .fails => {
                out.* = self;
                return E_FAIL;
            },
            .succeeds_with_nothing => {
                out.* = null;
                return S_OK;
            },
        }
    }

    fn addRefFn(u: *IUnknown) callconv(cc) ULONG {
        const self: *TestObject = @ptrCast(u);
        self.refs += 1;
        return self.refs;
    }

    fn releaseFn(u: *IUnknown) callconv(cc) ULONG {
        const self: *TestObject = @ptrCast(u);
        self.refs -= 1;
        return self.refs;
    }
};

test "com: addRef takes a reference and release drops one" {
    const testing = std.testing;
    var obj: TestObject = .{};
    addRef(&obj);
    try testing.expectEqual(2, obj.refs);
    release(&obj);
    release(&obj);
    try testing.expectEqual(0, obj.refs);
}

test "com: queryInterface asks for the type's IID and gives no object on failure" {
    const testing = std.testing;
    var obj: TestObject = .{};

    const got = try queryInterface(&obj, TestObject);
    try testing.expectEqual(&obj, got);
    try testing.expectEqual(2, obj.refs);
    try testing.expectEqual(TestObject.IID, obj.asked);

    obj.answer = .fails;
    try testing.expectError(error.QueryInterfaceFailed, queryInterface(&obj, TestObject));
    obj.answer = .succeeds_with_nothing;
    try testing.expectError(error.QueryInterfaceFailed, queryInterface(&obj, TestObject));
}

test "com: succeeded and failed split at zero" {
    const testing = std.testing;
    try testing.expect(succeeded(S_OK) and succeeded(S_FALSE));
    try testing.expect(!failed(S_OK) and !failed(S_FALSE));
    try testing.expect(failed(E_FAIL) and !succeeded(E_FAIL));
}

test "com: values match the Windows headers" {
    // The translated headers exist only in a MinGW Windows test build.
    if (comptime !builtin.target.isMinGW()) return error.SkipZigTest;
    const testing = std.testing;
    const c = @import("windows-com-h");
    // The headers' values are C longs or unsigned longs by macro; compare
    // their 32 bits.
    inline for (.{ "S_OK", "S_FALSE", "E_FAIL", "E_INVALIDARG", "E_NOTIMPL", "E_NOINTERFACE" }) |name| {
        const want: u32 = @truncate(@as(u64, @bitCast(@as(i64, @field(c, name)))));
        try testing.expectEqual(want, @as(u32, @bitCast(@field(@This(), name))));
    }
    // IID_IUnknown as the system's own uuid library has it.
    try testing.expect(std.mem.eql(u8, std.mem.asBytes(&c.IID_IUnknown), std.mem.asBytes(&IID_IUnknown)));
}
