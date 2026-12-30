// Native Metal per-card texture cache and compositor for BF Several pile animations.
// Zero Objective-C classes (pure C structs + ARC Metal objects) so stock and custom show hosts
// can link `design` into one unified OpenFX dylib without ObjC class collisions.
// Compiled with: -std=c23 -fobjc-arc -O2

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <math.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#pragma GCC visibility push(hidden)

enum {
    BF_PILE_MAX_CARDS = 64,
    BF_DIR_RAW_MAX = 464,
    BF_DIR_TAP_MAX = 336
};

typedef struct {
    int16_t x, y;
    double weight;
} BfDirRawTap;

typedef struct {
    uint32_t count;
    BfDirRawTap taps[BF_DIR_RAW_MAX];
} BfDirRaw;

typedef struct {
    float x, y, weight;
} BfDirTap;

typedef struct {
    uint32_t count;
    int32_t offX;
    int32_t offY;
    uint32_t outW;
    uint32_t outH;
    uint32_t pad[3];
    BfDirTap taps[BF_DIR_TAP_MAX];
} BfDirUniforms;

typedef struct {
    float m[4];       // inverse linear matrix: ixx, ixy, iyx, iyy
    float at[4];      // ax, ay, ax + tx, ay + ty
    float texOrigin[2];
    float texSize[2]; // logical valid sub-rect size (bw, bh) inside src texture
    float canvas[2];  // full canvas width, height
    float opacity;
    float edge;       // min(|sx|, |sy|) for frame-edge AA
    uint32_t dstOff[2];
    uint32_t dstDim[2];
    uint32_t exact;
    uint32_t pad[3];
} BfCompUniforms;

static const char *kBfPileMsl =
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"\n"
"struct BfDirTap { float x; float y; float weight; };\n"
"struct BfDirUniforms {\n"
"    uint count; int offX; int offY; uint outW; uint outH; uint pad0; uint pad1; uint pad2;\n"
"    BfDirTap taps[336];\n"
"};\n"
"struct BfCompUniforms {\n"
"    float4 m; float4 at; float2 texOrigin; float2 texSize; float2 canvas; float opacity; float edge;\n"
"    uint2 dstOff; uint2 dstDim; uint exact; uint pad0; uint pad1; uint pad2;\n"
"};\n"
"\n"
"constexpr sampler px_zero(coord::pixel, address::clamp_to_zero, filter::linear);\n"
"constexpr sampler px_clamp(coord::pixel, address::clamp_to_edge, filter::linear);\n"
"\n"
"kernel void bf_pile_clear(\n"
"    texture2d<float, access::write> dst [[texture(0)]],\n"
"    uint2 gid [[thread_position_in_grid]])\n"
"{\n"
"    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;\n"
"    dst.write(float4(0.0f), gid);\n"
"}\n"
"\n"
"kernel void bf_pile_dir_blur(\n"
"    texture2d<float, access::sample> src [[texture(0)]],\n"
"    texture2d<float, access::write> dst [[texture(1)]],\n"
"    constant BfDirUniforms &u [[buffer(0)]],\n"
"    uint2 gid [[thread_position_in_grid]])\n"
"{\n"
"    if (gid.x >= u.outW || gid.y >= u.outH) return;\n"
"    float2 centre = float2(float(int(gid.x) + u.offX) + 0.5f, float(int(gid.y) + u.offY) + 0.5f);\n"
"    float4 sum[4] = { float4(0.0f), float4(0.0f), float4(0.0f), float4(0.0f) };\n"
"    for (uint i = 0; i < u.count; i += 4) {\n"
"        #pragma unroll\n"
"        for (uint j = 0; j < 4; j++) {\n"
"            BfDirTap tap = u.taps[i + j];\n"
"            float4 c = src.sample(px_zero, centre + float2(tap.x, tap.y), level(0.0f));\n"
"            sum[j] += c * tap.weight;\n"
"        }\n"
"    }\n"
"    dst.write((sum[0] + sum[1]) + (sum[2] + sum[3]), gid);\n"
"}\n"
"\n"
"// Exact 9-tap Catmull-Rom bicubic in pixel coordinates clamped to [0.5, validSize - 0.5].\n"
"inline float4 sample_cr_sub(texture2d<float, access::sample> tex, float2 sp, float2 validSize) {\n"
"    float2 lo = float2(0.5f);\n"
"    float2 hi = max(lo, validSize - 0.5f);\n"
"    float2 t1 = floor(sp - 0.5f) + 0.5f;\n"
"    float2 f = sp - t1;\n"
"    float2 w0 = f * (-0.5f + f * (1.0f - 0.5f * f));\n"
"    float2 w1 = 1.0f + f * f * (-2.5f + 1.5f * f);\n"
"    float2 w2 = f * (0.5f + f * (2.0f - 1.5f * f));\n"
"    float2 w3 = f * f * (-0.5f + 0.5f * f);\n"
"    float2 w12 = w1 + w2;\n"
"    float2 t12 = clamp(t1 + w2 / w12, lo, hi);\n"
"    float2 t0 = clamp(t1 - 1.0f, lo, hi);\n"
"    float2 t3 = clamp(t1 + 2.0f, lo, hi);\n"
"    float4 r = float4(0.0f);\n"
"    r += tex.sample(px_clamp, float2(t0.x, t0.y), level(0.0f)) * (w0.x * w0.y);\n"
"    r += tex.sample(px_clamp, float2(t12.x, t0.y), level(0.0f)) * (w12.x * w0.y);\n"
"    r += tex.sample(px_clamp, float2(t3.x, t0.y), level(0.0f)) * (w3.x * w0.y);\n"
"    r += tex.sample(px_clamp, float2(t0.x, t12.y), level(0.0f)) * (w0.x * w12.y);\n"
"    r += tex.sample(px_clamp, float2(t12.x, t12.y), level(0.0f)) * (w12.x * w12.y);\n"
"    r += tex.sample(px_clamp, float2(t3.x, t12.y), level(0.0f)) * (w3.x * w12.y);\n"
"    r += tex.sample(px_clamp, float2(t0.x, t3.y), level(0.0f)) * (w0.x * w3.y);\n"
"    r += tex.sample(px_clamp, float2(t12.x, t3.y), level(0.0f)) * (w12.x * w3.y);\n"
"    r += tex.sample(px_clamp, float2(t3.x, t3.y), level(0.0f)) * (w3.x * w3.y);\n"
"    return r;\n"
"}\n"
"\n"
"kernel void bf_pile_comp_card(\n"
"    texture2d<float, access::sample> lay [[texture(0)]],\n"
"    texture2d<float, access::read_write> dst [[texture(1)]],\n"
"    constant BfCompUniforms &p [[buffer(0)]],\n"
"    uint2 gid [[thread_position_in_grid]])\n"
"{\n"
"    if (gid.x >= p.dstDim.x || gid.y >= p.dstDim.y) return;\n"
"    uint2 q = gid + p.dstOff;\n"
"    if (q.x >= uint(p.canvas.x) || q.y >= uint(p.canvas.y)) return;\n"
"    float2 o = float2(q) + 0.5f - p.at.zw;\n"
"    float2 sp = p.at.xy + float2(p.m.x * o.x + p.m.y * o.y, p.m.z * o.x + p.m.w * o.y);\n"
"    if (!(sp.x >= 0.0f && sp.y >= 0.0f && sp.x < p.canvas.x && sp.y < p.canvas.y)) return;\n"
"    float2 lsp = sp - p.texOrigin;\n"
"    if (!(lsp.x >= 0.0f && lsp.y >= 0.0f && lsp.x < p.texSize.x && lsp.y < p.texSize.y)) return;\n"
"    float4 L;\n"
"    if (p.exact != 0u) {\n"
"        L = lay.read(uint2(lsp));\n"
"    } else {\n"
"        L = sample_cr_sub(lay, lsp, p.texSize);\n"
"        float inside = min(min(sp.x, p.canvas.x - sp.x), min(sp.y, p.canvas.y - sp.y));\n"
"        L *= clamp(inside * p.edge + 0.5f, 0.0f, 1.0f);\n"
"    }\n"
"    L = clamp(L, 0.0f, 1.0f) * p.opacity;\n"
"    if (L.a <= 0.0f && L.r <= 0.0f && L.g <= 0.0f && L.b <= 0.0f) return;\n"
"    float3 col = L.rgb;\n"
"    float a = L.a;\n"
"    if (L.a < 1.0f) {\n"
"        float4 d = dst.read(q);\n"
"        col = L.rgb + d.rgb * (1.0f - L.a);\n"
"        a = L.a + d.a * (1.0f - L.a);\n"
"    }\n"
"    dst.write(float4(clamp(col, -65504.0f, 65504.0f), a), q);\n"
"}\n";

typedef struct {
    id<MTLTexture> tex;
    uint32_t x0, y0, w, h;
} BfPileCardSlot;

typedef struct {
    uint32_t width;
    uint32_t height;
    uint32_t cardCount;
    uint32_t landedCached;
    id<MTLTexture> workTex;
    id<MTLTexture> landedTex;
    id<MTLTexture> blurScratch;
    id<MTLTexture> stagingTex;
    BfPileCardSlot cards[BF_PILE_MAX_CARDS];
} BfPileCache;

static pthread_mutex_t g_pile_mu = PTHREAD_MUTEX_INITIALIZER;
static id<MTLDevice> g_dev = nil;
static id<MTLCommandQueue> g_queue = nil;
static id<MTLComputePipelineState> g_clearPipe = nil;
static id<MTLComputePipelineState> g_blurPipe = nil;
static id<MTLComputePipelineState> g_compPipe = nil;

static bool pile_init_metal(void) {
    pthread_mutex_lock(&g_pile_mu);
    if (!g_compPipe) {
        g_dev = MTLCreateSystemDefaultDevice();
        if (g_dev) {
            g_queue = [g_dev newCommandQueue];
            NSError *err = nil;
            MTLCompileOptions *opts = [MTLCompileOptions new];
            id<MTLLibrary> lib = [g_dev newLibraryWithSource:@(kBfPileMsl) options:opts error:&err];
            if (lib) {
                id<MTLFunction> fClear = [lib newFunctionWithName:@"bf_pile_clear"];
                id<MTLFunction> fBlur  = [lib newFunctionWithName:@"bf_pile_dir_blur"];
                id<MTLFunction> fComp  = [lib newFunctionWithName:@"bf_pile_comp_card"];
                if (fClear) g_clearPipe = [g_dev newComputePipelineStateWithFunction:fClear error:&err];
                if (fBlur)  g_blurPipe  = [g_dev newComputePipelineStateWithFunction:fBlur error:&err];
                if (fComp)  g_compPipe  = [g_dev newComputePipelineStateWithFunction:fComp error:&err];
            }
        }
    }
    bool ok = (g_dev && g_queue && g_clearPipe && g_blurPipe && g_compPipe);
    pthread_mutex_unlock(&g_pile_mu);
    return ok;
}

static id<MTLTexture> pile_alloc_tex(uint32_t w, uint32_t h, MTLTextureUsage usage) {
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                                    width:(NSUInteger)w
                                                                                   height:(NSUInteger)h
                                                                                mipmapped:NO];
    desc.storageMode = MTLStorageModePrivate;
    desc.usage = usage;
    return [g_dev newTextureWithDescriptor:desc];
}

static void pile_dispatch_2d(id<MTLComputeCommandEncoder> ce, id<MTLComputePipelineState> pipe, uint32_t w, uint32_t h) {
    if (!w || !h) return;
    [ce setComputePipelineState:pipe];
    MTLSize tg = MTLSizeMake(16, 16, 1);
    MTLSize grid = MTLSizeMake((NSUInteger)w, (NSUInteger)h, 1);
    [ce dispatchThreads:grid threadsPerThreadgroup:tg];
}

static inline void dir_emit(BfDirRaw *u, int x, int y, double weight) {
    if (weight > 0.0 && u->count < BF_DIR_RAW_MAX) {
        u->taps[u->count++] = (BfDirRawTap){ (int16_t)x, (int16_t)y, weight };
    }
}

// Exact mirror of bloodshot's fx_directional_blur_mac.m line-box bilinear tap integrator.
static void dir_integrate(BfDirRaw *u, double length, double angle) {
    double bias = 0.0;
    angle = remainder(angle, 360.0);
    if (angle >= 90.0) { angle -= 180.0; bias = -bias; }
    else if (angle < -90.0) { angle += 180.0; bias = -bias; }
    double dx, dy;
    __sincospi(angle / 180.0, &dy, &dx);
    const int sy = dy < 0.0 ? -1 : 1;
    dy = fabs(dy);

    double t = -0.5 * length * (1.0 + bias);
    const double end = 0.5 * length * (1.0 - bias);
    int x = (int)floor(t * dx), y = (int)floor(t * dy);
    double a = 0.0, b = 0.0, c = 0.0, d = 0.0;
    while (t < end) {
        const double tx = dx > 0.0 ? (x + 1) / dx : INFINITY;
        const double ty = dy > 0.0 ? (y + 1) / dy : INFINITY;
        const double next = fmin(end, fmin(tx, ty));
        const double dt = next - t, mid = (t + next) * 0.5;
        const double f = mid * dx - x, g = mid * dy - y;
        const double k = dx * dy * dt * dt / 12.0, mass = dt / length;
        a += ((1.0 - f) * (1.0 - g) + k) * mass;
        b += (f * (1.0 - g) - k) * mass;
        c += ((1.0 - f) * g - k) * mass;
        d += (f * g + k) * mass;
        t = next;
        if (t == end) break;
        if (tx <= ty) {
            dir_emit(u, x, sy * y, a);
            dir_emit(u, x, sy * (y + 1), c);
            x++;
            a = b; c = d; b = d = 0.0;
        }
        if (ty <= tx) {
            dir_emit(u, x, sy * y, a);
            dir_emit(u, x + 1, sy * y, b);
            y++;
            a = c; b = d; c = d = 0.0;
        }
    }
    dir_emit(u, x, sy * y, a);
    dir_emit(u, x + 1, sy * y, b);
    dir_emit(u, x, sy * (y + 1), c);
    dir_emit(u, x + 1, sy * (y + 1), d);
}

static bool dir_pack_bilinear(const BfDirRaw *raw, BfDirUniforms *out) {
    bool used[BF_DIR_RAW_MAX] = {0};
    out->count = 0;
    for (uint32_t i = 0; i < raw->count; i++) {
        if (used[i]) continue;
        used[i] = true;
        const BfDirRawTap a = raw->taps[i];
        uint32_t match = raw->count;
        const uint32_t lim = i + 8u < raw->count ? i + 8u : raw->count;
        for (uint32_t j = i + 1u; j < lim; j++) {
            if (used[j]) continue;
            const int md = abs((int)raw->taps[j].x - (int)a.x) + abs((int)raw->taps[j].y - (int)a.y);
            if (md == 1) { match = j; break; }
        }
        if (out->count >= BF_DIR_TAP_MAX) return false;
        if (match < raw->count) {
            used[match] = true;
            const BfDirRawTap b = raw->taps[match];
            const double w = a.weight + b.weight;
            out->taps[out->count++] = (BfDirTap){
                (float)((a.x * a.weight + b.x * b.weight) / w),
                (float)((a.y * a.weight + b.y * b.weight) / w),
                (float)w,
            };
        } else {
            out->taps[out->count++] = (BfDirTap){ (float)a.x, (float)a.y, (float)a.weight };
        }
    }
    // Zero-pad up to next multiple of 4 for unrolled 4-wide shader sum.
    while ((out->count & 3u) != 0u && out->count < BF_DIR_TAP_MAX) {
        out->taps[out->count++] = (BfDirTap){ 0.0f, 0.0f, 0.0f };
    }
    return true;
}

static void encode_clear_tex(id<MTLCommandBuffer> cb, id<MTLTexture> tex) {
    id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
    [ce setTexture:tex atIndex:0];
    pile_dispatch_2d(ce, g_clearPipe, (uint32_t)tex.width, (uint32_t)tex.height);
    [ce endEncoding];
}

static void encode_card_composite(
    BfPileCache *pc,
    id<MTLCommandBuffer> cb,
    uint32_t idx,
    const float *cp,
    id<MTLTexture> dstTex
) {
    if (idx >= pc->cardCount) return;
    BfPileCardSlot *slot = &pc->cards[idx];
    if (!slot->tex || !slot->w || !slot->h) return;

    const float ty = isfinite(cp[0]) ? cp[0] : 0.0f;
    float sx = isfinite(cp[1]) ? cp[1] : 1.0f;
    float sy = isfinite(cp[2]) ? cp[2] : 1.0f;
    const float rot = isfinite(cp[3]) ? cp[3] : 0.0f;
    const float ax = isfinite(cp[4]) ? cp[4] : 0.0f;
    const float ay = isfinite(cp[5]) ? cp[5] : 0.0f;
    float op = isfinite(cp[6]) ? cp[6] : 0.0f;
    const float blurPx = isfinite(cp[7]) ? cp[7] : 0.0f;

    if (op <= 0.0005f) return;
    if (op > 1.0f) op = 1.0f;
    if (fabsf(sx) < 0.001f) sx = sx < 0.0f ? -0.001f : 0.001f;
    if (fabsf(sy) < 0.001f) sy = sy < 0.0f ? -0.001f : 0.001f;

    id<MTLTexture> srcTex = slot->tex;
    uint32_t texOx = slot->x0;
    uint32_t texOy = slot->y0;
    uint32_t texW = slot->w;
    uint32_t texH = slot->h;

    if (blurPx >= 0.5f) {
        const float clampedLen = fminf(blurPx, 160.0f);
        const uint32_t pad = (uint32_t)ceilf(0.5f * clampedLen) + 4u;
        const uint32_t bx0 = (slot->x0 > pad) ? (slot->x0 - pad) : 0u;
        const uint32_t by0 = (slot->y0 > pad) ? (slot->y0 - pad) : 0u;
        const uint32_t bx1 = (slot->x0 + slot->w + pad < pc->width) ? (slot->x0 + slot->w + pad) : pc->width;
        const uint32_t by1 = (slot->y0 + slot->h + pad < pc->height) ? (slot->y0 + slot->h + pad) : pc->height;
        const uint32_t bw = bx1 - bx0;
        const uint32_t bh = by1 - by0;
        if (bw > 0u && bh > 0u) {
            if (!pc->blurScratch || pc->blurScratch.width < bw || pc->blurScratch.height < bh) {
                uint32_t allocW = pc->blurScratch ? (uint32_t)pc->blurScratch.width : 0u;
                uint32_t allocH = pc->blurScratch ? (uint32_t)pc->blurScratch.height : 0u;
                if (bw > allocW) allocW = bw;
                if (bh > allocH) allocH = bh;
                pc->blurScratch = pile_alloc_tex(allocW, allocH, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
            }
            if (pc->blurScratch) {
                BfDirRaw raw = {0};
                dir_integrate(&raw, (double)clampedLen, (double)(90.0f - rot));
                BfDirUniforms du = {0};
                if (dir_pack_bilinear(&raw, &du) && du.count > 0u) {
                    du.offX = (int32_t)bx0 - (int32_t)slot->x0;
                    du.offY = (int32_t)by0 - (int32_t)slot->y0;
                    du.outW = bw;
                    du.outH = bh;
                    id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
                    [ce setTexture:slot->tex atIndex:0];
                    [ce setTexture:pc->blurScratch atIndex:1];
                    [ce setBytes:&du length:sizeof(du) atIndex:0];
                    pile_dispatch_2d(ce, g_blurPipe, bw, bh);
                    [ce endEncoding];
                    srcTex = pc->blurScratch;
                    texOx = bx0;
                    texOy = by0;
                    texW = bw;
                    texH = bh;
                }
            }
        }
    }

    const float d2r = 0.017453292519943295f;
    const float c = cosf(rot * d2r), s = sinf(rot * d2r);
    const float xx = c * sx, xy = -s * sy;
    const float yx = s * sx, yy = c * sy;
    const float ixx = (float)((double)c / (double)sx);
    const float ixy = (float)((double)s / (double)sx);
    const float iyx = (float)((double)(-s) / (double)sy);
    const float iyy = (float)((double)c / (double)sy);
    const bool exact = (rot == 0.0f && sx == 1.0f && sy == 1.0f && ty == floorf(ty) && fabsf(ty) <= 4194304.0f);

    double ox0 = INFINITY, oy0 = INFINITY, ox1 = -INFINITY, oy1 = -INFINITY;
    for (int k = 0; k < 4; k++) {
        const double px = (double)((k & 1) ? (texOx + texW) : texOx) - (double)ax;
        const double py = (double)((k & 2) ? (texOy + texH) : texOy) - (double)ay;
        const double qx = (double)ax + (double)xx * px + (double)xy * py;
        const double qy = (double)ay + (double)ty + (double)yx * px + (double)yy * py;
        if (qx < ox0) ox0 = qx;
        if (qy < oy0) oy0 = qy;
        if (qx > ox1) ox1 = qx;
        if (qy > oy1) oy1 = qy;
    }
    const long rx0 = (long)fmin((double)pc->width,  fmax(0.0, floor(ox0) - 2.0));
    const long ry0 = (long)fmin((double)pc->height, fmax(0.0, floor(oy0) - 2.0));
    const long rx1 = (long)fmin((double)pc->width,  fmax(0.0, ceil(ox1) + 2.0));
    const long ry1 = (long)fmin((double)pc->height, fmax(0.0, ceil(oy1) + 2.0));
    if (rx1 <= rx0 || ry1 <= ry0) return;

    BfCompUniforms cu = {
        .m = { ixx, ixy, iyx, iyy },
        .at = { exact ? 0.0f : ax, exact ? 0.0f : ay, exact ? 0.0f : ax, exact ? ty : (ay + ty) },
        .texOrigin = { (float)texOx, (float)texOy },
        .texSize = { (float)texW, (float)texH },
        .canvas = { (float)pc->width, (float)pc->height },
        .opacity = op,
        .edge = fminf(fabsf(sx), fabsf(sy)),
        .dstOff = { (uint32_t)rx0, (uint32_t)ry0 },
        .dstDim = { (uint32_t)(rx1 - rx0), (uint32_t)(ry1 - ry0) },
        .exact = exact ? 1u : 0u,
    };

    id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
    [ce setTexture:srcTex atIndex:0];
    [ce setTexture:dstTex atIndex:1];
    [ce setBytes:&cu length:sizeof(cu) atIndex:0];
    pile_dispatch_2d(ce, g_compPipe, cu.dstDim[0], cu.dstDim[1]);
    [ce endEncoding];
}

__attribute__((visibility("default")))
uint64_t bf_pile_cache_open(uint32_t width, uint32_t height) {
    @autoreleasepool {
        if (!width || !height || !pile_init_metal()) return 0uLL;
        BfPileCache *pc = (BfPileCache *)calloc(1, sizeof(BfPileCache));
        if (!pc) return 0uLL;
        pc->width = width;
        pc->height = height;
        const MTLTextureUsage rw = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        pc->workTex = pile_alloc_tex(width, height, rw);
        pc->landedTex = pile_alloc_tex(width, height, rw);
        if (!pc->workTex || !pc->landedTex) {
            pc->workTex = nil;
            pc->landedTex = nil;
            free(pc);
            return 0uLL;
        }
        return (uint64_t)(uintptr_t)pc;
    }
}

__attribute__((visibility("default")))
void bf_pile_cache_close(uint64_t handle) {
    if (!handle) return;
    @autoreleasepool {
        BfPileCache *pc = (BfPileCache *)(uintptr_t)handle;
        for (uint32_t i = 0; i < BF_PILE_MAX_CARDS; i++) {
            pc->cards[i].tex = nil;
        }
        pc->workTex = nil;
        pc->landedTex = nil;
        pc->blurScratch = nil;
        pc->stagingTex = nil;
        free(pc);
    }
}

__attribute__((visibility("default")))
void bf_pile_cache_reset(uint64_t handle, uint32_t card_count) {
    if (!handle) return;
    @autoreleasepool {
        BfPileCache *pc = (BfPileCache *)(uintptr_t)handle;
        for (uint32_t i = 0; i < BF_PILE_MAX_CARDS; i++) {
            pc->cards[i].tex = nil;
            pc->cards[i].w = 0u;
            pc->cards[i].h = 0u;
        }
        pc->cardCount = card_count < BF_PILE_MAX_CARDS ? card_count : BF_PILE_MAX_CARDS;
        pc->landedCached = 0u;
        pc->stagingTex = nil;
    }
}

__attribute__((visibility("default")))
uint32_t bf_pile_cache_has_card(uint64_t handle, uint32_t idx) {
    if (!handle || idx >= BF_PILE_MAX_CARDS) return 0u;
    BfPileCache *pc = (BfPileCache *)(uintptr_t)handle;
    return (idx < pc->cardCount && pc->cards[idx].tex != nil) ? 1u : 0u;
}

__attribute__((visibility("default")))
uint64_t bf_pile_cache_prepare_card(uint64_t handle, uint32_t cw, uint32_t ch) {
    if (!handle || !cw || !ch) return 0uLL;
    @autoreleasepool {
        BfPileCache *pc = (BfPileCache *)(uintptr_t)handle;
        if (cw > pc->width || ch > pc->height) return 0uLL;
        id<MTLTexture> cardTex = pile_alloc_tex(cw, ch, MTLTextureUsageShaderRead);
        if (!cardTex) return 0uLL;
        pc->stagingTex = cardTex;
        return (uint64_t)(uintptr_t)(__bridge void *)cardTex;
    }
}

__attribute__((visibility("default")))
uint32_t bf_pile_cache_commit_card(
    uint64_t handle,
    uint32_t idx,
    uint32_t x0,
    uint32_t y0,
    uint32_t cw,
    uint32_t ch
) {
    if (!handle || idx >= BF_PILE_MAX_CARDS) return 0u;
    @autoreleasepool {
        BfPileCache *pc = (BfPileCache *)(uintptr_t)handle;
        if (idx >= pc->cardCount || !pc->stagingTex) return 0u;
        if (pc->stagingTex.width != cw || pc->stagingTex.height != ch) {
            pc->stagingTex = nil;
            return 0u;
        }
        pc->cards[idx].tex = pc->stagingTex;
        pc->cards[idx].x0 = x0;
        pc->cards[idx].y0 = y0;
        pc->cards[idx].w = cw;
        pc->cards[idx].h = ch;
        pc->stagingTex = nil;
        return 1u;
    }
}

__attribute__((visibility("default")))
uint32_t bf_pile_cache_compose(
    uint64_t handle,
    uint32_t landed_count,
    uint32_t vis_count,
    const float *params,
    uint64_t params_len,
    uint64_t dst_mtl_tex
) {
    if (!handle || !dst_mtl_tex) return 0u;
    @autoreleasepool {
        BfPileCache *pc = (BfPileCache *)(uintptr_t)handle;
        id<MTLTexture> dst = (__bridge id<MTLTexture>)(void *)(uintptr_t)dst_mtl_tex;
        if (!dst || dst.width != pc->width || dst.height != pc->height) return 0u;
        if (vis_count > pc->cardCount) vis_count = pc->cardCount;
        if (landed_count > vis_count) landed_count = vis_count;
        if ((uint64_t)vis_count * 8uLL > params_len) return 0u;

        id<MTLCommandBuffer> cb = [g_queue commandBuffer];
        if (!cb) return 0u;

        // 1. Maintain incremental `landedTex` containing cards [0 .. landed_count - 1].
        if (landed_count < pc->landedCached) {
            pc->landedCached = 0u;
        }
        if (landed_count > 0u) {
            if (pc->landedCached == 0u) {
                encode_clear_tex(cb, pc->landedTex);
            }
            for (uint32_t i = pc->landedCached; i < landed_count; i++) {
                encode_card_composite(pc, cb, i, params + (size_t)i * 8u, pc->landedTex);
            }
            pc->landedCached = landed_count;
        }

        // 2. Fast path when every visible card has landed: single GPU blit landedTex -> dst!
        if (vis_count == landed_count && landed_count > 0u) {
            id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
            [blit copyFromTexture:pc->landedTex
                      sourceSlice:0 sourceLevel:0
                     sourceOrigin:MTLOriginMake(0, 0, 0)
                       sourceSize:MTLSizeMake(pc->width, pc->height, 1)
                        toTexture:dst
                 destinationSlice:0 destinationLevel:0
                destinationOrigin:MTLOriginMake(0, 0, 0)];
            [blit endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            return (cb.status == MTLCommandBufferStatusCompleted) ? 1u : 0u;
        }

        // 3. Seed workTex from landedTex (or clear if no cards have landed yet).
        if (landed_count > 0u) {
            id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
            [blit copyFromTexture:pc->landedTex
                      sourceSlice:0 sourceLevel:0
                     sourceOrigin:MTLOriginMake(0, 0, 0)
                       sourceSize:MTLSizeMake(pc->width, pc->height, 1)
                        toTexture:pc->workTex
                 destinationSlice:0 destinationLevel:0
                destinationOrigin:MTLOriginMake(0, 0, 0)];
            [blit endEncoding];
        } else {
            encode_clear_tex(cb, pc->workTex);
        }

        // 4. Composite only the currently falling cards [landed_count .. vis_count - 1].
        for (uint32_t i = landed_count; i < vis_count; i++) {
            encode_card_composite(pc, cb, i, params + (size_t)i * 8u, pc->workTex);
        }

        // 5. Blit completed linear float frame into caller's dst_mtl_tex.
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit copyFromTexture:pc->workTex
                  sourceSlice:0 sourceLevel:0
                 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(pc->width, pc->height, 1)
                    toTexture:dst
             destinationSlice:0 destinationLevel:0
            destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit endEncoding];

        [cb commit];
        [cb waitUntilCompleted];
        return (cb.status == MTLCommandBufferStatusCompleted) ? 1u : 0u;
    }
}
