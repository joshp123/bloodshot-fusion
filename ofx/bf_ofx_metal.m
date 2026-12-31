// Pure C / Objective-C Metal OpenFX 1.4 host for Bloodshot Fusion.
// Zero C++, zero Blackmagic C++ SDK wrappers, zero CPU pixel readbacks.
// Reads the plugin catalogue and parameter schema from `libbf_host.dylib` (`bf_ofx_schema_json`)
// and composites Bloodshot's 16-bit linear float GPU `MTLTexture` directly onto Resolve's Metal
// queue asynchronously with per-ring-slot dispatch_group completion fencing and byte-budgeted LRU.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <math.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#include "ofxCore.h"
#include "ofxImageEffect.h"
#include "ofxParam.h"
#include "ofxProperty.h"
#include "ofxGPURender.h"

#define BF_MAX_PLUGINS 32
#define BF_RING_SIZE 3
#define BF_DEFAULT_VRAM_BUDGET_MB 512

// -----------------------------------------------------------------------------
// 1. 16-bit Linear GPU-to-GPU Metal Compute Kernel (zero CPU readback / row-bytes safe)
// -----------------------------------------------------------------------------
static const char *kBFLinearKernelSrc =
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct BFCompUniforms {\n"
"    int rwWidth;\n"
"    int rwHeight;\n"
"    int dstOffX;\n"
"    int dstOffY;\n"
"    int srcOffX;\n"
"    int srcOffY;\n"
"    int texOffX;\n"
"    int texOffY;\n"
"    int texWidth;\n"
"    int texHeight;\n"
"    int dstRowFloats;\n"
"    int srcRowFloats;\n"
"    int colorSpace;\n"
"    int compositeOver;\n"
"};\n"
"inline float3 bfRec709ToDwg(float3 c) {\n"
"    return float3(\n"
"        0.562767456f * c.r + 0.323516589f * c.g + 0.113715955f * c.b,\n"
"        0.077754635f * c.r + 0.749577346f * c.g + 0.172668019f * c.b,\n"
"        0.064669200f * c.r + 0.191998692f * c.g + 0.743332108f * c.b);\n"
"}\n"
"inline float bt709ToLin(float e) {\n"
"    e = clamp(e, 0.0f, 1.0f);\n"
"    return (e < 0.081f) ? (e / 4.5f) : pow((e + 0.099f) / 1.099f, 1.0f / 0.45f);\n"
"}\n"
"kernel void BFLinearCompositeKernel(\n"
"    constant BFCompUniforms& u      [[buffer(11)]],\n"
"    const device float* p_Input     [[buffer(0)]],\n"
"    device float* p_Output          [[buffer(8)]],\n"
"    texture2d<float, access::read> p_Tex [[texture(0)]],\n"
"    uint2 id                        [[thread_position_in_grid]])\n"
"{\n"
"    if (int(id.x) >= u.rwWidth || int(id.y) >= u.rwHeight) return;\n"
"    const int tx = clamp(u.texOffX + int(id.x), 0, u.texWidth - 1);\n"
"    const int ty = clamp((u.texHeight - 1) - (u.texOffY + int(id.y)), 0, u.texHeight - 1);\n"
"    const uint2 srcCoord = uint2(uint(tx), uint(ty));\n"
"    const float4 px = p_Tex.read(srcCoord);\n"
"    const float a = clamp(px.a, 0.0f, 1.0f);\n"
"    float3 fgPremul = float3(0.0f);\n"
"    if (a > 1e-6f) {\n"
"        if (u.colorSpace == 0) {\n"
"            fgPremul = float3(\n"
"                0.562767456f * px.r + 0.323516589f * px.g + 0.113715955f * px.b,\n"
"                0.077754635f * px.r + 0.749577346f * px.g + 0.172668019f * px.b,\n"
"                0.064669200f * px.r + 0.191998692f * px.g + 0.743332108f * px.b);\n"
"        } else {\n"
"            fgPremul = px.rgb;\n"
"        }\n"
"    }\n"
"    const int outIdx = (u.dstOffY + int(id.y)) * u.dstRowFloats + (u.dstOffX + int(id.x)) * 4;\n"
"    if (u.compositeOver != 0) {\n"
"        const int inIdx = (u.srcOffY + int(id.y)) * u.srcRowFloats + (u.srcOffX + int(id.x)) * 4;\n"
"        const float inv = 1.0f - a;\n"
"        p_Output[outIdx + 0] = fgPremul.x + p_Input[inIdx + 0] * inv;\n"
"        p_Output[outIdx + 1] = fgPremul.y + p_Input[inIdx + 1] * inv;\n"
"        p_Output[outIdx + 2] = fgPremul.z + p_Input[inIdx + 2] * inv;\n"
"        p_Output[outIdx + 3] = a + p_Input[inIdx + 3] * inv;\n"
"    } else {\n"
"        p_Output[outIdx + 0] = fgPremul.x;\n"
"        p_Output[outIdx + 1] = fgPremul.y;\n"
"        p_Output[outIdx + 2] = fgPremul.z;\n"
"        p_Output[outIdx + 3] = a;\n"
"    }\n"
"}\n"
"struct BFArUniforms {\n"
"    int rwWidth, rwHeight;\n"
"    int dstOffX, dstOffY;\n"
"    int srcOffX, srcOffY;\n"
"    int texOffX, texOffY;\n"
"    int texHeight;\n"
"    int dstRowFloats, srcRowFloats, colorSpace;\n"
"    float h00, h01, h02;\n"
"    float h10, h11, h12;\n"
"    float h20, h21, h22;\n"
"    int rx, ry, rw, rh;\n"
"    int hasMatte;\n"
"    float occlStrength, parallaxSplitV, subShiftU, focusMatch;\n"
"    float scaleX, scaleY;\n"
"    float gainR, gainG, gainB;\n"
"    int hasRepairContrib;\n"
"    float hp00, hp01, hp02, hp10, hp11, hp12, hp20, hp21, hp22;\n"
"    float hn00, hn01, hn02, hn10, hn11, hn12, hn20, hn21, hn22;\n"
"    int hasPrev, hasNext;\n"
"    float shutterFrac;\n"
"};\n"
"inline float3 bfPerceptualRgb(const device float* p_Input, int srcOffX, int srcOffY, int srcRowFloats, int texOffX, int texOffY, int texHeight, int rwW, int rwH, int fx, int fy) {\n"
"    int ix = clamp(fx - texOffX, 0, rwW - 1);\n"
"    int iy = clamp((texHeight - 1 - fy) - texOffY, 0, rwH - 1);\n"
"    int idx = (srcOffY + iy) * srcRowFloats + (srcOffX + ix) * 4;\n"
"    float3 lin = clamp(float3(p_Input[idx], p_Input[idx + 1], p_Input[idx + 2]), 0.0f, 2.0f);\n"
"    return pow(lin, float3(0.45f));\n"
"}\n"
"kernel void BFArFocusKernel(\n"
"    constant BFArUniforms& u           [[buffer(11)]],\n"
"    const device float* p_Input        [[buffer(0)]],\n"
"    device float* p_FocusOut           [[buffer(12)]],\n"
"    texture2d<float, access::sample> p_W [[texture(1)]],\n"
"    uint tid                           [[thread_index_in_threadgroup]])\n"
"{\n"
"    threadgroup atomic_uint hist[32];\n"
"    if (tid < 32u) atomic_store_explicit(&hist[tid], 0u, memory_order_relaxed);\n"
"    threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"    if (u.focusMatch > 0.01f && u.rw > 16 && u.rh > 16) {\n"
"        constexpr sampler sw(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"        uint gx = tid & 15u;\n"
"        uint gy = tid >> 4u;\n"
"        for (uint sy = gy; sy < 48u; sy += 16u) {\n"
"            float fy_src = float(u.ry) - 0.12f * float(u.rh) + (float(sy) / 48.0f) * (1.24f * float(u.rh));\n"
"            int fy = int(round((fy_src + 0.5f) / max(u.scaleY, 0.25f) - 0.5f));\n"
"            for (uint sx = gx; sx < 48u; sx += 16u) {\n"
"                float fx_src = float(u.rx) - 0.12f * float(u.rw) + (float(sx) / 48.0f) * (1.24f * float(u.rw));\n"
"                int fx = int(round((fx_src + 0.5f) / max(u.scaleX, 0.25f) - 0.5f));\n"
"                float pw_s = u.h20 * fx_src + u.h21 * fy_src + u.h22;\n"
"                if (fabs(pw_s) < 1e-6f) continue;\n"
"                float su_s = (u.h00 * fx_src + u.h01 * fy_src + u.h02) / pw_s;\n"
"                float sv_s = (u.h10 * fx_src + u.h11 * fy_src + u.h12) / pw_s;\n"
"                if (su_s < -0.15f || su_s > 1.15f || sv_s < -0.15f || sv_s > 1.15f) continue;\n"
"                if (u.hasMatte != 0) {\n"
"                    float2 muv = float2((fx_src - float(u.rx) + 0.5f) / float(u.rw), (fy_src - float(u.ry) + 0.5f) / float(u.rh));\n"
"                    if (muv.x >= 0.0f && muv.x <= 1.0f && muv.y >= 0.0f && muv.y <= 1.0f && p_W.sample(sw, muv).r < 0.8f) continue;\n"
"                }\n"
"                float3 cc   = bfPerceptualRgb(p_Input, u.srcOffX, u.srcOffY, u.srcRowFloats, u.texOffX, u.texOffY, u.texHeight, u.rwWidth, u.rwHeight, fx, fy);\n"
"                float3 cP4x = bfPerceptualRgb(p_Input, u.srcOffX, u.srcOffY, u.srcRowFloats, u.texOffX, u.texOffY, u.texHeight, u.rwWidth, u.rwHeight, fx + 4, fy);\n"
"                float3 cM4x = bfPerceptualRgb(p_Input, u.srcOffX, u.srcOffY, u.srcRowFloats, u.texOffX, u.texOffY, u.texHeight, u.rwWidth, u.rwHeight, fx - 4, fy);\n"
"                float3 cP4y = bfPerceptualRgb(p_Input, u.srcOffX, u.srcOffY, u.srcRowFloats, u.texOffX, u.texOffY, u.texHeight, u.rwWidth, u.rwHeight, fx, fy + 4);\n"
"                float3 cM4y = bfPerceptualRgb(p_Input, u.srcOffX, u.srcOffY, u.srcRowFloats, u.texOffX, u.texOffY, u.texHeight, u.rwWidth, u.rwHeight, fx, fy - 4);\n"
"                float3 dx4 = cP4x - cM4x, dy4 = cP4y - cM4y;\n"
"                float3 g4v = sqrt(dx4 * dx4 + dy4 * dy4);\n"
"                float3 mx4 = max(cc, max(max(cP4x, cM4x), max(cP4y, cM4y)));\n"
"                int bestCh = -1; float bestG4 = 0.14f;\n"
"                if (mx4.x <= 0.96f && g4v.x > bestG4) { bestCh = 0; bestG4 = g4v.x; }\n"
"                if (mx4.y <= 0.96f && g4v.y > bestG4) { bestCh = 1; bestG4 = g4v.y; }\n"
"                if (mx4.z <= 0.96f && g4v.z > bestG4) { bestCh = 2; bestG4 = g4v.z; }\n"
"                if (bestCh >= 0) {\n"
"                    float3 cP1x = bfPerceptualRgb(p_Input, u.srcOffX, u.srcOffY, u.srcRowFloats, u.texOffX, u.texOffY, u.texHeight, u.rwWidth, u.rwHeight, fx + 1, fy);\n"
"                    float3 cM1x = bfPerceptualRgb(p_Input, u.srcOffX, u.srcOffY, u.srcRowFloats, u.texOffX, u.texOffY, u.texHeight, u.rwWidth, u.rwHeight, fx - 1, fy);\n"
"                    float3 cP1y = bfPerceptualRgb(p_Input, u.srcOffX, u.srcOffY, u.srcRowFloats, u.texOffX, u.texOffY, u.texHeight, u.rwWidth, u.rwHeight, fx, fy + 1);\n"
"                    float3 cM1y = bfPerceptualRgb(p_Input, u.srcOffX, u.srcOffY, u.srcRowFloats, u.texOffX, u.texOffY, u.texHeight, u.rwWidth, u.rwHeight, fx, fy - 1);\n"
"                    float d1x = (bestCh == 0) ? (cP1x.x - cM1x.x) : ((bestCh == 1) ? (cP1x.y - cM1x.y) : (cP1x.z - cM1x.z));\n"
"                    float d1y = (bestCh == 0) ? (cP1y.x - cM1y.x) : ((bestCh == 1) ? (cP1y.y - cM1y.y) : (cP1y.z - cM1y.z));\n"
"                    float g1 = sqrt(d1x * d1x + d1y * d1y);\n"
"                    if (g1 > 0.10f * bestG4) {\n"
"                        uint bi = min(31u, uint(floor(min(1.0f, g1 / bestG4) * 32.0f)));\n"
"                        atomic_fetch_add_explicit(&hist[bi], 1u, memory_order_relaxed);\n"
"                    }\n"
"                }\n"
"            }\n"
"        }\n"
"    }\n"
"    threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"    if (tid == 0u) {\n"
"        float sigma = 0.0f;\n"
"        uint total = 0u;\n"
"        for (uint b = 0u; b < 32u; b++) total += atomic_load_explicit(&hist[b], memory_order_relaxed);\n"
"        if (u.focusMatch > 0.01f && total >= 12u) {\n"
"            uint target = (total * 3u) / 4u;\n"
"            uint acc = 0u;\n"
"            float p75 = 0.60f;\n"
"            for (uint b = 0u; b < 32u; b++) {\n"
"                acc += atomic_load_explicit(&hist[b], memory_order_relaxed);\n"
"                if (acc >= target) { p75 = (float(b) + 0.5f) / 32.0f; break; }\n"
"            }\n"
"            if (p75 < 0.44f) {\n"
"                float ratio = 0.44f / max(p75, 0.14f);\n"
"                sigma = min(5.2f, 2.8f * sqrt(max(0.0f, ratio * ratio - 1.0f))) * u.focusMatch * 0.5f * (u.scaleX + u.scaleY);\n"
"            }\n"
"        }\n"
"        if (u.focusMatch > 0.01f) {\n"
"            sigma = max(sigma, 0.60f * u.focusMatch * 0.5f * (u.scaleX + u.scaleY));\n"
"        }\n"
"        p_FocusOut[0] = sigma;\n"
"    }\n"
"}\n"
"kernel void BFArWarpOccludeKernel(\n"
"    constant BFArUniforms& u                [[buffer(11)]],\n"
"    const device float* p_Input             [[buffer(0)]],\n"
"    device float* p_Output                  [[buffer(8)]],\n"
"    const device float* p_Focus             [[buffer(12)]],\n"
"    texture2d<float, access::sample> p_Sign [[texture(0)]],\n"
"    texture2d<float, access::sample> p_W    [[texture(1)]],\n"
"    texture2d<float, access::sample> p_F    [[texture(2)]],\n"
"    texture2d<float, access::sample> p_RepC [[texture(3)]],\n"
"    uint2 id                                [[thread_position_in_grid]])\n"
"{\n"
"    if (int(id.x) >= u.rwWidth || int(id.y) >= u.rwHeight) return;\n"
"    const int outIdx = (u.dstOffY + int(id.y)) * u.dstRowFloats + (u.dstOffX + int(id.x)) * 4;\n"
"    const int inIdx  = (u.srcOffY + int(id.y)) * u.srcRowFloats + (u.srcOffX + int(id.x)) * 4;\n"
"    const float4 bg = float4(p_Input[inIdx], p_Input[inIdx + 1], p_Input[inIdx + 2], p_Input[inIdx + 3]);\n"
"    const float fx = (float(u.texOffX + int(id.x)) + 0.5f) * u.scaleX - 0.5f;\n"
"    const float fy = (float((u.texHeight - 1) - (u.texOffY + int(id.y))) + 0.5f) * u.scaleY - 0.5f;\n"
"    const float pw = u.h20 * fx + u.h21 * fy + u.h22;\n"
"    if (fabs(pw) < 1e-6f) {\n"
"        p_Output[outIdx] = bg.x; p_Output[outIdx+1] = bg.y; p_Output[outIdx+2] = bg.z; p_Output[outIdx+3] = bg.w;\n"
"        return;\n"
"    }\n"
"    float su = (u.h00 * fx + u.h01 * fy + u.h02) / pw;\n"
"    const float sv = (u.h10 * fx + u.h11 * fy + u.h12) / pw;\n"
"    if (u.parallaxSplitV > 0.001f && sv > u.parallaxSplitV) su -= u.subShiftU;\n"
"    const bool wantShutter = (u.hasPrev != 0 || u.hasNext != 0) && u.shutterFrac > 0.001f;\n"
"    const float uvPad = wantShutter ? 0.18f : 0.02f;\n"
"    if (su < -uvPad || su > 1.0f + uvPad || sv < -uvPad || sv > 1.0f + uvPad) {\n"
"        p_Output[outIdx] = bg.x; p_Output[outIdx+1] = bg.y; p_Output[outIdx+2] = bg.z; p_Output[outIdx+3] = bg.w;\n"
"        return;\n"
"    }\n"
"    constexpr sampler s(coord::normalized, address::clamp_to_zero, filter::linear);\n"
"    const float blurPx = (u.focusMatch > 0.01f) ? p_Focus[0] : 0.0f;\n"
"    const float2 uv0 = float2(su, sv);\n"
"    const float2 du_dx = float2((u.h00 - u.h20 * su) / pw, (u.h10 - u.h20 * sv) / pw);\n"
"    const float2 du_dy = float2((u.h01 - u.h21 * su) / pw, (u.h11 - u.h21 * sv) / pw);\n"
"    // Per-pixel shutter half-exposure UV displacement scaled by shutterFrac = shutter_angle_deg / 360.\n"
"    float2 duv = float2(0.0f);\n"
"    float velPx = 0.0f;\n"
"    if (wantShutter) {\n"
"        bool okP = false, okN = false;\n"
"        float2 uvP = uv0, uvN = uv0;\n"
"        if (u.hasPrev != 0) {\n"
"            float pwp = u.hp20 * fx + u.hp21 * fy + u.hp22;\n"
"            if (fabs(pwp) > 1e-6f) {\n"
"                uvP = float2((u.hp00 * fx + u.hp01 * fy + u.hp02) / pwp, (u.hp10 * fx + u.hp11 * fy + u.hp12) / pwp);\n"
"                if (u.parallaxSplitV > 0.001f && uvP.y > u.parallaxSplitV) uvP.x -= u.subShiftU;\n"
"                okP = true;\n"
"            }\n"
"        }\n"
"        if (u.hasNext != 0) {\n"
"            float pwn = u.hn20 * fx + u.hn21 * fy + u.hn22;\n"
"            if (fabs(pwn) > 1e-6f) {\n"
"                uvN = float2((u.hn00 * fx + u.hn01 * fy + u.hn02) / pwn, (u.hn10 * fx + u.hn11 * fy + u.hn12) / pwn);\n"
"                if (u.parallaxSplitV > 0.001f && uvN.y > u.parallaxSplitV) uvN.x -= u.subShiftU;\n"
"                okN = true;\n"
"            }\n"
"        }\n"
"        if (okP && okN) duv = (0.25f * u.shutterFrac) * (uvN - uvP);\n"
"        else if (okN)   duv = (0.50f * u.shutterFrac) * (uvN - uv0);\n"
"        else if (okP)   duv = (0.50f * u.shutterFrac) * (uv0 - uvP);\n"
"        float det = du_dx.x * du_dy.y - du_dx.y * du_dy.x;\n"
"        if (fabs(det) > 1e-12f) {\n"
"            float dxS = ( du_dy.y * duv.x - du_dy.x * duv.y) / det;\n"
"            float dyS = (-du_dx.y * duv.x + du_dx.x * duv.y) / det;\n"
"            velPx = sqrt(dxS * dxS + dyS * dyS);\n"
"            if (velPx > 48.0f) { duv *= (48.0f / velPx); velPx = 48.0f; }\n"
"        } else { duv = float2(0.0f); }\n"
"    }\n"
"    float4 px;\n"
"    if (velPx > 0.75f) {\n"
"        int halfTaps = clamp(int(ceil(velPx * 1.25f)), 3, 24);\n"
"        float invHalf = 1.0f / float(halfTaps);\n"
"        px = float4(0.0f);\n"
"        for (int k = -halfTaps; k <= halfTaps; ++k) {\n"
"            float2 uvk = uv0 + duv * (float(k) * invHalf);\n"
"            if (uvk.x >= 0.0f && uvk.x <= 1.0f && uvk.y >= 0.0f && uvk.y <= 1.0f) px += p_Sign.sample(s, uvk);\n"
"        }\n"
"        px *= (1.0f / float(2 * halfTaps + 1));\n"
"    } else if (blurPx <= 0.18f) {\n"
"        px = (su >= 0.0f && su <= 1.0f && sv >= 0.0f && sv <= 1.0f) ? p_Sign.sample(s, uv0) : float4(0.0f);\n"
"    } else {\n"
"        float2 r1x = du_dx * (0.95f * blurPx), r1y = du_dy * (0.95f * blurPx);\n"
"        float2 r2d = (du_dx + du_dy) * (1.06f * blurPx), r2a = (du_dx - du_dy) * (1.06f * blurPx);\n"
"        float2 r3x = du_dx * (2.10f * blurPx), r3y = du_dy * (2.10f * blurPx);\n"
"        px  = 0.20f * p_Sign.sample(s, uv0);\n"
"        px += 0.10f * (p_Sign.sample(s, uv0 + r1x) + p_Sign.sample(s, uv0 - r1x) + p_Sign.sample(s, uv0 + r1y) + p_Sign.sample(s, uv0 - r1y));\n"
"        px += 0.06f * (p_Sign.sample(s, uv0 + r2d) + p_Sign.sample(s, uv0 - r2d) + p_Sign.sample(s, uv0 + r2a) + p_Sign.sample(s, uv0 - r2a));\n"
"        px += 0.04f * (p_Sign.sample(s, uv0 + r3x) + p_Sign.sample(s, uv0 - r3x) + p_Sign.sample(s, uv0 + r3y) + p_Sign.sample(s, uv0 - r3y));\n"
"    }\n"
"    if (u.hasRepairContrib != 0) {\n"
"        float4 rpx;\n"
"        if (velPx > 0.75f) {\n"
"            int halfTaps = clamp(int(ceil(velPx * 1.25f)), 3, 24);\n"
"            float invHalf = 1.0f / float(halfTaps);\n"
"            rpx = float4(0.0f);\n"
"            for (int k = -halfTaps; k <= halfTaps; ++k) {\n"
"                float2 uvk = uv0 + duv * (float(k) * invHalf);\n"
"                if (uvk.x >= 0.0f && uvk.x <= 1.0f && uvk.y >= 0.0f && uvk.y <= 1.0f) rpx += p_RepC.sample(s, uvk);\n"
"            }\n"
"            rpx *= (1.0f / float(2 * halfTaps + 1));\n"
"        } else if (blurPx <= 0.18f) {\n"
"            rpx = (su >= 0.0f && su <= 1.0f && sv >= 0.0f && sv <= 1.0f) ? p_RepC.sample(s, uv0) : float4(0.0f);\n"
"        } else {\n"
"            float2 r1x = du_dx * (0.95f * blurPx), r1y = du_dy * (0.95f * blurPx);\n"
"            float2 r2d = (du_dx + du_dy) * (1.06f * blurPx), r2a = (du_dx - du_dy) * (1.06f * blurPx);\n"
"            float2 r3x = du_dx * (2.10f * blurPx), r3y = du_dy * (2.10f * blurPx);\n"
"            rpx  = 0.20f * p_RepC.sample(s, uv0);\n"
"            rpx += 0.10f * (p_RepC.sample(s, uv0 + r1x) + p_RepC.sample(s, uv0 - r1x) + p_RepC.sample(s, uv0 + r1y) + p_RepC.sample(s, uv0 - r1y));\n"
"            rpx += 0.06f * (p_RepC.sample(s, uv0 + r2d) + p_RepC.sample(s, uv0 - r2d) + p_RepC.sample(s, uv0 + r2a) + p_RepC.sample(s, uv0 - r2a));\n"
"            rpx += 0.04f * (p_RepC.sample(s, uv0 + r3x) + p_RepC.sample(s, uv0 - r3x) + p_RepC.sample(s, uv0 + r3y) + p_RepC.sample(s, uv0 - r3y));\n"
"        }\n"
"        px.rgb = max(float3(0.0f), px.rgb + (float3(u.gainR, u.gainG, u.gainB) - 1.0f) * rpx.rgb);\n"
"    }\n"
"    const float a = clamp(px.a, 0.0f, 1.0f);\n"
"    if (a <= 1e-5f) {\n"
"        p_Output[outIdx] = bg.x; p_Output[outIdx+1] = bg.y; p_Output[outIdx+2] = bg.z; p_Output[outIdx+3] = bg.w;\n"
"        return;\n"
"    }\n"
"    float vis = 1.0f;\n"
"    float3 fClean = bg.xyz;\n"
"    bool hasF = false;\n"
"    if (u.hasMatte != 0 && u.rw > 0 && u.rh > 0) {\n"
"        const float mx = fx - float(u.rx);\n"
"        const float my = fy - float(u.ry);\n"
"        if (mx >= 0.0f && mx < float(u.rw) && my >= 0.0f && my < float(u.rh)) {\n"
"            constexpr sampler sw(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"            const float2 muv = float2((mx + 0.5f) / float(u.rw), (my + 0.5f) / float(u.rh));\n"
"            vis = mix(1.0f, clamp(p_W.sample(sw, muv).r, 0.0f, 1.0f), u.occlStrength);\n"
"            if (vis > 0.01f && vis < 0.99f) {\n"
"                const float4 fs = p_F.sample(sw, muv);\n"
"                if (fs.a > 0.5f) {\n"
"                    float3 fl = float3(bt709ToLin(fs.r), bt709ToLin(fs.g), bt709ToLin(fs.b));\n"
"                    fClean = (u.colorSpace == 0) ? bfRec709ToDwg(fl) : fl;\n"
"                    hasF = true;\n"
"                }\n"
"            }\n"
"        }\n"
"    }\n"
"    const float3 signPremul = (u.colorSpace == 0) ? bfRec709ToDwg(px.rgb) : px.rgb;\n"
"    const float effA = a * vis;\n"
"    float3 outRgb = hasF\n"
"        ? (bg.xyz * (1.0f - a) + fClean * (a * (1.0f - vis)) + signPremul * vis)\n"
"        : (signPremul * vis + bg.xyz * (1.0f - effA));\n"
"    // Subtle camera-matched linear micro-grain on rendered sign pixels (avoids sterile CG smoothness)\n"
"    if (effA > 0.02f) {\n"
"        uint gx = uint(max(0, int(fx))) * 374761393u + uint(max(0, int(fy))) * 668265263u + uint(int(u.h02 * 1024.0f)) * 2147483647u;\n"
"        gx = (gx ^ (gx >> 13u)) * 1274126177u;\n"
"        float u1 = float((gx ^ (gx >> 16u)) & 0xFFFFu) / 65535.0f;\n"
"        float u2 = float(((gx * 1664525u + 1013904223u) >> 16u) & 0xFFFFu) / 65535.0f;\n"
"        float tri = u1 - u2;\n"
"        float lum = max(0.0f, 0.2126f * outRgb.x + 0.7152f * outRgb.y + 0.0722f * outRgb.z);\n"
"        float amp = 0.0085f * (0.04f + 0.14f * sqrt(min(lum, 1.0f))) * effA;\n"
"        outRgb = max(float3(0.0f), outRgb + float3(tri * amp));\n"
"    }\n"
"    p_Output[outIdx + 0] = outRgb.x;\n"
"    p_Output[outIdx + 1] = outRgb.y;\n"
"    p_Output[outIdx + 2] = outRgb.z;\n"
"    p_Output[outIdx + 3] = effA + bg.w * (1.0f - effA);\n"
"}\n";

typedef struct {
    int rwWidth, rwHeight;
    int dstOffX, dstOffY;
    int srcOffX, srcOffY;
    int texOffX, texOffY;
    int texHeight;
    int dstRowFloats, srcRowFloats, colorSpace;
    float h00, h01, h02;
    float h10, h11, h12;
    float h20, h21, h22;
    int rx, ry, rw, rh;
    int hasMatte;
    float occlStrength, parallaxSplitV, subShiftU, focusMatch;
    float scaleX, scaleY;
    float gainR, gainG, gainB;
    int hasRepairContrib;
    float hp00, hp01, hp02, hp10, hp11, hp12, hp20, hp21, hp22;
    float hn00, hn01, hn02, hn10, hn11, hn12, hn20, hn21, hn22;
    int hasPrev, hasNext;
    float shutterFrac;
} BFArUniforms;

typedef struct {
    int rwWidth;
    int rwHeight;
    int dstOffX;
    int dstOffY;
    int srcOffX;
    int srcOffY;
    int texOffX;
    int texOffY;
    int texWidth;
    int texHeight;
    int dstRowFloats;
    int srcRowFloats;
    int colorSpace;
    int compositeOver;
} BFCompUniforms;

// -----------------------------------------------------------------------------
// 2. Dynamic Blood library bindings (`libbf_host.dylib`)
// -----------------------------------------------------------------------------
typedef uint64_t (*FnSchemaJson)(uint8_t *, size_t);
typedef uint64_t (*FnTweetOpen)(const uint8_t *, size_t, const uint8_t *, size_t, const uint8_t *, size_t, const uint8_t *, size_t, uint32_t, uint32_t);
typedef int32_t  (*FnTweetRenderGpu)(uint64_t, const uint8_t *, size_t, uint64_t);
typedef int32_t  (*FnClose)(uint64_t);
typedef uint64_t (*FnGraphicOpen)(const uint8_t *, size_t, const uint8_t *, size_t, const uint8_t *, size_t, const uint8_t *, size_t, uint32_t, uint32_t);
typedef int32_t  (*FnGraphicRenderGpu)(uint64_t, const uint8_t *, size_t, uint64_t);
typedef uint64_t (*FnArSignOpen)(const uint8_t *, size_t, uint32_t, uint32_t);
typedef uint64_t (*FnBsocDecode)(const uint8_t *, size_t, uint8_t *, size_t);
typedef int32_t  (*FnThreadEnter)(void);

static void *gLib = NULL;
static FnSchemaJson       gFnSchema = NULL;
static FnTweetOpen        gFnTweetOpen = NULL;
static FnTweetRenderGpu   gFnTweetRenderGpu = NULL;
static FnClose            gFnTweetClose = NULL;
static FnGraphicOpen      gFnGraphicOpen = NULL;
static FnGraphicRenderGpu gFnGraphicRenderGpu = NULL;
static FnClose            gFnGraphicClose = NULL;
static FnArSignOpen       gFnArSignOpen = NULL;
static FnGraphicRenderGpu gFnArSignRenderGpu = NULL;
static FnClose            gFnArSignClose = NULL;
static FnBsocDecode       gFnBsocDecode = NULL;
static FnThreadEnter      gFnThreadEnter = NULL;

static NSArray<NSDictionary *> *gSchema = nil;
static OfxPlugin gOfxPlugins[BF_MAX_PLUGINS];
static char gPluginIds[BF_MAX_PLUGINS][128];
static int gPluginCount = 0;

static OfxHost *gHost = NULL;
static const OfxPropertySuiteV1 *gPropSuite = NULL;
static const OfxParameterSuiteV1 *gParamSuite = NULL;
static const OfxImageEffectSuiteV1 *gEffectSuite = NULL;

// -----------------------------------------------------------------------------
// 3. Byte-budgeted VRAM texture cache with per-slot dispatch_group completion fencing
// -----------------------------------------------------------------------------
@interface BFSession : NSObject
@property (nonatomic, assign) uint64_t handle;
@property (nonatomic, assign) int sessionKind; // 0 = graphic, 1 = tweet, 2 = ar_sign
@property (nonatomic, assign) int w;
@property (nonatomic, assign) int h;
@property (nonatomic, assign) uint64_t vramBytes;
@property (nonatomic, copy) NSString *frameKey;
@property (nonatomic, strong) NSLock *slotLock;
@property (nonatomic, strong) NSMutableArray<id<MTLTexture>> *ring;
@property (nonatomic, strong) NSMutableArray<dispatch_group_t> *ringGroups;
@property (nonatomic, assign) NSUInteger ringIdx;
@property (nonatomic, assign) uint64_t lastUsed;
@property (nonatomic, assign) NSInteger activeRenders;
@end
@implementation BFSession
@end

// Lock hierarchy (strictly ordered to prevent deadlocks):
//   1. `sess.slotLock` (per-session ring slot wait & update — NEVER held while waiting inside `gCacheMu`)
//   2. `gCacheMu` (session table + LRU bookkeeping — never held across dispatch_group_wait)
//   3. `gBloodshotMu` (preserves Bloodshot's single-owner GPU canvas constraint across open/render/close)
static pthread_mutex_t gCacheMu = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t gBloodshotMu = PTHREAD_MUTEX_INITIALIZER;
static NSMutableDictionary<NSString *, BFSession *> *gSessions = nil;
static uint64_t gTotalVramBytes = 0;
static uint64_t gClock = 0;

static const char *bfPerfLogPath(void) {
    static const char *cached = NULL;
    static int inited = 0;
    if (!inited) {
        const char *e = getenv("BF_PERF_LOG");
        cached = (e && e[0]) ? e : NULL;
        inited = 1;
    }
    return cached;
}

static void bfLogPerf(const char *kind, double time, int w, int h, BOOL hit, double ms) {
    const char *p = bfPerfLogPath();
    if (!p) return;
    if (p[0] == '/') {
        FILE *fp = fopen(p, "a");
        if (fp) {
            fprintf(fp, "bf_perf kind=%s time=%.2f size=%dx%d hit=%d ms=%.2f\n", kind, time, w, h, hit ? 1 : 0, ms);
            fclose(fp);
        }
    } else if (p[0] == '1') {
        fprintf(stderr, "bf_perf kind=%s time=%.2f size=%dx%d hit=%d ms=%.2f\n", kind, time, w, h, hit ? 1 : 0, ms);
    }
}

@interface BFPipePair : NSObject
@property (nonatomic, strong) id<MTLComputePipelineState> compPipe;
@property (nonatomic, strong) id<MTLComputePipelineState> arPipe;
@property (nonatomic, strong) id<MTLComputePipelineState> focusPipe;
@property (nonatomic, strong) id<MTLTexture> dummyW;
@property (nonatomic, strong) id<MTLTexture> dummyF;
@end
@implementation BFPipePair
@end

@interface BFBsocFile : NSObject
@property (nonatomic, assign) uint8_t *mapped;
@property (nonatomic, assign) size_t size;
@property (nonatomic, assign) uint64_t mtime;
@property (nonatomic, assign) int32_t frameStart;
@property (nonatomic, assign) uint32_t videoW;
@property (nonatomic, assign) uint32_t videoH;
@property (nonatomic, assign) uint32_t numFrames;
@property (nonatomic, assign) uint64_t tableOffset;
@end
@implementation BFBsocFile
- (void)dealloc { if (_mapped && _mapped != MAP_FAILED) munmap(_mapped, _size); }
@end

@interface BFArSpecMeta : NSObject
@property (nonatomic, assign) uint64_t mtime;
@property (nonatomic, assign) int renderW;
@property (nonatomic, assign) int renderH;
@property (nonatomic, assign) float refW;
@property (nonatomic, assign) BOOL hasLegacyTiming;
@property (nonatomic, assign) double clipStart;
@property (nonatomic, assign) double cueFrame;
@property (nonatomic, assign) double cueDuration;
@property (nonatomic, assign) float parallaxSplitV;
@property (nonatomic, strong) NSArray<NSArray<NSNumber *> *> *legacyShiftKeys;
@property (nonatomic, strong) NSArray<NSArray<NSNumber *> *> *legacyGainKeys;
@end
@implementation BFArSpecMeta
@end

@interface BFArPrepMeta : NSObject
@property (nonatomic, assign) uint64_t mtime;
@property (nonatomic, assign) float shutterAngleDeg;
@property (nonatomic, assign) float parallaxSplitV;
@property (nonatomic, strong) NSArray<NSArray<NSNumber *> *> *shiftKeys;
@property (nonatomic, strong) NSArray<NSArray<NSNumber *> *> *gainKeys;
@end
@implementation BFArPrepMeta
@end

static pthread_mutex_t gAuxMu = PTHREAD_MUTEX_INITIALIZER;
static NSMutableDictionary<NSString *, BFBsocFile *> *gBsocCache = nil;
static NSMutableDictionary<NSString *, BFArSpecMeta *> *gSpecMetaCache = nil;
static NSMutableDictionary<NSString *, BFArPrepMeta *> *gPrepMetaCache = nil;

static uint64_t bfFileMtimeKey(NSString *path) {
    if (!path.length) return 0;
    struct stat st;
    if (stat(path.UTF8String, &st) != 0) return 0;
    return ((uint64_t)st.st_mtimespec.tv_sec << 20) ^ (uint64_t)st.st_mtimespec.tv_nsec ^ ((uint64_t)st.st_size << 3);
}
static uint32_t bfReadU32LE(const uint8_t *p) { return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24); }
static uint16_t bfReadU16LE(const uint8_t *p) { return (uint16_t)p[0] | ((uint16_t)p[1] << 8); }
static uint64_t bfReadU64LE(const uint8_t *p) { return (uint64_t)bfReadU32LE(p) | ((uint64_t)bfReadU32LE(p + 4) << 32); }
static float bfReadF32LE(const uint8_t *p) { uint32_t u = bfReadU32LE(p); float f = 0.0f; memcpy(&f, &u, sizeof(f)); return f; }

static BFArSpecMeta *bfLoadSpecMeta(NSString *specPath) {
    uint64_t mtime = bfFileMtimeKey(specPath);
    if (mtime == 0) return nil;
    pthread_mutex_lock(&gAuxMu);
    if (!gSpecMetaCache) gSpecMetaCache = [NSMutableDictionary new];
    BFArSpecMeta *cached = gSpecMetaCache[specPath];
    if (cached && cached.mtime == mtime) { pthread_mutex_unlock(&gAuxMu); return cached; }
    pthread_mutex_unlock(&gAuxMu);
    NSData *data = [NSData dataWithContentsOfFile:specPath];
    id obj = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (![obj isKindOfClass:[NSDictionary class]]) return nil;
    NSDictionary *d = (NSDictionary *)obj;
    BFArSpecMeta *m = [BFArSpecMeta new];
    m.mtime = mtime;
    m.renderW = [d[@"render_w"] intValue] ?: 1536;
    m.renderH = [d[@"render_h"] intValue] ?: 638;
    m.refW = [d[@"ref_w"] floatValue] ?: 1024.0f;
    int ver = (d[@"version"] != nil) ? [d[@"version"] intValue] : 1;
    m.hasLegacyTiming = (ver <= 1 || d[@"clip_start"] != nil || d[@"cue_frame"] != nil || d[@"cue_duration"] != nil);
    m.clipStart = [d[@"clip_start"] doubleValue];
    m.cueFrame = (d[@"cue_frame"] != nil) ? [d[@"cue_frame"] doubleValue] : 0.0;
    m.cueDuration = (d[@"cue_duration"] != nil) ? [d[@"cue_duration"] doubleValue] : 24.0;
    NSDictionary *par = [d[@"parallax"] isKindOfClass:[NSDictionary class]] ? d[@"parallax"] : nil;
    float splitV = (d[@"parallax_split_v"] != nil) ? [d[@"parallax_split_v"] floatValue] : 0.0f;
    if (splitV <= 0.0f && par) splitV = [par[@"split_v"] floatValue];
    m.parallaxSplitV = splitV;
    m.legacyShiftKeys = (par && [par[@"shift_x_keys"] isKindOfClass:[NSArray class]]) ? par[@"shift_x_keys"] : nil;
    m.legacyGainKeys = [d[@"repair_gain_keys"] isKindOfClass:[NSArray class]] ? d[@"repair_gain_keys"] : nil;
    pthread_mutex_lock(&gAuxMu);
    if (gSpecMetaCache.count >= 32) [gSpecMetaCache removeAllObjects];
    gSpecMetaCache[specPath] = m;
    pthread_mutex_unlock(&gAuxMu);
    return m;
}

static NSString *bfDefaultPrepPathForBsoc(NSString *bsocPath) {
    if (!bsocPath.length) return @"";
    if ([bsocPath hasSuffix:@".bsoc"]) {
        return [[bsocPath substringToIndex:bsocPath.length - 5] stringByAppendingString:@".prep.json"];
    }
    return [bsocPath stringByAppendingString:@".prep.json"];
}

static BFArPrepMeta *bfLoadPrepMeta(NSString *prepPath) {
    if (!prepPath.length) return nil;
    uint64_t mtime = bfFileMtimeKey(prepPath);
    if (mtime == 0) return nil;
    pthread_mutex_lock(&gAuxMu);
    if (!gPrepMetaCache) gPrepMetaCache = [NSMutableDictionary new];
    BFArPrepMeta *cached = gPrepMetaCache[prepPath];
    if (cached && cached.mtime == mtime) { pthread_mutex_unlock(&gAuxMu); return cached; }
    pthread_mutex_unlock(&gAuxMu);
    NSData *data = [NSData dataWithContentsOfFile:prepPath];
    id obj = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (![obj isKindOfClass:[NSDictionary class]]) return nil;
    NSDictionary *d = (NSDictionary *)obj;
    BFArPrepMeta *p = [BFArPrepMeta new];
    p.mtime = mtime;
    p.shutterAngleDeg = (d[@"shutter_angle_deg"] != nil) ? [d[@"shutter_angle_deg"] floatValue] : 180.0f;
    p.parallaxSplitV = [d[@"parallax_split_v"] floatValue];
    p.shiftKeys = [d[@"parallax_shift_x_keys"] isKindOfClass:[NSArray class]] ? d[@"parallax_shift_x_keys"] : nil;
    p.gainKeys = [d[@"repair_gain_keys"] isKindOfClass:[NSArray class]] ? d[@"repair_gain_keys"] : nil;
    pthread_mutex_lock(&gAuxMu);
    if (gPrepMetaCache.count >= 32) [gPrepMetaCache removeAllObjects];
    gPrepMetaCache[prepPath] = p;
    pthread_mutex_unlock(&gAuxMu);
    return p;
}

static float bfEvalShiftX(NSArray<NSArray<NSNumber *> *> *keys, double clipOffset) {
    NSUInteger n = keys.count;
    if (n == 0 || keys[0].count < 2) return 0.0f;
    if (clipOffset <= [keys[0][0] doubleValue]) return [keys[0][1] floatValue];
    NSArray<NSNumber *> *last = keys[n - 1];
    if (last.count >= 2 && clipOffset >= [last[0] doubleValue]) return [last[1] floatValue];
    for (NSUInteger i = 0; i + 1 < n; ++i) {
        NSArray<NSNumber *> *a = keys[i], *b = keys[i + 1];
        if (a.count >= 2 && b.count >= 2) {
            double x0 = [a[0] doubleValue], x1 = [b[0] doubleValue];
            if (clipOffset >= x0 && clipOffset <= x1) {
                double t = (x1 - x0 > 1e-5) ? ((clipOffset - x0) / (x1 - x0)) : 0.0;
                return (float)([a[1] doubleValue] + ([b[1] doubleValue] - [a[1] doubleValue]) * t);
            }
        }
    }
    return 0.0f;
}

static void bfEvalRepairGain(NSArray<NSArray<NSNumber *> *> *keys, double srcFrame, float outGain[3]) {
    outGain[0] = 1.0f; outGain[1] = 1.0f; outGain[2] = 1.0f;
    NSUInteger n = keys.count;
    if (n == 0 || keys[0].count < 4) return;
    if (srcFrame <= [keys[0][0] doubleValue]) {
        outGain[0] = [keys[0][1] floatValue]; outGain[1] = [keys[0][2] floatValue]; outGain[2] = [keys[0][3] floatValue];
        return;
    }
    NSArray<NSNumber *> *last = keys[n - 1];
    if (last.count >= 4 && srcFrame >= [last[0] doubleValue]) {
        outGain[0] = [last[1] floatValue]; outGain[1] = [last[2] floatValue]; outGain[2] = [last[3] floatValue];
        return;
    }
    for (NSUInteger i = 0; i + 1 < n; ++i) {
        NSArray<NSNumber *> *a = keys[i], *b = keys[i + 1];
        if (a.count >= 4 && b.count >= 4) {
            double x0 = [a[0] doubleValue], x1 = [b[0] doubleValue];
            if (srcFrame >= x0 && srcFrame <= x1) {
                double t = (x1 - x0 > 1e-5) ? ((srcFrame - x0) / (x1 - x0)) : 0.0;
                outGain[0] = (float)([a[1] doubleValue] + ([b[1] doubleValue] - [a[1] doubleValue]) * t);
                outGain[1] = (float)([a[2] doubleValue] + ([b[2] doubleValue] - [a[2] doubleValue]) * t);
                outGain[2] = (float)([a[3] doubleValue] + ([b[3] doubleValue] - [a[3] doubleValue]) * t);
                return;
            }
        }
    }
}

static BFBsocFile *bfLoadBsocFile(NSString *bsocPath) {
    uint64_t mtime = bfFileMtimeKey(bsocPath);
    if (mtime == 0) return nil;
    pthread_mutex_lock(&gAuxMu);
    if (!gBsocCache) gBsocCache = [NSMutableDictionary new];
    BFBsocFile *cached = gBsocCache[bsocPath];
    if (cached && cached.mtime == mtime) { pthread_mutex_unlock(&gAuxMu); return cached; }
    pthread_mutex_unlock(&gAuxMu);
    int fd = open(bsocPath.UTF8String, O_RDONLY);
    if (fd < 0) return nil;
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size < 64) { close(fd); return nil; }
    uint8_t *map = (uint8_t *)mmap(NULL, (size_t)st.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
    close(fd);
    if (!map || map == MAP_FAILED) return nil;
    if (memcmp(map, "BSOC", 4) != 0 || bfReadU32LE(map + 4) != 2u) { munmap(map, (size_t)st.st_size); return nil; }
    BFBsocFile *bf = [BFBsocFile new];
    bf.mapped = map; bf.size = (size_t)st.st_size; bf.mtime = mtime;
    bf.videoW = bfReadU32LE(map + 8);
    bf.videoH = bfReadU32LE(map + 12);
    bf.frameStart = (int32_t)bfReadU32LE(map + 16);
    bf.numFrames = bfReadU32LE(map + 20);
    bf.tableOffset = bfReadU64LE(map + 40);
    pthread_mutex_lock(&gAuxMu);
    if (gBsocCache.count >= 32) [gBsocCache removeAllObjects];
    gBsocCache[bsocPath] = bf;
    pthread_mutex_unlock(&gAuxMu);
    return bf;
}

static pthread_mutex_t gPipeMu = PTHREAD_MUTEX_INITIALIZER;
static NSMapTable<id<MTLCommandQueue>, BFPipePair *> *gPipelines = nil;

static uint64_t bfVramBudgetBytes(void) {
    const char *env = getenv("BF_VRAM_BUDGET_MB");
    long mb = (env && env[0]) ? strtol(env, NULL, 10) : BF_DEFAULT_VRAM_BUDGET_MB;
    if (mb < 128) mb = 128;
    if (mb > 4096) mb = 4096;
    return (uint64_t)mb * 1024uLL * 1024uLL;
}

static BFPipePair *bfPipelinesForQueue(id<MTLCommandQueue> queue) {
    pthread_mutex_lock(&gPipeMu);
    if (!gPipelines) gPipelines = [NSMapTable strongToStrongObjectsMapTable];
    BFPipePair *pair = [gPipelines objectForKey:queue];
    if (!pair) {
        NSError *err = nil;
        MTLCompileOptions *opts = [MTLCompileOptions new];
        if (@available(macOS 15.0, *)) { opts.mathMode = MTLMathModeFast; }
        id<MTLLibrary> lib = [queue.device newLibraryWithSource:@(kBFLinearKernelSrc) options:opts error:&err];
        if (lib) {
            id<MTLFunction> f0 = [lib newFunctionWithName:@"BFLinearCompositeKernel"];
            id<MTLFunction> f1 = [lib newFunctionWithName:@"BFArWarpOccludeKernel"];
            id<MTLFunction> f2 = [lib newFunctionWithName:@"BFArFocusKernel"];
            id<MTLComputePipelineState> p0 = f0 ? [queue.device newComputePipelineStateWithFunction:f0 error:&err] : nil;
            id<MTLComputePipelineState> p1 = f1 ? [queue.device newComputePipelineStateWithFunction:f1 error:&err] : nil;
            id<MTLComputePipelineState> p2 = f2 ? [queue.device newComputePipelineStateWithFunction:f2 error:&err] : nil;
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:1 height:1 mipmapped:NO];
            td.usage = MTLTextureUsageShaderRead;
            id<MTLTexture> dw = [queue.device newTextureWithDescriptor:td];
            uint8_t ff = 255; [dw replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&ff bytesPerRow:1];
            MTLTextureDescriptor *fd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:1 height:1 mipmapped:NO];
            fd.usage = MTLTextureUsageShaderRead;
            id<MTLTexture> df = [queue.device newTextureWithDescriptor:fd];
            uint8_t z4[4] = {0, 0, 0, 0}; [df replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:z4 bytesPerRow:4];
            if (p0 && p1 && p2 && dw && df) {
                pair = [BFPipePair new];
                pair.compPipe = p0; pair.arPipe = p1; pair.focusPipe = p2; pair.dummyW = dw; pair.dummyF = df;
                [gPipelines setObject:pair forKey:queue];
            }
        }
        if (!pair) fprintf(stderr, "bf_ofx_metal: Metal pipeline error: %s\n", err ? err.localizedDescription.UTF8String : "unknown");
    }
    pthread_mutex_unlock(&gPipeMu);
    return pair;
}

static id<MTLTexture> bfAllocPrivateTex(id<MTLDevice> dev, int w, int h) {
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                                    width:(NSUInteger)w
                                                                                   height:(NSUInteger)h
                                                                                mipmapped:NO];
    desc.storageMode = MTLStorageModePrivate;
    desc.usage = MTLTextureUsageShaderRead;
    return [dev newTextureWithDescriptor:desc];
}

static void bfDestroySessionUnlocked(BFSession *v) {
    if (!v) return;
    [v.slotLock lock];
    dispatch_time_t waitLim = dispatch_time(DISPATCH_TIME_NOW, 10LL * NSEC_PER_SEC);
    for (dispatch_group_t grp in v.ringGroups) {
        dispatch_group_wait(grp, waitLim);
    }
    if (v.handle != 0) {
        pthread_mutex_lock(&gBloodshotMu);
        if (gFnThreadEnter) gFnThreadEnter();
        if (v.sessionKind == 1) gFnTweetClose(v.handle);
        else if (v.sessionKind == 2 && gFnArSignClose) gFnArSignClose(v.handle);
        else gFnGraphicClose(v.handle);
        pthread_mutex_unlock(&gBloodshotMu);
        v.handle = 0;
    }
    [v.slotLock unlock];
}

// Soft byte-budgeted LRU eviction: evicts oldest idle sessions until total VRAM fits within
// budget; active in-flight sessions (`activeRenders > 0`) are pinned so renders never race close.
static NSMutableArray<BFSession *> *bfCollectEvictionsLocked(uint64_t incomingBytes) {
    NSMutableArray<BFSession *> *evicted = [NSMutableArray new];
    uint64_t budget = bfVramBudgetBytes();
    while (gSessions.count > 0 && (gTotalVramBytes + incomingBytes) > budget) {
        NSString *victimKey = nil;
        uint64_t oldest = UINT64_MAX;
        for (NSString *k in gSessions) {
            BFSession *s = gSessions[k];
            if (s.activeRenders > 0) continue;
            if (s.lastUsed < oldest) { oldest = s.lastUsed; victimKey = k; }
        }
        if (!victimKey) break;
        BFSession *v = gSessions[victimKey];
        [gSessions removeObjectForKey:victimKey];
        if (gTotalVramBytes >= v.vramBytes) gTotalVramBytes -= v.vramBytes;
        else gTotalVramBytes = 0;
        [evicted addObject:v];
    }
    return evicted;
}

// Acquires a ready-to-read texture and enters its `dispatch_group_t`.
// Releases `gCacheMu` before any `dispatch_group_wait` or Bloodshot GPU work; preserves Bloodshot's
// single-owner GPU canvas constraint via `gBloodshotMu`.
// Caller MUST call `dispatch_group_leave(outGroup)` once the Metal compute buffer completes (or on error).
static BOOL bfRenderOrFetchTexture(
    NSDictionary *pdef,
    NSString *sessionSalt,
    NSString *postsDir,
    NSString *fontsDir,
    NSString *displayFont,
    NSString *assetOrUrl,
    NSString *backdropImg,
    NSString *controls,
    int w, int h,
    id<MTLDevice> dev,
    id<MTLTexture> __strong *outTex,
    dispatch_group_t __strong *outGroup,
    BOOL *outCacheHit)
{
    NSString *kind = pdef[@"kind"];
    int sessionKind = [kind isEqualToString:@"tweet"] ? 1 : ([kind isEqualToString:@"ar_sign"] ? 2 : 0);
    NSString *sKey = [NSString stringWithFormat:@"%@|%@|%@|%@|%@|%@|%@|%dx%d",
        kind, sessionSalt ?: @"", postsDir ?: @"", fontsDir ?: @"", displayFont ?: @"", assetOrUrl ?: @"", backdropImg ?: @"", w, h];

    pthread_mutex_lock(&gCacheMu);
    if (!gSessions) gSessions = [NSMutableDictionary new];
    BFSession *sess = gSessions[sKey];
    if (sess) {
        sess.lastUsed = ++gClock;
        sess.activeRenders += 1;
    }
    pthread_mutex_unlock(&gCacheMu);

    if (!sess) {
        uint64_t ringBytes = (uint64_t)w * (uint64_t)h * 8uLL * (uint64_t)BF_RING_SIZE;

        // Open Bloodshot session under single-owner GPU canvas lock (never holding `gCacheMu`).
        uint64_t hnd = 0;
        pthread_mutex_lock(&gBloodshotMu);
        if (gFnThreadEnter) gFnThreadEnter();
        if (sessionKind == 1) {
            const char *p = postsDir.UTF8String ?: "", *f = fontsDir.UTF8String ?: "";
            const char *u = assetOrUrl.UTF8String ?: "", *b = backdropImg.UTF8String ?: "";
            hnd = gFnTweetOpen((const uint8_t *)p, strlen(p), (const uint8_t *)f, strlen(f),
                               (const uint8_t *)u, strlen(u), (const uint8_t *)b, strlen(b),
                               (uint32_t)w, (uint32_t)h);
        } else if (sessionKind == 2 && gFnArSignOpen) {
            const char *a = assetOrUrl.UTF8String ?: "";
            hnd = gFnArSignOpen((const uint8_t *)a, strlen(a), (uint32_t)w, (uint32_t)h);
        } else {
            const char *k = kind.UTF8String ?: "", *a = assetOrUrl.UTF8String ?: "";
            const char *f = fontsDir.UTF8String ?: "", *df = displayFont.UTF8String ?: "";
            hnd = gFnGraphicOpen((const uint8_t *)k, strlen(k), (const uint8_t *)a, strlen(a),
                                 (const uint8_t *)f, strlen(f), (const uint8_t *)df, strlen(df),
                                 (uint32_t)w, (uint32_t)h);
        }
        pthread_mutex_unlock(&gBloodshotMu);
        if (hnd == 0) return NO;

        BFSession *fresh = [BFSession new];
        fresh.handle = hnd;
        fresh.sessionKind = sessionKind;
        fresh.w = w;
        fresh.h = h;
        fresh.vramBytes = ringBytes;
        fresh.slotLock = [NSLock new];
        fresh.ring = [NSMutableArray arrayWithCapacity:BF_RING_SIZE];
        fresh.ringGroups = [NSMutableArray arrayWithCapacity:BF_RING_SIZE];
        for (int i = 0; i < BF_RING_SIZE; ++i) {
            id<MTLTexture> t = bfAllocPrivateTex(dev, w, h);
            if (!t) {
                pthread_mutex_lock(&gBloodshotMu);
                if (gFnThreadEnter) gFnThreadEnter();
                if (sessionKind == 1) gFnTweetClose(hnd);
                else if (sessionKind == 2 && gFnArSignClose) gFnArSignClose(hnd);
                else gFnGraphicClose(hnd);
                pthread_mutex_unlock(&gBloodshotMu);
                return NO;
            }
            [fresh.ring addObject:t];
            [fresh.ringGroups addObject:dispatch_group_create()];
        }
        fresh.ringIdx = 0;

        NSMutableArray<BFSession *> *toDestroy = nil;
        BFSession *discarded = nil;
        pthread_mutex_lock(&gCacheMu);
        BFSession *race = gSessions[sKey];
        if (race) {
            sess = race;
            sess.lastUsed = ++gClock;
            sess.activeRenders += 1;
            discarded = fresh;
        } else {
            toDestroy = bfCollectEvictionsLocked(ringBytes);
            fresh.lastUsed = ++gClock;
            fresh.activeRenders = 1;
            gSessions[sKey] = fresh;
            gTotalVramBytes += ringBytes;
            sess = fresh;
        }
        pthread_mutex_unlock(&gCacheMu);

        if (discarded) bfDestroySessionUnlocked(discarded);
        for (BFSession *ev in toDestroy) bfDestroySessionUnlocked(ev);
    }

    BOOL ok = NO;
    id<MTLTexture> resultTex = nil;
    dispatch_group_t resultGrp = nil;
    BOOL cacheHit = NO;

    NSString *fKey = [NSString stringWithFormat:@"%@||%@", sKey, controls];
    [sess.slotLock lock];
    if (sess.handle != 0) {
        cacheHit = [sess.frameKey isEqualToString:fKey];
        BOOL rendered = YES;
        if (!cacheHit) {
            NSUInteger nextIdx = (sess.ringIdx + 1) % BF_RING_SIZE;
            dispatch_group_t nextGrp = sess.ringGroups[nextIdx];
            // Wait ONLY on this session's ring slot (never holding `gCacheMu` or `gBloodshotMu`).
            if (dispatch_group_wait(nextGrp, dispatch_time(DISPATCH_TIME_NOW, 10LL * NSEC_PER_SEC)) != 0) {
                rendered = NO;
            } else {
                id<MTLTexture> dstTex = sess.ring[nextIdx];
                const char *cstr = controls.UTF8String ?: "";
                pthread_mutex_lock(&gBloodshotMu);
                if (gFnThreadEnter) gFnThreadEnter();
                int32_t rc = (sessionKind == 1)
                    ? gFnTweetRenderGpu(sess.handle, (const uint8_t *)cstr, strlen(cstr), (uint64_t)(uintptr_t)(__bridge void *)dstTex)
                    : ((sessionKind == 2 && gFnArSignRenderGpu)
                        ? gFnArSignRenderGpu(sess.handle, (const uint8_t *)cstr, strlen(cstr), (uint64_t)(uintptr_t)(__bridge void *)dstTex)
                        : gFnGraphicRenderGpu(sess.handle, (const uint8_t *)cstr, strlen(cstr), (uint64_t)(uintptr_t)(__bridge void *)dstTex));
                pthread_mutex_unlock(&gBloodshotMu);
                if (rc != 0) {
                    rendered = NO;
                } else {
                    sess.ringIdx = nextIdx;
                    sess.frameKey = fKey;
                }
            }
        }
        if (rendered) {
            resultTex = sess.ring[sess.ringIdx];
            resultGrp = sess.ringGroups[sess.ringIdx];
            dispatch_group_enter(resultGrp);
            ok = YES;
        }
    }
    [sess.slotLock unlock];

    pthread_mutex_lock(&gCacheMu);
    if (sess.activeRenders > 0) sess.activeRenders -= 1;
    pthread_mutex_unlock(&gCacheMu);

    if (!ok) return NO;
    *outTex = resultTex;
    *outGroup = resultGrp;
    if (outCacheHit) *outCacheHit = cacheHit;
    return YES;
}

// -----------------------------------------------------------------------------
// 4. Generic OpenFX 1.4 C ABI Plugin Engine (driven 100% by Blood's schema)
// -----------------------------------------------------------------------------
typedef struct {
    int pluginIdx;
    OfxImageClipHandle srcClip;
    OfxImageClipHandle dstClip;
    OfxParamSetHandle paramSet;
} BFInstance;

static NSString *bfSanitize(const char *raw) {
    if (!raw) return @"";
    NSString *s = [NSString stringWithUTF8String:raw];
    if (!s) return @"";
    s = [s stringByReplacingOccurrencesOfString:@"\r" withString:@""];
    s = [s stringByReplacingOccurrencesOfString:@"\n" withString:@"\\n"];
    return s;
}

static OfxStatus bfDescribe(int idx, OfxImageEffectHandle effect) {
    NSDictionary *pdef = gSchema[(NSUInteger)idx];
    OfxPropertySetHandle props = NULL;
    gEffectSuite->getPropertySet(effect, &props);

    const char *name = [pdef[@"name"] UTF8String];
    const char *desc = [pdef[@"description"] UTF8String];
    gPropSuite->propSetString(props, kOfxPropLabel, 0, name);
    gPropSuite->propSetString(props, kOfxPropShortLabel, 0, name);
    gPropSuite->propSetString(props, kOfxPropLongLabel, 0, name);
    gPropSuite->propSetString(props, kOfxImageEffectPluginPropGrouping, 0, "Bloodshot Fusion");
    gPropSuite->propSetString(props, kOfxPropPluginDescription, 0, desc);

    gPropSuite->propSetString(props, kOfxImageEffectPropSupportedContexts, 0, kOfxImageEffectContextFilter);
    gPropSuite->propSetString(props, kOfxImageEffectPropSupportedContexts, 1, kOfxImageEffectContextGeneral);
    gPropSuite->propSetString(props, kOfxImageEffectPropSupportedPixelDepths, 0, kOfxBitDepthFloat);

    gPropSuite->propSetInt(props, kOfxImageEffectPluginPropSingleInstance, 0, 0);
    gPropSuite->propSetInt(props, kOfxImageEffectPluginPropHostFrameThreading, 0, 0);
    gPropSuite->propSetInt(props, kOfxImageEffectPropSupportsMultiResolution, 0, 0);
    gPropSuite->propSetInt(props, kOfxImageEffectPropSupportsTiles, 0, 0);
    gPropSuite->propSetInt(props, kOfxImageEffectPropTemporalClipAccess, 0, 0);
    gPropSuite->propSetInt(props, kOfxImageEffectPluginPropFieldRenderTwiceAlways, 0, 0);
    gPropSuite->propSetInt(props, kOfxImageEffectPropSupportsMultipleClipPARs, 0, 0);
    gPropSuite->propSetString(props, kOfxImageEffectPropMetalRenderSupported, 0, "true");
    return kOfxStatOK;
}

static OfxStatus bfDescribeInContext(int idx, OfxImageEffectHandle effect) {
    NSDictionary *pdef = gSchema[(NSUInteger)idx];
    OfxPropertySetHandle srcProps = NULL, dstProps = NULL;
    gEffectSuite->clipDefine(effect, kOfxImageEffectSimpleSourceClipName, &srcProps);
    gPropSuite->propSetString(srcProps, kOfxImageEffectPropSupportedComponents, 0, kOfxImageComponentRGBA);
    gPropSuite->propSetInt(srcProps, kOfxImageEffectPropTemporalClipAccess, 0, 0);
    gPropSuite->propSetInt(srcProps, kOfxImageEffectPropSupportsTiles, 0, 0);
    gPropSuite->propSetInt(srcProps, kOfxImageClipPropIsMask, 0, 0);
    gPropSuite->propSetInt(srcProps, kOfxImageClipPropOptional, 0, 1);

    gEffectSuite->clipDefine(effect, kOfxImageEffectOutputClipName, &dstProps);
    gPropSuite->propSetString(dstProps, kOfxImageEffectPropSupportedComponents, 0, kOfxImageComponentRGBA);
    gPropSuite->propSetInt(dstProps, kOfxImageEffectPropSupportsTiles, 0, 0);

    OfxParamSetHandle paramSet = NULL;
    gEffectSuite->getParamSet(effect, &paramSet);

    NSMutableDictionary<NSString *, NSValue *> *pages = [NSMutableDictionary new];
    NSMutableDictionary<NSString *, NSNumber *> *pageCounts = [NSMutableDictionary new];

    for (NSDictionary *pm in pdef[@"params"]) {
        const char *pname = [pm[@"name"] UTF8String];
        const char *label = [pm[@"label"] UTF8String];
        NSString *pkind = pm[@"kind"];
        NSString *pageName = pm[@"page"] ?: @"Controls";

        OfxPropertySetHandle pProps = NULL;
        if ([pkind isEqualToString:@"string"]) {
            gParamSuite->paramDefine(paramSet, kOfxParamTypeString, pname, &pProps);
            gPropSuite->propSetString(pProps, kOfxParamPropDefault, 0, [pm[@"str_default"] UTF8String] ?: "");
        } else if ([pkind isEqualToString:@"double"]) {
            gParamSuite->paramDefine(paramSet, kOfxParamTypeDouble, pname, &pProps);
            double defv = [pm[@"num_default"] doubleValue];
            double minv = [pm[@"min_val"] doubleValue];
            double maxv = [pm[@"max_val"] doubleValue];
            gPropSuite->propSetDouble(pProps, kOfxParamPropDefault, 0, defv);
            gPropSuite->propSetDouble(pProps, kOfxParamPropMin, 0, minv);
            gPropSuite->propSetDouble(pProps, kOfxParamPropMax, 0, maxv);
            gPropSuite->propSetDouble(pProps, kOfxParamPropDisplayMin, 0, minv);
            gPropSuite->propSetDouble(pProps, kOfxParamPropDisplayMax, 0, maxv);
        } else if ([pkind isEqualToString:@"bool"]) {
            gParamSuite->paramDefine(paramSet, kOfxParamTypeBoolean, pname, &pProps);
            gPropSuite->propSetInt(pProps, kOfxParamPropDefault, 0, [pm[@"num_default"] intValue] ? 1 : 0);
        } else if ([pkind isEqualToString:@"choice"]) {
            gParamSuite->paramDefine(paramSet, kOfxParamTypeChoice, pname, &pProps);
            NSArray<NSString *> *choices = pm[@"choices"];
            for (NSUInteger ci = 0; ci < choices.count; ++ci) {
                gPropSuite->propSetString(pProps, kOfxParamPropChoiceOption, (int)ci, choices[ci].UTF8String);
            }
            gPropSuite->propSetInt(pProps, kOfxParamPropDefault, 0, [pm[@"num_default"] intValue]);
        }
        if (pProps) {
            gPropSuite->propSetString(pProps, kOfxPropLabel, 0, label);
            gPropSuite->propSetString(pProps, kOfxPropShortLabel, 0, label);
            gPropSuite->propSetString(pProps, kOfxPropLongLabel, 0, label);
        }

        OfxPropertySetHandle pageProps = NULL;
        if (!pages[pageName]) {
            gParamSuite->paramDefine(paramSet, kOfxParamTypePage, pageName.UTF8String, &pageProps);
            gPropSuite->propSetString(pageProps, kOfxPropLabel, 0, pageName.UTF8String);
            pages[pageName] = [NSValue valueWithPointer:pageProps];
            pageCounts[pageName] = @0;
        } else {
            pageProps = (OfxPropertySetHandle)[pages[pageName] pointerValue];
        }
        int childIdx = [pageCounts[pageName] intValue];
        gPropSuite->propSetString(pageProps, kOfxParamPropPageChild, childIdx, pname);
        pageCounts[pageName] = @(childIdx + 1);
    }
    return kOfxStatOK;
}

static OfxStatus bfRender(int idx, OfxImageEffectHandle effect, OfxPropertySetHandle inArgs) {
    @autoreleasepool {
        OfxPropertySetHandle instProps = NULL;
        gEffectSuite->getPropertySet(effect, &instProps);
        void *ud = NULL;
        gPropSuite->propGetPointer(instProps, kOfxPropInstanceData, 0, &ud);
        BFInstance *inst = (BFInstance *)ud;
        if (!inst) return kOfxStatFailed;

        OfxTime time = 0.0;
        int metalEnabled = 0;
        void *cmdQPtr = NULL;
        gPropSuite->propGetDouble(inArgs, kOfxPropTime, 0, &time);
        gPropSuite->propGetInt(inArgs, kOfxImageEffectPropMetalEnabled, 0, &metalEnabled);
        gPropSuite->propGetPointer(inArgs, kOfxImageEffectPropMetalCommandQueue, 0, &cmdQPtr);
        if (!metalEnabled || !cmdQPtr) return kOfxStatErrUnsupported;

        OfxPropertySetHandle dstImg = NULL, srcImg = NULL;
        if (gEffectSuite->clipGetImage(inst->dstClip, time, NULL, &dstImg) != kOfxStatOK || !dstImg) return kOfxStatFailed;
        if (inst->srcClip) gEffectSuite->clipGetImage(inst->srcClip, time, NULL, &srcImg);

        int dstBounds[4] = {0, 0, 0, 0};
        int srcBounds[4] = {0, 0, 0, 0};
        int rw[4] = {0, 0, 0, 0};
        int dstRowBytes = 0, srcRowBytes = 0;
        void *dstData = NULL, *srcData = NULL;
        gPropSuite->propGetIntN(dstImg, kOfxImagePropBounds, 4, dstBounds);
        gPropSuite->propGetInt(dstImg, kOfxImagePropRowBytes, 0, &dstRowBytes);
        gPropSuite->propGetPointer(dstImg, kOfxImagePropData, 0, &dstData);
        if (gPropSuite->propGetIntN(inArgs, kOfxImageEffectPropRenderWindow, 4, rw) != kOfxStatOK || rw[2] <= rw[0] || rw[3] <= rw[1]) {
            memcpy(rw, dstBounds, sizeof(rw));
        }
        // Clamp renderWindow to dstBounds so out-of-bounds writes are impossible.
        if (rw[0] < dstBounds[0]) rw[0] = dstBounds[0];
        if (rw[1] < dstBounds[1]) rw[1] = dstBounds[1];
        if (rw[2] > dstBounds[2]) rw[2] = dstBounds[2];
        if (rw[3] > dstBounds[3]) rw[3] = dstBounds[3];
        if (srcImg) {
            gPropSuite->propGetIntN(srcImg, kOfxImagePropBounds, 4, srcBounds);
            gPropSuite->propGetInt(srcImg, kOfxImagePropRowBytes, 0, &srcRowBytes);
            gPropSuite->propGetPointer(srcImg, kOfxImagePropData, 0, &srcData);
        } else {
            memcpy(srcBounds, dstBounds, sizeof(srcBounds));
        }

        const int texW = dstBounds[2] - dstBounds[0];
        const int texH = dstBounds[3] - dstBounds[1];
        const int rwW = rw[2] - rw[0];
        const int rwH = rw[3] - rw[1];
        if (texW <= 0 || texH <= 0 || rwW <= 0 || rwH <= 0 || !dstData) {
            if (srcImg) gEffectSuite->clipReleaseImage(srcImg);
            gEffectSuite->clipReleaseImage(dstImg);
            return kOfxStatFailed;
        }
        const int dstRowFloats = (dstRowBytes > 0) ? (dstRowBytes / (int)sizeof(float)) : (texW * 4);
        const int srcW = srcBounds[2] - srcBounds[0];
        const int srcRowFloats = (srcRowBytes > 0) ? (srcRowBytes / (int)sizeof(float)) : ((srcW > 0 ? srcW : texW) * 4);
        const int dstOffX = rw[0] - dstBounds[0];
        const int dstOffY = rw[1] - dstBounds[1];
        const int srcOffX = rw[0] - srcBounds[0];
        const int srcOffY = rw[1] - srcBounds[1];
        // Texture coordinates map onto the full frame origin (dstBounds[0..1] when full-frame, or ROI origin).
        const int texOffX = rw[0] - dstBounds[0];
        const int texOffY = rw[1] - dstBounds[1];
        const int canComposite = (srcData && srcOffX >= 0 && srcOffY >= 0 && (rw[2] <= srcBounds[2]) && (rw[3] <= srcBounds[3])) ? 1 : 0;

        NSDictionary *pdef = gSchema[(NSUInteger)idx];
        NSString *kind = pdef[@"kind"] ?: @"";
        NSString *assetParamName = pdef[@"asset_param"] ?: @"";
        NSString *postsParamName = pdef[@"posts_param"] ?: @"";
        NSString *backdropParamName = pdef[@"backdrop_param"] ?: @"";
        NSString *displayFontParamName = pdef[@"display_font_param"] ?: @"DisplayFont";

        NSString *postsDir = @"", *fontsDir = @"", *displayFont = @"", *assetOrUrl = @"", *backdropImg = @"", *bsocPath = @"", *trackPrepPath = @"";
        double cueFrame = -1.0, cueDur = -1.0, clipStart = -1.0, srcOffset = 0.0, progOv = -1.0, occlStr = 1.0, focusMatch = 1.0;
        int colorSpace = 0, compositeOver = 0;
        NSMutableString *kv = [NSMutableString new];

        for (NSDictionary *pm in pdef[@"params"]) {
            NSString *pname = pm[@"name"];
            NSString *pkey = pm[@"key"] ?: @"";
            NSString *pkind = pm[@"kind"];
            OfxParamHandle ph = NULL;
            gParamSuite->paramGetHandle(inst->paramSet, pname.UTF8String, &ph, NULL);
            if (!ph) continue;

            if ([pkind isEqualToString:@"string"]) {
                char *val = NULL;
                gParamSuite->paramGetValueAtTime(ph, time, &val);
                NSString *clean = bfSanitize(val);
                if ([pname isEqualToString:@"FontsDir"]) fontsDir = clean;
                if ([pname isEqualToString:@"BsocPath"]) bsocPath = clean;
                if ([pname isEqualToString:@"TrackPrepPath"]) trackPrepPath = clean;
                if (displayFontParamName.length && [pname isEqualToString:displayFontParamName]) displayFont = clean;
                if (postsParamName.length && [pname isEqualToString:postsParamName]) postsDir = clean;
                if (assetParamName.length && [pname isEqualToString:assetParamName]) assetOrUrl = clean;
                if (backdropParamName.length && [pname isEqualToString:backdropParamName]) backdropImg = clean;
                if (pkey.length) [kv appendFormat:@"%@=%@\n", pkey, clean];
            } else if ([pkind isEqualToString:@"double"]) {
                double v = 0.0;
                gParamSuite->paramGetValueAtTime(ph, time, &v);
                if ([pname isEqualToString:@"CueFrame"]) cueFrame = v;
                else if ([pname isEqualToString:@"CueDuration"]) cueDur = v;
                else if ([pname isEqualToString:@"ClipStart"]) clipStart = v;
                else if ([pname isEqualToString:@"SourceOffset"]) srcOffset = v;
                else if ([pname isEqualToString:@"ProgressOverride"]) progOv = v;
                else if ([pname isEqualToString:@"OcclusionStrength"]) occlStr = v;
                else if ([pname isEqualToString:@"FocusMatch"]) focusMatch = v;
                if (pkey.length) [kv appendFormat:@"%@=%.6f\n", pkey, v];
                if ([pm[@"velocity"] boolValue] && pkey.length) {
                    double vPrev = 0.0, vNext = 0.0;
                    gParamSuite->paramGetValueAtTime(ph, time - 0.5, &vPrev);
                    gParamSuite->paramGetValueAtTime(ph, time + 0.5, &vNext);
                    [kv appendFormat:@"%@_vel=%.6f\n", pkey, (vNext - vPrev)];
                }
            } else if ([pkind isEqualToString:@"bool"]) {
                int b = 0;
                gParamSuite->paramGetValueAtTime(ph, time, &b);
                if ([pname isEqualToString:@"CompositeOverInput"]) compositeOver = b ? 1 : 0;
                if (pkey.length) [kv appendFormat:@"%@=%s\n", pkey, b ? "true" : "false"];
            } else if ([pkind isEqualToString:@"choice"]) {
                int c = 0;
                gParamSuite->paramGetValueAtTime(ph, time, &c);
                if ([pname isEqualToString:@"ColorSpace"]) colorSpace = c;
                if (pkey.length) [kv appendFormat:@"%@=%d\n", pkey, c];
            }
        }

        if ([pdef[@"pass_time"] boolValue]) {
            double fps = 0.0;
            double frameRange[2] = {0.0, 0.0};
            OfxPropertySetHandle clipProps = NULL;
            if (srcImg && inst->srcClip && gEffectSuite->clipGetPropertySet(inst->srcClip, &clipProps) == kOfxStatOK && clipProps) {
                gPropSuite->propGetDouble(clipProps, kOfxImageEffectPropFrameRate, 0, &fps);
                gPropSuite->propGetDoubleN(clipProps, kOfxImageEffectPropFrameRange, 2, frameRange);
            }
            if (fps <= 0.0 && gEffectSuite->clipGetPropertySet(inst->dstClip, &clipProps) == kOfxStatOK && clipProps) {
                gPropSuite->propGetDouble(clipProps, kOfxImageEffectPropFrameRate, 0, &fps);
                gPropSuite->propGetDoubleN(clipProps, kOfxImageEffectPropFrameRange, 2, frameRange);
            }
            if (fps <= 0.0) fps = 25.0;
            [kv appendFormat:@"host_time_f=%.6f\nhost_fps=%.6f\nhost_clip_start_f=%.6f\n", time, fps, frameRange[0]];
        }

        CFAbsoluteTime tStart = bfPerfLogPath() ? CFAbsoluteTimeGetCurrent() : 0.0;
        id<MTLCommandQueue> queue = (__bridge id<MTLCommandQueue>)cmdQPtr;
        BFPipePair *pipes = bfPipelinesForQueue(queue);
        id<MTLBuffer> dstBuf = (__bridge id<MTLBuffer>)dstData;
        id<MTLBuffer> srcBuf = (canComposite && srcData) ? (__bridge id<MTLBuffer>)srcData : dstBuf;

        if ([kind isEqualToString:@"ar_sign"]) {
            if (!assetOrUrl.length || !bsocPath.length) {
                if (canComposite && srcBuf != dstBuf) {
                    id<MTLCommandBuffer> cb = [queue commandBuffer];
                    id<MTLBlitCommandEncoder> bl = cb ? [cb blitCommandEncoder] : nil;
                    size_t nBytes = (size_t)texH * (size_t)MIN(dstRowFloats, srcRowFloats) * sizeof(float);
                    if (nBytes > srcBuf.length) nBytes = srcBuf.length;
                    if (nBytes > dstBuf.length) nBytes = dstBuf.length;
                    if (bl && nBytes > 0) { [bl copyFromBuffer:srcBuf sourceOffset:0 toBuffer:dstBuf destinationOffset:0 size:nBytes]; [bl endEncoding]; [cb commit]; }
                }
                if (srcImg) gEffectSuite->clipReleaseImage(srcImg);
                gEffectSuite->clipReleaseImage(dstImg);
                return kOfxStatOK;
            }
            BFArSpecMeta *meta = bfLoadSpecMeta(assetOrUrl);
            BFBsocFile *bsoc = bfLoadBsocFile(bsocPath);
            if (!pipes || !meta || !bsoc) {
                fprintf(stderr, "bf_ofx_metal: ar_sign fail-closed (pipes=%d meta=%d bsoc=%d spec='%s' bsoc='%s')\n",
                        pipes != nil, meta != nil, bsoc != nil, assetOrUrl.UTF8String, bsocPath.UTF8String);
                fflush(stderr);
                if (srcImg) gEffectSuite->clipReleaseImage(srcImg);
                gEffectSuite->clipReleaseImage(dstImg);
                return kOfxStatFailed;
            }
            NSString *resolvedPrepPath = trackPrepPath.length ? trackPrepPath : bfDefaultPrepPathForBsoc(bsocPath);
            BFArPrepMeta *prep = bfLoadPrepMeta(resolvedPrepPath);
            if (trackPrepPath.length && !prep) {
                fprintf(stderr, "bf_ofx_metal: ar_sign fail-closed missing explicit TrackPrepPath='%s'\n", trackPrepPath.UTF8String);
                fflush(stderr);
                if (srcImg) gEffectSuite->clipReleaseImage(srcImg);
                gEffectSuite->clipReleaseImage(dstImg);
                return kOfxStatFailed;
            }
            double cStart = (clipStart >= 0.0) ? clipStart : (meta.hasLegacyTiming ? meta.clipStart : 0.0);
            double cFrame = (cueFrame >= 0.0) ? cueFrame : (meta.hasLegacyTiming ? meta.cueFrame : (double)bsoc.frameStart);
            double cDur = (cueDur >= 0.0) ? cueDur : meta.cueDuration;
            int32_t srcFrame = (int32_t)llround(cStart + time + srcOffset);
            double progress = (progOv >= 0.0) ? progOv : ((cDur > 0.0) ? ((double)srcFrame - cFrame) / cDur : (((double)srcFrame >= cFrame) ? 1.0 : 0.0));
            if (progress < 0.0) progress = 0.0; if (progress > 1.0) progress = 1.0;
            int64_t rel = (int64_t)srcFrame - (int64_t)bsoc.frameStart;
            const uint8_t *ep = (rel >= 0 && (uint64_t)rel < (uint64_t)bsoc.numFrames && (bsoc.tableOffset + (uint64_t)rel * 64uLL + 64uLL <= bsoc.size))
                ? (bsoc.mapped + bsoc.tableOffset + (uint64_t)rel * 64uLL) : NULL;
            if (!canComposite || !ep || bfReadU32LE(ep) == 0u || progress <= 0.0005) {
                if (bfPerfLogPath()) {
                    fprintf(stderr, "bf_ar_skip t=%.2f srcF=%d prog=%.3f ep=%d valid=%u\n",
                            time, srcFrame, progress, ep != nil, ep ? bfReadU32LE(ep) : 0u);
                }
                if (canComposite && srcBuf != dstBuf) {
                    id<MTLCommandBuffer> cb = [queue commandBuffer];
                    id<MTLBlitCommandEncoder> bl = cb ? [cb blitCommandEncoder] : nil;
                    size_t nBytes = (size_t)texH * (size_t)MIN(dstRowFloats, srcRowFloats) * sizeof(float);
                    if (nBytes > srcBuf.length) nBytes = srcBuf.length;
                    if (nBytes > dstBuf.length) nBytes = dstBuf.length;
                    if (bl && nBytes > 0) { [bl copyFromBuffer:srcBuf sourceOffset:0 toBuffer:dstBuf destinationOffset:0 size:nBytes]; [bl endEncoding]; [cb commit]; }
                }
                if (srcImg) gEffectSuite->clipReleaseImage(srcImg);
                gEffectSuite->clipReleaseImage(dstImg);
                return kOfxStatOK;
            }
            float hInv[9], hPrev[9] = {0}, hNext[9] = {0};
            for (int k = 0; k < 9; ++k) hInv[k] = bfReadF32LE(ep + 4 + k * 4);
            int hasPrev = 0, hasNext = 0;
            if (rel > 0 && (bsoc.tableOffset + (uint64_t)(rel - 1) * 64uLL + 64uLL <= bsoc.size)) {
                const uint8_t *epp = bsoc.mapped + bsoc.tableOffset + (uint64_t)(rel - 1) * 64uLL;
                if (bfReadU32LE(epp) != 0u) {
                    for (int k = 0; k < 9; ++k) hPrev[k] = bfReadF32LE(epp + 4 + k * 4);
                    hasPrev = 1;
                }
            }
            if ((uint64_t)(rel + 1) < (uint64_t)bsoc.numFrames && (bsoc.tableOffset + (uint64_t)(rel + 1) * 64uLL + 64uLL <= bsoc.size)) {
                const uint8_t *epn = bsoc.mapped + bsoc.tableOffset + (uint64_t)(rel + 1) * 64uLL;
                if (bfReadU32LE(epn) != 0u) {
                    for (int k = 0; k < 9; ++k) hNext[k] = bfReadF32LE(epn + 4 + k * 4);
                    hasNext = 1;
                }
            }
            int rx = (int)bfReadU16LE(ep + 40), ry = (int)bfReadU16LE(ep + 42);
            int rw = (int)bfReadU16LE(ep + 44), rh = (int)bfReadU16LE(ep + 46);
            uint64_t dataOff = bfReadU64LE(ep + 48);
            uint32_t compBytes = bfReadU32LE(ep + 56);
            NSArray<NSArray<NSNumber *> *> *activeGainKeys = prep ? prep.gainKeys : meta.legacyGainKeys;
            NSArray<NSArray<NSNumber *> *> *activeShiftKeys = prep ? prep.shiftKeys : meta.legacyShiftKeys;
            float activeSplitV = (prep && prep.parallaxSplitV > 0.001f) ? prep.parallaxSplitV : meta.parallaxSplitV;
            float repGain[3] = {1.0f, 1.0f, 1.0f};
            bfEvalRepairGain(activeGainKeys, (double)srcFrame, repGain);
            BOOL wantGain = (activeGainKeys.count > 0 && (fabsf(repGain[0] - 1.0f) > 1e-4f || fabsf(repGain[1] - 1.0f) > 1e-4f || fabsf(repGain[2] - 1.0f) > 1e-4f));
            BOOL splitCached = (activeGainKeys.count > 0 && progress >= 0.999);
            [kv appendFormat:@"progress=%.3f\n", progress];
            if (wantGain && !splitCached) {
                // During animated reveals, apply gain directly in the existing single Bloodshot render!
                [kv appendFormat:@"repair_gain_r=%.4f\nrepair_gain_g=%.4f\nrepair_gain_b=%.4f\n", repGain[0], repGain[1], repGain[2]];
            }
            NSString *salt = [NSString stringWithFormat:@"%llu", meta.mtime];
            id<MTLTexture> signTex = nil; dispatch_group_t signGrp = nil; BOOL arHit = NO;
            if (!bfRenderOrFetchTexture(pdef, salt, @"", @"", @"", assetOrUrl, @"", kv, meta.renderW, meta.renderH, queue.device, &signTex, &signGrp, &arHit) || !signTex || !signGrp) {
                fprintf(stderr, "bf_ofx_metal: ar_sign render_or_fetch failed t=%.2f spec='%s'\n", time, assetOrUrl.UTF8String);
                fflush(stderr);
                if (signGrp) dispatch_group_leave(signGrp);
                if (srcImg) gEffectSuite->clipReleaseImage(srcImg);
                gEffectSuite->clipReleaseImage(dstImg);
                return kOfxStatFailed;
            }
            id<MTLTexture> repTex = pipes.dummyF; dispatch_group_t repGrp = nil; BOOL repHit = NO;
            int hasRepContrib = 0;
            if (splitCached && wantGain) {
                NSString *repSalt = [NSString stringWithFormat:@"%llu_repc", meta.mtime];
                NSString *repKv = [NSString stringWithFormat:@"%@repair_contrib_only=1.0\n", kv];
                if (!bfRenderOrFetchTexture(pdef, repSalt, @"", @"", @"", assetOrUrl, @"", repKv, meta.renderW, meta.renderH, queue.device, &repTex, &repGrp, &repHit) || !repTex || !repGrp) {
                    if (repGrp) dispatch_group_leave(repGrp);
                    dispatch_group_leave(signGrp);
                    if (srcImg) gEffectSuite->clipReleaseImage(srcImg);
                    gEffectSuite->clipReleaseImage(dstImg);
                    return kOfxStatFailed;
                }
                hasRepContrib = 1;
            }
            id<MTLTexture> wTex = pipes.dummyW, fTex = pipes.dummyF;
            int hasMatte = 0;
            if (compBytes > 0u) {
                size_t hw = ((size_t)rw + 1) / 2, hh = ((size_t)rh + 1) / 2;
                size_t wBytes = (size_t)rw * (size_t)rh, planarLen = wBytes + hw * hh * 3;
                NSMutableData *dec = (rw > 0 && rh > 0 && gFnBsocDecode && dataOff + compBytes <= bsoc.size) ? [NSMutableData dataWithLength:planarLen] : nil;
                if (gFnThreadEnter) gFnThreadEnter();
                uint64_t wrote = dec ? gFnBsocDecode(bsoc.mapped + dataOff, compBytes, (uint8_t *)dec.mutableBytes, planarLen) : 0;
                if (wrote < (uint64_t)planarLen) {
                    fprintf(stderr, "bf_ofx_metal: ar_sign matte decode failed t=%.2f wrote=%llu need=%zu\n", time, (unsigned long long)wrote, planarLen);
                    fflush(stderr);
                    if (repGrp) dispatch_group_leave(repGrp);
                    dispatch_group_leave(signGrp);
                    if (srcImg) gEffectSuite->clipReleaseImage(srcImg);
                    gEffectSuite->clipReleaseImage(dstImg);
                    return kOfxStatFailed;
                }
                MTLTextureDescriptor *wd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:(NSUInteger)rw height:(NSUInteger)rh mipmapped:NO];
                wd.usage = MTLTextureUsageShaderRead;
                id<MTLTexture> wt = [queue.device newTextureWithDescriptor:wd];
                MTLTextureDescriptor *fd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:(NSUInteger)hw height:(NSUInteger)hh mipmapped:NO];
                fd.usage = MTLTextureUsageShaderRead;
                id<MTLTexture> ft = [queue.device newTextureWithDescriptor:fd];
                if (!wt || !ft) { if (repGrp) dispatch_group_leave(repGrp); dispatch_group_leave(signGrp); if (srcImg) gEffectSuite->clipReleaseImage(srcImg); gEffectSuite->clipReleaseImage(dstImg); return kOfxStatFailed; }
                [wt replaceRegion:MTLRegionMake2D(0, 0, (NSUInteger)rw, (NSUInteger)rh) mipmapLevel:0 withBytes:dec.bytes bytesPerRow:(NSUInteger)rw];
                const uint8_t *fSrc = (const uint8_t *)dec.bytes + wBytes;
                NSMutableData *fRgba = [NSMutableData dataWithLength:hw * hh * 4];
                uint8_t *fDst = (uint8_t *)fRgba.mutableBytes;
                for (size_t fi = 0; fi < hw * hh; ++fi) {
                    uint8_t r = fSrc[fi*3], g = fSrc[fi*3+1], b = fSrc[fi*3+2];
                    fDst[fi*4] = r; fDst[fi*4+1] = g; fDst[fi*4+2] = b; fDst[fi*4+3] = (r | g | b) ? 255 : 0;
                }
                [ft replaceRegion:MTLRegionMake2D(0, 0, (NSUInteger)hw, (NSUInteger)hh) mipmapLevel:0 withBytes:fRgba.bytes bytesPerRow:(NSUInteger)(hw * 4)];
                wTex = wt; fTex = ft; hasMatte = 1;
            }
            double shiftEvalX = prep ? (double)srcFrame : ((double)srcFrame - cStart);
            float subShiftU = (meta.refW > 1.0f) ? (bfEvalShiftX(activeShiftKeys, shiftEvalX) / meta.refW) : 0.0f;
            float scaleX = (bsoc.videoW > 0u && texW > 0) ? ((float)bsoc.videoW / (float)texW) : 1.0f;
            float scaleY = (bsoc.videoH > 0u && texH > 0) ? ((float)bsoc.videoH / (float)texH) : 1.0f;
            float shutterDeg = prep ? prep.shutterAngleDeg : 180.0f;
            if (shutterDeg < 0.0f) shutterDeg = 0.0f;
            if (shutterDeg > 360.0f) shutterDeg = 360.0f;
            BFArUniforms auni = {
                .rwWidth = rwW, .rwHeight = rwH, .dstOffX = dstOffX, .dstOffY = dstOffY,
                .srcOffX = srcOffX, .srcOffY = srcOffY, .texOffX = texOffX, .texOffY = texOffY,
                .texHeight = texH, .dstRowFloats = dstRowFloats, .srcRowFloats = srcRowFloats, .colorSpace = colorSpace,
                .h00 = hInv[0], .h01 = hInv[1], .h02 = hInv[2], .h10 = hInv[3], .h11 = hInv[4], .h12 = hInv[5],
                .h20 = hInv[6], .h21 = hInv[7], .h22 = hInv[8],
                .rx = rx, .ry = ry, .rw = rw, .rh = rh, .hasMatte = hasMatte,
                .occlStrength = (float)occlStr, .parallaxSplitV = activeSplitV, .subShiftU = subShiftU, .focusMatch = (float)focusMatch,
                .scaleX = scaleX, .scaleY = scaleY,
                .gainR = repGain[0], .gainG = repGain[1], .gainB = repGain[2], .hasRepairContrib = hasRepContrib,
                .hp00 = hPrev[0], .hp01 = hPrev[1], .hp02 = hPrev[2], .hp10 = hPrev[3], .hp11 = hPrev[4], .hp12 = hPrev[5], .hp20 = hPrev[6], .hp21 = hPrev[7], .hp22 = hPrev[8],
                .hn00 = hNext[0], .hn01 = hNext[1], .hn02 = hNext[2], .hn10 = hNext[3], .hn11 = hNext[4], .hn12 = hNext[5], .hn20 = hNext[6], .hn21 = hNext[7], .hn22 = hNext[8],
                .hasPrev = hasPrev, .hasNext = hasNext,
                .shutterFrac = shutterDeg / 360.0f,
            };
            id<MTLBuffer> focusBuf = [queue.device newBufferWithLength:16 options:MTLResourceStorageModePrivate];
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            id<MTLComputeCommandEncoder> enc = (cb && focusBuf) ? [cb computeCommandEncoder] : nil;
            if (!cb || !enc) { if (repGrp) dispatch_group_leave(repGrp); dispatch_group_leave(signGrp); if (srcImg) gEffectSuite->clipReleaseImage(srcImg); gEffectSuite->clipReleaseImage(dstImg); return kOfxStatFailed; }
            cb.label = @"BFArWarpOccludeKernel";
            [enc setComputePipelineState:pipes.focusPipe];
            [enc setBuffer:srcBuf offset:0 atIndex:0];
            [enc setBuffer:focusBuf offset:0 atIndex:12];
            [enc setTexture:wTex atIndex:1];
            [enc setBytes:&auni length:sizeof(auni) atIndex:11];
            [enc dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
            [enc setComputePipelineState:pipes.arPipe];
            [enc setBuffer:srcBuf offset:0 atIndex:0]; [enc setBuffer:dstBuf offset:0 atIndex:8]; [enc setBuffer:focusBuf offset:0 atIndex:12];
            [enc setTexture:signTex atIndex:0]; [enc setTexture:wTex atIndex:1]; [enc setTexture:fTex atIndex:2]; [enc setTexture:repTex atIndex:3];
            [enc setBytes:&auni length:sizeof(auni) atIndex:11];
            NSUInteger exeW = pipes.arPipe.threadExecutionWidth;
            [enc dispatchThreadgroups:MTLSizeMake(((NSUInteger)rwW + exeW - 1) / exeW, (NSUInteger)rwH, 1) threadsPerThreadgroup:MTLSizeMake(exeW, 1, 1)];
            [enc endEncoding];
            id<MTLTexture> keepS = signTex, keepW = wTex, keepF = fTex, keepR = repTex;
            id<MTLBuffer> keepFB = focusBuf;
            dispatch_group_t keepG = signGrp, keepRG = repGrp;
            [cb addCompletedHandler:^(__unused id<MTLCommandBuffer> completed) { (void)keepS; (void)keepW; (void)keepF; (void)keepR; (void)keepFB; if (keepRG) dispatch_group_leave(keepRG); dispatch_group_leave(keepG); }];
            [cb commit];
            if (bfPerfLogPath()) bfLogPerf("ar_sign", time, rwW, rwH, arHit, (CFAbsoluteTimeGetCurrent() - tStart) * 1000.0);
            if (srcImg) gEffectSuite->clipReleaseImage(srcImg);
            gEffectSuite->clipReleaseImage(dstImg);
            return kOfxStatOK;
        }

        id<MTLComputePipelineState> pipe = pipes ? pipes.compPipe : nil;
        id<MTLTexture> frameTex = nil;
        dispatch_group_t frameGroup = nil;
        BOOL cacheHit = NO;

        BOOL ok = pipe != nil && bfRenderOrFetchTexture(
            pdef, @"", postsDir, fontsDir, displayFont, assetOrUrl, backdropImg, kv, texW, texH,
            queue.device, &frameTex, &frameGroup, &cacheHit);

        if (!ok || !frameTex || !frameGroup) {
            if (frameGroup) dispatch_group_leave(frameGroup);
            if (srcImg) gEffectSuite->clipReleaseImage(srcImg);
            gEffectSuite->clipReleaseImage(dstImg);
            return kOfxStatFailed;
        }

        BFCompUniforms uni = {
            .rwWidth = rwW,
            .rwHeight = rwH,
            .dstOffX = dstOffX,
            .dstOffY = dstOffY,
            .srcOffX = srcOffX,
            .srcOffY = srcOffY,
            .texOffX = texOffX,
            .texOffY = texOffY,
            .texWidth = texW,
            .texHeight = texH,
            .dstRowFloats = dstRowFloats,
            .srcRowFloats = srcRowFloats,
            .colorSpace = colorSpace,
            .compositeOver = (canComposite && compositeOver) ? 1 : 0,
        };

        id<MTLCommandBuffer> cb = [queue commandBuffer];
        if (!cb) {
            dispatch_group_leave(frameGroup);
            if (srcImg) gEffectSuite->clipReleaseImage(srcImg);
            gEffectSuite->clipReleaseImage(dstImg);
            return kOfxStatFailed;
        }
        cb.label = @"BFLinearCompositeKernel";
        id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
        if (!enc) {
            dispatch_group_leave(frameGroup);
            if (srcImg) gEffectSuite->clipReleaseImage(srcImg);
            gEffectSuite->clipReleaseImage(dstImg);
            return kOfxStatFailed;
        }

        [enc setComputePipelineState:pipe];
        [enc setBuffer:srcBuf offset:0 atIndex:0];
        [enc setBuffer:dstBuf offset:0 atIndex:8];
        [enc setTexture:frameTex atIndex:0];
        [enc setBytes:&uni length:sizeof(uni) atIndex:11];

        NSUInteger exeW = pipe.threadExecutionWidth;
        MTLSize tg = MTLSizeMake(exeW, 1, 1);
        MTLSize grid = MTLSizeMake(((NSUInteger)rwW + exeW - 1) / exeW, (NSUInteger)rwH, 1);
        [enc dispatchThreadgroups:grid threadsPerThreadgroup:tg];
        [enc endEncoding];

        // Retain `frameTex` and release ring-slot fence ONLY after Resolve's Metal command buffer finishes.
        id<MTLTexture> keepTex = frameTex;
        dispatch_group_t keepGroup = frameGroup;
        [cb addCompletedHandler:^(__unused id<MTLCommandBuffer> completed) {
            (void)keepTex;
            dispatch_group_leave(keepGroup);
        }];
        [cb commit];

        if (bfPerfLogPath()) {
            double ms = (CFAbsoluteTimeGetCurrent() - tStart) * 1000.0;
            bfLogPerf([pdef[@"kind"] UTF8String], time, rwW, rwH, cacheHit, ms);
        }

        if (srcImg) gEffectSuite->clipReleaseImage(srcImg);
        gEffectSuite->clipReleaseImage(dstImg);
        return kOfxStatOK;
    }
}

static OfxStatus bfMainEntry(int idx, const char *action, const void *handle, OfxPropertySetHandle inArgs, OfxPropertySetHandle outArgs) {
    (void)outArgs;
    if (strcmp(action, kOfxActionLoad) == 0) {
        if (gHost) {
            gPropSuite = (const OfxPropertySuiteV1 *)gHost->fetchSuite(gHost->host, kOfxPropertySuite, 1);
            gParamSuite = (const OfxParameterSuiteV1 *)gHost->fetchSuite(gHost->host, kOfxParameterSuite, 1);
            gEffectSuite = (const OfxImageEffectSuiteV1 *)gHost->fetchSuite(gHost->host, kOfxImageEffectSuite, 1);
        }
        return kOfxStatOK;
    }
    if (strcmp(action, kOfxActionUnload) == 0) return kOfxStatOK;
    if (strcmp(action, kOfxActionDescribe) == 0) return bfDescribe(idx, (OfxImageEffectHandle)handle);
    if (strcmp(action, kOfxImageEffectActionDescribeInContext) == 0) return bfDescribeInContext(idx, (OfxImageEffectHandle)handle);
    if (strcmp(action, kOfxActionCreateInstance) == 0) {
        OfxImageEffectHandle eff = (OfxImageEffectHandle)handle;
        BFInstance *inst = (BFInstance *)calloc(1, sizeof(BFInstance));
        inst->pluginIdx = idx;
        gEffectSuite->clipGetHandle(eff, kOfxImageEffectSimpleSourceClipName, &inst->srcClip, NULL);
        gEffectSuite->clipGetHandle(eff, kOfxImageEffectOutputClipName, &inst->dstClip, NULL);
        gEffectSuite->getParamSet(eff, &inst->paramSet);
        OfxPropertySetHandle props = NULL;
        gEffectSuite->getPropertySet(eff, &props);
        gPropSuite->propSetPointer(props, kOfxPropInstanceData, 0, inst);
        return kOfxStatOK;
    }
    if (strcmp(action, kOfxActionDestroyInstance) == 0) {
        OfxPropertySetHandle props = NULL;
        gEffectSuite->getPropertySet((OfxImageEffectHandle)handle, &props);
        void *ud = NULL;
        gPropSuite->propGetPointer(props, kOfxPropInstanceData, 0, &ud);
        if (ud) free(ud);
        return kOfxStatOK;
    }
    if (strcmp(action, kOfxImageEffectActionRender) == 0) return bfRender(idx, (OfxImageEffectHandle)handle, inArgs);
    return kOfxStatReplyDefault;
}

static void bfSetHost(OfxHost *host) { gHost = host; }

#define DEF_ENTRY(N) static OfxStatus bfEntry##N(const char *a, const void *h, OfxPropertySetHandle i, OfxPropertySetHandle o) { return bfMainEntry(N, a, h, i, o); }
DEF_ENTRY(0)  DEF_ENTRY(1)  DEF_ENTRY(2)  DEF_ENTRY(3)  DEF_ENTRY(4)  DEF_ENTRY(5)  DEF_ENTRY(6)  DEF_ENTRY(7)
DEF_ENTRY(8)  DEF_ENTRY(9)  DEF_ENTRY(10) DEF_ENTRY(11) DEF_ENTRY(12) DEF_ENTRY(13) DEF_ENTRY(14) DEF_ENTRY(15)
DEF_ENTRY(16) DEF_ENTRY(17) DEF_ENTRY(18) DEF_ENTRY(19) DEF_ENTRY(20) DEF_ENTRY(21) DEF_ENTRY(22) DEF_ENTRY(23)
DEF_ENTRY(24) DEF_ENTRY(25) DEF_ENTRY(26) DEF_ENTRY(27) DEF_ENTRY(28) DEF_ENTRY(29) DEF_ENTRY(30) DEF_ENTRY(31)

static OfxPluginEntryPoint *const kEntries[BF_MAX_PLUGINS] = {
    bfEntry0,  bfEntry1,  bfEntry2,  bfEntry3,  bfEntry4,  bfEntry5,  bfEntry6,  bfEntry7,
    bfEntry8,  bfEntry9,  bfEntry10, bfEntry11, bfEntry12, bfEntry13, bfEntry14, bfEntry15,
    bfEntry16, bfEntry17, bfEntry18, bfEntry19, bfEntry20, bfEntry21, bfEntry22, bfEntry23,
    bfEntry24, bfEntry25, bfEntry26, bfEntry27, bfEntry28, bfEntry29, bfEntry30, bfEntry31,
};

static void bfEnsureLoaded(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        @autoreleasepool {
            NSMutableArray<NSString *> *paths = [NSMutableArray new];
            const char *envPath = getenv("BF_DYLIB");
            if (envPath && envPath[0]) [paths addObject:@(envPath)];
            const char *legacyEnv = getenv("BF_TWEET_DYLIB");
            if (legacyEnv && legacyEnv[0]) [paths addObject:@(legacyEnv)];
            Dl_info info;
            if (dladdr((const void *)bfEnsureLoaded, &info) && info.dli_fname) {
                NSString *dir = [@(info.dli_fname) stringByDeletingLastPathComponent];
                [paths addObject:[dir stringByAppendingPathComponent:@"libbf_host.dylib"]];
                [paths addObject:[dir stringByAppendingPathComponent:@"libbf_tweet.dylib"]];
            }
            for (NSString *p in paths) {
                void *h = dlopen(p.UTF8String, RTLD_NOW | RTLD_LOCAL);
                if (!h) continue;
                gFnSchema           = (FnSchemaJson)dlsym(h, "bf_ofx_schema_json");
                gFnTweetOpen        = (FnTweetOpen)dlsym(h, "bf_tweet_open");
                gFnTweetRenderGpu   = (FnTweetRenderGpu)dlsym(h, "bf_tweet_render_gpu");
                gFnTweetClose       = (FnClose)dlsym(h, "bf_tweet_close");
                gFnGraphicOpen      = (FnGraphicOpen)dlsym(h, "bf_graphic_open");
                gFnGraphicRenderGpu = (FnGraphicRenderGpu)dlsym(h, "bf_graphic_render_gpu");
                gFnGraphicClose     = (FnClose)dlsym(h, "bf_graphic_close");
                gFnArSignOpen       = (FnArSignOpen)dlsym(h, "bf_ar_sign_open");
                gFnArSignRenderGpu  = (FnGraphicRenderGpu)dlsym(h, "bf_ar_sign_render_gpu");
                gFnArSignClose      = (FnClose)dlsym(h, "bf_ar_sign_close");
                gFnBsocDecode       = (FnBsocDecode)dlsym(h, "bf_bsoc_decode_tile");
                gFnThreadEnter      = (FnThreadEnter)dlsym(h, "blood_thread_enter");
                if (gFnSchema && gFnTweetOpen && gFnTweetRenderGpu && gFnGraphicOpen && gFnGraphicRenderGpu) {
                    gLib = h;
                    break;
                }
                dlclose(h);
            }
            if (!gLib) { fprintf(stderr, "bf_ofx_metal: failed to load libbf_host.dylib\n"); return; }

            uint64_t need = gFnSchema(NULL, 0);
            NSMutableData *buf = [NSMutableData dataWithLength:(NSUInteger)need];
            gFnSchema((uint8_t *)buf.mutableBytes, buf.length);
            NSError *err = nil;
            id parsed = [NSJSONSerialization JSONObjectWithData:buf options:0 error:&err];
            if (![parsed isKindOfClass:[NSArray class]]) {
                fprintf(stderr, "bf_ofx_metal: invalid schema JSON\n");
                return;
            }
            gSchema = parsed;
            gPluginCount = (int)MIN((NSUInteger)BF_MAX_PLUGINS, gSchema.count);
            for (int i = 0; i < gPluginCount; ++i) {
                NSString *pid = gSchema[(NSUInteger)i][@"id"];
                strlcpy(gPluginIds[i], pid.UTF8String, sizeof(gPluginIds[i]));
                gOfxPlugins[i] = (OfxPlugin){
                    .pluginApi = kOfxImageEffectPluginApi,
                    .apiVersion = 1,
                    .pluginIdentifier = gPluginIds[i],
                    .pluginVersionMajor = 1,
                    .pluginVersionMinor = 0,
                    .setHost = bfSetHost,
                    .mainEntry = kEntries[i],
                };
            }
        }
    });
}

__attribute__((visibility("default")))
int OfxGetNumberOfPlugins(void) {
    bfEnsureLoaded();
    return gPluginCount;
}

__attribute__((visibility("default")))
OfxPlugin *OfxGetPlugin(int nth) {
    bfEnsureLoaded();
    if (nth < 0 || nth >= gPluginCount) return NULL;
    return &gOfxPlugins[nth];
}
