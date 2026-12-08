//! The colour a tab can be given from its menu (`ContextMenu`), shown as
//! a filled circle before its title (`TabBar`) and kept with the tab
//! between runs (`State.Tab.color`). The colours are GTK's: libadwaita's
//! nine accent colours, in the order of its tab colour dialog
//! (`tab_color_dialog.zig` in src/apprt/gtk/class), under the names that
//! dialog shows, which are the ones the translations are of. macOS has
//! the same nine under its own system colours, its Graphite where GTK
//! has Slate (TerminalTabColor.swift). No colour is null, as GTK's
//! `?adw.AccentColor`.
//!
//! No core action sets it: like GTK's and macOS's, it is the runtime's
//! own, chosen from the tab's menu only.

const std = @import("std");

pub const TabColor = enum {
    blue,
    teal,
    green,
    yellow,
    orange,
    red,
    pink,
    purple,
    slate,

    /// Red, green and blue.
    pub const Rgb = [3]u8;

    /// As GTK draws its swatch and its tab's mark: libadwaita's colour
    /// for the accent, the same in a light and a dark theme
    /// (`adw_accent_color_to_rgba` in libadwaita's adw-accent-color.c).
    pub fn rgb(self: TabColor) Rgb {
        return switch (self) {
            .blue => .{ 0x35, 0x84, 0xe4 },
            .teal => .{ 0x21, 0x90, 0xa4 },
            .green => .{ 0x3a, 0x94, 0x4a },
            .yellow => .{ 0xc8, 0x88, 0x00 },
            .orange => .{ 0xed, 0x5b, 0x00 },
            .red => .{ 0xe6, 0x2d, 0x42 },
            .pink => .{ 0xd5, 0x61, 0x99 },
            .purple => .{ 0x91, 0x41, 0xac },
            .slate => .{ 0x6f, 0x83, 0x96 },
        };
    }

    /// As the source words it: GTK's name for the colour, which the
    /// translations are of.
    pub fn label(self: TabColor) [:0]const u8 {
        return switch (self) {
            .blue => "Blue",
            .teal => "Teal",
            .green => "Green",
            .yellow => "Yellow",
            .orange => "Orange",
            .red => "Red",
            .pink => "Pink",
            .purple => "Purple",
            .slate => "Slate",
        };
    }
};

/// GTK's name for no colour.
pub const none_label: [:0]const u8 = "None";

/// How much of the pixel at `x`, `y` a circle that fills a square `size`
/// pixels wide covers, from 0 to 255: the share of the pixel's 16 sample
/// points, a 4 by 4 grid, that lie inside it. A mark's edge is drawn
/// with it, so that a circle some ten pixels wide is round, which GDI's
/// own, with no shades at its edge, is not.
pub fn coverage(size: u16, x: u16, y: u16) u8 {
    if (x >= size or y >= size) return 0;
    // In eighths of a pixel: the samples of pixel p are at 8p + 1, 3, 5
    // and 7, the centre at 4 * size, and the radius 4 * size.
    const c: i32 = 4 * @as(i32, size);
    var inside: u32 = 0;
    for ([_]i32{ 1, 3, 5, 7 }) |sy| {
        const dy = 8 * @as(i32, y) + sy - c;
        for ([_]i32{ 1, 3, 5, 7 }) |sx| {
            const dx = 8 * @as(i32, x) + sx - c;
            if (dx * dx + dy * dy <= c * c) inside += 1;
        }
    }
    return @intCast((inside * 255 + 8) / 16);
}

/// `fg` over `bg` where `alpha` of 255 of the pixel is `fg`'s, each
/// channel rounded to nearest.
pub fn blend(fg: TabColor.Rgb, bg: TabColor.Rgb, alpha: u8) TabColor.Rgb {
    var out: TabColor.Rgb = undefined;
    for (&out, fg, bg) |*o, f, b| {
        const a: u32 = alpha;
        o.* = @intCast((@as(u32, f) * a + @as(u32, b) * (255 - a) + 127) / 255);
    }
    return out;
}

const testing = std.testing;

test "win32: a tab colour's circle is whole in the middle, nothing at the corners, and the same in each quarter" {
    for ([_]u16{ 1, 2, 7, 10, 15, 20, 33 }) |size| {
        var total: u64 = 0;
        for (0..size) |yy| for (0..size) |xx| {
            const x: u16 = @intCast(xx);
            const y: u16 = @intCast(yy);
            const v = coverage(size, x, y);
            total += v;
            // Mirrored left to right, top to bottom, and across the diagonal.
            try testing.expectEqual(v, coverage(size, size - 1 - x, y));
            try testing.expectEqual(v, coverage(size, x, size - 1 - y));
            try testing.expectEqual(v, coverage(size, y, x));
        };
        if (size >= 7) {
            try testing.expectEqual(255, coverage(size, size / 2, size / 2));
            try testing.expectEqual(0, coverage(size, 0, 0));
            // A pixel half way along an edge is nearly all inside.
            try testing.expect(coverage(size, size / 2, 0) >= 191);
        }
        // The circle's share of its square is a quarter of pi, 0.785:
        // within a twentieth of it from seven pixels on.
        const share = @as(f64, @floatFromInt(total)) / (255.0 * @as(f64, @floatFromInt(@as(u32, size) * size)));
        if (size >= 7) try testing.expectApproxEqAbs(std.math.pi / 4.0, share, 0.05);
        // Outside the square there is nothing.
        try testing.expectEqual(0, coverage(size, size, 0));
        try testing.expectEqual(0, coverage(size, 0, size));
    }
}

test "win32: a tab colour blended is itself where it covers, the background where it does not, and between them between" {
    const fg: TabColor.Rgb = .{ 0xe6, 0x2d, 0x42 };
    const bg: TabColor.Rgb = .{ 0x20, 0x20, 0x20 };
    try testing.expectEqual(fg, blend(fg, bg, 255));
    try testing.expectEqual(bg, blend(fg, bg, 0));
    try testing.expectEqual(TabColor.Rgb{ 0x83, 0x27, 0x31 }, blend(fg, bg, 128));
    // Never outside the two, whatever the share.
    for (0..256) |a| {
        const v = blend(fg, bg, @intCast(a));
        for (v, fg, bg) |c, f, b| try testing.expect(c >= @min(f, b) and c <= @max(f, b));
    }
}

test "win32: every tab colour has its own name and colour, GTK's" {
    const all = std.enums.values(TabColor);
    try testing.expectEqual(9, all.len);
    for (all, 0..) |a, i| for (all[i + 1 ..]) |b| {
        try testing.expect(!std.mem.eql(u8, a.label(), b.label()));
        try testing.expect(!std.mem.eql(u8, &a.rgb(), &b.rgb()));
    };
    // The names GTK's dialog shows and the colours libadwaita gives its
    // accents, copied from the two sources apart from the table above.
    const gtk = [_]struct { TabColor, []const u8, u24 }{
        .{ .blue, "Blue", 0x3584e4 },
        .{ .teal, "Teal", 0x2190a4 },
        .{ .green, "Green", 0x3a944a },
        .{ .yellow, "Yellow", 0xc88800 },
        .{ .orange, "Orange", 0xed5b00 },
        .{ .red, "Red", 0xe62d42 },
        .{ .pink, "Pink", 0xd56199 },
        .{ .purple, "Purple", 0x9141ac },
        .{ .slate, "Slate", 0x6f8396 },
    };
    for (gtk, all) |g, color| {
        // In the dialog's order.
        try testing.expectEqual(g[0], color);
        try testing.expectEqualStrings(g[1], color.label());
        const rgb = color.rgb();
        try testing.expectEqual(g[2], @as(u24, rgb[0]) << 16 | @as(u24, rgb[1]) << 8 | rgb[2]);
    }
}
