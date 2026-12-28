//! A 32-bit top-down DIB section whose pixels the program writes, for a
//! bitmap drawn by hand: the bell's taskbar badge (BellBadge.zig), a
//! terminal's drag handle (DragHandle.zig) and its labels (Overlays.zig),
//! and a row of the command palette (CommandPalette.zig).
//! Also the coverage of a disc, which all blend their round edges by.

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

/// `color` as a pixel has it: blue, green, red.
fn bytesOf(color: win32.COLORREF) [3]u8 {
    return .{ @truncate(color >> 16), @truncate(color >> 8), @truncate(color) };
}

/// The radii of a rectangle's corners in pixels, 0 for a square one, as CSS
/// lists them: clockwise from the upper left.
pub const Corners = struct {
    upper_left: i32 = 0,
    upper_right: i32 = 0,
    lower_right: i32 = 0,
    lower_left: i32 = 0,

    pub fn all(radius: i32) Corners {
        return .{ .upper_left = radius, .upper_right = radius, .lower_right = radius, .lower_left = radius };
    }
};

/// Give what GDI drew into `pixels`, `width` wide, the alpha it leaves out,
/// for UpdateLayeredWindow: opaque, but round at `corners`, with the frame,
/// `line` pixels wide in `color`, drawn round with them, and
/// premultiplied. The pixels GDI drew inside the frame's curve stay, so
/// text cut at a corner is cut by the curve.
pub fn roundOff(pixels: [][4]u8, width: usize, line: i32, color: win32.COLORREF, corners: Corners) void {
    const height = pixels.len / width;
    std.debug.assert(pixels.len == width * height);
    for (pixels) |*p| p[3] = 255;
    // Two corners along a side share it.
    const most: i32 = @intCast(@min(width, height) / 2);
    for ([_]i32{ corners.upper_left, corners.upper_right, corners.lower_right, corners.lower_left }, 0..) |wanted, i| {
        const radius = @min(wanted, most);
        if (radius <= 0) continue;
        const n: usize = @intCast(radius);
        const right = i == 1 or i == 2;
        const lower = i >= 2;
        const outer: f32 = @floatFromInt(radius);
        const inner: f32 = @floatFromInt(radius - line);
        for (0..n) |y| for (0..n) |x| {
            // From the corner's own centre, `radius` in from both edges.
            const dx = outer - @as(f32, @floatFromInt(x)) - 0.5;
            const dy = outer - @as(f32, @floatFromInt(y)) - 0.5;
            const covered = discCoverage(dx, dy, outer);
            const inside = @min(covered, discCoverage(dx, dy, inner));
            const at = (if (lower) height - 1 - y else y) * width + if (right) width - 1 - x else x;
            const p = &pixels[at];
            for (p[0..3], bytesOf(color)) |*c, l| c.* = @intFromFloat(@round(@as(f32, @floatFromInt(c.*)) * inside + @as(f32, @floatFromInt(l)) * (covered - inside)));
            p[3] = @intFromFloat(@round(255 * covered));
        };
    }
}

/// Round the corners of a box GDI filled in `pixels`, `width` wide, to
/// `radius`: past the curve they are `back`, smooth between. The box,
/// `left`, `top`, `right` and `bottom`, is cut to the bitmap's edges, its
/// corners staying where they are.
pub fn roundIn(pixels: [][4]u8, width: usize, box: win32.RECT, radius: i32, back: win32.COLORREF) void {
    const height = pixels.len / width;
    std.debug.assert(pixels.len == width * height);
    const wide = box.right - box.left;
    const high = box.bottom - box.top;
    const r = @min(radius, @divTrunc(@min(wide, high), 2));
    if (r <= 0) return;
    const reach: f32 = @floatFromInt(r);
    var y: i32 = 0;
    while (y < r) : (y += 1) {
        var x: i32 = 0;
        while (x < r) : (x += 1) {
            const covered = discCoverage(reach - @as(f32, @floatFromInt(x)) - 0.5, reach - @as(f32, @floatFromInt(y)) - 0.5, reach);
            if (covered == 1) continue;
            for ([_]i32{ box.left + x, box.right - 1 - x }) |px| for ([_]i32{ box.top + y, box.bottom - 1 - y }) |py| {
                if (px < 0 or py < 0 or px >= width or py >= height) continue;
                const p = &pixels[@as(usize, @intCast(py)) * width + @as(usize, @intCast(px))];
                for (p[0..3], bytesOf(back)) |*c, b| c.* = @intFromFloat(@round(@as(f32, @floatFromInt(c.*)) * covered + @as(f32, @floatFromInt(b)) * (1 - covered)));
            };
        }
    }
}

test "win32: a box's corners are rounded into what is behind it, smoothly, and nothing else is touched" {
    const testing = std.testing;
    const width = 30;
    const height = 20;
    const back = [3]u8{ 10, 20, 30 };
    const tint = [3]u8{ 210, 120, 230 };
    const box: win32.RECT = .{ .left = 3, .top = 2, .right = 27, .bottom = 18 };
    var square: [width * height][4]u8 = undefined;
    for (&square, 0..) |*p, i| {
        const x = i % width;
        const y = i / width;
        const in = x >= 3 and x < 27 and y >= 2 and y < 18;
        const c = if (in) tint else back;
        p.* = .{ c[0], c[1], c[2], 7 };
    }
    var pixels = square;
    roundIn(&pixels, width, box, 6, win32.rgb(back[2], back[1], back[0]));
    var taken: f64 = 0;
    var blended: usize = 0;
    for (0..height) |y| for (0..width) |x| {
        const p = pixels[y * width + x];
        const was = square[y * width + x];
        // The same in each corner, and the byte GDI does not use kept.
        try testing.expectEqual(p, pixels[y * width + width - 1 - x]);
        try testing.expectEqual(p, pixels[(height - 1 - y) * width + x]);
        try testing.expectEqual(7, p[3]);
        const across = @min(x -| 3, 26 -| x);
        const down = @min(y -| 2, 17 -| y);
        const in = x >= 3 and x < 27 and y >= 2 and y < 18;
        if (!in or across >= 6 or down >= 6) {
            try testing.expectEqual(was, p);
            continue;
        }
        for (p[0..3], back, tint) |c, from, to| try testing.expect(c >= from and c <= to);
        taken += 1 - @as(f64, @floatFromInt(p[0] - back[0])) / @as(f64, @floatFromInt(tint[0] - back[0]));
        if (p[0] != back[0] and p[0] != tint[0]) blended += 1;
    };
    // Whole at the tip, and as much gone as a circle leaves of its square.
    try testing.expectEqualSlices(u8, &back, pixels[2 * width + 3][0..3]);
    try testing.expect(blended >= 4 * 4);
    try testing.expectApproxEqRel((4 - std.math.pi) * 36, taken, 0.05);

    // Cut by the bitmap's edges: only the corners that are in it.
    pixels = square;
    roundIn(&pixels, width, .{ .left = -4, .top = -4, .right = 27, .bottom = 18 }, 4, win32.rgb(back[2], back[1], back[0]));
    try testing.expectEqual(square[0], pixels[0]);
    try testing.expectEqualSlices(u8, &back, pixels[17 * width + 26][0..3]);
    // By one pixel, right and below: none goes to the next row.
    pixels = square;
    roundIn(&pixels, width, .{ .left = 3, .top = 2, .right = width + 1, .bottom = height + 1 }, 6, win32.rgb(back[2], back[1], back[0]));
    try testing.expectEqualSlices(u8, &back, pixels[2 * width + 3][0..3]);
    for (0..height) |y| try testing.expectEqual(square[y * width], pixels[y * width]);
    // No radius, and no box.
    pixels = square;
    roundIn(&pixels, width, box, 0, win32.rgb(back[2], back[1], back[0]));
    roundIn(&pixels, width, .{ .left = 5, .top = 5, .right = 5, .bottom = 9 }, 6, win32.rgb(back[2], back[1], back[0]));
    try testing.expectEqualSlices([4]u8, &square, &pixels);
}

test "win32: a label's pixels are opaque but for its round corners, where its frame goes round and its text is cut" {
    const testing = std.testing;
    const width = 40;
    const height = 24;
    const fill = [4]u8{ 10, 20, 30, 0 };
    const frame = [3]u8{ 200, 150, 100 };
    // As GDI leaves it: a square frame, one pixel wide, the alpha unset.
    var square: [width * height][4]u8 = undefined;
    for (&square, 0..) |*p, i| {
        const x = i % width;
        const y = i / width;
        p.* = if (x == 0 or y == 0 or x == width - 1 or y == height - 1) .{ frame[0], frame[1], frame[2], 0 } else fill;
    }

    // No round corner: only the alpha is new.
    var pixels = square;
    roundOff(&pixels, width, 1, win32.rgb(frame[2], frame[1], frame[0]), .{});
    for (pixels, square) |p, was| try testing.expectEqual([4]u8{ was[0], was[1], was[2], 255 }, p);

    pixels = square;
    roundOff(&pixels, width, 1, win32.rgb(frame[2], frame[1], frame[0]), .all(8));
    var clear: usize = 0;
    var blended: usize = 0;
    for (0..height) |y| for (0..width) |x| {
        const p = pixels[y * width + x];
        // Premultiplied, and the same in each corner.
        for (p[0..3]) |c| try testing.expect(c <= p[3]);
        try testing.expectEqual(p, pixels[y * width + width - 1 - x]);
        try testing.expectEqual(p, pixels[(height - 1 - y) * width + x]);
        const corner = @min(x, width - 1 - x) < 8 and @min(y, height - 1 - y) < 8;
        if (!corner) {
            const was = square[y * width + x];
            try testing.expectEqual([4]u8{ was[0], was[1], was[2], 255 }, p);
        }
        if (p[3] == 0) clear += 1 else if (p[3] < 255) blended += 1;
    };
    // The tip of each corner is gone, its edge is smooth, and what the
    // four take away is what circles of that radius leave of their squares.
    try testing.expectEqual([4]u8{ 0, 0, 0, 0 }, pixels[0]);
    try testing.expect(clear >= 4 * 4);
    try testing.expect(blended >= 4 * 6);
    var taken: f64 = 0;
    for (pixels) |p| taken += 1 - @as(f64, @floatFromInt(p[3])) / 255;
    try testing.expectApproxEqRel((4 - std.math.pi) * 64, taken, 0.05);
    // The frame goes round: half way round the curve is its colour, 45
    // degrees in from the corner, and the fill just inside it.
    const on: usize = 2;
    try testing.expect(pixels[on * width + on][3] >= 128);
    try testing.expect(pixels[on * width + on][0] > 100);
    try testing.expectEqual([4]u8{ 10, 20, 30, 255 }, pixels[(on + 2) * width + on + 2]);

    // One corner alone, as a link preview's: the other three stay square.
    pixels = square;
    roundOff(&pixels, width, 1, win32.rgb(frame[2], frame[1], frame[0]), .{ .upper_right = 6 });
    try testing.expectEqual(0, pixels[width - 1][3]);
    for ([_]usize{ 0, (height - 1) * width, height * width - 1 }) |i| try testing.expectEqual(255, pixels[i][3]);
    pixels = square;
    roundOff(&pixels, width, 1, win32.rgb(frame[2], frame[1], frame[0]), .{ .upper_left = 6 });
    try testing.expectEqual(0, pixels[0][3]);
    for ([_]usize{ width - 1, (height - 1) * width, height * width - 1 }) |i| try testing.expectEqual(255, pixels[i][3]);

    // Text cut at a corner: kept inside the curve, gone outside it.
    pixels = square;
    for (0..8) |i| pixels[(i + 1) * width + i + 1] = .{ 255, 255, 255, 0 };
    roundOff(&pixels, width, 1, win32.rgb(frame[2], frame[1], frame[0]), .all(8));
    try testing.expectEqual([4]u8{ 255, 255, 255, 255 }, pixels[7 * width + 7]);
    try testing.expectEqual([4]u8{ 0, 0, 0, 0 }, pixels[0]);

    // Corners wider than the label meet in its middle, and one a pixel
    // high has none.
    pixels = square;
    roundOff(&pixels, width, 1, win32.rgb(frame[2], frame[1], frame[0]), .all(100));
    try testing.expectEqual(0, pixels[0][3]);
    try testing.expect(pixels[(height / 2) * width][3] > 250);
    roundOff(pixels[0..width], width, 1, win32.rgb(frame[2], frame[1], frame[0]), .all(8));
    for (pixels[0..width]) |p| try testing.expectEqual(255, p[3]);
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
