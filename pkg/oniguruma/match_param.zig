const std = @import("std");
const c = @import("c.zig").c;
const errors = @import("errors.zig");
const Error = errors.Error;

pub const MatchParam = struct {
    value: *c.OnigMatchParam,

    pub fn init() !MatchParam {
        const value = c.onig_new_match_param() orelse return Error.Memory;
        return .{ .value = value };
    }

    pub fn deinit(self: *MatchParam) void {
        c.onig_free_match_param(self.value);
    }

    /// Oniguruma takes the limit as `unsigned long`, which is 32 bits
    /// where `usize` is 64 (Windows). A limit too large for it becomes
    /// the largest one it can hold.
    pub fn setRetryLimitInSearch(self: *MatchParam, limit: usize) !void {
        _ = try errors.convertError(c.onig_set_retry_limit_in_search_of_match_param(
            self.value,
            std.math.cast(c_ulong, limit) orelse std.math.maxInt(c_ulong),
        ));
    }
};

test "MatchParam: a retry limit too large for the C type" {
    const testing = @import("testing.zig");
    try testing.ensureInit();

    var param = try MatchParam.init();
    defer param.deinit();
    try param.setRetryLimitInSearch(std.math.maxInt(usize));
}
