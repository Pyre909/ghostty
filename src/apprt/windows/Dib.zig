//! A 32-bit top-down DIB section whose pixels the program writes, for a
//! bitmap drawn by hand: the bell's taskbar badge (BellBadge.zig) and a
//! terminal's drag handle (DragHandle.zig). Also the coverage of a disc,
//! which both blend their round edges by.

const std = @import("std");

const win32 = @import("win32.zig");

const Dib = @This();

bitmap: win32.HGDIOBJ,
/// BGRA, top row first, `width` by `height`.
pixels: [][4]u8,

/// A bitmap `width` by `height` for `dc`; null if it cannot be made.
pub fn init(dc: ?win32.HDC, width: i32, height: i32) ?Dib {
    const header = headerOf(width, height);
    var bits: ?*anyopaque = null;
    const bitmap = win32.CreateDIBSection(dc, &header, win32.DIB_RGB_COLORS, &bits, null, 0) orelse return null;
    const n: usize = @as(usize, @intCast(width)) * @as(usize, @intCast(height));
    return .{ .bitmap = bitmap, .pixels = @as([*][4]u8, @ptrCast(@alignCast(bits.?)))[0..n] };
}

/// The header of 32-bit pixels `width` by `height`, top row first: this
/// bitmap's, and that of pixels kept elsewhere and drawn as they are
/// (StretchDIBits).
pub fn headerOf(width: i32, height: i32) win32.BITMAPINFOHEADER {
    return .{
        .biSize = @sizeOf(win32.BITMAPINFOHEADER),
        .biWidth = width,
        // Rows from the top down.
        .biHeight = -height,
        .biPlanes = 1,
        .biBitCount = 32,
        .biCompression = win32.BI_RGB,
        .biSizeImage = 0,
        .biXPelsPerMeter = 0,
        .biYPelsPerMeter = 0,
        .biClrUsed = 0,
        .biClrImportant = 0,
    };
}

pub fn deinit(self: Dib) void {
    _ = win32.DeleteObject(self.bitmap);
}

/// How much of a pixel whose centre is `dx`, `dy` from a disc's centre the
/// disc of `radius` covers, 0 to 1: all within it less half a pixel, none
/// beyond it plus half, linear between, which smooths the edge.
pub fn discCoverage(dx: f32, dy: f32, radius: f32) f32 {
    return std.math.clamp(radius - @sqrt(dx * dx + dy * dy) + 0.5, 0, 1);
}

/// `discCoverage` of the pixel at `x`, `y` of a square `size` pixels
/// wide, by the disc of `radius` about the square's centre: the centre
/// is between two pixels where `size` is even, so a disc of any width
/// is as far from one side of the square as from the other.
pub fn discIn(size: u32, x: u32, y: u32, radius: f32) f32 {
    const c = @as(f32, @floatFromInt(size)) / 2;
    return discCoverage(@as(f32, @floatFromInt(x)) + 0.5 - c, @as(f32, @floatFromInt(y)) + 0.5 - c, radius);
}

test "win32: a disc in a square is whole in the middle, nothing at the corners, and the same in each quarter" {
    const testing = std.testing;
    for ([_]u32{ 1, 2, 7, 10, 15, 16, 20, 24, 33, 128 }) |size| {
        // The disc that fills the square, and narrower ones of the
        // other parity, as a menu's swatch has in its box.
        const full = @as(f32, @floatFromInt(size)) / 2;
        for ([_]f32{ full, full - 0.5, full - 1.5, full * 10 / 16 }) |radius| {
            if (radius <= 0) continue;
            var total: f64 = 0;
            for (0..size) |yy| for (0..size) |xx| {
                const x: u32 = @intCast(xx);
                const y: u32 = @intCast(yy);
                const v = discIn(size, x, y, radius);
                try testing.expect(v >= 0 and v <= 1);
                total += v;
                // Mirrored left to right, top to bottom, and across the
                // diagonal.
                try testing.expectEqual(v, discIn(size, size - 1 - x, y, radius));
                try testing.expectEqual(v, discIn(size, x, size - 1 - y, radius));
                try testing.expectEqual(v, discIn(size, y, x, radius));
            };
            if (size < 7) continue;
            try testing.expectEqual(1, discIn(size, size / 2, size / 2, radius));
            try testing.expectEqual(0, discIn(size, 0, 0, radius));
            // What it covers is the disc's area: pi times the radius
            // squared, within a twentieth.
            const area = std.math.pi * @as(f64, radius) * radius;
            try testing.expectApproxEqRel(area, total, 0.05);
        }
        // A pixel half way along an edge of the disc that fills the
        // square is nearly all inside.
        if (size >= 7) try testing.expect(discIn(size, size / 2, 0, full) >= 0.75);
    }
}
