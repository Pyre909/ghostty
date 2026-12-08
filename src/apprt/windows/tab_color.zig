//! The colour a tab can be given from its menu (`ContextMenu`), shown as
//! a filled circle before its title (`TabBar.drawMark`) and kept with
//! the tab between runs (`State.Tab.color`). The colours are GTK's:
//! libadwaita's nine accent colours, in the order of its tab colour
//! dialog (`tab_color_dialog.zig` in src/apprt/gtk/class), under the
//! names that dialog shows, which are the ones the translations are of. macOS has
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

const testing = std.testing;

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
