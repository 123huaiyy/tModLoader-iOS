#include <stdint.h>
#include <stddef.h>

static inline void convert_rgb565_to_rgb888(uint16_t color, uint8_t *r, uint8_t *g, uint8_t *b) {
    int32_t temp = ((int32_t)(color >> 11)) * 255 + 16;
    *r = (uint8_t)((temp / 32 + temp) / 32);
    temp = ((int32_t)((color & 0x07E0u) >> 5)) * 255 + 32;
    *g = (uint8_t)((temp / 64 + temp) / 64);
    temp = ((int32_t)(color & 0x001Fu)) * 255 + 16;
    *b = (uint8_t)((temp / 32 + temp) / 32);
}

int tml_bridge_decode_dxt3_to_rgba8(
    const uint8_t *src, int32_t src_len,
    int32_t width, int32_t height,
    uint8_t *dst, int32_t dst_len)
{
    if (!src || !dst || width <= 0 || height <= 0)
        return -1;

    int32_t bw = (width + 3) >> 2;
    int32_t bh = (height + 3) >> 2;
    int64_t req_src = (int64_t)bw * (int64_t)bh * 16LL;
    int64_t req_dst = (int64_t)width * (int64_t)height * 4LL;
    if ((int64_t)src_len < req_src || (int64_t)dst_len < req_dst)
        return -1;

    int32_t stride = width * 4;
    const uint8_t *blk = src;

    for (int32_t by = 0; by < bh; by++) {
        int32_t py_base = by << 2;
        int32_t full_rows = (py_base + 4 <= height) ? 1 : 0;

        for (int32_t bx = 0; bx < bw; bx++, blk += 16) {
            uint16_t c0 = (uint16_t)blk[8] | ((uint16_t)blk[9] << 8);
            uint16_t c1 = (uint16_t)blk[10] | ((uint16_t)blk[11] << 8);
            uint32_t indices = (uint32_t)blk[12]
                             | ((uint32_t)blk[13] << 8)
                             | ((uint32_t)blk[14] << 16)
                             | ((uint32_t)blk[15] << 24);

            uint8_t r0, g0, b0, r1, g1, b1;
            convert_rgb565_to_rgb888(c0, &r0, &g0, &b0);
            convert_rgb565_to_rgb888(c1, &r1, &g1, &b1);

            uint8_t pal_r[4] = { r0, r1, (uint8_t)((2 * r0 + r1) / 3), (uint8_t)((r0 + 2 * r1) / 3) };
            uint8_t pal_g[4] = { g0, g1, (uint8_t)((2 * g0 + g1) / 3), (uint8_t)((g0 + 2 * g1) / 3) };
            uint8_t pal_b[4] = { b0, b1, (uint8_t)((2 * b0 + b1) / 3), (uint8_t)((b0 + 2 * b1) / 3) };

            int32_t px_base = bx << 2;
            if (full_rows && px_base + 4 <= width) {
                uint8_t *row = dst + (py_base * stride) + (px_base * 4);
                for (int32_t y = 0; y < 4; y++) {
                    uint8_t a0 = blk[y * 2];
                    uint8_t a1 = blk[y * 2 + 1];
                    uint8_t n0 = a0 & 0x0Fu;
                    uint8_t n1 = (a0 >> 4) & 0x0Fu;
                    uint8_t n2 = a1 & 0x0Fu;
                    uint8_t n3 = (a1 >> 4) & 0x0Fu;

                    uint32_t idx0 = indices & 3u;
                    uint32_t idx1 = (indices >> 2) & 3u;
                    uint32_t idx2 = (indices >> 4) & 3u;
                    uint32_t idx3 = (indices >> 6) & 3u;
                    indices >>= 8;

                    row[0]  = pal_r[idx0]; row[1]  = pal_g[idx0]; row[2]  = pal_b[idx0]; row[3]  = (uint8_t)(n0 | (n0 << 4));
                    row[4]  = pal_r[idx1]; row[5]  = pal_g[idx1]; row[6]  = pal_b[idx1]; row[7]  = (uint8_t)(n1 | (n1 << 4));
                    row[8]  = pal_r[idx2]; row[9]  = pal_g[idx2]; row[10] = pal_b[idx2]; row[11] = (uint8_t)(n2 | (n2 << 4));
                    row[12] = pal_r[idx3]; row[13] = pal_g[idx3]; row[14] = pal_b[idx3]; row[15] = (uint8_t)(n3 | (n3 << 4));
                    row += stride;
                }
            } else {
                for (int32_t y = 0; y < 4; y++) {
                    int32_t py = py_base + y;
                    if (py >= height) break;
                    for (int32_t x = 0; x < 4; x++) {
                        int32_t px = px_base + x;
                        if (px >= width) continue;
                        int32_t p = (y << 2) + x;
                        uint8_t nib = (blk[p >> 1] >> ((p & 1) << 2)) & 0x0Fu;
                        uint8_t a = (uint8_t)(nib | (nib << 4));
                        uint32_t ci = (indices >> (p << 1)) & 3u;
                        uint8_t *out = dst + (py * stride) + (px * 4);
                        out[0] = pal_r[ci];
                        out[1] = pal_g[ci];
                        out[2] = pal_b[ci];
                        out[3] = a;
                    }
                }
            }
        }
    }
    return 0;
}

static inline uint64_t tml_fastrandom_next_seed(uint64_t seed) {
    return (seed * 25214903917ULL + 11ULL) & 281474976710655ULL;
}

static void blur_line(
    float *colors, const uint8_t *mask,
    int32_t start_idx, int32_t end_idx, int32_t stride,
    float decay_air, float decay_solid,
    float water_r, float water_g, float water_b,
    float honey_r, float honey_g, float honey_b,
    uint64_t seed)
{
    float zr = 0.0f, zg = 0.0f, zb = 0.0f;
    int32_t stop_r = 0, stop_g = 0, stop_b = 0;
    int32_t stop_cond = end_idx + stride;

    for (int32_t i = start_idx; i != stop_cond; i += stride) {
        float *c = colors + (i * 3);
        float cr = c[0], cg = c[1], cb = c[2];

        if (zr < cr) {
            zr = cr;
            stop_r = 0;
        } else if (!stop_r) {
            if (zr < 0.0185f) stop_r = 1;
            else c[0] = zr;
        }

        if (zg < cg) {
            zg = cg;
            stop_g = 0;
        } else if (!stop_g) {
            if (zg < 0.0185f) stop_g = 1;
            else c[1] = zg;
        }

        if (zb < cb) {
            zb = cb;
            stop_b = 0;
        } else if (!stop_b) {
            if (zb < 0.0185f) stop_b = 1;
            else c[2] = zb;
        }

        if (stop_r & stop_g & stop_b)
            continue;

        switch (mask[i]) {
            case 0: // LightMaskMode.None
                if (!stop_r) zr *= decay_air;
                if (!stop_g) zg *= decay_air;
                if (!stop_b) zb *= decay_air;
                break;
            case 1: // LightMaskMode.Solid
                if (!stop_r) zr *= decay_solid;
                if (!stop_g) zg *= decay_solid;
                if (!stop_b) zb *= decay_solid;
                break;
            case 2: { // LightMaskMode.Water
                uint64_t mod_seed = tml_fastrandom_next_seed((uint64_t)(uint32_t)i) ^ seed;
                uint64_t next = tml_fastrandom_next_seed(mod_seed);
                int32_t bits = (int32_t)(next >> 17);
                int32_t r01 = (int32_t)(((int64_t)bits * 2LL) >> 31);
                float scale = (float)(98 + r01) / 100.0f;
                if (!stop_r) zr *= water_r * scale;
                if (!stop_g) zg *= water_g * scale;
                if (!stop_b) zb *= water_b * scale;
                break;
            }
            case 3: // LightMaskMode.Honey
                if (!stop_r) zr *= honey_r;
                if (!stop_g) zg *= honey_g;
                if (!stop_b) zb *= honey_b;
                break;
            default:
                break;
        }
    }
}

uint64_t tml_bridge_lightmap_blur(
    float *colors, const uint8_t *mask,
    int32_t width, int32_t height, int32_t non_visible_padding,
    float decay_air, float decay_solid,
    float water_r, float water_g, float water_b,
    float honey_r, float honey_g, float honey_b,
    uint64_t seed)
{
    if (!colors || !mask || width <= 1 || height <= 1 ||
        non_visible_padding < 0 || non_visible_padding >= width || non_visible_padding >= height)
    {
        return tml_fastrandom_next_seed(seed);
    }

    int32_t max_y_fwd = height - 1 - non_visible_padding;
    int32_t max_x_fwd = width - 1 - non_visible_padding;

    for (int32_t pass = 0; pass < 2; pass++) {
        for (int32_t x = 0; x < width; x++) {
            int32_t col_base = x * height;
            blur_line(colors, mask, col_base, col_base + max_y_fwd, 1,
                      decay_air, decay_solid, water_r, water_g, water_b, honey_r, honey_g, honey_b, seed);
            blur_line(colors, mask, col_base + height - 1, col_base + non_visible_padding, -1,
                      decay_air, decay_solid, water_r, water_g, water_b, honey_r, honey_g, honey_b, seed);
        }
        for (int32_t y = 0; y < height; y++) {
            blur_line(colors, mask, y, max_x_fwd * height + y, height,
                      decay_air, decay_solid, water_r, water_g, water_b, honey_r, honey_g, honey_b, seed);
            blur_line(colors, mask, (width - 1) * height + y, non_visible_padding * height + y, -height,
                      decay_air, decay_solid, water_r, water_g, water_b, honey_r, honey_g, honey_b, seed);
        }
    }

    return tml_fastrandom_next_seed(seed);
}

static inline uint32_t pack_corner(
    float r0, float g0, float b0,
    float r1, float g1, float b1,
    float r2, float g2, float b2,
    float r3, float g3, float b3,
    float factor)
{
    int32_t ir = (int32_t)((r0 + r1 + r2 + r3) * factor);
    int32_t ig = (int32_t)((g0 + g1 + g2 + g3) * factor);
    int32_t ib = (int32_t)((b0 + b1 + b2 + b3) * factor);
    if (ir > 255) ir = 255; else if (ir < 0) ir = 0;
    if (ig > 255) ig = 255; else if (ig < 0) ig = 0;
    if (ib > 255) ib = 255; else if (ib < 0) ib = 0;
    return (uint32_t)ir | ((uint32_t)ig << 8) | ((uint32_t)ib << 16) | 0xFF000000u;
}

static inline void sample_map(
    const float *colors, int32_t colors_len,
    int32_t map_w, int32_t map_h,
    int32_t area_x, int32_t area_y, int32_t area_w, int32_t area_h,
    int32_t wx, int32_t wy,
    float *r, float *g, float *b)
{
    uint32_t lx = (uint32_t)(wx - area_x);
    uint32_t ly = (uint32_t)(wy - area_y);
    if (lx < (uint32_t)area_w && ly < (uint32_t)area_h &&
        lx < (uint32_t)map_w && ly < (uint32_t)map_h)
    {
        uint32_t idx = lx * (uint32_t)map_h + ly;
        if (idx < (uint32_t)colors_len) {
            const float *p = colors + (idx * 3u);
            *r = p[0]; *g = p[1]; *b = p[2];
            return;
        }
    }
    *r = 0.0f; *g = 0.0f; *b = 0.0f;
}

int32_t tml_bridge_get_corner_colors(
    const float *colors, int32_t colors_len,
    int32_t map_w, int32_t map_h,
    int32_t area_x, int32_t area_y, int32_t area_w, int32_t area_h,
    int32_t x, int32_t y, float factor,
    uint32_t *out_colors4)
{
    if (!colors || !out_colors4 || map_w <= 0 || map_h <= 0 || colors_len <= 0)
        return 0;

    float cr, cg, cb;
    float tr, tg, tb, br, bg, bb, lr, lg, lb, rr, rg, rb;
    float tlr, tlg, tlb, trr, trg, trb, blr, blg, blb, brr, brg, brb;

    uint32_t lx = (uint32_t)(x - area_x);
    uint32_t ly = (uint32_t)(y - area_y);

    // Fast interior path: all 9 samples (x-1..x+1, y-1..y+1) strictly in bounds with 1 pointer base.
    if (lx >= 1u && ly >= 1u &&
        lx + 1u < (uint32_t)area_w && ly + 1u < (uint32_t)area_h &&
        lx + 1u < (uint32_t)map_w && ly + 1u < (uint32_t)map_h)
    {
        uint32_t col_stride = (uint32_t)map_h * 3u;
        uint32_t center_off = (lx * (uint32_t)map_h + ly) * 3u;
        if ((center_off + col_stride + 6u) <= (uint32_t)colors_len * 3u && center_off >= col_stride + 3u) {
            const float *mc = colors + center_off;
            const float *ml = mc - col_stride;
            const float *mr = mc + col_stride;

            tlr = ml[-3]; tlg = ml[-2]; tlb = ml[-1];
            lr  = ml[0];  lg  = ml[1];  lb  = ml[2];
            blr = ml[3];  blg = ml[4];  blb = ml[5];

            tr  = mc[-3]; tg  = mc[-2]; tb  = mc[-1];
            cr  = mc[0];  cg  = mc[1];  cb  = mc[2];
            br  = mc[3];  bg  = mc[4];  bb  = mc[5];

            trr = mr[-3]; trg = mr[-2]; trb = mr[-1];
            rr  = mr[0];  rg  = mr[1];  rb  = mr[2];
            brr = mr[3];  brg = mr[4];  brb = mr[5];

            out_colors4[0] = pack_corner(tr, tg, tb, tlr, tlg, tlb, lr, lg, lb, cr, cg, cb, factor);
            out_colors4[1] = pack_corner(tr, tg, tb, trr, trg, trb, rr, rg, rb, cr, cg, cb, factor);
            out_colors4[2] = pack_corner(br, bg, bb, blr, blg, blb, lr, lg, lb, cr, cg, cb, factor);
            out_colors4[3] = pack_corner(br, bg, bb, brr, brg, brb, rr, rg, rb, cr, cg, cb, factor);
            return 1;
        }
    }

    sample_map(colors, colors_len, map_w, map_h, area_x, area_y, area_w, area_h, x,     y,     &cr,  &cg,  &cb);
    sample_map(colors, colors_len, map_w, map_h, area_x, area_y, area_w, area_h, x,     y - 1, &tr,  &tg,  &tb);
    sample_map(colors, colors_len, map_w, map_h, area_x, area_y, area_w, area_h, x,     y + 1, &br,  &bg,  &bb);
    sample_map(colors, colors_len, map_w, map_h, area_x, area_y, area_w, area_h, x - 1, y,     &lr,  &lg,  &lb);
    sample_map(colors, colors_len, map_w, map_h, area_x, area_y, area_w, area_h, x + 1, y,     &rr,  &rg,  &rb);
    sample_map(colors, colors_len, map_w, map_h, area_x, area_y, area_w, area_h, x - 1, y - 1, &tlr, &tlg, &tlb);
    sample_map(colors, colors_len, map_w, map_h, area_x, area_y, area_w, area_h, x + 1, y - 1, &trr, &trg, &trb);
    sample_map(colors, colors_len, map_w, map_h, area_x, area_y, area_w, area_h, x - 1, y + 1, &blr, &blg, &blb);
    sample_map(colors, colors_len, map_w, map_h, area_x, area_y, area_w, area_h, x + 1, y + 1, &brr, &brg, &brb);

    out_colors4[0] = pack_corner(tr, tg, tb, tlr, tlg, tlb, lr, lg, lb, cr, cg, cb, factor);
    out_colors4[1] = pack_corner(tr, tg, tb, trr, trg, trb, rr, rg, rb, cr, cg, cb, factor);
    out_colors4[2] = pack_corner(br, bg, bb, blr, blg, blb, lr, lg, lb, cr, cg, cb, factor);
    out_colors4[3] = pack_corner(br, bg, bb, brr, brg, brb, rr, rg, rb, cr, cg, cb, factor);
    return 1;
}
