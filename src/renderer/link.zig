const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const oni = @import("oniguruma");
const inputpkg = @import("../input.zig");
const terminal = @import("../terminal/main.zig");
const point = terminal.point;
const Screen = terminal.Screen;
const Terminal = terminal.Terminal;

const log = std.log.scoped(.renderer_link);

/// The work one regex search may do before it gives up, in Oniguruma
/// retry steps (its backtracking counter, not bytes or time).
///
/// A search for highlights runs on the renderer thread during a frame
/// update, over every line of the viewport, so it has to end. The
/// budget grows with the text because a search that finds nothing
/// visits every byte: the default URL regex was measured at up to 24
/// steps per byte on ordinary text without links (`ls -l` output,
/// wrapped prose, hex), so a fixed budget would stop on a long wrapped
/// line before reaching a link near its end. The factor is twice that.
/// Some text costs far more (a long run of `dir/dir/`), and a search
/// over it gives up.
///
/// The floor is the budget of the search for the link under the
/// pointer (terminal.StringMap), so the search here never has less
/// than that one. The two can still disagree: that search sees the
/// whole wrapped line, and this one only the rows in the viewport. A
/// costly line that starts above the viewport can then give up here,
/// and a link on it is opened by a click but not highlighted.
fn searchRetryLimit(len: usize) usize {
    return @max(terminal.StringMap.oni_search_retry_limit, len *| 48);
}

/// The link configuration needed for renderers.
pub const Link = struct {
    /// The regular expression to match the link against.
    regex: oni.Regex,

    /// The situations in which the link should be highlighted.
    highlight: inputpkg.Link.Highlight,

    pub fn deinit(self: *Link) void {
        self.regex.deinit();
    }

    /// Returns true if this link's highlight condition matches the given mouse state.
    fn active(
        self: *const Link,
        mouse_viewport: ?point.Coordinate,
        mouse_mods: inputpkg.Mods,
    ) bool {
        return switch (self.highlight) {
            .always => true,
            .always_mods => |v| mouse_mods.equal(v),
            .hover => mouse_viewport != null,
            .hover_mods => |v| mouse_viewport != null and mouse_mods.equal(v),
        };
    }
};

/// A set of links. This provides a higher level API for renderers
/// to match against a viewport and determine if cells are part of
/// a link.
pub const Set = struct {
    links: []Link,

    /// Returns the slice of links from the configuration.
    pub fn fromConfig(
        alloc: Allocator,
        config: []const inputpkg.Link,
    ) !Set {
        var links: std.ArrayList(Link) = .empty;
        defer links.deinit(alloc);

        for (config) |link| {
            var regex = try link.oniRegex();
            errdefer regex.deinit();
            try links.append(alloc, .{
                .regex = regex,
                .highlight = link.highlight,
            });
        }

        return .{ .links = try links.toOwnedSlice(alloc) };
    }

    pub fn deinit(self: *Set, alloc: Allocator) void {
        for (self.links) |*link| link.deinit();
        alloc.free(self.links);
    }

    /// Fills matches with the matches from regex link matches.
    pub fn renderCellMap(
        self: *const Set,
        alloc: Allocator,
        result: *terminal.RenderState.CellSet,
        render_state: *const terminal.RenderState,
        mouse_viewport: ?point.Coordinate,
        mouse_mods: inputpkg.Mods,
    ) !void {
        // Fast path, not very likely since we have default links.
        if (self.links.len == 0) return;

        // Determine if any links are active before building the string and
        // byte-to-cell map. Those buffers scale with viewport size and this
        // function runs during frame updates, so avoid allocating them when
        // the current mouse/modifier state can't highlight any regex links.
        for (self.links) |*link| {
            if (link.active(mouse_viewport, mouse_mods)) break;
        } else return;

        // Convert our render state to a string + byte map.
        var builder: std.Io.Writer.Allocating = .init(alloc);
        defer builder.deinit();
        var map: terminal.RenderState.StringMap = .empty;
        defer map.deinit(alloc);
        try render_state.string(&builder.writer, .{
            .alloc = alloc,
            .map = &map,
        });

        const str = builder.writer.buffered();

        // Go through each link and see if we have any matches.
        for (self.links) |*link| {
            if (!link.active(mouse_viewport, mouse_mods)) continue;

            // Each line is searched on its own, as the search for the
            // link under the pointer does (a wrapped line is one line
            // here: only an unwrapped row ends in a newline). A line
            // whose search gives up then costs the other lines
            // nothing.
            //
            // The searches that give up are bounded together: once
            // their budgets add up to twice that of the whole
            // viewport, the scan for this link ends, so a screen full
            // of costly lines cannot hold a frame for each of them.
            // Twice, so that one line alone never ends the scan.
            const given_up_max = searchRetryLimit(str.len) *| 2;
            var given_up: usize = 0;

            // A link that is highlighted only under the pointer can
            // only match on the pointer's line, so that is the only
            // line searched for it. The lines above it then cannot
            // use up the bound before the search gets there.
            var line_start: usize = 0;
            var lines_end: usize = str.len;
            switch (link.highlight) {
                .always, .always_mods => {},
                .hover, .hover_mods => {
                    const vp = mouse_viewport orelse continue;
                    const at = for (map.items, 0..) |pt, i| {
                        if (pt.eql(vp)) break i;
                    } else continue;
                    line_start = if (std.mem.lastIndexOfScalar(
                        u8,
                        str[0..at],
                        '\n',
                    )) |i| i + 1 else 0;
                    lines_end = std.mem.indexOfScalarPos(
                        u8,
                        str,
                        at,
                        '\n',
                    ) orelse str.len;
                },
            }

            lines: while (line_start < lines_end) {
                const line_end = std.mem.indexOfScalarPos(
                    u8,
                    str,
                    line_start,
                    '\n',
                ) orelse str.len;
                defer line_start = line_end + 1;

                var offset: usize = line_start;
                while (offset < line_end) {
                    const limit = searchRetryLimit(line_end - offset);
                    var match_param = try oni.MatchParam.init();
                    defer match_param.deinit();
                    try match_param.setRetryLimitInSearch(limit);

                    var region = link.regex.searchWithParam(
                        str[offset..line_end],
                        .{},
                        &match_param,
                    ) catch |err| switch (err) {
                        error.Mismatch => break,

                        // The search used up its budget. That ends
                        // this line with the matches found so far, as
                        // it does for terminal.StringMap. It must not
                        // be an error: the lines and links after it
                        // still get their turn, and the caller would
                        // only log it, on every frame.
                        error.RetryLimitInMatchOver,
                        error.RetryLimitInSearchOver,
                        error.MatchStackLimitOver,
                        error.SubexpCallLimitInSearchOver,
                        => {
                            given_up +|= limit;
                            if (given_up >= given_up_max) break :lines;
                            break;
                        },

                        else => return err,
                    };
                    defer region.deinit();

                    // We have a match!
                    const offset_start: usize = @intCast(region.starts()[0]);
                    const offset_end: usize = @intCast(region.ends()[0]);
                    const start = offset + offset_start;
                    const end = offset + offset_end;

                    // Increment our offset by the number of bytes in the match.
                    // We defer this so that we can return the match before
                    // modifying the offset.
                    defer offset = end;

                    switch (link.highlight) {
                        .always, .always_mods => {},
                        .hover, .hover_mods => if (mouse_viewport) |vp| {
                            for (map.items[start..end]) |pt| {
                                if (pt.eql(vp)) break;
                            } else continue;
                        } else continue,
                    }

                    // Record the match
                    for (map.items[start..end]) |pt| {
                        try result.put(alloc, pt, {});
                    }
                }
            }
        }
    }
};

test "renderCellMap" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var t: terminal.Terminal = try .init(testing.io, alloc, .{
        .cols = 5,
        .rows = 3,
    });
    defer t.deinit(alloc);

    var s = t.vtStream();
    defer s.deinit();
    const str = "1ABCD2EFGH\r\n3IJKL";
    s.nextSlice(str);

    var state: terminal.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);

    // Get a set
    var set = try Set.fromConfig(alloc, &.{
        .{
            .regex = "AB",
            .action = .{ .open = {} },
            .highlight = .{ .always = {} },
        },

        .{
            .regex = "EF",
            .action = .{ .open = {} },
            .highlight = .{ .always = {} },
        },
    });
    defer set.deinit(alloc);

    // Get our matches
    var result: terminal.RenderState.CellSet = .empty;
    defer result.deinit(alloc);
    try set.renderCellMap(
        alloc,
        &result,
        &state,
        null,
        .{},
    );
    try testing.expect(!result.contains(.{ .x = 0, .y = 0 }));
    try testing.expect(result.contains(.{ .x = 1, .y = 0 }));
    try testing.expect(result.contains(.{ .x = 2, .y = 0 }));
    try testing.expect(!result.contains(.{ .x = 3, .y = 0 }));
    try testing.expect(result.contains(.{ .x = 1, .y = 1 }));
    try testing.expect(!result.contains(.{ .x = 1, .y = 2 }));
}

test "renderCellMap hover links" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var t: terminal.Terminal = try .init(testing.io, alloc, .{
        .cols = 5,
        .rows = 3,
    });
    defer t.deinit(alloc);

    var s = t.vtStream();
    defer s.deinit();
    const str = "1ABCD2EFGH\r\n3IJKL";
    s.nextSlice(str);

    var state: terminal.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);

    // Get a set
    var set = try Set.fromConfig(alloc, &.{
        .{
            .regex = "AB",
            .action = .{ .open = {} },
            .highlight = .{ .hover = {} },
        },

        .{
            .regex = "EF",
            .action = .{ .open = {} },
            .highlight = .{ .always = {} },
        },
    });
    defer set.deinit(alloc);

    // Not hovering over the first link
    {
        var result: terminal.RenderState.CellSet = .empty;
        defer result.deinit(alloc);
        try set.renderCellMap(
            alloc,
            &result,
            &state,
            null,
            .{},
        );

        // Test our matches
        try testing.expect(!result.contains(.{ .x = 0, .y = 0 }));
        try testing.expect(!result.contains(.{ .x = 1, .y = 0 }));
        try testing.expect(!result.contains(.{ .x = 2, .y = 0 }));
        try testing.expect(!result.contains(.{ .x = 3, .y = 0 }));
        try testing.expect(result.contains(.{ .x = 1, .y = 1 }));
        try testing.expect(!result.contains(.{ .x = 1, .y = 2 }));
    }

    // Hovering over the first link
    {
        var result: terminal.RenderState.CellSet = .empty;
        defer result.deinit(alloc);
        try set.renderCellMap(
            alloc,
            &result,
            &state,
            .{ .x = 1, .y = 0 },
            .{},
        );

        // Test our matches
        try testing.expect(!result.contains(.{ .x = 0, .y = 0 }));
        try testing.expect(result.contains(.{ .x = 1, .y = 0 }));
        try testing.expect(result.contains(.{ .x = 2, .y = 0 }));
        try testing.expect(!result.contains(.{ .x = 3, .y = 0 }));
        try testing.expect(result.contains(.{ .x = 1, .y = 1 }));
        try testing.expect(!result.contains(.{ .x = 1, .y = 2 }));
    }
}

test "renderCellMap inactive links don't allocate" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;

    var t: terminal.Terminal = try .init(io, alloc, .{
        .cols = 5,
        .rows = 3,
    });
    defer t.deinit(alloc);

    var s = t.vtStream();
    defer s.deinit();
    const str = "1ABCD2EFGH\r\n3IJKL";
    s.nextSlice(str);

    var state: terminal.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);

    var set = try Set.fromConfig(alloc, &.{
        .{
            .regex = "AB",
            .action = .{ .open = {} },
            .highlight = .{ .hover = {} },
        },

        .{
            .regex = "EF",
            .action = .{ .open = {} },
            .highlight = .{ .always_mods = .{ .ctrl = true } },
        },

        .{
            .regex = "IJ",
            .action = .{ .open = {} },
            .highlight = .{ .hover_mods = .{ .shift = true } },
        },
    });
    defer set.deinit(alloc);

    var failing = std.testing.FailingAllocator.init(
        alloc,
        .{ .fail_index = 0 },
    );
    const failing_alloc = failing.allocator();

    var result: terminal.RenderState.CellSet = .empty;
    defer result.deinit(failing_alloc);
    try set.renderCellMap(
        failing_alloc,
        &result,
        &state,
        null,
        .{},
    );

    try testing.expectEqual(@as(usize, 0), result.count());
}

test "renderCellMap mods no match" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var t: terminal.Terminal = try .init(testing.io, alloc, .{
        .cols = 5,
        .rows = 3,
    });
    defer t.deinit(alloc);

    var s = t.vtStream();
    defer s.deinit();
    const str = "1ABCD2EFGH\r\n3IJKL";
    s.nextSlice(str);

    var state: terminal.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);

    // Get a set
    var set = try Set.fromConfig(alloc, &.{
        .{
            .regex = "AB",
            .action = .{ .open = {} },
            .highlight = .{ .always = {} },
        },

        .{
            .regex = "EF",
            .action = .{ .open = {} },
            .highlight = .{ .always_mods = .{ .ctrl = true } },
        },
    });
    defer set.deinit(alloc);

    // Get our matches
    var result: terminal.RenderState.CellSet = .empty;
    defer result.deinit(alloc);
    try set.renderCellMap(
        alloc,
        &result,
        &state,
        null,
        .{},
    );

    // Test our matches
    try testing.expect(!result.contains(.{ .x = 0, .y = 0 }));
    try testing.expect(result.contains(.{ .x = 1, .y = 0 }));
    try testing.expect(result.contains(.{ .x = 2, .y = 0 }));
    try testing.expect(!result.contains(.{ .x = 3, .y = 0 }));
    try testing.expect(!result.contains(.{ .x = 1, .y = 1 }));
    try testing.expect(!result.contains(.{ .x = 1, .y = 2 }));
}

test "renderCellMap a search over its budget keeps the other links" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var t: terminal.Terminal = try .init(testing.io, alloc, .{
        .cols = 40,
        .rows = 2,
    });
    defer t.deinit(alloc);

    var s = t.vtStream();
    defer s.deinit();
    s.nextSlice("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaab\r\nEF");

    var state: terminal.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);

    // The first regex takes exponential work on the run of "a": every
    // way of splitting the run into "a" and "aa" is tried before the
    // "b" refuses the end of the line. Oniguruma stops such a match
    // with a limit error even when no budget is set.
    var set = try Set.fromConfig(alloc, &.{
        .{
            .regex = "(?:a|aa)+$",
            .action = .{ .open = {} },
            .highlight = .{ .always = {} },
        },
        .{
            .regex = "EF",
            .action = .{ .open = {} },
            .highlight = .{ .always = {} },
        },
    });
    defer set.deinit(alloc);

    var result: terminal.RenderState.CellSet = .empty;
    defer result.deinit(alloc);
    try set.renderCellMap(alloc, &result, &state, null, .{});
    try testing.expect(!result.contains(.{ .x = 0, .y = 0 }));
    try testing.expect(result.contains(.{ .x = 0, .y = 1 }));
    try testing.expect(result.contains(.{ .x = 1, .y = 1 }));
}

test "renderCellMap finds a link at the end of a large viewport" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const cols = 200;
    const rows = 100;
    var t: terminal.Terminal = try .init(testing.io, alloc, .{
        .cols = cols,
        .rows = rows,
    });
    defer t.deinit(alloc);

    // One wrapped line that fills the viewport and ends in a URL.
    // Reaching the URL takes about 23 retry steps per byte.
    const url = "https://example.com";
    const words = "the quick brown fox jumps over the lazy dog, see notes.txt and ";
    var s = t.vtStream();
    defer s.deinit();
    var len: usize = 0;
    while (len + words.len + url.len <= cols * rows) : (len += words.len) {
        s.nextSlice(words);
    }
    s.nextSlice(url);
    const end = len + url.len - 1;

    var state: terminal.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);

    var set = try Set.fromConfig(alloc, &.{.{
        .regex = @import("../config/url.zig").regex,
        .action = .{ .open = {} },
        .highlight = .{ .always = {} },
    }});
    defer set.deinit(alloc);

    var result: terminal.RenderState.CellSet = .empty;
    defer result.deinit(alloc);
    try set.renderCellMap(alloc, &result, &state, null, .{});
    try testing.expect(result.contains(.{
        .x = @intCast(end % cols),
        .y = @intCast(end / cols),
    }));
    try testing.expect(!result.contains(.{ .x = 0, .y = 0 }));
}

test "renderCellMap the largest retry budget is accepted" {
    const testing = std.testing;
    try oni.testing.ensureInit();

    // Where `usize` is wider than the C type of the limit (Windows),
    // the saturated budget of a huge text must still be one that can
    // be set.
    var match_param = try oni.MatchParam.init();
    defer match_param.deinit();
    try match_param.setRetryLimitInSearch(
        searchRetryLimit(std.math.maxInt(usize)),
    );
    try testing.expectEqual(
        std.math.maxInt(usize),
        searchRetryLimit(std.math.maxInt(usize)),
    );
}

test "renderCellMap a line whose search gives up keeps the later lines" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var t: terminal.Terminal = try .init(testing.io, alloc, .{
        .cols = 120,
        .rows = 40,
    });
    defer t.deinit(alloc);

    // A wrapped run of path segments without a dot costs the URL regex
    // about 400 retry steps per byte, several times the budget. The
    // URL is on the line after it.
    var s = t.vtStream();
    defer s.deinit();
    for (0..1125) |_| s.nextSlice("dir/");
    s.nextSlice("\r\nsee https://example.com");

    var state: terminal.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);

    var set = try Set.fromConfig(alloc, &.{.{
        .regex = @import("../config/url.zig").regex,
        .action = .{ .open = {} },
        .highlight = .{ .always = {} },
    }});
    defer set.deinit(alloc);

    var result: terminal.RenderState.CellSet = .empty;
    defer result.deinit(alloc);
    try set.renderCellMap(alloc, &result, &state, null, .{});

    // 4,500 characters fill rows 0 to 37.
    try testing.expect(!result.contains(.{ .x = 0, .y = 0 }));
    try testing.expect(!result.contains(.{ .x = 3, .y = 38 }));
    try testing.expect(result.contains(.{ .x = 4, .y = 38 }));
    try testing.expect(result.contains(.{ .x = 22, .y = 38 }));
}

test "renderCellMap searches that give up end the scan together" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var t: terminal.Terminal = try .init(testing.io, alloc, .{
        .cols = 50,
        .rows = 49,
    });
    defer t.deinit(alloc);

    // Three lines of 800 bytes, each of which uses up its budget of
    // 100,000 steps. Together that passes twice the budget of this
    // viewport (about 118,000), so the line after them is not
    // searched.
    var s = t.vtStream();
    defer s.deinit();
    for (0..3) |_| {
        for (0..400) |_| s.nextSlice("a/");
        s.nextSlice("\r\n");
    }
    s.nextSlice("see https://example.com");

    var state: terminal.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);

    var set = try Set.fromConfig(alloc, &.{.{
        .regex = @import("../config/url.zig").regex,
        .action = .{ .open = {} },
        .highlight = .{ .always = {} },
    }});
    defer set.deinit(alloc);

    var result: terminal.RenderState.CellSet = .empty;
    defer result.deinit(alloc);
    try set.renderCellMap(alloc, &result, &state, null, .{});
    try testing.expectEqual(0, result.count());
}

test "renderCellMap a hover link is searched on the pointer's line only" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var t: terminal.Terminal = try .init(testing.io, alloc, .{
        .cols = 50,
        .rows = 49,
    });
    defer t.deinit(alloc);

    // The three costly lines that end the scan of a link that is
    // always highlighted (the test above). Under the pointer, the URL
    // on the line after them is found: its line is the only one
    // searched.
    var s = t.vtStream();
    defer s.deinit();
    for (0..3) |_| {
        for (0..400) |_| s.nextSlice("a/");
        s.nextSlice("\r\n");
    }
    s.nextSlice("see https://example.com");

    var state: terminal.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);

    var set = try Set.fromConfig(alloc, &.{.{
        .regex = @import("../config/url.zig").regex,
        .action = .{ .open = {} },
        .highlight = .{ .hover = {} },
    }});
    defer set.deinit(alloc);

    // On the URL.
    {
        var result: terminal.RenderState.CellSet = .empty;
        defer result.deinit(alloc);
        try set.renderCellMap(alloc, &result, &state, .{ .x = 10, .y = 48 }, .{});
        try testing.expectEqual(19, result.count());
        try testing.expect(result.contains(.{ .x = 4, .y = 48 }));
        try testing.expect(result.contains(.{ .x = 22, .y = 48 }));
    }

    // On the same line, beside the URL.
    {
        var result: terminal.RenderState.CellSet = .empty;
        defer result.deinit(alloc);
        try set.renderCellMap(alloc, &result, &state, .{ .x = 1, .y = 48 }, .{});
        try testing.expectEqual(0, result.count());
    }
}
