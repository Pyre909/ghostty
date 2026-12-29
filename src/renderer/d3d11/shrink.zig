//! A smaller copy of a picture, each of its pixels the average of the light
//! of what it covers: a terminal's thumbnail (Picture.zig).
//!
//! The bytes are sRGB, which is not in proportion to light, so an average of
//! the bytes themselves comes out too dark. That shows most where a
//! thumbnail is made of thin light strokes on a dark ground, as a
//! terminal's is. The averages are taken of the light, over the exact area
//! of each new pixel, parts of a pixel at its edges included, so a picture
//! of any size is covered evenly.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// Red, green and blue as light, in the order of the bytes, and nothing.
const Light = @Vector(4, f32);

/// A picture in memory: 4 bytes a pixel, blue, green, red and alpha, the
/// top row first.
pub const Source = struct {
    pixels: [*]const u8,
    /// Bytes from the start of one row to that of the next.
    pitch: usize,
    width: usize,
    height: usize,
};

/// What is seen through a source premultiplied with its alpha.
pub const Behind = struct {
    /// Blue, green and red.
    color: [3]u8,
    /// Whether the source was premultiplied in light, as linear blending
    /// does, and not as sRGB values. The two are then put together in
    /// light too, so that a colour let through in part, on itself, is that
    /// colour either way.
    linear: bool,
};

/// Fill `out`, `width` by `height`, with all of `from`, which is at least as
/// large each way. What is written is opaque. `behind` is null for a source
/// whose alpha says nothing.
pub fn shrink(
    alloc: Allocator,
    out: [][4]u8,
    width: usize,
    height: usize,
    from: Source,
    behind: ?Behind,
) Allocator.Error!void {
    std.debug.assert(width > 0 and height > 0 and out.len == width * height);
    std.debug.assert(width <= from.width and height <= from.height);

    // Across first, then down. Both count in parts of a pixel that make
    // whole ones of either picture: across, a pixel of the source is
    // `width` parts, and one of `out` is `from.width`.
    const rows = try alloc.alloc(Light, 2 * width);
    defer alloc.free(rows);
    const row = rows[0..width];
    const sums = rows[width..];
    @memset(sums, @splat(0));
    const per_pixel: Light = @splat(1 / (@as(f32, @floatFromInt(from.width)) * @as(f32, @floatFromInt(from.height))));

    var y: usize = 0;
    var room = from.height;
    for (0..from.height) |from_y| {
        across(row, (from.pixels + from_y * from.pitch)[0 .. from.width * 4], behind);
        var left = height;
        while (left > 0) {
            const parts = @min(left, room);
            const share: Light = @splat(@floatFromInt(parts));
            for (sums, row) |*sum, light| sum.* += light * share;
            left -= parts;
            room -= parts;
            if (room > 0) break;

            for (out[y * width ..][0..width], sums) |*pixel, sum| {
                const light = sum * per_pixel;
                pixel.* = .{ byteOf(light[0]), byteOf(light[1]), byteOf(light[2]), 255 };
            }
            @memset(sums, @splat(0));
            y += 1;
            room = from.height;
        }
    }
    std.debug.assert(y == height);
}

/// The sums of one row of the source, `from`, over the pixels of `row`.
fn across(row: []Light, from: []const u8, behind: ?Behind) void {
    @memset(row, @splat(0));
    const from_width = from.len / 4;
    var x: usize = 0;
    var room = from_width;
    for (0..from_width) |from_x| {
        const light = lightOf(from[from_x * 4 ..][0..4].*, behind);
        var left = row.len;
        while (left > 0) {
            const parts = @min(left, room);
            row[x] += light * @as(Light, @splat(@floatFromInt(parts)));
            left -= parts;
            room -= parts;
            if (room > 0) break;
            x += 1;
            room = from_width;
        }
    }
}

/// The light of one pixel of the source, with `behind` seen through it.
fn lightOf(pixel: [4]u8, behind: ?Behind) Light {
    var bytes = pixel[0..3].*;
    const through: u32 = 255 - @as(u32, pixel[3]);
    if (through > 0) if (behind) |b| {
        if (b.linear) {
            const part: f32 = @floatFromInt(through);
            return lightOfBytes(bytes) + lightOfBytes(b.color) * @as(Light, @splat(part / 255));
        }
        for (&bytes, b.color) |*byte, under| {
            byte.* = @intCast(@min(255, byte.* + (under * through + 127) / 255));
        }
    };
    return lightOfBytes(bytes);
}

fn lightOfBytes(bytes: [3]u8) Light {
    return .{ light_of_byte[bytes[0]], light_of_byte[bytes[1]], light_of_byte[bytes[2]], 0 };
}

/// The light an sRGB value stands for, both 0 to 1 (IEC 61966-2-1).
fn decode(value: f64) f64 {
    return if (value <= 0.04045) value / 12.92 else std.math.pow(f64, (value + 0.055) / 1.055, 2.4);
}

const light_of_byte: [256]f32 = table: {
    @setEvalBranchQuota(1_000_000);
    var table: [256]f32 = undefined;
    for (&table, 0..) |*light, byte| light.* = @floatCast(decode(@as(f64, byte) / 255));
    break :table table;
};

/// For each byte but the last, the least light that is nearer the next one,
/// as sRGB values.
const next_from: [255]f32 = table: {
    @setEvalBranchQuota(1_000_000);
    var table: [255]f32 = undefined;
    for (&table, 0..) |*light, byte| light.* = @floatCast(decode((@as(f64, byte) + 0.5) / 255));
    break :table table;
};

/// How many equal steps of light `byte_of_step` has. A step is smaller than
/// the least distance between two values of `next_from`, so `byteOf` goes on
/// from the byte at the step by one at most.
const steps = 4096;

/// The byte of each step's first light.
const byte_of_step: [steps + 1]u8 = table: {
    @setEvalBranchQuota(1_000_000);
    var table: [steps + 1]u8 = undefined;
    var byte: u8 = 0;
    for (&table, 0..) |*b, step| {
        const light = @as(f32, step) / steps;
        while (byte < 255 and light >= next_from[byte]) byte += 1;
        b.* = byte;
    }
    break :table table;
};

/// The byte whose sRGB value is nearest that of `light`.
fn byteOf(light: f32) u8 {
    const l = std.math.clamp(light, 0, 1);
    const byte = byte_of_step[@intFromFloat(l * steps)];
    return if (byte < 255 and l >= next_from[byte]) byte + 1 else byte;
}

/// For tests: the sRGB value of `light`, both 0 to 1 (IEC 61966-2-1).
fn encode(light: f64) f64 {
    return if (light <= 0.0031308) light * 12.92 else 1.055 * std.math.pow(f64, light, 1.0 / 2.4) - 0.055;
}

test "d3d11 shrink: light goes back to the byte it came from, and to the nearest between two" {
    const testing = std.testing;
    for (0..256) |byte| try testing.expectEqual(byte, byteOf(light_of_byte[byte]));
    for (1..steps) |step| try testing.expect(byte_of_step[step] - byte_of_step[step - 1] <= 1);
    // Against the formula the other way round, off the steps too.
    for (0..100_003) |i| {
        const light = @as(f64, @floatFromInt(i)) / 100_002;
        const exact = encode(light) * 255;
        const got: f64 = @floatFromInt(byteOf(@floatCast(light)));
        try testing.expect(@abs(exact - got) <= 0.501);
    }
    // What rounding may leave outside.
    try testing.expectEqual(0, byteOf(-0.001));
    try testing.expectEqual(255, byteOf(1.001));
}

test "d3d11 shrink: each pixel is the light of the area it covers" {
    // Against the same average worked out one new pixel at a time, from the
    // pixels under it and how much of each.
    const testing = std.testing;
    const alloc = testing.allocator;
    var random: std.Random.DefaultPrng = .init(20);
    const Case = struct { from: [2]usize, to: [2]usize };
    for ([_]Case{
        .{ .from = .{ 12, 8 }, .to = .{ 3, 2 } },
        .{ .from = .{ 12, 8 }, .to = .{ 5, 3 } },
        .{ .from = .{ 13, 7 }, .to = .{ 12, 6 } },
        .{ .from = .{ 13, 7 }, .to = .{ 13, 2 } },
        .{ .from = .{ 13, 7 }, .to = .{ 4, 7 } },
        .{ .from = .{ 9, 9 }, .to = .{ 1, 1 } },
        .{ .from = .{ 1, 1 }, .to = .{ 1, 1 } },
        .{ .from = .{ 101, 67 }, .to = .{ 37, 24 } },
    }) |c| {
        // Rows further apart than they are long, as a texture's.
        const pitch = c.from[0] * 4 + 12;
        const pixels = try alloc.alloc(u8, pitch * c.from[1]);
        defer alloc.free(pixels);
        random.random().bytes(pixels);
        const out = try alloc.alloc([4]u8, c.to[0] * c.to[1]);
        defer alloc.free(out);
        try shrink(alloc, out, c.to[0], c.to[1], .{
            .pixels = pixels.ptr,
            .pitch = pitch,
            .width = c.from[0],
            .height = c.from[1],
        }, null);

        const wide = @as(f64, @floatFromInt(c.from[0])) / @as(f64, @floatFromInt(c.to[0]));
        const high = @as(f64, @floatFromInt(c.from[1])) / @as(f64, @floatFromInt(c.to[1]));
        for (0..c.to[1]) |y| for (0..c.to[0]) |x| {
            const pixel = out[y * c.to[0] + x];
            try testing.expectEqual(255, pixel[3]);
            for (0..3) |channel| {
                var light: f64 = 0;
                for (0..c.from[1]) |from_y| for (0..c.from[0]) |from_x| {
                    const covered = overlap(x, wide, from_x) * overlap(y, high, from_y);
                    const byte = pixels[from_y * pitch + from_x * 4 + channel];
                    light += covered * decode(@as(f64, @floatFromInt(byte)) / 255);
                };
                light /= wide * high;
                try testing.expect(@abs(encode(light) * 255 - @as(f64, @floatFromInt(pixel[channel]))) <= 0.51);
            }
        };
    }
}

/// For tests: how much of the source's pixel `from` lies under the new pixel
/// `at`, each new one `size` of the source's wide.
fn overlap(at: usize, size: f64, from: usize) f64 {
    const start = @as(f64, @floatFromInt(at)) * size;
    const low: f64 = @floatFromInt(from);
    return @max(0, @min(start + size, low + 1) - @max(start, low));
}

test "d3d11 shrink: a picture of the same size is the same, and one colour stays that colour" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var pixels: [256][4]u8 = undefined;
    for (&pixels, 0..) |*p, i| p.* = .{ @intCast(i), @intCast(255 - i), @intCast(i ^ 0x55), 9 };
    var same: [256][4]u8 = undefined;
    try shrink(alloc, &same, 16, 16, .{ .pixels = @ptrCast(&pixels), .pitch = 64, .width = 16, .height = 16 }, null);
    for (pixels, same) |was, is| try testing.expectEqual([4]u8{ was[0], was[1], was[2], 255 }, is);

    for (0..256) |byte| {
        const b: u8 = @intCast(byte);
        @memset(&pixels, .{ b, 255 - b, 40, 0 });
        var few: [7 * 5][4]u8 = undefined;
        try shrink(alloc, &few, 7, 5, .{ .pixels = @ptrCast(&pixels), .pitch = 64, .width = 16, .height = 16 }, null);
        for (few) |p| try testing.expectEqual([4]u8{ b, 255 - b, 40, 255 }, p);
    }
}

test "d3d11 shrink: black and white in turn make the gray that gives half the light" {
    // 188, and not the 128 between the bytes.
    const testing = std.testing;
    var pixels: [64][4]u8 = undefined;
    for (&pixels, 0..) |*p, i| p.* = if ((i + i / 8) % 2 == 0) .{ 0, 0, 0, 255 } else .{ 255, 255, 255, 255 };
    var out: [16][4]u8 = undefined;
    try shrink(testing.allocator, &out, 4, 4, .{ .pixels = @ptrCast(&pixels), .pitch = 32, .width = 8, .height = 8 }, null);
    for (out) |p| try testing.expectEqual([4]u8{ 188, 188, 188, 255 }, p);
}

test "d3d11 shrink: what is behind a picture is seen where it lets it through" {
    // Premultiplied: whole, half and none of it there, on blue 200, green
    // 100, red 50.
    const testing = std.testing;
    const pixels = [_][4]u8{ .{ 10, 20, 30, 255 }, .{ 10, 20, 30, 128 }, .{ 0, 0, 0, 0 }, .{ 255, 255, 255, 128 } };
    var out: [4][4]u8 = undefined;
    const from: Source = .{ .pixels = @ptrCast(&pixels), .pitch = 16, .width = 4, .height = 1 };
    for ([_]bool{ false, true }, [_][4]u8{ .{ 110, 70, 55, 255 }, .{ 147, 75, 47, 255 } }) |linear, half| {
        try shrink(testing.allocator, &out, 4, 1, from, .{ .color = .{ 200, 100, 50 }, .linear = linear });
        try testing.expectEqual([4][4]u8{
            .{ 10, 20, 30, 255 },
            half,
            .{ 200, 100, 50, 255 },
            // More than there is room for.
            .{ 255, 255, 255, 255 },
        }, out);
    }
    // Not asked about, the alpha says nothing.
    try shrink(testing.allocator, &out, 4, 1, from, null);
    for (pixels, out) |was, is| try testing.expectEqual([4]u8{ was[0], was[1], was[2], 255 }, is);
}

test "d3d11 shrink: a colour let through in part, on itself, is that colour" {
    // A terminal's background, in a frame, is as it is beside the frame,
    // for every shade and every opacity, premultiplied either way.
    const testing = std.testing;
    var out: [256][4]u8 = undefined;
    for ([_]bool{ false, true }) |linear| for (0..256) |alpha| {
        const part = @as(f64, @floatFromInt(alpha)) / 255;
        for (0..256) |shade| {
            const value = @as(f64, @floatFromInt(shade)) / 255;
            const kept = if (linear) encode(decode(value) * part) else value * part;
            const b: u8 = @intFromFloat(@round(kept * 255));
            const pixel = [4]u8{ b, b, b, @intCast(alpha) };
            const one = out[shade..][0..1];
            const color: u8 = @intCast(shade);
            try shrink(testing.allocator, one, 1, 1, .{ .pixels = &pixel, .pitch = 4, .width = 1, .height = 1 }, .{
                .color = @splat(color),
                .linear = linear,
            });
            errdefer std.debug.print("shade {d} alpha {d} linear {}\n", .{ shade, alpha, linear });
            // Two roundings meet as bytes.
            const off = @abs(@as(i32, one[0][0]) - color);
            try testing.expect(off <= @intFromBool(!linear));
        }
    };
}

test "d3d11 shrink: no memory leaves nothing behind" {
    var out: [1][4]u8 = undefined;
    const pixels = [_]u8{ 1, 2, 3, 4 };
    try std.testing.expectError(error.OutOfMemory, shrink(std.testing.failing_allocator, &out, 1, 1, .{
        .pixels = &pixels,
        .pitch = 4,
        .width = 1,
        .height = 1,
    }, null));
}
