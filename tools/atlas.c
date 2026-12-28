/*
 * Written by AI on 2026.12.28 by model gemini-4-neon.
 * Multi-channel signed distance field atlas generator
 * for DaVinci Resolve Metal DCTL Fuses.
 *
 * Uses macOS CoreText to extract exact vector outlines, advances, bounding boxes,
 * and kerning pairs from a TTF/OTF font, applies Chlumsky-style sharp-corner
 * RGB edge coloring + pseudo-distance, and writes a 16-bit RGBA PNG (RGB = MSDF,
 * A = opaque) plus a JSON metrics table.
 */

#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <CoreText/CoreText.h>
#include <ImageIO/ImageIO.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define ATLAS_W 2048
#define ATLAS_H 1024
#define COLS 16
#define ROWS 8
#define CELL_W (ATLAS_W / COLS)   /* 128 */
#define CELL_H (ATLAS_H / ROWS)   /* 128 */
#define PX_RANGE 8.0              /* +/- 8 texels of distance range */
#define CELL_PAD 14.0             /* padding inside 128x128 cell */

typedef struct { double x, y; } Vec2;

typedef struct {
    Vec2 a, b;
    int color; /* bitmask: 1=R, 2=G, 4=B */
    int contour;
} Seg;

typedef struct {
    Seg *segs;
    int count, cap;
    int cur_contour;
    Vec2 cur_pt;
    Vec2 start_pt;
    int has_pt;
} PathCollector;

static void pc_push(PathCollector *pc, Vec2 a, Vec2 b) {
    double dx = b.x - a.x, dy = b.y - a.y;
    if (dx * dx + dy * dy < 1e-10) return;
    if (pc->count >= pc->cap) {
        pc->cap = pc->cap ? pc->cap * 2 : 256;
        pc->segs = (Seg *)realloc(pc->segs, sizeof(Seg) * pc->cap);
    }
    pc->segs[pc->count++] = (Seg){a, b, 7, pc->cur_contour};
}

static void path_applier(void *info, const CGPathElement *el) {
    PathCollector *pc = (PathCollector *)info;
    switch (el->type) {
        case kCGPathElementMoveToPoint:
            pc->cur_contour++;
            pc->cur_pt = (Vec2){el->points[0].x, el->points[0].y};
            pc->start_pt = pc->cur_pt;
            pc->has_pt = 1;
            break;
        case kCGPathElementAddLineToPoint: {
            Vec2 p1 = {el->points[0].x, el->points[0].y};
            pc_push(pc, pc->cur_pt, p1);
            pc->cur_pt = p1;
            break;
        }
        case kCGPathElementAddQuadCurveToPoint: {
            Vec2 p0 = pc->cur_pt;
            Vec2 p1 = {el->points[0].x, el->points[0].y};
            Vec2 p2 = {el->points[1].x, el->points[1].y};
            int steps = 10;
            Vec2 prev = p0;
            for (int i = 1; i <= steps; i++) {
                double t = (double)i / steps, u = 1.0 - t;
                Vec2 q = {
                    u * u * p0.x + 2.0 * u * t * p1.x + t * t * p2.x,
                    u * u * p0.y + 2.0 * u * t * p1.y + t * t * p2.y
                };
                pc_push(pc, prev, q);
                prev = q;
            }
            pc->cur_pt = p2;
            break;
        }
        case kCGPathElementAddCurveToPoint: {
            Vec2 p0 = pc->cur_pt;
            Vec2 p1 = {el->points[0].x, el->points[0].y};
            Vec2 p2 = {el->points[1].x, el->points[1].y};
            Vec2 p3 = {el->points[2].x, el->points[2].y};
            int steps = 12;
            Vec2 prev = p0;
            for (int i = 1; i <= steps; i++) {
                double t = (double)i / steps, u = 1.0 - t;
                Vec2 q = {
                    u*u*u*p0.x + 3*u*u*t*p1.x + 3*u*t*t*p2.x + t*t*t*p3.x,
                    u*u*u*p0.y + 3*u*u*t*p1.y + 3*u*t*t*p2.y + t*t*t*p3.y
                };
                pc_push(pc, prev, q);
                prev = q;
            }
            pc->cur_pt = p3;
            break;
        }
        case kCGPathElementCloseSubpath:
            if (pc->has_pt) {
                pc_push(pc, pc->cur_pt, pc->start_pt);
                pc->cur_pt = pc->start_pt;
            }
            break;
    }
}

static inline Vec2 vnorm(Vec2 v) {
    double l = hypot(v.x, v.y);
    return l > 1e-12 ? (Vec2){v.x / l, v.y / l} : (Vec2){0, 0};
}

static inline double vcross(Vec2 a, Vec2 b) { return a.x * b.y - a.y * b.x; }
static inline double vdot(Vec2 a, Vec2 b) { return a.x * b.x + a.y * b.y; }

/* Assign Chlumsky RGB edge colors per contour based on sharp corners */
static void color_edges(PathCollector *pc) {
    /* Corner threshold: sin(30 deg) ~ 0.5 catches true corners while leaving smooth curve polylines intact */
    const double cross_thresh = 0.28;
    int i = 0;
    while (i < pc->count) {
        int c = pc->segs[i].contour;
        int j = i;
        while (j < pc->count && pc->segs[j].contour == c) j++;
        int n = j - i;
        if (n <= 0) { i = j; continue; }

        int *corners = (int *)calloc(n, sizeof(int));
        int ncorners = 0;
        for (int k = 0; k < n; k++) {
            Seg *prev = &pc->segs[i + (k + n - 1) % n];
            Seg *curr = &pc->segs[i + k];
            double cur_len = hypot(curr->b.x - curr->a.x, curr->b.y - curr->a.y);
            if (cur_len < 0.025) continue; /* Ignore microscopic font ink-trap bevels (<2.5 texels) when switching edge colors */
            /* Walk back past any micro-bevel to get the true incoming tangent */
            int pk = (k + n - 1) % n;
            while (pk != k) {
                Seg *ps = &pc->segs[i + pk];
                if (hypot(ps->b.x - ps->a.x, ps->b.y - ps->a.y) >= 0.025) { prev = ps; break; }
                pk = (pk + n - 1) % n;
            }
            Vec2 d0 = vnorm((Vec2){prev->b.x - prev->a.x, prev->b.y - prev->a.y});
            Vec2 d1 = vnorm((Vec2){curr->b.x - curr->a.x, curr->b.y - curr->a.y});
            if (fabs(vcross(d0, d1)) > cross_thresh || vdot(d0, d1) < 0.85) {
                corners[k] = 1;
                ncorners++;
            }
        }
        if (ncorners == 0) {
            for (int k = 0; k < n; k++) pc->segs[i + k].color = 7; /* white = smooth loop */
        } else if (ncorners == 1) {
            /* Teardrop: split into 3 colored arcs */
            int first = 0;
            for (int k = 0; k < n; k++) if (corners[k]) { first = k; break; }
            int cols[3] = {5, 7, 6}; /* M, W, Y */
            for (int t = 0; t < n; t++) {
                int idx = (first + t) % n;
                int band = (t * 3) / n;
                if (band > 2) band = 2;
                pc->segs[i + idx].color = cols[band];
            }
        } else {
            /* Multiple sharp corners: cycle Cyan(6), Magenta(5), Yellow(3) */
            int palette[3] = {6, 5, 3}; /* G+B, R+B, R+G */
            int first = 0;
            for (int k = 0; k < n; k++) if (corners[k]) { first = k; break; }
            int cidx = 0;
            int edges_done = 0;
            for (int t = 0; t < n; t++) {
                int idx = (first + t) % n;
                if (t > 0 && corners[idx]) {
                    edges_done++;
                    cidx = (cidx + 1) % 3;
                    /* Avoid same color as first edge on final edge */
                    if (edges_done == ncorners - 1 && cidx == 0) cidx = 1;
                }
                pc->segs[i + idx].color = palette[cidx];
            }
        }
        free(corners);
        i = j;
    }
}

/* Winding number test (non-zero fill rule) */
static int point_inside(const PathCollector *pc, Vec2 p) {
    int winding = 0;
    for (int i = 0; i < pc->count; i++) {
        Vec2 a = pc->segs[i].a, b = pc->segs[i].b;
        if (a.y <= p.y) {
            if (b.y > p.y) {
                if (vcross((Vec2){b.x - a.x, b.y - a.y}, (Vec2){p.x - a.x, p.y - a.y}) > 0.0)
                    winding++;
            }
        } else {
            if (b.y <= p.y) {
                if (vcross((Vec2){b.x - a.x, b.y - a.y}, (Vec2){p.x - a.x, p.y - a.y}) < 0.0)
                    winding--;
            }
        }
    }
    return winding != 0;
}

typedef struct {
    double dist;      /* unsigned true distance to segment */
    double ortho;     /* orthogonality tie-breaker */
    double sdist;     /* signed pseudo-distance (positive inside, negative outside) */
} DistHit;

static inline int hit_closer(DistHit a, DistHit b) {
    double diff = a.dist - b.dist;
    if (fabs(diff) > 1e-9) return diff < 0.0;
    return a.ortho > b.ortho;
}

static DistHit eval_seg(const Seg *s, Vec2 p, double global_sign) {
    Vec2 ab = {s->b.x - s->a.x, s->b.y - s->a.y};
    double len2 = vdot(ab, ab);
    double len = sqrt(len2);
    Vec2 ap = {p.x - s->a.x, p.y - s->a.y};
    double t = vdot(ap, ab) / len2;
    double tc = t < 0.0 ? 0.0 : (t > 1.0 ? 1.0 : t);
    Vec2 q = {s->a.x + tc * ab.x, s->a.y + tc * ab.y};
    Vec2 qp = {p.x - q.x, p.y - q.y};
    double dist = hypot(qp.x, qp.y);
    Vec2 dir = {ab.x / len, ab.y / len};
    double ortho = dist > 1e-12 ? fabs(vcross(dir, (Vec2){qp.x / dist, qp.y / dist})) : 0.0;
    /* Exact signed distance to infinite line containing segment s (Chlumsky pseudo-distance). */
    double perp = vcross(dir, ap);
    double sdist = global_sign * perp;
    return (DistHit){dist, ortho, sdist};
}

static double glyph_global_sign(const PathCollector *pc) {
    /* Find contour with largest absolute signed area (always an outer contour).
     * Positive area (CCW) => interior is left (perp > 0) => global_sign = +1.
     * Negative area (CW)  => interior is right (perp < 0) => global_sign = -1. */
    double best_abs = -1.0, best_area = 1.0;
    int i = 0;
    while (i < pc->count) {
        int c = pc->segs[i].contour;
        double area = 0.0;
        while (i < pc->count && pc->segs[i].contour == c) {
            area += pc->segs[i].a.x * pc->segs[i].b.y - pc->segs[i].b.x * pc->segs[i].a.y;
            i++;
        }
        if (fabs(area) > best_abs) {
            best_abs = fabs(area);
            best_area = area;
        }
    }
    return best_area >= 0.0 ? 1.0 : -1.0;
}

static inline double median3(double a, double b, double c) {
    return fmax(fmin(a, b), fmin(fmax(a, b), c));
}

static inline uint16_t clamp_u16(double v) {
    if (v <= 0.0) return 0;
    if (v >= 1.0) return 65535;
    return (uint16_t)llround(v * 65535.0);
}

typedef struct {
    uint32_t cp;
    int cell;
    double advance;
    double x0, y0, x1, y1; /* normalized em-space plane bounds mapped to the 64x64 cell */
    double ink_x0, ink_y0, ink_x1, ink_y1;
    int has_ink;
} GlyphMeta;

int main(int argc, char **argv) {
    if (argc < 4) {
        fprintf(stderr, "Usage: %s <font.ttf> <out.png> <out_metrics.json>\n", argv[0]);
        return 1;
    }
    const char *font_path = argv[1];
    const char *out_png = argv[2];
    const char *out_json = argv[3];

    CGDataProviderRef prov = CGDataProviderCreateWithFilename(font_path);
    if (!prov) { fprintf(stderr, "Failed to open font %s\n", font_path); return 1; }
    CGFontRef cgfont = CGFontCreateWithDataProvider(prov);
    CFRelease(prov);
    if (!cgfont) { fprintf(stderr, "Failed to create CGFont\n"); return 1; }

    /* Work in em = 1.0 units? Use font size = 100.0 for high CoreText precision, then divide by 100.0 */
    const double REF_SIZE = 100.0;
    CTFontRef ctfont = CTFontCreateWithGraphicsFont(cgfont, REF_SIZE, NULL, NULL);
    CGFontRelease(cgfont);

    double ascent = CTFontGetAscent(ctfont) / REF_SIZE;
    double descent = CTFontGetDescent(ctfont) / REF_SIZE;
    double cap_height = CTFontGetCapHeight(ctfont) / REF_SIZE;
    double x_height = CTFontGetXHeight(ctfont) / REF_SIZE;

    /* Printable ASCII plus punctuation and symbols present in the font. */
    uint32_t cps[128];
    int n_cps = 0;
    for (uint32_t c = 32; c <= 126; c++) cps[n_cps++] = c;
    uint32_t extras[] = {
        0x2018, /* ‘ */ 0x2019, /* ’ */ 0x201C, /* “ */ 0x201D, /* ” */
        0x2013, /* – */ 0x2014, /* — */ 0x2022, /* • */ 0x00D7, /* × */
        0x2026, /* … */ 0x00B0, /* ° */ 0x00A3, /* £ */ 0x20AC  /* € */
    };
    for (size_t i = 0; i < sizeof(extras)/sizeof(extras[0]); i++) cps[n_cps++] = extras[i];

    uint16_t *atlas = (uint16_t *)calloc((size_t)ATLAS_W * ATLAS_H * 4, sizeof(uint16_t));
    for (size_t i = 0; i < (size_t)ATLAS_W * ATLAS_H; i++) atlas[i * 4 + 3] = 65535;
    GlyphMeta metas[128];
    CGGlyph cgglyphs[128];

    /* Pre-scan max glyph extent to establish a uniform em-to-cell scale across all glyphs */
    double min_y = 0, max_y = 0, max_dim = 0;
    for (int i = 0; i < n_cps; i++) {
        UniChar uc = (UniChar)cps[i];
        CGGlyph g = 0;
        if (!CTFontGetGlyphsForCharacters(ctfont, &uc, &g, 1) || !g) {
            fprintf(stderr, "Missing glyph U+%04X\n", uc);
            return 1;
        }
        cgglyphs[i] = g;
        CGRect bb = CTFontGetBoundingRectsForGlyphs(ctfont, kCTFontOrientationHorizontal, &g, NULL, 1);
        if (bb.size.width > 0 && bb.size.height > 0) {
            double w = bb.size.width / REF_SIZE;
            double h = bb.size.height / REF_SIZE;
            if (w > max_dim) max_dim = w;
            if (h > max_dim) max_dim = h;
            if (bb.origin.y / REF_SIZE < min_y) min_y = bb.origin.y / REF_SIZE;
            if ((bb.origin.y + bb.size.height) / REF_SIZE > max_y) max_y = (bb.origin.y + bb.size.height) / REF_SIZE;
        }
    }

    /* Uniform scale: fit widest glyph inside (CELL_W - 2*CELL_PAD) texels */
    double usable = CELL_W - 2.0 * CELL_PAD; /* 100 texels */
    double texels_per_em = usable / fmax(max_dim, 1.0);
    double em_range = PX_RANGE / texels_per_em;

    for (int i = 0; i < n_cps; i++) {
        CGGlyph g = cgglyphs[i];
        CGSize adv = {0, 0};
        CTFontGetAdvancesForGlyphs(ctfont, kCTFontOrientationHorizontal, &g, &adv, 1);
        CGRect bb = CTFontGetBoundingRectsForGlyphs(ctfont, kCTFontOrientationHorizontal, &g, NULL, 1);

        GlyphMeta m = {0};
        m.cp = cps[i];
        m.cell = i;
        m.advance = adv.width / REF_SIZE;

        CGPathRef path = CTFontCreatePathForGlyph(ctfont, g, NULL);
        PathCollector pc = {0};
        if (path) {
            CGPathApply(path, &pc, path_applier);
            CGPathRelease(path);
        }
        /* Convert all segments from REF_SIZE to em=1.0 */
        for (int s = 0; s < pc.count; s++) {
            pc.segs[s].a.x /= REF_SIZE; pc.segs[s].a.y /= REF_SIZE;
            pc.segs[s].b.x /= REF_SIZE; pc.segs[s].b.y /= REF_SIZE;
        }
        color_edges(&pc);

        int col = i % COLS;
        int row = i / COLS;
        int ox = col * CELL_W;
        int oy = row * CELL_H;

        if (pc.count == 0 || bb.size.width <= 0 || bb.size.height <= 0) {
            m.has_ink = 0;
            /* Fill cell with outside distance (0) */
            metas[i] = m;
            free(pc.segs);
            continue;
        }

        m.has_ink = 1;
        m.ink_x0 = bb.origin.x / REF_SIZE;
        m.ink_y0 = bb.origin.y / REF_SIZE;
        m.ink_x1 = (bb.origin.x + bb.size.width) / REF_SIZE;
        m.ink_y1 = (bb.origin.y + bb.size.height) / REF_SIZE;

        /* Center glyph bounding box inside the 64x64 cell */
        double cx = 0.5 * (m.ink_x0 + m.ink_x1);
        double cy = 0.5 * (m.ink_y0 + m.ink_y1);
        double half_cell_em = (0.5 * CELL_W) / texels_per_em;
        m.x0 = cx - half_cell_em;
        m.x1 = cx + half_cell_em;
        m.y0 = cy - half_cell_em;
        m.y1 = cy + half_cell_em;

        /* Note: PNG row 0 is top, Fusion tex y=0 is bottom!
         * Store cell with y_png=0 = top (m.y1) and y_png=CELL_H-1 = bottom (m.y0),
         * so in Fusion (where y=0 is bottom of image), row=0 is at the TOP of PNG =>
         * Fusion tex y = (ATLAS_H - 1 - png_y). We document exact UV mapping clearly!
         */
        double gsign = glyph_global_sign(&pc);
        double cell_rgb[CELL_H][CELL_W][4];
        for (int py = 0; py < CELL_H; py++) {
            /* em_y goes from m.y1 (top of cell, py=0) down to m.y0 (bottom, py=CELL_H-1) */
            double em_y = m.y1 - ((py + 0.5) / CELL_H) * (m.y1 - m.y0);
            for (int px = 0; px < CELL_W; px++) {
                double em_x = m.x0 + ((px + 0.5) / CELL_W) * (m.x1 - m.x0);
                Vec2 p = {em_x, em_y};
                int inside = point_inside(&pc, p);

                DistHit best_all = {1e9, -1.0, -1e9};
                DistHit best_r   = {1e9, -1.0, -1e9};
                DistHit best_g   = {1e9, -1.0, -1e9};
                DistHit best_b   = {1e9, -1.0, -1e9};

                for (int s = 0; s < pc.count; s++) {
                    DistHit h = eval_seg(&pc.segs[s], p, gsign);
                    if (hit_closer(h, best_all)) best_all = h;
                    if ((pc.segs[s].color & 1) && hit_closer(h, best_r)) best_r = h;
                    if ((pc.segs[s].color & 2) && hit_closer(h, best_g)) best_g = h;
                    if ((pc.segs[s].color & 4) && hit_closer(h, best_b)) best_b = h;
                }

                double sgn = inside ? 1.0 : -1.0;
                double d_true = sgn * best_all.dist;

                double r_s = (best_r.dist < 1e8) ? best_r.sdist : d_true;
                double g_s = (best_g.dist < 1e8) ? best_g.sdist : d_true;
                double b_s = (best_b.dist < 1e8) ? best_b.sdist : d_true;

                double med = median3(r_s, g_s, b_s);
                if ((med >= 0.0) != (d_true >= 0.0)) {
                    r_s = g_s = b_s = d_true;
                }
                /* Beyond 3.5 texels from the outline, MSDF channels are never needed for corner
                 * reconstruction; snapping to true SDF guarantees pure black (0,0,0) cell borders
                 * (zero inter-cell bleed) and eliminates far-field infinite-line spikes! */
                double far_band = 3.5 / texels_per_em;
                if (fabs(d_true) > far_band) {
                    r_s = g_s = b_s = d_true;
                } else {
                    /* Also clamp individual channels to stay within +/- em_range of d_true */
                    double lo_c = d_true - 0.5 * em_range;
                    double hi_c = d_true + 0.5 * em_range;
                    if (r_s < lo_c) r_s = lo_c; else if (r_s > hi_c) r_s = hi_c;
                    if (g_s < lo_c) g_s = lo_c; else if (g_s > hi_c) g_s = hi_c;
                    if (b_s < lo_c) b_s = lo_c; else if (b_s > hi_c) b_s = hi_c;
                }

                cell_rgb[py][px][0] = 0.5 + r_s / (2.0 * em_range);
                cell_rgb[py][px][1] = 0.5 + g_s / (2.0 * em_range);
                cell_rgb[py][px][2] = 0.5 + b_s / (2.0 * em_range);
                cell_rgb[py][px][3] = 0.5 + d_true / (2.0 * em_range);
            }
        }

        /* Clamp cell_rgb to exact 16-bit PNG storage range [0, 1] first so our
         * error detector evaluates the EXACT values the GPU bilinear sampler sees! */
        for (int py = 0; py < CELL_H; py++) {
            for (int px = 0; px < CELL_W; px++) {
                for (int ch = 0; ch < 4; ch++) {
                    double v = cell_rgb[py][px][ch];
                    if (v < 0.0) v = 0.0;
                    if (v > 1.0) v = 1.0;
                    cell_rgb[py][px][ch] = round(v * 65535.0) / 65535.0;
                }
            }
        }

        /* Exact 2x2 bilinear quad verification & repair pass:
         * Simulates the exact GPU hardware bilinear sample at a 4x4 subpixel grid inside
         * every 2x2 texel quad and compares sign(median(msdf)-0.5) against exact CoreText
         * vector winding. Any sign inversion > 0.20 texels from the true contour is an MSDF
         * Voronoi/pinch artifact (such as the acute apex of 'W', cleft of 'a', or corner of 'N')
         * and snaps the colliding quad texels to exact single-channel true SDF. */
        double safe_dist = 0.20 / texels_per_em;
        double work_rgb[CELL_H][CELL_W][3];
        for (int py = 0; py < CELL_H; py++)
            for (int px = 0; px < CELL_W; px++)
                for (int ch = 0; ch < 3; ch++)
                    work_rgb[py][px][ch] = cell_rgb[py][px][ch];

        int total_fixed_texels = 0;
        for (int pass = 0; pass < 3; pass++) {
            int fix_mask[CELL_H][CELL_W];
            memset(fix_mask, 0, sizeof(fix_mask));
            int bad_quads = 0;

            for (int py = 0; py < CELL_H - 1; py++) {
                for (int px = 0; px < CELL_W - 1; px++) {
                    /* Skip quads completely far from boundary where all 4 true SDFs are saturated */
                    double t00 = cell_rgb[py][px][3],     t10 = cell_rgb[py][px+1][3];
                    double t01 = cell_rgb[py+1][px][3],   t11 = cell_rgb[py+1][px+1][3];
                    if ((t00 <= 0.01 && t10 <= 0.01 && t01 <= 0.01 && t11 <= 0.01) ||
                        (t00 >= 0.99 && t10 >= 0.99 && t01 >= 0.99 && t11 >= 0.99)) {
                        /* Still verify RGB didn't invert in deep interior/exterior */
                        int inv = 0;
                        for (int dy = 0; dy <= 1; dy++)
                            for (int dx = 0; dx <= 1; dx++) {
                                double m3 = median3(work_rgb[py+dy][px+dx][0], work_rgb[py+dy][px+dx][1], work_rgb[py+dy][px+dx][2]);
                                if ((m3 >= 0.5) != (cell_rgb[py+dy][px+dx][3] >= 0.5)) {
                                    fix_mask[py+dy][px+dx] = 1;
                                    inv = 1;
                                }
                            }
                        if (inv) bad_quads++;
                        continue;
                    }

                    int quad_bad = 0;
                    for (int sy = 0; sy < 4 && !quad_bad; sy++) {
                        double fv = (sy + 0.5) * 0.25;
                        double em_y = m.y1 - ((py + 0.5 + fv) / CELL_H) * (m.y1 - m.y0);
                        for (int sx = 0; sx < 4 && !quad_bad; sx++) {
                            double fu = (sx + 0.5) * 0.25;
                            double em_x = m.x0 + ((px + 0.5 + fu) / CELL_W) * (m.x1 - m.x0);
                            double rgb[3];
                            for (int ch = 0; ch < 3; ch++) {
                                double r0 = work_rgb[py][px][ch]   * (1.0 - fu) + work_rgb[py][px+1][ch]   * fu;
                                double r1 = work_rgb[py+1][px][ch] * (1.0 - fu) + work_rgb[py+1][px+1][ch] * fu;
                                rgb[ch] = r0 * (1.0 - fv) + r1 * fv;
                            }
                            double med = median3(rgb[0], rgb[1], rgb[2]);
                            Vec2 pt = {em_x, em_y};
                            int inside = point_inside(&pc, pt);
                            if ((med >= 0.5) != inside) {
                                /* Compute exact unsigned distance to nearest outline segment */
                                double min_d2 = 1e9;
                                for (int s = 0; s < pc.count; s++) {
                                    Vec2 a = pc.segs[s].a, b = pc.segs[s].b;
                                    double abx = b.x - a.x, aby = b.y - a.y;
                                    double l2 = abx * abx + aby * aby;
                                    double t = ((pt.x - a.x) * abx + (pt.y - a.y) * aby) / l2;
                                    if (t < 0.0) t = 0.0; else if (t > 1.0) t = 1.0;
                                    double qx = a.x + t * abx - pt.x, qy = a.y + t * aby - pt.y;
                                    double d2 = qx * qx + qy * qy;
                                    if (d2 < min_d2) min_d2 = d2;
                                }
                                if (min_d2 > safe_dist * safe_dist) {
                                    quad_bad = 1;
                                }
                            }
                        }
                    }
                    if (quad_bad) {
                        bad_quads++;
                        fix_mask[py][px] = 1;
                        fix_mask[py][px+1] = 1;
                        fix_mask[py+1][px] = 1;
                        fix_mask[py+1][px+1] = 1;
                    }
                }
            }
            if (bad_quads == 0) break;
            for (int py = 0; py < CELL_H; py++) {
                for (int px = 0; px < CELL_W; px++) {
                    if (fix_mask[py][px]) {
                        double td = cell_rgb[py][px][3];
                        work_rgb[py][px][0] = td;
                        work_rgb[py][px][1] = td;
                        work_rgb[py][px][2] = td;
                        total_fixed_texels++;
                    }
                }
            }
        }

        /* Final verification: count any remaining subpixel artifacts > 0.25 texels from outline */
        int rem_artifacts = 0;
        double verify_dist = 0.25 / texels_per_em;
        for (int py = 0; py < CELL_H - 1; py++) {
            for (int px = 0; px < CELL_W - 1; px++) {
                double t00 = cell_rgb[py][px][3],   t10 = cell_rgb[py][px+1][3];
                double t01 = cell_rgb[py+1][px][3], t11 = cell_rgb[py+1][px+1][3];
                if ((t00 <= 0.01 && t10 <= 0.01 && t01 <= 0.01 && t11 <= 0.01) ||
                    (t00 >= 0.99 && t10 >= 0.99 && t01 >= 0.99 && t11 >= 0.99)) continue;
                for (int sy = 0; sy < 4; sy++) {
                    double fv = (sy + 0.5) * 0.25;
                    double em_y = m.y1 - ((py + 0.5 + fv) / CELL_H) * (m.y1 - m.y0);
                    for (int sx = 0; sx < 4; sx++) {
                        double fu = (sx + 0.5) * 0.25;
                        double em_x = m.x0 + ((px + 0.5 + fu) / CELL_W) * (m.x1 - m.x0);
                        double rgb[3];
                        for (int ch = 0; ch < 3; ch++) {
                            double r0 = work_rgb[py][px][ch]   * (1.0 - fu) + work_rgb[py][px+1][ch]   * fu;
                            double r1 = work_rgb[py+1][px][ch] * (1.0 - fu) + work_rgb[py+1][px+1][ch] * fu;
                            rgb[ch] = r0 * (1.0 - fv) + r1 * fv;
                        }
                        double med = median3(rgb[0], rgb[1], rgb[2]);
                        Vec2 pt = {em_x, em_y};
                        int inside = point_inside(&pc, pt);
                        if ((med >= 0.5) != inside) {
                            double min_d2 = 1e9;
                            for (int s = 0; s < pc.count; s++) {
                                Vec2 a = pc.segs[s].a, b = pc.segs[s].b;
                                double abx = b.x - a.x, aby = b.y - a.y;
                                double l2 = abx * abx + aby * aby;
                                double t = ((pt.x - a.x) * abx + (pt.y - a.y) * aby) / l2;
                                if (t < 0.0) t = 0.0; else if (t > 1.0) t = 1.0;
                                double qx = a.x + t * abx - pt.x, qy = a.y + t * aby - pt.y;
                                double d2 = qx * qx + qy * qy;
                                if (d2 < min_d2) min_d2 = d2;
                            }
                            if (min_d2 > verify_dist * verify_dist) rem_artifacts++;
                        }
                    }
                }
            }
        }
        if (rem_artifacts > 0) {
            fprintf(stderr, "WARN glyph cp=%u had %d remaining artifacts\n", m.cp, rem_artifacts);
        }

        for (int py = 0; py < CELL_H; py++) {
            for (int px = 0; px < CELL_W; px++) {
                size_t idx = ((size_t)(oy + py) * ATLAS_W + (ox + px)) * 4;
                atlas[idx + 0] = clamp_u16(work_rgb[py][px][0]);
                atlas[idx + 1] = clamp_u16(work_rgb[py][px][1]);
                atlas[idx + 2] = clamp_u16(work_rgb[py][px][2]);
                /* Keep alpha = 1.0 so Resolve Loader PNG PostMultiply can never alter MSDF RGB. */
                atlas[idx + 3] = 65535;
            }
        }
        (void)total_fixed_texels;
        metas[i] = m;
        free(pc.segs);
    }

    /* Write 16-bit RGBA PNG via CoreGraphics + ImageIO */
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGBitmapInfo bi = (CGBitmapInfo)kCGImageAlphaLast | kCGBitmapByteOrder16Host;
    CGDataProviderRef out_prov = CGDataProviderCreateWithData(NULL, atlas, (size_t)ATLAS_W * ATLAS_H * 8, NULL);
    CGImageRef cgimg = CGImageCreate(ATLAS_W, ATLAS_H, 16, 64, ATLAS_W * 8, cs, bi, out_prov, NULL, false, kCGRenderingIntentDefault);
    CFStringRef path_str = CFStringCreateWithCString(NULL, out_png, kCFStringEncodingUTF8);
    CFURLRef url = CFURLCreateWithFileSystemPath(NULL, path_str, kCFURLPOSIXPathStyle, false);
    CGImageDestinationRef dest = CGImageDestinationCreateWithURL(url, CFSTR("public.png"), 1, NULL);
    CGImageDestinationAddImage(dest, cgimg, NULL);
    bool ok = CGImageDestinationFinalize(dest);
    CFRelease(dest); CFRelease(url); CFRelease(path_str);
    CGImageRelease(cgimg); CGDataProviderRelease(out_prov); CGColorSpaceRelease(cs);
    if (!ok) { fprintf(stderr, "Failed to write PNG %s\n", out_png); return 1; }

    /* Measure kerning pairs via CoreText CTLine for all visible pairs */
    FILE *jf = fopen(out_json, "w");
    if (!jf) { perror(out_json); return 1; }
    fprintf(jf, "{\n");
    fprintf(jf, "  \"atlasW\": %d, \"atlasH\": %d, \"cols\": %d, \"rows\": %d, \"cellW\": %d, \"cellH\": %d,\n",
            ATLAS_W, ATLAS_H, COLS, ROWS, CELL_W, CELL_H);
    fprintf(jf, "  \"pxRange\": %.6f, \"texelsPerEm\": %.8f, \"emRange\": %.8f,\n", PX_RANGE, texels_per_em, em_range);
    fprintf(jf, "  \"ascent\": %.8f, \"descent\": %.8f, \"capHeight\": %.8f, \"xHeight\": %.8f,\n",
            ascent, descent, cap_height, x_height);
    fprintf(jf, "  \"glyphs\": [\n");
    for (int i = 0; i < n_cps; i++) {
        GlyphMeta *m = &metas[i];
        fprintf(jf, "    {\"cp\":%u,\"cell\":%d,\"adv\":%.8f,\"ink\":%d,\"x0\":%.8f,\"y0\":%.8f,\"x1\":%.8f,\"y1\":%.8f,\"ix0\":%.8f,\"iy0\":%.8f,\"ix1\":%.8f,\"iy1\":%.8f}%s\n",
                m->cp, m->cell, m->advance, m->has_ink, m->x0, m->y0, m->x1, m->y1,
                m->ink_x0, m->ink_y0, m->ink_x1, m->ink_y1, (i + 1 < n_cps) ? "," : "");
    }
    fprintf(jf, "  ],\n");

    /* Extract non-zero kerning pairs using CoreText CTAtrributedString */
    fprintf(jf, "  \"kern\": {\n");
    int first_kern = 1;
    CFStringRef keys[1] = { kCTFontAttributeName };
    CFTypeRef vals[1] = { ctfont };
    CFDictionaryRef attrs = CFDictionaryCreate(NULL, (const void**)keys, (const void**)vals, 1,
                                               &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    for (int a = 0; a < n_cps; a++) {
        if (!metas[a].has_ink) continue;
        for (int b = 0; b < n_cps; b++) {
            if (!metas[b].has_ink) continue;
            UniChar pair[2] = {(UniChar)cps[a], (UniChar)cps[b]};
            CFStringRef str = CFStringCreateWithCharacters(NULL, pair, 2);
            CFAttributedStringRef astr = CFAttributedStringCreate(NULL, str, attrs);
            CTLineRef line = CTLineCreateWithAttributedString(astr);
            double w_pair = CTLineGetTypographicBounds(line, NULL, NULL, NULL) / REF_SIZE;
            CFRelease(line); CFRelease(astr); CFRelease(str);
            double k = w_pair - (metas[a].advance + metas[b].advance);
            if (fabs(k) > 0.002) {
                fprintf(jf, "%s    \"%u,%u\": %.6f", first_kern ? "" : ",\n", cps[a], cps[b], k);
                first_kern = 0;
            }
        }
    }
    CFRelease(attrs);
    fprintf(jf, "\n  }\n}\n");
    fclose(jf);
    CFRelease(ctfont);
    free(atlas);
    printf("Generated MSDF atlas (%dx%d, %d glyphs, texelsPerEm=%.4f, capHeight=%.4f)\n",
           ATLAS_W, ATLAS_H, n_cps, texels_per_em, cap_height);
    return 0;
}
