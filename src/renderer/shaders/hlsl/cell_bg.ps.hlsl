// Per-cell background colors: the color cell_bg.vs.hlsl loaded for the
// cell, the same for every pixel of its quad.
struct VertexOut {
    float4 position : SV_Position;
    nointerpolation float4 color : COLOR0;
};

float4 main(VertexOut in_data) : SV_Target {
    return in_data.color;
}
