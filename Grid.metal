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

half3 rgb(uint c) {
    return half3(c >> 16, (c >> 8) & 255, c & 255) / 255.h;
}

half4 color(uint2 position, device const Cell *cells, constant Layout &layout, texture2d<half, access::read> atlas) {
    uint2 p = position - layout.origin;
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

// The driver reserves about 140 MiB less for a compute pass than for a render pass.
kernel void terminal(uint2 position [[thread_position_in_grid]], device const Cell *cells [[buffer(0)]],
                     constant Layout &layout [[buffer(1)]], texture2d<half, access::read> atlas [[texture(0)]],
                     texture2d<half, access::write> screen [[texture(1)]]) {
    if (position.x < screen.get_width() && position.y < screen.get_height())
        screen.write(color(position, cells, layout, atlas), position);
}
