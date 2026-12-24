#include <metal_stdlib>
using namespace metal;

struct Cell {
    ushort2 glyph;
    uint ink, paper, style;
};
struct Layout {
    uint2 origin, cell, size;
    uint background, cursor;
};

vertex float4 canvas(uint id [[vertex_id]]) {
    return float4(id == 1 ? 3 : -1, id == 2 ? 3 : -1, 0, 1);
}

half3 rgb(uint c) {
    return half3(c >> 16, (c >> 8) & 255, c & 255) / 255.h;
}

fragment half4 terminal(float4 position [[position]], device const Cell *cells [[buffer(0)]],
                        constant Layout &layout [[buffer(1)]], texture2d<half, access::read> atlas [[texture(0)]]) {
    uint2 p = uint2(position.xy) - layout.origin;
    if (any(p >= layout.cell * layout.size)) return half4(rgb(layout.background), 1);
    uint2 coord = p / layout.cell;
    uint2 local = p - coord * layout.cell;
    Cell c = cells[coord.y * layout.size.x + coord.x];
    if ((c.style & 4 && local.x < 3) || (c.style & 8 && local.y + 3 >= layout.cell.y))
        return half4(rgb(layout.cursor), 1);
    if ((c.style & 1 && local.y + 4 >= layout.cell.y && local.y + 2 < layout.cell.y) ||
        (c.style & 2 && local.y == layout.cell.y / 2))
        return half4(rgb(c.ink), 1);
    half3 result = rgb(c.paper);
    if (c.glyph.x != 65535) {
        half4 mask = atlas.read(uint2(c.glyph) + local);
        half3 ink = (c.style & 16) ? mask.rgb : mask.a * rgb(c.ink);
        result = result * (1.h - mask.a) + ink;
    }
    return half4(result, 1);
}
