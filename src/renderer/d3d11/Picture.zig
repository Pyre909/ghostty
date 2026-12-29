//! A small copy of a finished frame in this process's memory, opaque, for
//! the apprt to draw among its own controls: a thumbnail (`D3D11.exportNext`).
//!
//! The GPU halves the frame, in light, for as long as twice the picture's
//! size is left, so that little of it has to be read back. The last step is
//! taken here (shrink.zig), because it is seldom a half: each pixel is the
//! average of exactly what it covers, which a blend of the halves nearest
//! its size is not. A frame put on what is behind it as bytes is read back
//! whole: that comes before any average, and is not the GPU's to do.
const Picture = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api.zig");
const Target = @import("Target.zig");
const shrinkpkg = @import("shrink.zig");

const log = std.log.scoped(.d3d11);

alloc: Allocator,
/// Blue, green, red and 255, the top row first, `width` by `height`.
pixels: [][4]u8,
width: u32,
height: u32,
/// The picture's size as a part of the frame's, as it was asked for.
scale: f32,

pub const Options = struct {
    device: *api.ID3D11Device,
    /// The immediate context, so the caller holds the draw mutex.
    context: *api.ID3D11DeviceContext,
    /// The frame, drawn.
    target: Target,
    /// The picture's size as a part of the frame's, at most 1.
    scale: f32,
    /// What is seen through the frame; null for one that is shown opaque,
    /// whose alpha says nothing.
    behind: ?shrinkpkg.Behind,
};

pub const Error = Allocator.Error || error{D3D11Failed};

/// Waits for the GPU to have drawn the frame.
pub fn init(alloc: Allocator, opts: Options) Error!Picture {
    const target = opts.target;
    const width = scaled(target.width, opts.scale);
    const height = scaled(target.height, opts.scale);
    const halves = if (opts.behind) |behind| behind.linear else true;
    const level = if (halves) levelFor(target, width, height) else 0;

    // The halves, unless the frame itself is what is read.
    const mips: ?*api.ID3D11Texture2D = if (level == 0) null else try halved(opts, level);
    defer if (mips) |m| api.release(m);
    const read_width = target.width >> level;
    const read_height = target.height >> level;

    const staging = try texture(opts.device, .{
        .Width = @intCast(read_width),
        .Height = @intCast(read_height),
        .MipLevels = 1,
        .ArraySize = 1,
        .Format = if (mips != null) mips_format else target.format,
        .SampleDesc = .{ .Count = 1, .Quality = 0 },
        .Usage = .STAGING,
        .BindFlags = 0,
        .CPUAccessFlags = api.D3D11_CPU_ACCESS_READ,
        .MiscFlags = 0,
    });
    defer api.release(staging);
    const context = opts.context;
    const from = mips orelse target.texture;
    context.vtable.CopySubresourceRegion(context, staging.resource(), 0, 0, 0, 0, from.resource(), level, null);

    var mapped: api.D3D11_MAPPED_SUBRESOURCE = undefined;
    const hr = context.vtable.Map(context, staging.resource(), 0, .READ, 0, &mapped);
    if (api.failed(hr)) {
        log.warn("Map of a frame's copy failed hr=0x{x}", .{@as(u32, @bitCast(hr))});
        return error.D3D11Failed;
    }
    defer context.vtable.Unmap(context, staging.resource(), 0);
    const data = mapped.pData orelse return error.D3D11Failed;

    const pixels = try alloc.alloc([4]u8, @as(usize, width) * height);
    errdefer alloc.free(pixels);
    try shrinkpkg.shrink(alloc, pixels, width, height, .{
        .pixels = @ptrCast(data),
        .pitch = mapped.RowPitch,
        .width = read_width,
        .height = read_height,
    }, opts.behind);
    return .{ .alloc = alloc, .pixels = pixels, .width = width, .height = height, .scale = opts.scale };
}

pub fn deinit(self: *Picture) void {
    self.alloc.free(self.pixels);
    self.* = undefined;
}

/// `size` pixels of the frame at `scale`: at least one, and no more than
/// there are.
fn scaled(size: usize, scale: f32) u32 {
    const all: f32 = @floatFromInt(size);
    return @intFromFloat(std.math.clamp(@round(all * scale), 1, all));
}

/// How many times the GPU halves `target`: as often as leaves at least two
/// pixels each way for one of the picture. From fewer, whether a stroke
/// falls on one new pixel or two would depend on where the halves lie.
fn levelFor(target: Target, width: u32, height: u32) u5 {
    var level: u5 = 0;
    while (target.width >> (level + 1) >= 2 * @as(usize, width) and
        target.height >> (level + 1) >= 2 * @as(usize, height)) level += 1;
    return level;
}

/// The bytes read as sRGB, which has the GPU average the light they stand
/// for. A target's own format may be the other view of the same bytes, and
/// a copy between the two changes nothing.
const mips_format: api.DXGI_FORMAT = .B8G8R8A8_UNORM_SRGB;

/// A copy of the frame with its halves, `level` of them.
fn halved(opts: Options, level: u5) Error!*api.ID3D11Texture2D {
    const mips = try texture(opts.device, .{
        .Width = @intCast(opts.target.width),
        .Height = @intCast(opts.target.height),
        .MipLevels = @as(api.UINT, level) + 1,
        .ArraySize = 1,
        .Format = mips_format,
        .SampleDesc = .{ .Count = 1, .Quality = 0 },
        .Usage = .DEFAULT,
        // GenerateMips asks for both.
        .BindFlags = api.D3D11_BIND_RENDER_TARGET | api.D3D11_BIND_SHADER_RESOURCE,
        .CPUAccessFlags = 0,
        .MiscFlags = api.D3D11_RESOURCE_MISC_GENERATE_MIPS,
    });
    errdefer api.release(mips);

    var view_ptr: ?*api.ID3D11ShaderResourceView = null;
    const hr = opts.device.vtable.CreateShaderResourceView(opts.device, mips.resource(), null, &view_ptr);
    if (api.failed(hr)) {
        log.warn("CreateShaderResourceView of a frame's copy failed hr=0x{x}", .{@as(u32, @bitCast(hr))});
        return error.D3D11Failed;
    }
    const view = view_ptr orelse return error.D3D11Failed;
    defer api.release(view);

    const context = opts.context;
    context.vtable.CopySubresourceRegion(context, mips.resource(), 0, 0, 0, 0, opts.target.texture.resource(), 0, null);
    context.vtable.GenerateMips(context, view);
    return mips;
}

fn texture(device: *api.ID3D11Device, desc: api.D3D11_TEXTURE2D_DESC) Error!*api.ID3D11Texture2D {
    var texture_ptr: ?*api.ID3D11Texture2D = null;
    const hr = device.vtable.CreateTexture2D(device, &desc, null, &texture_ptr);
    if (api.failed(hr)) {
        log.warn("CreateTexture2D for a {d}x{d} copy of a frame failed hr=0x{x}", .{
            desc.Width, desc.Height, @as(u32, @bitCast(hr)),
        });
        return error.D3D11Failed;
    }
    return texture_ptr orelse error.D3D11Failed;
}

test "d3d11 picture: its size, and how often the GPU halves the frame for it" {
    const testing = std.testing;
    try testing.expectEqual(476, scaled(2806, 0.1696));
    try testing.expectEqual(64, scaled(64, 1));
    try testing.expectEqual(64, scaled(64, 1.5));
    try testing.expectEqual(1, scaled(64, 0.001));
    try testing.expectEqual(1, scaled(1, 0.5));

    const Case = struct { target: [2]usize, picture: [2]u32, level: u5 };
    for ([_]Case{
        .{ .target = .{ 2806, 1563 }, .picture = .{ 476, 265 }, .level = 1 },
        .{ .target = .{ 2806, 1563 }, .picture = .{ 350, 195 }, .level = 2 },
        // Two pixels for one, and one short of it, each way.
        .{ .target = .{ 64, 48 }, .picture = .{ 16, 12 }, .level = 1 },
        .{ .target = .{ 63, 48 }, .picture = .{ 16, 12 }, .level = 0 },
        .{ .target = .{ 64, 47 }, .picture = .{ 16, 12 }, .level = 0 },
        .{ .target = .{ 64, 48 }, .picture = .{ 64, 48 }, .level = 0 },
        .{ .target = .{ 1, 1 }, .picture = .{ 1, 1 }, .level = 0 },
        .{ .target = .{ 16384, 16384 }, .picture = .{ 1, 1 }, .level = 13 },
    }) |c| {
        const target: Target = .{ .texture = undefined, .rtv = undefined, .format = .B8G8R8A8_UNORM, .width = c.target[0], .height = c.target[1] };
        try testing.expectEqual(c.level, levelFor(target, c.picture[0], c.picture[1]));
    }
}
