#include "common.hlsl"

// Per-cell background colors, one quad per cell; with cell_bg.ps.hlsl
// this draws what glsl/cell_bg.f.glsl draws, in a different shape.
//
// The GLSL and Metal shaders cover the screen with one triangle and find
// the cell of each pixel in the fragment shader. Here each cell is an
// instance of a four-vertex strip, the color is loaded once per vertex
// and the fragment shader only returns it. The software rasterizer
// (WARP) runs fragment shaders on the CPU, and this pass alone took more
// than a third of the CPU time of a frame there. No Windows GPU has
// been measured.
//
// The output is the same pixel for pixel:
//
// - The cell size and the padding are whole pixels, so every edge of a
//   quad lies between two pixel centers and each pixel is inside the
//   quad of exactly the cell the fragment shader would have computed.
// - A pixel in the padding takes the color of the nearest edge cell on
//   the sides that `padding_extend` names, and stays transparent on the
//   others. The edge cells' quads reach the edge of the screen on those
//   sides, which covers the same pixels, the corners included.
// - A pixel that no quad covers is not drawn. The fragment shader drew
//   transparent there, which under this pass's blending leaves the
//   target as it was.

// One packed RGBA color per cell, row-major. Storage buffers follow the
// textures in the t registers: buffers[1] of the render step is t8.
StructuredBuffer<uint> cells : register(t8);

struct VertexOut {
    float4 position : SV_Position;
    nointerpolation float4 color : COLOR0;
};

// vid 0..3 are the corners of the cell in strip order: left top,
// right top, left bottom, right bottom. iid is the cell's index in
// `cells`.
VertexOut main(uint vid : SV_VertexID, uint iid : SV_InstanceID) {
    int2 grid_size = int2(unpack2u16(grid_size_packed_2u16));
    int2 grid_pos = int2(int(iid) % grid_size.x, int(iid) / grid_size.x);
    bool right = (vid & 1u) != 0u;
    bool bottom = (vid & 2u) != 0u;

    // The corner in pixels, origin in the upper left.
    float2 corner = float2(right ? 1.0 : 0.0, bottom ? 1.0 : 0.0);
    float2 px = grid_padding.wx + (float2(grid_pos) + corner) * cell_size;

    // Extend the edge cells into the padding.
    if (grid_pos.x == 0 && !right && (padding_extend & EXTEND_LEFT) != 0) {
        px.x = 0.0;
    }
    if (grid_pos.x == grid_size.x - 1 && right && (padding_extend & EXTEND_RIGHT) != 0) {
        px.x = screen_size.x;
    }
    if (grid_pos.y == 0 && !bottom && (padding_extend & EXTEND_UP) != 0) {
        px.y = 0.0;
    }
    if (grid_pos.y == grid_size.y - 1 && bottom && (padding_extend & EXTEND_DOWN) != 0) {
        px.y = screen_size.y;
    }

    VertexOut out_data;
    // Direct3D clips z to 0..w; see full_screen.vs.hlsl.
    out_data.position = float4(
        px.x / screen_size.x * 2.0 - 1.0,
        1.0 - px.y / screen_size.y * 2.0,
        0.5,
        1.0
    );
    out_data.color = load_color(
        unpack4u8(cells[iid]),
        (bools & USE_LINEAR_BLENDING) != 0
    );
    return out_data;
}
