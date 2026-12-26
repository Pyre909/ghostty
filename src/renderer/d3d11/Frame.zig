//! A frame: the render passes drawn into one target, presented when the
//! frame completes.
const Self = @This();

const std = @import("std");

const api = @import("api.zig");
const Renderer = @import("../generic.zig").Renderer(D3D11);
const D3D11 = @import("../D3D11.zig");
const Target = @import("Target.zig");
const RenderPass = @import("RenderPass.zig");

const Health = @import("../../renderer.zig").Health;

const log = std.log.scoped(.d3d11);

pub const Options = struct {
    context: *api.ID3D11DeviceContext,

    /// Every render pass of the frame begins with this sampler at s0.
    default_sampler: *api.ID3D11SamplerState,
};

context: *api.ID3D11DeviceContext,
default_sampler: *api.ID3D11SamplerState,
renderer: *Renderer,
target: *Target,

pub fn begin(
    opts: Options,
    /// Once the frame has been completed, the `frameCompleted` method
    /// on the renderer is called with the health status of the frame.
    renderer: *Renderer,
    /// The target is presented via the provided renderer's API when completed.
    target: *Target,
) !Self {
    return .{
        .context = opts.context,
        .default_sampler = opts.default_sampler,
        .renderer = renderer,
        .target = target,
    };
}

/// Add a render pass to this frame with the provided attachments.
/// Returns a RenderPass which allows render steps to be added.
pub inline fn renderPass(
    self: *const Self,
    attachments: []const RenderPass.Options.Attachment,
) RenderPass {
    return RenderPass.begin(.{
        .context = self.context,
        .attachments = attachments,
        .default_sampler = self.default_sampler,
    });
}

/// Complete this frame and present the target.
///
/// Presentation is synchronous on this thread either way; `sync` only
/// tells `present` whose frame this is. The frame is unhealthy only
/// when the device was lost; a present that failed for any other reason,
/// or a frame dropped for a stale size, leaves the renderer healthy, but
/// the screen shows an older frame, so this one is wanted again.
pub fn complete(self: *Self, sync: bool) void {
    // The colour this frame cleared to: the terminal's background as the
    // generic renderer last took it, under the draw mutex this runs in.
    const bg = self.renderer.uniforms.bg_color;
    const health: Health = if (self.renderer.api.present(self.target.*, .{ bg[0], bg[1], bg[2] }, sync)) .healthy else |err| switch (err) {
        error.DeviceLost => .unhealthy,
        error.PresentFailed, error.StaleSize => healthy: {
            self.renderer.drawAgain();
            break :healthy .healthy;
        },
    };

    self.renderer.frameCompleted(health);
}
