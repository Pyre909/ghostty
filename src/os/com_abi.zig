//! Checks hand-written COM and Win32 declarations against the Windows SDK
//! headers.
//!
//! The Windows code declares the COM interfaces it calls as Zig vtable
//! structs, copied by hand from the mingw headers Zig ships. A slot dropped,
//! shuffled or given the wrong signature still compiles, and the first sign
//! of it is a call into the wrong function on a Windows machine. This file
//! compares those declarations, at compile time, with translate-c's
//! translation of the same headers, which a Windows test build imports as
//! `windows-com-h` (see `src/build/c_deps.zig`).
//!
//! For a vtable the check flattens both sides (a Zig vtable embeds its
//! parent's as a `base` field; the C one lists every slot, or in Direct2D's
//! headers embeds its parent's as `Base`) and requires the
//! same number of slots, with the same name at each index. A slot the Zig
//! side types must also take the same parameters and return the same type,
//! compared by shape:
//!
//!   - integers by width and signedness, and an enum by width only
//!     (translate-c makes every C enum a plain integer, signed or not),
//!   - pointers by depth, constness and what they point at, named structs
//!     and interfaces by name, so a pointer to the wrong interface or
//!     struct fails; a `void` pointer on either side matches a pointer to
//!     anything but another pointer,
//!   - structs passed by value by name.
//!
//! The first parameter, the object itself, must be a single pointer, to any
//! type: an implementation names its own type there. An untyped slot is
//! checked by name and index only.
//!
//! For a struct the check requires the same size and alignment, and the
//! same fields: the same names, offsets and sizes, and types of the same
//! shape. A field whose name the header lacks is compared with the one in
//! its place. Where the header has an anonymous union, each member the Zig
//! side declares in its place must be one of the union's.
//!
//! A plain function is compared as a typed slot is, its first parameter
//! included, and must be called the same way. A whole-number constant must
//! have the value the headers give its name, and an enum's fields the
//! values of the header's names for them. The type of a function pointer is
//! compared as the function is: one that ends in `Fn` with the function
//! named before that, and any other with the header's type of its name.
//!
//! What it cannot see: two parameters of the same shape swapped, the
//! signature of a function pointer whose type has no public name (a
//! parameter or a field is compared as a pointer to some function), interface
//! ids, constants of other types (a string, a handle made of a number),
//! declarations private to their file, and mistakes in the headers
//! themselves.
//!
//! `mismatches` only reads types, so it runs for any target; the self tests
//! below check it on hand-made "C" declarations. Against the real headers it
//! must run for a Windows target, since a C `long` is 64 bits elsewhere:
//! `expectMatch` runs it from tests that a MinGW Windows test build
//! compiles, and a mismatch fails that build. A test filter that leaves
//! those tests out skips the check; to run only it:
//!
//!     zig build test -Dtarget=x86_64-windows-gnu -Dapp-runtime=windows \
//!       -Demit-test-exe=true -Dtest-filter="the Windows headers"
//!
//! On a host other than Windows the build then stops at running the tests,
//! once they have compiled.
const std = @import("std");

/// A Zig declaration and the name of its C counterpart: for an interface,
/// the C interface name (`ID3D11Device`, compared with `ID3D11DeviceVtbl`);
/// for a struct, the C typedef name.
pub const Entry = struct {
    zig: type,
    c: []const u8,
};

/// Every mismatch between `entries` and the translated headers `c`, one per
/// line, or an empty string. Each line names the Zig type and the C one.
pub fn mismatches(comptime c: type, comptime entries: []const Entry) []const u8 {
    @setEvalBranchQuota(2_000_000);
    comptime var out: []const u8 = "";
    inline for (entries) |e| {
        if (@hasDecl(e.zig, "VTable")) {
            out = out ++ checkVTable(c, e.zig, e.c);
        } else {
            out = out ++ checkStruct(c, e.zig, e.c);
        }
    }
    return out;
}

/// Fails compilation, naming each mismatch, if `entries` differ from the
/// translated headers. Only a MinGW Windows test build has the headers, as
/// the `windows-com-h` module, so a test calls this after skipping other
/// targets.
pub fn expectMatch(comptime entries: []const Entry) void {
    comptime {
        const found = mismatches(@import("windows-com-h"), entries);
        if (found.len != 0) @compileError("COM declarations differ from the headers:\n" ++ found);
    }
}

/// An entry for every public declaration of `M` that the headers could
/// declare: each interface (a struct with a `VTable`, extern or not, so
/// that one declared without `extern` is reported rather than skipped) and
/// each other extern struct, under its own name, less the names in `skip`.
/// Listing a module this way means a declaration added to it later is
/// checked too. Private declarations are not seen.
pub fn entriesOf(comptime M: type, comptime skip: []const []const u8) []const Entry {
    @setEvalBranchQuota(200_000);
    comptime var out: []const Entry = &.{};
    decls: inline for (@typeInfo(M).@"struct".decl_names) |name| {
        inline for (skip) |s| if (comptime std.mem.eql(u8, s, name)) continue :decls;
        if (@TypeOf(@field(M, name)) != type) continue;
        const T = @field(M, name);
        if (@typeInfo(T) != .@"struct") continue;
        if (@typeInfo(T).@"struct".layout != .@"extern" and !@hasDecl(T, "VTable")) continue;
        out = out ++ [_]Entry{.{ .zig = T, .c = name }};
    }
    // A module listed by mistake, or whose declarations went private,
    // would otherwise be checked by nobody.
    if (out.len == 0) @compileError(@typeName(M) ++ " has no public interface or extern struct to check");
    return out;
}

/// As `expectMatch`, for the interfaces and structs of `M` (`entriesOf`),
/// with the lines that `known` lists, as `expectDecls` takes them. A struct
/// of std's that `M` gives a second name is checked too, as `M`'s users hand
/// it to Windows all the same. (Not so an enum of std's: std names the
/// values in its own way.)
pub fn expectStructs(comptime M: type, comptime known: []const []const u8) void {
    comptime {
        const found = notKnown(mismatches(@import("windows-com-h"), entriesOf(M, &.{})), known);
        if (found.len != 0) @compileError(@typeName(M) ++ "'s structs differ from the headers:\n" ++ found);
    }
}

/// Fails compilation, naming each difference, unless the plain declarations
/// of `M` differ from the translated headers in exactly the lines `known`
/// lists: what the headers lack, and what is declared otherwise on purpose.
/// Whole lines, so that the rest of a function listed for one parameter is
/// still checked, and so that a line no longer true is reported as well. As
/// with `expectMatch`, only a MinGW Windows test build can call this.
pub fn expectDecls(comptime M: type, comptime known: []const []const u8) void {
    comptime {
        const found = notKnown(declMismatches(@import("windows-com-h"), M), known);
        if (found.len != 0) @compileError(@typeName(M) ++ " differs from the headers:\n" ++ found);
    }
}

/// Every way the plain public declarations of `M` differ from the
/// translated headers `c`, one per line, or an empty string: its functions
/// with a calling convention other than Zig's own, the types of pointers to
/// such functions, its whole-number constants, and the enums declared in it.
/// A type of pointers to functions that is named as a Windows function's is
/// checked whatever its convention, which is easily left out of one. A name
/// the headers do not declare is a line too. Interfaces and structs are
/// `entriesOf`'s.
pub fn declMismatches(comptime c: type, comptime M: type) []const u8 {
    @setEvalBranchQuota(10_000_000);
    comptime var out: []const u8 = "";
    comptime var checked: usize = 0;
    inline for (@typeInfo(M).@"struct".decl_names) |name| {
        // A `var` has no value to compare, and is nothing of the headers'.
        if (!@typeInfo(@TypeOf(&@field(M, name))).pointer.attrs.@"const") continue;
        const value = @field(M, name);
        switch (@typeInfo(@TypeOf(value))) {
            .@"fn" => |f| if (foreign(f)) {
                checked += 1;
                out = out ++ checkFunction(c, name, name, f);
            },
            .int, .comptime_int => {
                checked += 1;
                out = out ++ checkConstant(c, name, name, value);
            },
            .type => if (@typeInfo(value) == .@"enum" and declaredIn(M, value)) {
                checked += 1;
                out = out ++ checkEnum(c, name, value);
            } else if (fnOf(value)) |f| {
                // Ours for a function looked up at run time, or the headers'
                // own for one that Windows calls (WNDPROC).
                const looked_up = std.mem.cutSuffix(u8, name, "Fn");
                if (foreign(f) or looked_up != null or @hasDecl(c, name)) {
                    checked += 1;
                    out = out ++ checkFunction(c, name, looked_up orelse name, f);
                }
            },
            else => {},
        }
    }
    // As in `entriesOf`: a module that offers nothing is checked by nobody.
    if (checked == 0) @compileError(@typeName(M) ++ " has no public function, constant or enum to check");
    return out;
}

/// Whether the type `T` is declared in `M`, not another file's under a
/// second name. Type names leave out the package, so std's `os/windows.zig`
/// and ours give the same ones: what std has by that name is std's.
fn declaredIn(comptime M: type, comptime T: type) bool {
    const name = @typeName(T);
    const prefix = @typeName(M) ++ ".";
    if (!std.mem.startsWith(u8, name, prefix)) return false;
    const rest = name[prefix.len..];
    // Nested deeper: std's own `ntstatus.NTSTATUS`, for one.
    if (std.mem.indexOfScalar(u8, rest, '.') != null) return false;
    const theirs = std.os.windows;
    return !(@hasDecl(theirs, rest) and @TypeOf(@field(theirs, rest)) == type and @field(theirs, rest) == T);
}

/// Whether a function is called as another language's, not as Zig's own.
fn foreign(comptime f: std.lang.Type.Fn) bool {
    return f.attrs.@"callconv" != .auto and f.attrs.@"callconv" != .@"inline";
}

/// The function that `T` is, or that a pointer of that type points at.
fn fnOf(comptime T: type) ?std.lang.Type.Fn {
    return switch (@typeInfo(T)) {
        .@"fn" => |f| f,
        .optional => |o| fnOf(o.child),
        .pointer => |p| if (@typeInfo(p.child) == .@"fn") @typeInfo(p.child).@"fn" else null,
        else => null,
    };
}

/// `label` is the Zig side's name for the lines, `name` the headers', of a
/// function or of a type of pointers to one.
fn checkFunction(
    comptime c: type,
    comptime label: []const u8,
    comptime name: []const u8,
    comptime zf: std.lang.Type.Fn,
) []const u8 {
    if (!@hasDecl(c, name)) return label ++ ": the headers have none\n";
    const C = @TypeOf(@field(c, name));
    const cf = fnOf(if (C == type) @field(c, name) else C) orelse
        return label ++ ": the headers' is no function\n";
    const z_conv = @tagName(zf.attrs.@"callconv");
    const c_conv = @tagName(cf.attrs.@"callconv");
    comptime var out: []const u8 = "";
    if (!std.mem.eql(u8, z_conv, c_conv))
        out = out ++ label ++ ": called as " ++ z_conv ++ ", the header's as " ++ c_conv ++ "\n";
    if (zf.attrs.varargs != cf.attrs.varargs)
        out = out ++ label ++ ": only one side takes further arguments\n";
    return out ++ checkFn(c, "", label, zf, cf, false);
}

/// `label` is the Zig side's name for the line, `name` the headers'.
fn checkConstant(
    comptime c: type,
    comptime label: []const u8,
    comptime name: []const u8,
    comptime value: anytype,
) []const u8 {
    if (!@hasDecl(c, name)) return label ++ ": the headers have none\n";
    const h = @field(c, name);
    switch (@typeInfo(@TypeOf(h))) {
        .int, .comptime_int => {},
        else => return label ++ ": the headers' is no whole number\n",
    }
    // Only two constants of 32 bits or fewer can be equal by their bits
    // alone: a `usize` of 0xFFFFFFFF is not a header's -1, and neither is a
    // `u32` of it a -1 of 64 bits.
    const by_bits = narrow(@TypeOf(value)) and narrow(@TypeOf(h));
    if (@as(i128, value) == @as(i128, h) or (by_bits and sameBits(value, h))) return "";
    return std.fmt.comptimePrint("{s}: {d}, the header's is {d}\n", .{ label, value, h });
}

/// Whether a constant of type `T` has 32 bits or fewer wherever it is used.
/// One without a type takes the width of each place that uses it.
fn narrow(comptime T: type) bool {
    return T != comptime_int and @typeInfo(T).int.bits <= 32;
}

/// Whether two constants, each of 32 bits or fewer, are the same 32 bits: a
/// macro gives an HRESULT or a DWORD of all ones as a signed or an unsigned
/// long as it happens to be written, and either reaches the call as those
/// bits.
fn sameBits(comptime a: i128, comptime b: i128) bool {
    return @as(u32, @truncate(@as(u128, @bitCast(a)))) == @as(u32, @truncate(@as(u128, @bitCast(b))));
}

/// The headers name an enum's values with the enum's name before them
/// (`DXGI_SCALING_NONE`), with that name less its last word
/// (`D3D11_CULL_NONE` of `D3D11_CULL_MODE`), or without it
/// (`FileDispositionInfo`).
fn checkEnum(comptime c: type, comptime name: []const u8, comptime E: type) []const u8 {
    comptime var out: []const u8 = "";
    const info = @typeInfo(E).@"enum";
    inline for (info.field_names, info.field_values) |field, value| {
        const long = name ++ "_" ++ field;
        const short = name[0 .. std.mem.lastIndexOfScalar(u8, name, '_') orelse name.len] ++ "_" ++ field;
        const theirs = if (@hasDecl(c, long)) long else if (@hasDecl(c, short)) short else field;
        // As wide as the enum is: `field_values` has them without a type.
        out = out ++ checkConstant(c, name ++ "." ++ field, theirs, @as(info.tag_type, value));
    }
    return out;
}

/// The lines of `found` that are not in `known`, and those of `known` that
/// are not in `found`.
fn notKnown(comptime found: []const u8, comptime known: []const []const u8) []const u8 {
    @setEvalBranchQuota(10_000_000);
    comptime var out: []const u8 = "";
    comptime var seen: [known.len]bool = @splat(false);
    comptime var lines = std.mem.tokenizeScalar(u8, found, '\n');
    inline while (lines.next()) |line| {
        inline for (known, 0..) |k, i| {
            if (comptime std.mem.eql(u8, k, line)) {
                seen[i] = true;
                break;
            }
        } else out = out ++ line ++ "\n";
    }
    inline for (known, seen) |k, s| if (!s) {
        out = out ++ "listed as a known difference, but no longer one: " ++ k ++ "\n";
    };
    return out;
}

/// A vtable slot: its name and its type.
const SlotInfo = struct {
    name: []const u8,
    T: type,
};

/// The slots of a vtable, its parents' first. A Zig vtable embeds its
/// parent's as a leading `base` field; a C one is already flat, except in
/// Direct2D's headers, which embed the parent's as `Base`.
fn flatten(comptime V: type) []const SlotInfo {
    const info = @typeInfo(V).@"struct";
    comptime var out: []const SlotInfo = &.{};
    inline for (info.field_names, info.field_types) |name, T| {
        if ((std.mem.eql(u8, name, "base") or std.mem.eql(u8, name, "Base")) and
            @typeInfo(T) == .@"struct")
        {
            out = out ++ flatten(T);
        } else {
            out = out ++ [_]SlotInfo{.{ .name = name, .T = T }};
        }
    }
    return out;
}

fn checkVTable(comptime c: type, comptime Z: type, comptime c_name: []const u8) []const u8 {
    const vtbl_name = c_name ++ "Vtbl";
    if (!@hasDecl(c, vtbl_name)) return lineFor(Z, c_name, "the header has no " ++ vtbl_name);
    const zs = flatten(Z.VTable);
    const cs = flatten(@field(c, vtbl_name));
    comptime var out: []const u8 = "";
    // Without extern layout, Zig may reorder the fields, and the vtable
    // pointer need not come first nor the slots in their written order.
    if (@typeInfo(Z).@"struct".layout != .@"extern")
        out = out ++ lineFor(Z, c_name, "the interface is not extern");
    if (@typeInfo(Z.VTable).@"struct".layout != .@"extern")
        out = out ++ lineFor(Z, c_name, "the vtable is not extern");
    if (zs.len != cs.len) out = out ++ lineFor(Z, c_name, std.fmt.comptimePrint(
        "{d} slots, the header has {d}",
        .{ zs.len, cs.len },
    ));

    // Over the slots both sides have, so that a dropped or added slot is
    // named by the first one it displaces.
    inline for (0..@min(zs.len, cs.len)) |i| {
        const z = zs[i];
        const h = cs[i];
        if (!sameSlotName(c, z.name, h.name)) {
            out = out ++ lineFor(Z, c_name, std.fmt.comptimePrint(
                "slot {d} is {s}, the header's is {s}",
                .{ i, z.name, h.name },
            ));
        } else if (z.T != *const anyopaque) {
            out = out ++ checkSlot(c, Z, c_name, z.name, z.T, h.T);
        }
    }
    return out;
}

/// Whether a Zig slot's name is the header's. Two habits of the headers
/// are allowed for: mingw prefixes an overloaded method's slot with its
/// interface (`IDWriteFactory1_CreateCustomRenderingParams`), and a method
/// that shares a Win32 function's name gets windows.h's ANSI rename
/// (`GetMessage` is `GetMessageA`), as the translation leaves UNICODE
/// undefined. The prefix must name an interface the headers declare.
fn sameSlotName(comptime c: type, comptime z: []const u8, comptime h: []const u8) bool {
    if (std.mem.eql(u8, z, h)) return true;
    if (h.len == z.len + 1 and std.mem.startsWith(u8, h, z) and h[z.len] == 'A') return true;
    if (h[0] == 'I') if (std.mem.indexOfScalar(u8, h, '_')) |i| {
        return std.mem.eql(u8, h[i + 1 ..], z) and @hasDecl(c, h[0..i] ++ "Vtbl");
    };
    return false;
}

/// Whether a shape is exactly one pointer, to anything that is not itself
/// a pointer.
fn onePointer(comptime s: []const u8) bool {
    const rest = if (std.mem.startsWith(u8, s, "*const "))
        s["*const ".len..]
    else if (s[0] == '*')
        s[1..]
    else
        return false;
    return rest.len == 0 or rest[0] != '*';
}

/// The function type behind a slot: `*const fn` on the Zig side,
/// `?*const fn` in translate-c's.
fn slotFn(comptime T: type) ?std.lang.Type.Fn {
    const P = switch (@typeInfo(T)) {
        .optional => |o| o.child,
        else => T,
    };
    return switch (@typeInfo(P)) {
        .pointer => |p| switch (@typeInfo(p.child)) {
            .@"fn" => |f| f,
            else => null,
        },
        else => null,
    };
}

fn checkSlot(
    comptime c: type,
    comptime Z: type,
    comptime c_name: []const u8,
    comptime slot: []const u8,
    comptime ZT: type,
    comptime CT: type,
) []const u8 {
    const zf = slotFn(ZT) orelse return lineFor(Z, c_name, slot ++ ": not a function pointer");
    const cf = slotFn(CT) orelse return lineFor(Z, c_name, slot ++ ": the header's is not a function pointer");
    return checkFn(c, bareName(Z) ++ " (" ++ c_name ++ "): ", slot, zf, cf, true);
}

/// Compares two functions' parameters and what they return. Each line
/// begins with `owner` and `slot`.
fn checkFn(
    comptime c: type,
    comptime owner: []const u8,
    comptime slot: []const u8,
    comptime zf: std.lang.Type.Fn,
    comptime cf: std.lang.Type.Fn,
    /// Whether the first parameter is the object a method is called on.
    comptime method: bool,
) []const u8 {
    if (zf.param_types.len != cf.param_types.len) return owner ++ std.fmt.comptimePrint(
        "{s}: {d} parameters, the header has {d}\n",
        .{ slot, zf.param_types.len, cf.param_types.len },
    );

    comptime var out: []const u8 = "";
    inline for (zf.param_types, cf.param_types, 0..) |zp, cp, i| {
        const zs = shape(c, zp.?);
        const cs = shape(c, cp.?);
        // The object itself: an implementation names its own type, so
        // only the single pointer is compared.
        const same = if (method and i == 0)
            onePointer(zs) and onePointer(cs)
        else
            shapesMatch(zs, cs, false);
        if (!same) out = out ++ owner ++ std.fmt.comptimePrint(
            "{s}: parameter {d} is {s}, the header's is {s}\n",
            .{ slot, i, zs, cs },
        );
    }
    const zr = shape(c, zf.return_type.?);
    const cr = shape(c, cf.return_type.?);
    if (!shapesMatch(zr, cr, false)) out = out ++ owner ++ std.fmt.comptimePrint(
        "{s}: returns {s}, the header's returns {s}\n",
        .{ slot, zr, cr },
    );
    return out;
}

fn checkStruct(comptime c: type, comptime Z: type, comptime c_name: []const u8) []const u8 {
    if (!@hasDecl(c, c_name)) return lineFor(Z, c_name, "the header has no " ++ c_name);
    const C = @field(c, c_name);
    comptime var out: []const u8 = "";
    if (@sizeOf(Z) != @sizeOf(C) or @alignOf(Z) != @alignOf(C)) {
        out = out ++ lineFor(Z, c_name, std.fmt.comptimePrint(
            "size {d} align {d}, the header's size {d} align {d}",
            .{ @sizeOf(Z), @alignOf(Z), @sizeOf(C), @alignOf(C) },
        ));
    }
    const zi = @typeInfo(Z).@"struct";
    const ci = @typeInfo(C).@"struct";
    if (zi.field_names.len != ci.field_names.len) out = out ++ lineFor(Z, c_name, std.fmt.comptimePrint(
        "{d} fields, the header has {d}",
        .{ zi.field_names.len, ci.field_names.len },
    ));
    inline for (zi.field_names, 0..) |zn, i| {
        // By name first, so that a field one side lacks does not leave all
        // those after it compared with their neighbours.
        const cn = if (@hasField(C, zn)) zn else if (i < ci.field_names.len) ci.field_names[i] else continue;
        const anonymous = std.mem.startsWith(u8, cn, "unnamed_");
        if (!std.mem.eql(u8, zn, cn) and !anonymous)
            out = out ++ lineFor(Z, c_name, "field " ++ zn ++ " stands where the header has " ++ cn);
        // Under another name it is still the header's field.
        if (@offsetOf(Z, zn) != @offsetOf(C, cn) or
            @sizeOf(@FieldType(Z, zn)) != @sizeOf(@FieldType(C, cn)))
        {
            out = out ++ lineFor(Z, c_name, std.fmt.comptimePrint(
                "field {s} at {d} size {d}, the header's at {d} size {d}",
                .{ zn, @offsetOf(Z, zn), @sizeOf(@FieldType(Z, zn)), @offsetOf(C, cn), @sizeOf(@FieldType(C, cn)) },
            ));
        } else if (anonymous) {
            out = out ++ checkAnonymous(c, Z, c_name, zn, @FieldType(Z, zn), @FieldType(C, cn));
        } else {
            out = out ++ checkFieldType(c, Z, c_name, zn, @FieldType(Z, zn), @FieldType(C, cn));
        }
    }
    return out;
}

fn checkFieldType(
    comptime c: type,
    comptime Z: type,
    comptime c_name: []const u8,
    comptime field: []const u8,
    comptime ZT: type,
    comptime CT: type,
) []const u8 {
    const zs = shape(c, ZT);
    const cs = shape(c, CT);
    if (fieldShapesMatch(zs, cs)) return "";
    return lineFor(Z, c_name, "field " ++ field ++ " is " ++ zs ++ ", the header's is " ++ cs);
}

/// A field that stands on one of the header's anonymous unions, which
/// translate-c names `unnamed_N`. The Zig side either names the union and
/// declares some of its members (D3D11_RENDER_TARGET_VIEW_DESC's `u`), or
/// declares one member in its place (D3D11_BUFFER_SRV's FirstElement).
/// Either way each member it declares must be one of the union's, of the
/// same type. A member whose name starts with `_` only pads the union to
/// the header's size, which the caller has compared.
fn checkAnonymous(
    comptime c: type,
    comptime Z: type,
    comptime c_name: []const u8,
    comptime field: []const u8,
    comptime ZT: type,
    comptime CT: type,
) []const u8 {
    if (@typeInfo(CT) != .@"union") return lineFor(Z, c_name, "field " ++ field ++ " stands on an anonymous field that is not a union");
    const cu = @typeInfo(CT).@"union";
    const members: []const []const u8 = switch (@typeInfo(ZT)) {
        .@"union" => |u| u.field_names,
        else => &.{field},
    };
    comptime var out: []const u8 = "";
    inline for (members) |m| {
        if (comptime std.mem.startsWith(u8, m, "_")) continue;
        const MT = if (@typeInfo(ZT) == .@"union") @FieldType(ZT, m) else ZT;
        const label = if (@typeInfo(ZT) == .@"union") field ++ "." ++ m else field;
        const found = comptime for (cu.field_names) |n| {
            if (std.mem.eql(u8, n, m)) break true;
        } else false;
        if (!found) {
            out = out ++ lineFor(Z, c_name, "field " ++ label ++ " is not a member of the header's anonymous union");
        } else {
            out = out ++ checkFieldType(c, Z, c_name, label, MT, @FieldType(CT, m));
        }
    }
    return out;
}

/// Whether two shapes match: equal, except that an enum (`e32`) matches an
/// integer of its width (translate-c has no enum types, and makes some
/// unsigned), and that past a pointer, `void` matches anything but another
/// pointer. Pointer levels must agree in number and constness.
fn shapesMatch(comptime a: []const u8, comptime b: []const u8, comptime pointee: bool) bool {
    if (std.mem.eql(u8, a, b)) return true;
    if (a[0] == '*' and b[0] == '*') {
        const ac = std.mem.startsWith(u8, a, "*const ");
        const bc = std.mem.startsWith(u8, b, "*const ");
        if (ac != bc) return false;
        const n = if (ac) "*const ".len else 1;
        return shapesMatch(a[n..], b[n..], true);
    }
    if (pointee and ((std.mem.eql(u8, a, "void") and b[0] != '*') or
        (std.mem.eql(u8, b, "void") and a[0] != '*'))) return true;
    if ((a[0] == 'e') != (b[0] == 'e') and
        std.mem.indexOfScalar(u8, "eiu", a[0]) != null and
        std.mem.indexOfScalar(u8, "eiu", b[0]) != null and
        isNumber(a[1..]) and std.mem.eql(u8, a[1..], b[1..])) return true;
    return false;
}

/// `shapesMatch` for a field: equal array lengths are peeled first, so
/// that an array of enums matches an array of integers.
fn fieldShapesMatch(comptime a: []const u8, comptime b: []const u8) bool {
    if (a[0] == '[' and b[0] == '[') {
        const ai = std.mem.indexOfScalar(u8, a, ']').?;
        const bi = std.mem.indexOfScalar(u8, b, ']').?;
        if (!std.mem.eql(u8, a[0..ai], b[0..bi])) return false;
        return fieldShapesMatch(a[ai + 1 ..], b[bi + 1 ..]);
    }
    return shapesMatch(a, b, false);
}

fn isNumber(comptime s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}

/// A type as the check compares it: `void`, `i32`/`u32`/..., `e32` for an
/// enum, `f32`/`f64`, `fn`, a struct, union or opaque type's name (see
/// `typeName`), or `*` (and `const `) followed by the pointee's shape.
/// Optional, many-item and C pointers are all `*`, and a pointer to an
/// array is a pointer to its element, as a C array parameter is. A packed
/// struct of flags is an enum of its width, and the headers' unions of one
/// 64-bit number and its halves are that number.
fn shape(comptime c: type, comptime T: type) []const u8 {
    return switch (@typeInfo(T)) {
        .void => "void",
        .bool => "bool",
        .int => |i| (if (i.signedness == .signed) "i" else "u") ++ std.fmt.comptimePrint("{d}", .{i.bits}),
        .float => |f| std.fmt.comptimePrint("f{d}", .{f.bits}),
        .@"enum" => |e| std.fmt.comptimePrint("e{d}", .{@typeInfo(e.tag_type).int.bits}),
        .optional => |o| shape(c, o.child),
        .pointer => |p| "*" ++ (if (p.attrs.@"const") "const " else "") ++ switch (@typeInfo(p.child)) {
            .@"fn" => "fn",
            .@"opaque" => if (p.child == anyopaque) "void" else typeName(c, p.child),
            .array => |a| shape(c, a.child),
            else => shape(c, p.child),
        },
        .@"struct" => |s| if (s.layout == .@"packed")
            std.fmt.comptimePrint("e{d}", .{@bitSizeOf(T)})
        else
            typeName(c, T),
        .@"union" => if (std.mem.eql(u8, bareName(T), "LARGE_INTEGER"))
            "i64"
        else if (std.mem.eql(u8, bareName(T), "ULARGE_INTEGER"))
            "u64"
        else
            typeName(c, T),
        .@"opaque" => typeName(c, T),
        .array => |a| std.fmt.comptimePrint("[{d}]", .{a.len}) ++ shape(c, a.child),
        else => @typeName(T),
    };
}

/// A container's name as the headers know it: its bare name, or, when the
/// headers declare that name as a typedef of another struct (dwrite's
/// `DWRITE_COLOR_F` is `D3DCOLORVALUE`), that struct's. The same for a
/// handle that is another handle's typedef (an `HMODULE` is an
/// `HINSTANCE`). std nests some names (`OBJECT.ATTRIBUTES`): where the
/// headers declare the parts joined by `_`, that is the name.
fn typeName(comptime c: type, comptime T: type) []const u8 {
    const name = nestedName(c, T) orelse bareName(T);
    if (@hasDecl(c, name) and @TypeOf(@field(c, name)) == type) {
        const C = @field(c, name);
        switch (@typeInfo(C)) {
            .@"struct", .@"union", .@"opaque" => return bareName(C),
            .pointer => |p| switch (@typeInfo(p.child)) {
                .@"struct" => return bareName(p.child),
                else => {},
            },
            else => {},
        }
    }
    return name;
}

/// The longest run of `T`'s namespaces and its name that the headers
/// declare a type for when joined by `_`, if any.
fn nestedName(comptime c: type, comptime T: type) ?[]const u8 {
    var rest: []const u8 = @typeName(T);
    // Not a generic type's: its arguments may hold dots.
    if (std.mem.indexOfScalar(u8, rest, '(') != null) return null;
    while (std.mem.indexOfScalar(u8, rest, '.')) |dot| : (rest = rest[dot + 1 ..]) {
        var joined: []const u8 = "";
        for (rest) |b| joined = joined ++ [_]u8{if (b == '.') '_' else b};
        if (@hasDecl(c, joined) and @TypeOf(@field(c, joined)) == type) return joined;
    }
    return null;
}

/// A container's name without its namespace, and with translate-c's
/// `struct_`/`union_` prefixes, mingw's leading `_` or `tag` and a handle's
/// trailing `__` dropped, so that `struct__GUID` and `std.os.windows.GUID`
/// are both `GUID`.
fn bareName(comptime T: type) []const u8 {
    const full = @typeName(T);
    var name: []const u8 = full;
    // A generic type's arguments may hold dots of their own.
    const head = std.mem.indexOfScalar(u8, full, '(') orelse full.len;
    if (std.mem.lastIndexOfScalar(u8, full[0..head], '.')) |i| name = full[i + 1 ..];
    for ([_][]const u8{ "struct_", "union_" }) |prefix| {
        if (std.mem.startsWith(u8, name, prefix)) name = name[prefix.len..];
    }
    if (std.mem.startsWith(u8, name, "_")) name = name[1..];
    if (std.mem.startsWith(u8, name, "tag")) name = name[3..];
    // A handle: std's `HWND` points at `HWND__opaque_N`, the headers' at
    // `HWND__`.
    if (std.mem.indexOf(u8, name, "__opaque_")) |i| name = name[0..i];
    if (std.mem.endsWith(u8, name, "__")) name = name[0 .. name.len - 2];
    return name;
}

fn lineFor(comptime Z: type, comptime c_name: []const u8, comptime msg: []const u8) []const u8 {
    return bareName(Z) ++ " (" ++ c_name ++ "): " ++ msg ++ "\n";
}

// The self tests check the checker on hand-made "C" declarations shaped as
// translate-c writes them, so they run on every host. Each seeded defect
// must produce a line; the faithful copy must produce none.

const cc: std.lang.CallingConvention = .c;

const FakeHeaders = struct {
    pub const struct_IThing = extern struct { lpVtbl: [*c]IThingVtbl = null };
    pub const IThing = struct_IThing;
    pub const struct_IOther = extern struct { lpVtbl: ?*anyopaque = null };
    pub const IOther = struct_IOther;
    pub const struct__THING_DESC = extern struct { Width: c_uint, Height: c_uint, Flags: u8 };
    pub const THING_DESC = struct__THING_DESC;
    pub const struct_IThingVtbl = extern struct {
        QueryInterface: ?*const fn ([*c]IThing, ?*const anyopaque, [*c]?*anyopaque) callconv(cc) i32 = null,
        AddRef: ?*const fn ([*c]IThing) callconv(cc) c_uint = null,
        Release: ?*const fn ([*c]IThing) callconv(cc) c_uint = null,
        Create: ?*const fn ([*c]IThing, [*c]const THING_DESC, [*c][*c]IOther) callconv(cc) i32 = null,
        GetCount: ?*const fn ([*c]IThing) callconv(cc) c_uint = null,
        SetMode: ?*const fn ([*c]IThing, c_int, c_uint) callconv(cc) void = null,
        Fill: ?*const fn ([*c]IThing, ?*anyopaque, usize) callconv(cc) i32 = null,
        // An overload, which mingw prefixes with the interface's name.
        IThing_Draw: ?*const fn ([*c]IThing, [*c]const f32, c_uint) callconv(cc) void = null,
        // windows.h's ANSI rename of a name it shares with a function.
        GetTextA: ?*const fn ([*c]IThing, [*c]LABEL) callconv(cc) i32 = null,
    };
    pub const IThingVtbl = struct_IThingVtbl;
    pub const struct_IChild = extern struct { lpVtbl: ?*anyopaque = null };
    pub const IChild = struct_IChild;
    /// A child's table as Direct2D's headers write it: the parent's inside.
    pub const struct_IChildVtbl = extern struct {
        Base: struct_IThingVtbl,
        SetName: ?*const fn ([*c]IChild, c_uint) callconv(cc) void = null,
    };
    pub const IChildVtbl = struct_IChildVtbl;
    pub const struct__COLOR = extern struct { r: f32, g: f32 };
    pub const COLOR = struct__COLOR;
    /// A typedef of another struct, as dwrite's DWRITE_COLOR_F is.
    pub const LABEL = COLOR;
    pub const struct__VIEW = extern struct {
        Kind: c_uint,
        unnamed_0: extern union { a: c_uint, b: f32 },
    };
    pub const struct__RANGE = extern struct {
        unnamed_0: extern union { First: c_uint, Offset: c_uint },
        unnamed_1: extern union { Count: c_uint, Width: c_uint },
        Owner: [*c]IOther,
    };
    pub const RANGE = struct__RANGE;
    pub const VIEW = struct__VIEW;

    pub const struct_HTHING__ = extern struct { unused: c_int };
    pub const HTHING = [*c]struct_HTHING__;
    /// A handle that is another's typedef, as HMODULE is HINSTANCE.
    pub const HPART = HTHING;
    pub const union__LARGE_INTEGER = extern union {
        u: extern struct { LowPart: c_ulong, HighPart: c_int },
        QuadPart: i64,
    };
    // Functions as constants of their type: only the type is read, and an
    // `extern fn` that no library has can fail the link through debug info.
    pub const OpenThing: fn (name: [*c]const u16, desc: [*c]THING_DESC, flags: c_uint) callconv(cc) HTHING = undefined;
    pub const CountThings: fn (count: [*c]union__LARGE_INTEGER) callconv(cc) c_int = undefined;
    pub const ClosePart: fn (part: HPART) callconv(cc) void = undefined;
    pub const PrintThing: fn (name: [*c]const u16, ...) callconv(cc) c_int = undefined;
    pub const THINGPROC = ?*const fn (other: [*c]IOther, code: c_uint) callconv(cc) c_int;
    pub const THING_NONE = @as(c_int, 0);
    pub const THING_ALL = -@as(c_int, 1);
    pub const THING_WIDE = @as(c_ulonglong, 0x1_0000_0001);
    pub const THING_ALL_WIDE = -@as(c_longlong, 1);
    pub const THING_NAME = "thing";
    pub const KIND_FLAT = @as(c_int, 2);
    pub const KindRound = @as(c_int, 3);
    pub const KIND_ALL = -@as(c_int, 1);
    pub const SHADE_DARK = @as(c_int, 4);
    pub const struct__OUTER_INNER = extern struct { unused: c_int };
    pub const OUTER_INNER = struct__OUTER_INNER;
    pub const NestThing: fn (inner: [*c]OUTER_INNER) callconv(cc) void = undefined;
};

/// The Zig side, faithful. The variants below each differ in one way.
fn ZigThing(comptime variant: enum {
    faithful,
    swapped,
    dropped,
    param_count,
    param_width,
    param_sign,
    wrong_pointee,
    wrong_interface,
    lost_const,
    returns,
    unicode_name,
    enum_width,
    array_element,
    overload_name,
    self_by_value,
    self_depth,
    void_depth,
}) type {
    return extern struct {
        vtable: *const VTable,
        const Self = @This();
        const Slot = *const anyopaque;
        const Desc = if (variant == .wrong_pointee) WrongDesc else zig_side.THING_DESC;
        const Out = if (variant == .wrong_interface) zig_side.IWrong else zig_side.IOther;
        const DescPtr = if (variant == .lost_const) *Desc else *const Desc;
        const DrawFn = switch (variant) {
            .enum_width => *const fn (*Self, *const [4]f32, Mode16) callconv(cc) void,
            .array_element => *const fn (*Self, *const [4]f64, Mode) callconv(cc) void,
            else => *const fn (*Self, *const [4]f32, Mode) callconv(cc) void,
        };
        const TextFn = *const fn (*Self, *zig_side.LABEL) callconv(cc) i32;
        const Base = extern struct {
            QueryInterface: Slot,
            AddRef: Slot,
            Release: *const fn (*Self) callconv(cc) u32,
        };
        pub const VTable = switch (variant) {
            .swapped => extern struct {
                base: Base,
                Create: *const fn (*Self, DescPtr, *?*Out) callconv(cc) i32,
                SetMode: Slot,
                GetCount: Slot,
                Fill: Slot,
                Draw: Slot,
                GetText: Slot,
            },
            .overload_name => extern struct {
                base: Base,
                Create: Slot,
                GetCount: Slot,
                SetMode: Slot,
                Fill: Slot,
                Paint: Slot,
                GetText: Slot,
            },
            .unicode_name => extern struct {
                base: Base,
                Create: Slot,
                GetCount: Slot,
                SetMode: Slot,
                Fill: Slot,
                Draw: Slot,
                GetTextW: TextFn,
            },
            .dropped => extern struct {
                base: Base,
                Create: *const fn (*Self, DescPtr, *?*Out) callconv(cc) i32,
                GetCount: Slot,
                Fill: Slot,
                Draw: Slot,
                GetText: Slot,
            },
            else => extern struct {
                base: Base,
                Create: if (variant == .param_count)
                    *const fn (*Self, DescPtr) callconv(cc) i32
                else
                    *const fn (*Self, DescPtr, *?*Out) callconv(cc) i32,
                GetCount: switch (variant) {
                    .returns => *const fn (*Self) callconv(cc) u64,
                    .self_by_value => *const fn (Self) callconv(cc) u32,
                    .self_depth => *const fn (*?*Self) callconv(cc) u32,
                    else => *const fn (*Self) callconv(cc) u32,
                },
                SetMode: switch (variant) {
                    .param_width => *const fn (*Self, i16, u32) callconv(cc) void,
                    .param_sign => *const fn (*Self, u32, u32) callconv(cc) void,
                    else => *const fn (*Self, Mode, u32) callconv(cc) void,
                },
                Fill: if (variant == .void_depth)
                    *const fn (*Self, *?*anyopaque, usize) callconv(cc) i32
                else
                    *const fn (*Self, *anyopaque, usize) callconv(cc) i32,
                Draw: DrawFn,
                GetText: TextFn,
            },
        };
    };
}

const Mode = enum(i32) { a, b };
const Mode16 = enum(i16) { a, b };
const WrongDesc = extern struct { Width: u32, Height: u32, Flags: u8 };
/// Types the Zig side points at, in their own namespace so that their
/// names can equal the fake header's.
const zig_side = struct {
    const THING_DESC = extern struct { Width: u32, Height: u32, Flags: u8 };
    const LABEL = extern struct { r: f32, g: f32 };
    const VIEW = extern struct { Kind: u32, u: extern union { a: u32, b: f32 } };
    const RANGE = extern struct { First: u32, Count: u32, Owner: ?*IOther };
    const IOther = opaque {};
    const IWrong = opaque {};
};

/// A module of plain declarations, faithful to the fake headers.
const plain = struct {
    const HTHING = *opaque {};
    const HPART = *opaque {};
    const Flags = packed struct(u32) { open: bool, _: u31 = 0 };
    pub const OpenThing: fn (name: [*:0]const u16, desc: ?*zig_side.THING_DESC, flags: Flags) callconv(cc) ?HTHING = undefined;
    pub const CountThings: fn (count: *i64) callconv(cc) Mode = undefined;
    pub const ClosePart: fn (part: HPART) callconv(cc) void = undefined;
    pub const PrintThing: fn (name: [*:0]const u16, ...) callconv(cc) i32 = undefined;
    pub const OpenThingFn = *const fn (name: [*:0]const u16, desc: ?*zig_side.THING_DESC, flags: Flags) callconv(cc) ?HTHING;
    pub const THINGPROC = *const fn (other: *zig_side.IOther, code: u32) callconv(cc) i32;
    pub const THING_NONE = 0;
    pub const THING_ALL: u32 = 0xFFFFFFFF;
    pub const KIND = enum(c_int) { FLAT = 2, KindRound = 3, _ };
    pub const SHADE_MODE = enum(c_int) { DARK = 4, _ };
    // Named as std names OBJECT_ATTRIBUTES.
    const OUTER = struct {
        const INNER = extern struct { unused: c_int };
    };
    pub const NestThing: fn (inner: *OUTER.INNER) callconv(cc) void = undefined;
    // None of these is the headers' to know.
    pub const elsewhere = Mode;
    pub const title = "thing";
    pub const Helper = *const fn (n: usize) usize;
    pub var opened: u32 = 0;
    pub fn helper(n: usize) usize {
        return n;
    }
};

fn expectLines(comptime M: type, comptime lines: []const u8) !void {
    try std.testing.expectEqualStrings(lines, comptime declMismatches(FakeHeaders, M));
}

fn expectClean(comptime entries: []const Entry) !void {
    const found = comptime mismatches(FakeHeaders, entries);
    if (found.len != 0) {
        std.debug.print("unexpected mismatches:\n{s}", .{found});
        return error.TestUnexpectedResult;
    }
}

fn expectCaught(comptime entries: []const Entry, comptime needle: []const u8) !void {
    const found = comptime mismatches(FakeHeaders, entries);
    if (std.mem.indexOf(u8, found, needle) == null) {
        std.debug.print("expected a mismatch containing \"{s}\", got:\n{s}", .{ needle, found });
        return error.TestUnexpectedResult;
    }
}

test "com abi: a faithful vtable and struct have no mismatches" {
    try expectClean(&.{
        .{ .zig = ZigThing(.faithful), .c = "IThing" },
        .{ .zig = zig_side.THING_DESC, .c = "THING_DESC" },
        .{ .zig = zig_side.VIEW, .c = "VIEW" },
        .{ .zig = zig_side.RANGE, .c = "RANGE" },
    });
}

test "com abi: each seeded vtable defect is caught" {
    try expectCaught(&.{.{ .zig = ZigThing(.swapped), .c = "IThing" }}, "slot 4 is SetMode, the header's is GetCount");
    try expectCaught(&.{.{ .zig = ZigThing(.dropped), .c = "IThing" }}, "8 slots, the header has 9");
    try expectCaught(&.{.{ .zig = ZigThing(.dropped), .c = "IThing" }}, "slot 5 is Fill, the header's is SetMode");
    try expectCaught(&.{.{ .zig = ZigThing(.param_count), .c = "IThing" }}, "Create: 2 parameters, the header has 3");
    try expectCaught(&.{.{ .zig = ZigThing(.param_width), .c = "IThing" }}, "SetMode: parameter 1 is i16, the header's is i32");
    try expectCaught(&.{.{ .zig = ZigThing(.param_sign), .c = "IThing" }}, "SetMode: parameter 1 is u32, the header's is i32");
    try expectCaught(&.{.{ .zig = ZigThing(.wrong_pointee), .c = "IThing" }}, "Create: parameter 1 is *const WrongDesc, the header's is *const THING_DESC");
    try expectCaught(&.{.{ .zig = ZigThing(.wrong_interface), .c = "IThing" }}, "Create: parameter 2 is **IWrong, the header's is **IOther");
    try expectCaught(&.{.{ .zig = ZigThing(.lost_const), .c = "IThing" }}, "Create: parameter 1 is *THING_DESC, the header's is *const THING_DESC");
    try expectCaught(&.{.{ .zig = ZigThing(.returns), .c = "IThing" }}, "GetCount: returns u64, the header's returns u32");
    try expectCaught(&.{.{ .zig = ZigThing(.faithful), .c = "INone" }}, "the header has no INoneVtbl");
}

/// A child of `Parent`, a `ZigThing`, whose method takes an `Arg`.
fn ZigChild(comptime Parent: type, comptime Arg: type) type {
    return extern struct {
        vtable: *const VTable,
        const Self = @This();
        pub const VTable = extern struct {
            base: Parent.VTable,
            SetName: *const fn (*Self, Arg) callconv(cc) void,
        };
    };
}

test "com abi: a header's table with its parent's inside is compared slot by slot" {
    try expectClean(&.{.{ .zig = ZigChild(ZigThing(.faithful), u32), .c = "IChild" }});
    try expectCaught(&.{.{ .zig = ZigChild(ZigThing(.faithful), u16), .c = "IChild" }}, "SetName: parameter 1 is u16, the header's is u32");
    // The parent's slots count too, though the header names none of them in
    // the child's table.
    try expectCaught(&.{.{ .zig = ZigChild(ZigThing(.swapped), u32), .c = "IChild" }}, "slot 4 is SetMode, the header's is GetCount");
    try expectCaught(&.{.{ .zig = ZigChild(ZigThing(.dropped), u32), .c = "IChild" }}, "9 slots, the header has 10");
}

test "com abi: what the headers' habits allow stays narrow" {
    // Only the ANSI rename is allowed for, not the wide one.
    try expectCaught(&.{.{ .zig = ZigThing(.unicode_name), .c = "IThing" }}, "slot 8 is GetTextW, the header's is GetTextA");
    // An enum matches an integer of its own width only.
    try expectCaught(&.{.{ .zig = ZigThing(.enum_width), .c = "IThing" }}, "Draw: parameter 2 is e16, the header's is u32");
    // A pointer to an array is a pointer to its element, of its type.
    try expectCaught(&.{.{ .zig = ZigThing(.array_element), .c = "IThing" }}, "Draw: parameter 1 is *const f64, the header's is *const f32");
    // The overload prefix is accepted for the same method name only, and
    // only when it names an interface the headers declare.
    try std.testing.expect(comptime sameSlotName(FakeHeaders, "Draw", "IThing_Draw"));
    try std.testing.expect(comptime !sameSlotName(FakeHeaders, "Draw", "INothing_Draw"));
    try expectCaught(&.{.{ .zig = ZigThing(.overload_name), .c = "IThing" }}, "slot 7 is Paint, the header's is IThing_Draw");
    // The object parameter may name any type, but must be one pointer.
    try expectCaught(&.{.{ .zig = ZigThing(.self_by_value), .c = "IThing" }}, "GetCount: parameter 0 is");
    try expectCaught(&.{.{ .zig = ZigThing(.self_depth), .c = "IThing" }}, "GetCount: parameter 0 is **");
    // A void pointer matches a pointer to anything but a pointer.
    try expectCaught(&.{.{ .zig = ZigThing(.void_depth), .c = "IThing" }}, "Fill: parameter 1 is **void, the header's is *void");
    // An anonymous union is compared by place and size.
    const WideView = extern struct { Kind: u32, u: extern union { a: u64, b: f32 } };
    try expectCaught(&.{.{ .zig = WideView, .c = "VIEW" }}, "field u at 8 size 8, the header's at 4 size 4");
}

/// A faithful IThing but for the layout of the interface or its vtable.
fn LooseThing(comptime extern_interface: bool) type {
    const S = *const anyopaque;
    const V = struct {
        QueryInterface: S,
        AddRef: S,
        Release: S,
        Create: S,
        GetCount: S,
        SetMode: S,
        Fill: S,
        Draw: S,
        GetText: S,
    };
    return if (extern_interface)
        extern struct {
            vtable: *const V,
            pub const VTable = V;
        }
    else
        struct {
            vtable: *const ZigThing(.faithful).VTable,
            pub const VTable = ZigThing(.faithful).VTable;
        };
}

test "com abi: an interface or vtable without extern layout is caught" {
    try expectCaught(&.{.{ .zig = LooseThing(true), .c = "IThing" }}, "the vtable is not extern");
    try expectCaught(&.{.{ .zig = LooseThing(false), .c = "IThing" }}, "the interface is not extern");

    // Listing a module finds them; a plain struct with no vtable is left out.
    const names = comptime names: {
        var out: []const u8 = "";
        for (entriesOf(struct {
            pub const IThing = LooseThing(false);
            pub const Helper = struct { x: u32 };
            pub const THING_DESC = zig_side.THING_DESC;
        }, &.{})) |e| out = out ++ e.c ++ " ";
        break :names out;
    };
    try std.testing.expectEqualStrings("IThing THING_DESC ", names);
}

test "com abi: each seeded struct defect is caught" {
    const Reordered = extern struct { Height: u32, Width: u32, Flags: u8 };
    const Wider = extern struct { Width: u32, Height: u64, Flags: u8 };
    const Shorter = extern struct { Width: u32, Height: u32 };
    try expectCaught(&.{.{ .zig = Reordered, .c = "THING_DESC" }}, "field Height at 0 size 4, the header's at 4 size 4");
    try expectCaught(&.{.{ .zig = Wider, .c = "THING_DESC" }}, "field Height at 8 size 8, the header's at 4 size 4");
    try expectCaught(&.{.{ .zig = Shorter, .c = "THING_DESC" }}, "2 fields, the header has 3");
    const NoHeight = extern struct { Width: u32, Flags: u8 };
    // Field types, not only sizes.
    const FloatWidth = extern struct { Width: f32, Height: u32, Flags: u8 };
    try expectCaught(&.{.{ .zig = FloatWidth, .c = "THING_DESC" }}, "field Width is f32, the header's is u32");
    const WrongOwner = extern struct { First: u32, Count: u32, Owner: ?*zig_side.IWrong };
    try expectCaught(&.{.{ .zig = WrongOwner, .c = "RANGE" }}, "field Owner is *IWrong, the header's is *IOther");
    // A member standing on an anonymous union must be one of its own.
    const Swapped = extern struct { Count: u32, First: u32, Owner: ?*zig_side.IOther };
    try expectCaught(&.{.{ .zig = Swapped, .c = "RANGE" }}, "field Count is not a member of the header's anonymous union");
    const WrongMember = extern struct { Kind: u32, u: extern union { a: u32, c: f32 } };
    try expectCaught(&.{.{ .zig = WrongMember, .c = "VIEW" }}, "field u.c is not a member of the header's anonymous union");
    const WrongMemberType = extern struct { Kind: u32, u: extern union { a: f32, b: f32 } };
    try expectCaught(&.{.{ .zig = WrongMemberType, .c = "VIEW" }}, "field u.a is f32, the header's is u32");
    try expectCaught(&.{.{ .zig = NoHeight, .c = "THING_DESC" }}, "field Flags at 4 size 1, the header's at 8 size 1");
    // A name of ours excuses neither the field's size nor its type.
    const Renamed = extern struct { Width: u32, Tall: u16, Flags: u8 };
    try expectCaught(&.{.{ .zig = Renamed, .c = "THING_DESC" }}, "field Tall stands where the header has Height");
    try expectCaught(&.{.{ .zig = Renamed, .c = "THING_DESC" }}, "field Tall at 4 size 2, the header's at 4 size 4");
    const RenamedFloat = extern struct { Width: u32, Tall: f32, Flags: u8 };
    try expectCaught(&.{.{ .zig = RenamedFloat, .c = "THING_DESC" }}, "field Tall is f32, the header's is u32");
    // One field left out is one line, not one for each that follows.
    const NoWidth = extern struct { Height: u32 align(8), Flags: u8 };
    try std.testing.expect(std.mem.indexOf(
        u8,
        comptime mismatches(FakeHeaders, &.{.{ .zig = NoWidth, .c = "THING_DESC" }}),
        "stands where",
    ) == null);
}

test "com abi: faithful plain declarations have no mismatches" {
    try expectLines(plain, "");
}

test "com abi: each seeded function defect is caught" {
    const Desc = zig_side.THING_DESC;
    try expectLines(struct {
        pub const OpenThing: fn (name: [*:0]const u16, desc: ?*Desc) callconv(cc) ?plain.HTHING = undefined;
    }, "OpenThing: 2 parameters, the header has 3\n");
    // A function has no object: its first parameter is compared too.
    try expectLines(struct {
        pub const OpenThing: fn (name: [*:0]const u8, desc: ?*Desc, flags: u32) callconv(cc) ?plain.HTHING = undefined;
    }, "OpenThing: parameter 0 is *const u8, the header's is *const u16\n");
    try expectLines(struct {
        pub const OpenThing: fn (name: [*:0]const u16, desc: ?*const Desc, flags: u64) callconv(cc) ?plain.HTHING = undefined;
    }, "OpenThing: parameter 1 is *const THING_DESC, the header's is *THING_DESC\n" ++
        "OpenThing: parameter 2 is u64, the header's is u32\n");
    try expectLines(struct {
        const Flags = packed struct(u16) { open: bool, _: u15 = 0 };
        pub const OpenThing: fn (name: [*:0]const u16, desc: ?*Desc, flags: Flags) callconv(cc) u32 = undefined;
    }, "OpenThing: parameter 2 is e16, the header's is u32\n" ++
        "OpenThing: returns u32, the header's returns *HTHING\n");
    try expectLines(struct {
        pub const CountThings: fn (count: *i32) callconv(cc) c_int = undefined;
        pub const PrintThing: fn (name: [*:0]const u16) callconv(cc) c_int = undefined;
        pub const CloseThing: fn (thing: plain.HTHING) callconv(cc) void = undefined;
        pub const THING_NONE: fn () callconv(cc) void = undefined;
    }, "CountThings: parameter 0 is *i32, the header's is *i64\n" ++
        "PrintThing: only one side takes further arguments\n" ++
        "CloseThing: the headers have none\n" ++
        "THING_NONE: the headers' is no function\n");
    // Any convention that is not the target's C one.
    const target = @import("builtin").target;
    const other: std.lang.CallingConvention = switch (target.cpu.arch) {
        .aarch64 => .{ .aarch64_vfabi = .{} },
        .x86_64 => if (target.os.tag == .windows) .{ .x86_64_sysv = .{} } else .{ .x86_64_win = .{} },
        else => return,
    };
    const Other = struct {
        pub const ClosePart: fn (plain.HPART) callconv(other) void = undefined;
    };
    try std.testing.expect(std.mem.startsWith(
        u8,
        comptime declMismatches(FakeHeaders, Other),
        "ClosePart: called as " ++ @tagName(other) ++ ", the header's as ",
    ));
}

test "com abi: each seeded defect of a function pointer's type is caught" {
    try expectLines(struct {
        pub const OpenThingFn = *const fn (name: [*:0]const u16, desc: ?*zig_side.THING_DESC, flags: u64) callconv(cc) ?plain.HTHING;
        pub const CloseThingFn = *const fn (thing: plain.HTHING) callconv(cc) void;
        pub const THINGPROC = ?*const fn (other: *zig_side.IOther, code: u64) callconv(cc) i32;
        pub const THINGPROCFn = *const fn (other: *zig_side.IWrong, code: u32) callconv(cc) i32;
        pub const THING_NAME = *const fn () callconv(cc) void;
        pub const THING_DESC = *const fn () callconv(cc) void;
    }, "OpenThingFn: parameter 2 is u64, the header's is u32\n" ++
        "CloseThingFn: the headers have none\n" ++
        "THINGPROC: parameter 1 is u64, the header's is u32\n" ++
        "THINGPROCFn: parameter 0 is *IWrong, the header's is *IOther\n" ++
        "THING_NAME: the headers' is no function\n" ++
        "THING_DESC: the headers' is no function\n");
    // The convention left out, which makes the type one of Zig's functions.
    try expectLines(struct {
        pub const OpenThingFn = *const fn (name: [*:0]const u16, desc: ?*zig_side.THING_DESC, flags: u32) ?plain.HTHING;
        pub const THINGPROC = *const fn (other: *zig_side.IOther, code: u32) i32;
    }, "OpenThingFn: called as auto, the header's as " ++ @tagName(cc) ++ "\n" ++
        "THINGPROC: called as auto, the header's as " ++ @tagName(cc) ++ "\n");
}

test "com abi: each seeded constant and enum defect is caught" {
    try expectLines(struct {
        pub const THING_NONE = 1;
        pub const THING_ALL: u64 = 0xFFFFFFFF_FFFFFFFF;
        pub const THING_SOME = 1;
        pub const THING_NAME = 5;
        pub const KIND = enum(c_int) { FLAT = 5, KindRound = 3, SQUARE = 4 };
        pub const SHADE_MODE = enum(c_int) { DARK = 1 };
    }, "THING_NONE: 1, the header's is 0\n" ++
        "THING_ALL: 18446744073709551615, the header's is -1\n" ++
        "THING_SOME: the headers have none\n" ++
        "THING_NAME: the headers' is no whole number\n" ++
        "KIND.FLAT: 5, the header's is 2\n" ++
        "KIND.SQUARE: the headers have none\n" ++
        "SHADE_MODE.DARK: 1, the header's is 4\n");
    // The header's 32 bits, in a constant that is wider, or that is as wide
    // as the place it is used in.
    try expectLines(struct {
        pub const THING_ALL: u64 = 0xFFFFFFFF;
    }, "THING_ALL: 4294967295, the header's is -1\n");
    try expectLines(struct {
        pub const THING_ALL = 0xFFFFFFFF;
    }, "THING_ALL: 4294967295, the header's is -1\n");
    // The low 32 bits of a header's constant that is wider.
    try expectLines(struct {
        pub const THING_ALL_WIDE: u32 = 0xFFFFFFFF;
    }, "THING_ALL_WIDE: 4294967295, the header's is -1\n");
    // An enum's values are as wide as the enum.
    try expectLines(struct {
        pub const KIND = enum(u32) { ALL = 0xFFFFFFFF };
    }, "");
    try expectLines(struct {
        pub const KIND = enum(u64) { ALL = 0xFFFFFFFF };
    }, "KIND.ALL: 4294967295, the header's is -1\n");
    // More than 32 bits are not the same as the low ones of them.
    try expectLines(struct {
        pub const THING_NONE = 0x1_0000_0000;
        pub const THING_WIDE = 1;
    }, "THING_NONE: 4294967296, the header's is 0\n" ++
        "THING_WIDE: 1, the header's is 4294967297\n");
}

test "com abi: a known difference is exactly one line, and must still be one" {
    const found = "A: 1, the header's is 2\nB: the headers have none\n";
    const eq = std.testing.expectEqualStrings;
    try eq("", comptime notKnown(found, &.{ "B: the headers have none", "A: 1, the header's is 2" }));
    try eq("B: the headers have none\n", comptime notKnown(found, &.{"A: 1, the header's is 2"}));
    // A listed name does not excuse another difference of the same name.
    try eq(
        "A: 1, the header's is 2\nlisted as a known difference, but no longer one: A: 1, the header's is 3\n",
        comptime notKnown(found, &.{ "A: 1, the header's is 3", "B: the headers have none" }),
    );
}

test "com abi: only a module's own enums are its to check" {
    try std.testing.expect(comptime declaredIn(plain, plain.KIND));
    try std.testing.expect(comptime !declaredIn(plain, plain.elsewhere));
    // std's, under the type names our own os/windows.zig would give.
    try std.testing.expect(comptime !declaredIn(std.os.windows, std.os.windows.GUID));
    try std.testing.expect(comptime !declaredIn(std.os.windows, std.os.windows.OBJECT.ATTRIBUTES));
}
