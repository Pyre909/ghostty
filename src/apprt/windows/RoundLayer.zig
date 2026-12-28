//! The layer (Chrome.zig) of a control that lies over a terminal, with
//! round corners past which the terminal shows and has the clicks: the
//! control's window is layered, and taken away where it paints one colour
//! (`Transparency.setKey`), which it does at the corners alone. What it
//! paints under the rest is never seen, but has the clicks: with that
//! taken away too they are all the terminal's, though the layer is over
//! it. Measured over both kinds of terminal, in an opaque frame and in a
//! transparent one.

const RoundLayer = @This();

const std = @import("std");
const builtin = @import("builtin");

const win32 = @import("win32.zig");
const Chrome = @import("Chrome.zig");
const Transparency = @import("Transparency.zig");
const fillGdi = @import("Canvas.zig").fillGdi;

const RECT = win32.RECT;

layer: Chrome.Layer = .{},
/// Whether the window is layered, and the colour that takes it away, null
/// for none.
layered: bool = false,
key: ?win32.COLORREF = null,

/// For the window just made, `hwnd`, layered here in any frame.
pub fn init(hwnd: win32.HWND) RoundLayer {
    return .{ .layered = Transparency.layer(hwnd) };
}

/// The window is destroyed, or let go of: nothing of it is left.
pub fn destroyed(self: *RoundLayer, alloc: std.mem.Allocator) void {
    self.layer.release(alloc, null);
    self.* = .{};
}

pub const Began = struct {
    painter: Chrome.Painter,
    /// The radius of the corners to draw: 0 where the window cannot be
    /// taken away, for a layer that is opaque.
    corner: i32,
    /// Whether the layer was made for this picture.
    first: bool,
};

/// Start a picture of the control, `client` big, whose own colour is
/// `color`, with corners of `radius` (`Chrome.Layer.begin`); and paint the
/// window, whose DC is `hdc`, under it.
pub fn begin(
    self: *RoundLayer,
    alloc: std.mem.Allocator,
    device: *Chrome.Device,
    hwnd: win32.HWND,
    hdc: win32.HDC,
    client: RECT,
    radius: i32,
    color: win32.COLORREF,
) Chrome.Error!Began {
    // Not the control's colour, and as near it as can be.
    const outside = color ^ 1;
    const keyed = self.setKey(hwnd, outside);
    const corner = if (keyed) radius else 0;
    fillUnder(hdc, client, corner, color, outside);
    const first = self.layer.bound == null;
    const painter = try self.layer.begin(
        alloc,
        device,
        hwnd,
        @intCast(client.right),
        @intCast(client.bottom),
        if (keyed) .clear else .{ .color = color },
    );
    return .{ .painter = painter, .corner = corner, .first = first };
}

/// GDI draws the control, square, before it does: no pixel of its text is
/// to be the colour that takes the window away.
pub fn square(self: *RoundLayer, hwnd: win32.HWND) void {
    _ = self.setKey(hwnd, null);
}

/// Take the window away where it paints `color`, or nowhere. Whether it is.
fn setKey(self: *RoundLayer, hwnd: win32.HWND, color: ?win32.COLORREF) bool {
    if (!self.layered) return false;
    if (std.meta.eql(self.key, color)) return true;
    if (!Transparency.setKey(hwnd, color)) return false;
    self.key = color;
    return true;
}

/// Paint `r` in `color`, for a layer with corners of `radius` over it,
/// which then has something under every pixel it covers whole; and the
/// others, outside its corners or on their edges, in `outside`.
fn fillUnder(hdc: win32.HDC, r: RECT, radius: i32, color: win32.COLORREF, outside: win32.COLORREF) void {
    fillGdi(hdc, r, color);
    var y: i32 = 0;
    while (y < radius) : (y += 1) {
        const n = uncovered(radius, y);
        for ([_]i32{ r.top + y, r.bottom - 1 - y }) |row| {
            fillGdi(hdc, .{ .left = r.left, .top = row, .right = r.left + n, .bottom = row + 1 }, outside);
            fillGdi(hdc, .{ .left = r.right - n, .top = row, .right = r.right, .bottom = row + 1 }, outside);
        }
    }
}

/// How many pixels at an end of row `y` a corner of `radius` does not
/// cover whole: those whose outer corner is farther than that from the
/// middle of its circle.
fn uncovered(radius: i32, y: i32) i32 {
    const down = radius - y;
    var n: i32 = 0;
    while ((radius - n) * (radius - n) + down * down > radius * radius) n += 1;
    return n;
}

test "win32: what is under a round corner is its own colour only where it covers the pixel" {
    const testing = std.testing;
    // The top row has nothing whole before the corner ends, and past the
    // corner every row is.
    try testing.expectEqual(8, uncovered(8, 0));
    try testing.expectEqual(0, uncovered(8, 8));
    // Row by row for a radius of 5: 3-4-5 triangles, and between them.
    const rows = [_]i32{ 5, 2, 1, 1, 1 };
    for (rows, 0..) |n, y| try testing.expectEqual(n, uncovered(5, @intCast(y)));
}

test "win32: a control's ground under its layer leaves out its round corners, and nothing else" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    // Each pixel, painted, against its four corners' distances to the
    // middle of the corner's circle, for a box that is not at 0,0.
    const testing = std.testing;
    const screen = win32.GetDC(null) orelse return error.TestUnexpectedResult;
    defer _ = win32.ReleaseDC(null, screen);
    const dc = win32.CreateCompatibleDC(screen) orelse return error.TestUnexpectedResult;
    defer _ = win32.DeleteDC(dc);
    const bitmap = win32.CreateCompatibleBitmap(screen, 60, 50) orelse return error.TestUnexpectedResult;
    defer _ = win32.DeleteObject(bitmap);
    const old = win32.SelectObject(dc, bitmap);
    defer if (old) |o| {
        _ = win32.SelectObject(dc, o);
    };
    const back = win32.rgb(0, 0, 255);
    const color = win32.rgb(0x2b, 0x2b, 0x2b);
    const box: RECT = .{ .left = 5, .top = 3, .right = 55, .bottom = 45 };
    for ([_]i32{ 0, 1, 8, 12, 20 }) |radius| {
        fillGdi(dc, .{ .left = 0, .top = 0, .right = 60, .bottom = 50 }, back);
        fillUnder(dc, box, radius, color, color ^ 1);
        var y: i32 = 0;
        while (y < 50) : (y += 1) {
            var x: i32 = 0;
            while (x < 60) : (x += 1) {
                const in = x >= box.left and x < box.right and y >= box.top and y < box.bottom;
                var whole = true;
                for ([_]i32{ x, x + 1 }) |px| for ([_]i32{ y, y + 1 }) |py| {
                    // The nearest point of the box without its corners.
                    const dx = px - std.math.clamp(px, box.left + radius, box.right - radius);
                    const dy = py - std.math.clamp(py, box.top + radius, box.bottom - radius);
                    if (dx * dx + dy * dy > radius * radius) whole = false;
                };
                const want = if (!in) back else if (whole) color else color ^ 1;
                testing.expectEqual(want, win32.GetPixel(dc, x, y)) catch |err| {
                    std.debug.print("pixel {d},{d} radius {d}\n", .{ x, y, radius });
                    return err;
                };
            }
        }
    }
}
