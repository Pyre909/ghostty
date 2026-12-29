//! The thumbnails in a window's tab overview (TabOverview.zig): of each
//! terminal its cards show, a small copy of the frame its renderer drew
//! (`Surface.exportFrame`), for as long as the overview is open.
//!
//! One terminal is asked at a time: a hidden one has let go of what it
//! draws with, and takes it again for its frame, so that all of them at
//! once would need as much memory as if they all showed.

const std = @import("std");
const Allocator = std.mem.Allocator;

const renderer = @import("../../renderer.zig");
const Chrome = @import("Chrome.zig");

const Thumbnails = @This();

pub const Frame = renderer.Renderer.ExportedFrame;

list: std.ArrayList(Thumbnail) = .empty,
/// The terminal whose answer is awaited (`Thumbnail.id`), 0 for none.
asking: u64 = 0,

/// What a terminal is asked for: a frame of its size, this many pixels,
/// at this part of it. Asked again for another.
pub const Ask = struct {
    width: u32,
    height: u32,
    scale: f32,
};

pub const Thumbnail = struct {
    /// Which terminal's: its core surface's `id`, never 0.
    id: u64,
    /// What it was last asked for; null once that is out of date, or it
    /// is to be asked again.
    asked: ?Ask,
    /// Whether its last answer was that it could not draw one.
    failed: bool = false,
    /// The last frame it gave, if it could.
    frame: ?Frame = null,
    /// `frame`'s own number (`Chrome.Image.serial`).
    serial: u64 = 0,

    /// `frame` as a canvas draws it.
    pub fn image(self: *const Thumbnail) ?Chrome.Image {
        const frame = self.frame orelse return null;
        return .{ .pixels = frame.pixels, .width = frame.width, .height = frame.height, .serial = self.serial };
    }
};

/// The number of the last frame any overview was given. The main thread's.
var last_serial: u64 = 0;

pub fn deinit(self: *Thumbnails, alloc: Allocator) void {
    for (self.list.items) |*t| if (t.frame) |*frame| frame.deinit();
    self.list.deinit(alloc);
    self.* = .{};
}

pub fn find(self: *const Thumbnails, id: u64) ?*Thumbnail {
    for (self.list.items) |*t| if (t.id == id) return t;
    return null;
}

/// Whether terminal `id` is to be asked for `ask`: it was not yet, or, if
/// `again`, it was for another.
pub fn wants(self: *const Thumbnails, id: u64, ask: Ask, again: bool) bool {
    const t = self.find(id) orelse return true;
    return again and !std.meta.eql(t.asked, ask);
}

/// Terminal `id` is asked for `ask`. Its last frame stays until another
/// comes.
pub fn asked(self: *Thumbnails, alloc: Allocator, id: u64, ask: Ask) Allocator.Error!void {
    std.debug.assert(id != 0 and self.asking == 0);
    if (self.find(id)) |t| {
        t.asked = ask;
    } else try self.list.append(alloc, .{ .id = id, .asked = ask });
    self.asking = id;
}

/// Terminal `id` answered, with `frame`, or null if it could not draw one.
/// It is then asked once more: a hidden terminal finds out that the GPU was
/// reset only as it draws, and draws again on a new device. After that not
/// until `retry`. Whether it was ever asked: if not, `frame` is still the
/// caller's.
pub fn answered(self: *Thumbnails, id: u64, frame: ?Frame) bool {
    const t = self.find(id) orelse return false;
    if (self.asking == id) self.asking = 0;
    const new = frame orelse {
        if (!t.failed) t.asked = null;
        t.failed = true;
        return true;
    };
    t.failed = false;
    if (t.frame) |*old| old.deinit();
    t.frame = new;
    last_serial += 1;
    t.serial = last_serial;
    // The answer to what it was asked before: the next is still to come,
    // but is not awaited any more.
    if (t.asked) |ask| if (ask.scale != new.scale) {
        t.asked = null;
    };
    return true;
}

/// The terminals draw otherwise now, so each is asked again. One that has
/// yet to answer is not waited for: its frame may be of either kind, and
/// the next replaces it.
pub fn outdate(self: *Thumbnails) void {
    for (self.list.items) |*t| {
        t.asked = null;
        t.failed = false;
    }
    self.asking = 0;
}

/// The GPU draws again: the terminals that could not are asked again.
/// Whether there are any.
pub fn retry(self: *Thumbnails) bool {
    var any = false;
    for (self.list.items) |*t| if (t.failed) {
        t.failed = false;
        t.asked = null;
        any = true;
    };
    return any;
}

/// Forget the terminals `there.has(id)` is false for.
pub fn sweep(self: *Thumbnails, there: anytype) void {
    var i: usize = 0;
    while (i < self.list.items.len) {
        const t = &self.list.items[i];
        if (there.has(t.id)) {
            i += 1;
            continue;
        }
        if (self.asking == t.id) self.asking = 0;
        if (t.frame) |*frame| frame.deinit();
        _ = self.list.swapRemove(i);
    }
}

/// For tests: a frame of one colour, `width` by `height`.
pub fn testFrame(alloc: Allocator, width: u32, height: u32, scale: f32, color: [3]u8) !Frame {
    const pixels = try alloc.alloc([4]u8, width * height);
    @memset(pixels, .{ color[2], color[1], color[0], 255 });
    return .{ .alloc = alloc, .pixels = pixels, .width = width, .height = height, .scale = scale };
}

test "win32: a tab overview's thumbnails: asked for once, and again for another size" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var all: Thumbnails = .{};
    defer all.deinit(alloc);
    const half: Ask = .{ .width = 80, .height = 40, .scale = 0.5 };

    try testing.expect(all.wants(1, half, false));
    try all.asked(alloc, 1, half);
    try testing.expectEqual(1, all.asking);
    try testing.expect(!all.wants(1, half, true));
    try testing.expect(all.find(1).?.image() == null);

    // Nobody's: it is left to the caller.
    var other = try testFrame(alloc, 4, 2, 0.5, .{ 1, 2, 3 });
    try testing.expect(!all.answered(2, other));
    other.deinit();
    try testing.expectEqual(1, all.asking);

    try testing.expect(all.answered(1, try testFrame(alloc, 40, 20, 0.5, .{ 1, 2, 3 })));
    try testing.expectEqual(0, all.asking);
    const first = all.find(1).?.image().?;
    try testing.expectEqual([2]u32{ 40, 20 }, [2]u32{ first.width, first.height });
    try testing.expect(!all.wants(1, half, true));

    // At another scale, or as the terminal's size changed, but not in the
    // middle of a size drag.
    for ([_]Ask{
        .{ .width = 80, .height = 40, .scale = 0.25 },
        .{ .width = 81, .height = 40, .scale = 0.5 },
        .{ .width = 80, .height = 41, .scale = 0.5 },
    }) |ask| {
        try testing.expect(all.wants(1, ask, true));
        try testing.expect(!all.wants(1, ask, false));
    }

    // The frame it has stays until the next, which has a number of its own.
    const quarter: Ask = .{ .width = 80, .height = 40, .scale = 0.25 };
    try all.asked(alloc, 1, quarter);
    try testing.expectEqual(first.serial, all.find(1).?.image().?.serial);
    try testing.expect(all.answered(1, try testFrame(alloc, 20, 10, 0.25, .{ 1, 2, 3 })));
    const second = all.find(1).?.image().?;
    try testing.expect(second.serial != first.serial);
    try testing.expectEqual(20, second.width);

    // One that cannot draw is asked for the same once more, and then not
    // until the GPU draws again.
    try testing.expect(!all.retry());
    for (0..2) |_| {
        for ([_]bool{ true, false }) |more| {
            try all.asked(alloc, 2, half);
            try testing.expect(all.answered(2, null));
            try testing.expectEqual(0, all.asking);
            try testing.expectEqual(more, all.wants(2, half, true));
            try testing.expect(all.find(2).?.image() == null);
        }
        try testing.expect(all.retry());
        try testing.expect(all.wants(2, half, true));
        // One that could is not asked again for that.
        try testing.expect(!all.wants(1, quarter, true));
    }
    // One that did, after it could not, has two more tries again.
    try all.asked(alloc, 2, half);
    try testing.expect(all.answered(2, null));
    try all.asked(alloc, 2, half);
    try testing.expect(all.answered(2, try testFrame(alloc, 40, 20, 0.5, .{ 1, 2, 3 })));
    try testing.expect(!all.wants(2, half, true));
    try testing.expect(!all.retry());
    try all.asked(alloc, 2, quarter);
    try testing.expect(all.answered(2, null));
    try testing.expect(all.wants(2, quarter, true));
}

test "win32: a tab overview's thumbnails that are out of date are asked for again" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var all: Thumbnails = .{};
    defer all.deinit(alloc);
    const half: Ask = .{ .width = 80, .height = 40, .scale = 0.5 };
    const quarter: Ask = .{ .width = 80, .height = 40, .scale = 0.25 };

    // While one is awaited: it is asked again without waiting for it, and
    // the answer to the first is taken, then the second in its place.
    try all.asked(alloc, 1, half);
    all.outdate();
    try testing.expectEqual(0, all.asking);
    try testing.expect(all.wants(1, half, true));
    try all.asked(alloc, 1, half);
    try testing.expect(all.answered(1, try testFrame(alloc, 40, 20, 0.5, .{ 1, 2, 3 })));
    try testing.expect(all.answered(1, try testFrame(alloc, 40, 20, 0.5, .{ 4, 5, 6 })));
    try testing.expectEqual([4]u8{ 6, 5, 4, 255 }, all.find(1).?.image().?.pixels[0]);

    // An answer at the scale asked before leaves it to be asked again.
    try all.asked(alloc, 1, quarter);
    try testing.expect(all.answered(1, try testFrame(alloc, 40, 20, 0.5, .{ 1, 2, 3 })));
    try testing.expectEqual(0, all.asking);
    try testing.expect(all.wants(1, quarter, true));

    // A terminal that is gone goes, awaited or not, and no other.
    try all.asked(alloc, 2, half);
    try testing.expect(all.answered(2, null));
    try all.asked(alloc, 3, half);
    const There = struct {
        id: u64,
        pub fn has(self: @This(), id: u64) bool {
            return id == self.id;
        }
    };
    all.sweep(There{ .id = 3 });
    try testing.expectEqual(1, all.list.items.len);
    try testing.expectEqual(3, all.asking);
    all.sweep(There{ .id = 2 });
    try testing.expectEqual(0, all.list.items.len);
    try testing.expectEqual(0, all.asking);
}
