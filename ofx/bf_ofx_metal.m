// Pure C / Objective-C Metal OpenFX 1.4 host for Bloodshot Fusion.
// Zero C++, zero Blackmagic C++ SDK wrappers, zero CPU pixel readbacks.
// Reads the plugin catalogue and parameter schema from `libbf_host.dylib` (`bf_ofx_schema_json`)
// and composites Bloodshot's 16-bit linear float GPU `MTLTexture` directly onto Resolve's Metal
// queue asynchronously with per-ring-slot dispatch_group completion fencing and byte-budgeted LRU.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <dlfcn.h>
#include <math.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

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
"}\n";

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
typedef int32_t  (*FnThreadEnter)(void);

static void *gLib = NULL;
static FnSchemaJson       gFnSchema = NULL;
static FnTweetOpen        gFnTweetOpen = NULL;
static FnTweetRenderGpu   gFnTweetRenderGpu = NULL;
static FnClose            gFnTweetClose = NULL;
static FnGraphicOpen      gFnGraphicOpen = NULL;
static FnGraphicRenderGpu gFnGraphicRenderGpu = NULL;
static FnClose            gFnGraphicClose = NULL;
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
@property (nonatomic, assign) BOOL isTweet;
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

static pthread_mutex_t gPipeMu = PTHREAD_MUTEX_INITIALIZER;
static NSMapTable<id<MTLCommandQueue>, id<MTLComputePipelineState>> *gPipelines = nil;

static uint64_t bfVramBudgetBytes(void) {
    const char *env = getenv("BF_VRAM_BUDGET_MB");
    long mb = (env && env[0]) ? strtol(env, NULL, 10) : BF_DEFAULT_VRAM_BUDGET_MB;
    if (mb < 128) mb = 128;
    if (mb > 4096) mb = 4096;
    return (uint64_t)mb * 1024uLL * 1024uLL;
}

static id<MTLComputePipelineState> bfPipelineForQueue(id<MTLCommandQueue> queue) {
    pthread_mutex_lock(&gPipeMu);
    if (!gPipelines) gPipelines = [NSMapTable strongToStrongObjectsMapTable];
    id<MTLComputePipelineState> pipe = [gPipelines objectForKey:queue];
    if (!pipe) {
        NSError *err = nil;
        MTLCompileOptions *opts = [MTLCompileOptions new];
        opts.fastMathEnabled = YES;
        id<MTLLibrary> lib = [queue.device newLibraryWithSource:@(kBFLinearKernelSrc) options:opts error:&err];
        if (lib) {
            id<MTLFunction> fn = [lib newFunctionWithName:@"BFLinearCompositeKernel"];
            if (fn) {
                pipe = [queue.device newComputePipelineStateWithFunction:fn error:&err];
                if (pipe) [gPipelines setObject:pipe forKey:queue];
            }
        }
        if (!pipe) fprintf(stderr, "bf_ofx_metal: Metal pipeline error: %s\n", err ? err.localizedDescription.UTF8String : "unknown");
    }
    pthread_mutex_unlock(&gPipeMu);
    return pipe;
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
        if (v.isTweet) gFnTweetClose(v.handle); else gFnGraphicClose(v.handle);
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
    BOOL isTweet = [kind isEqualToString:@"tweet"];
    NSString *sKey = [NSString stringWithFormat:@"%@|%@|%@|%@|%@|%@|%dx%d",
        kind, postsDir ?: @"", fontsDir ?: @"", displayFont ?: @"", assetOrUrl ?: @"", backdropImg ?: @"", w, h];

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
        if (isTweet) {
            const char *p = postsDir.UTF8String ?: "", *f = fontsDir.UTF8String ?: "";
            const char *u = assetOrUrl.UTF8String ?: "", *b = backdropImg.UTF8String ?: "";
            hnd = gFnTweetOpen((const uint8_t *)p, strlen(p), (const uint8_t *)f, strlen(f),
                               (const uint8_t *)u, strlen(u), (const uint8_t *)b, strlen(b),
                               (uint32_t)w, (uint32_t)h);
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
        fresh.isTweet = isTweet;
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
                if (isTweet) gFnTweetClose(hnd); else gFnGraphicClose(hnd);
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
                int32_t rc = isTweet
                    ? gFnTweetRenderGpu(sess.handle, (const uint8_t *)cstr, strlen(cstr), (uint64_t)(uintptr_t)(__bridge void *)dstTex)
                    : gFnGraphicRenderGpu(sess.handle, (const uint8_t *)cstr, strlen(cstr), (uint64_t)(uintptr_t)(__bridge void *)dstTex);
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
    int isTemporal = [pdef[@"pass_time"] boolValue] ? 1 : 0;
    gPropSuite->propSetInt(props, kOfxImageEffectPropTemporalClipAccess, 0, isTemporal);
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
    int isTemporal = [pdef[@"pass_time"] boolValue] ? 1 : 0;
    gPropSuite->propSetInt(srcProps, kOfxImageEffectPropTemporalClipAccess, 0, isTemporal);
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

static BOOL bfStringHasVideoPath(NSString *s) {
    if (!s.length) return NO;
    NSString *low = s.lowercaseString;
    return [low containsString:@"clip:"]
        || [low containsString:@".mov"]
        || [low containsString:@".mp4"]
        || [low containsString:@".m4v"]
        || [low containsString:@".mkv"]
        || [low containsString:@".avi"]
        || [low containsString:@".webm"];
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
        NSString *assetParamName = pdef[@"asset_param"] ?: @"";
        NSString *postsParamName = pdef[@"posts_param"] ?: @"";
        NSString *backdropParamName = pdef[@"backdrop_param"] ?: @"";
        NSString *displayFontParamName = pdef[@"display_font_param"] ?: @"DisplayFont";

        NSString *postsDir = @"", *fontsDir = @"", *displayFont = @"", *assetOrUrl = @"", *backdropImg = @"";
        NSString *itemsVal = @"", *swapItemsVal = @"";
        int colorSpace = 0, compositeOver = 0, driftMode = 0;
        double driftProgress = -1.0, swapVal = 0.0;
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
                if (displayFontParamName.length && [pname isEqualToString:displayFontParamName]) displayFont = clean;
                if (postsParamName.length && [pname isEqualToString:postsParamName]) postsDir = clean;
                if (assetParamName.length && [pname isEqualToString:assetParamName]) assetOrUrl = clean;
                if (backdropParamName.length && [pname isEqualToString:backdropParamName]) backdropImg = clean;
                if ([pname isEqualToString:@"Items"]) itemsVal = clean;
                if ([pname isEqualToString:@"SwapItems"]) swapItemsVal = clean;
                if (pkey.length) [kv appendFormat:@"%@=%@\n", pkey, clean];
            } else if ([pkind isEqualToString:@"double"]) {
                double v = 0.0;
                gParamSuite->paramGetValueAtTime(ph, time, &v);
                if (fabs(v) < 1e-7) v = 0.0;
                if ([pname isEqualToString:@"DriftProgress"]) driftProgress = v;
                if ([pname isEqualToString:@"Swap"]) swapVal = v;
                if (pkey.length) [kv appendFormat:@"%@=%.6f\n", pkey, v];
                if ([pm[@"velocity"] boolValue] && pkey.length) {
                    double vPrev = 0.0, vNext = 0.0;
                    gParamSuite->paramGetValueAtTime(ph, time - 0.5, &vPrev);
                    gParamSuite->paramGetValueAtTime(ph, time + 0.5, &vNext);
                    double vel = vNext - vPrev;
                    if (fabs(vel) < 1e-7) vel = 0.0;
                    [kv appendFormat:@"%@_vel=%.6f\n", pkey, vel];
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
                if ([pname isEqualToString:@"Drift"]) driftMode = c;
                if (pkey.length) [kv appendFormat:@"%@=%d\n", pkey, c];
            }
        }

        if ([pdef[@"pass_time"] boolValue]) {
            NSString *kind = pdef[@"kind"] ?: @"";
            BOOL frameNeedsTime = NO;
            if (driftMode != 0 && driftProgress < 0.0) {
                frameNeedsTime = YES;
            } else if ([kind isEqualToString:@"picture"]) {
                frameNeedsTime = bfStringHasVideoPath(assetOrUrl);
            } else if ([kind isEqualToString:@"several"]) {
                frameNeedsTime = bfStringHasVideoPath(itemsVal)
                    || (swapVal > 0.001 && bfStringHasVideoPath(swapItemsVal));
            } else if (![kind isEqualToString:@"tweet"] && ![kind isEqualToString:@"chart"] &&
                       ![kind isEqualToString:@"passage"] && ![kind isEqualToString:@"speaker"] &&
                       ![kind isEqualToString:@"note"] && ![kind isEqualToString:@"page"] &&
                       ![kind isEqualToString:@"prompt"] && ![kind isEqualToString:@"camera_settings"]) {
                frameNeedsTime = YES;
            }
            if (frameNeedsTime) {
                double fps = 25.0;
                double frameRange[2] = {0.0, 0.0};
                OfxPropertySetHandle clipProps = NULL;
                if (inst->srcClip && gEffectSuite->clipGetPropertySet(inst->srcClip, &clipProps) == kOfxStatOK && clipProps) {
                    gPropSuite->propGetDouble(clipProps, kOfxImageEffectPropFrameRate, 0, &fps);
                    gPropSuite->propGetDoubleN(clipProps, kOfxImageEffectPropFrameRange, 2, frameRange);
                } else if (gEffectSuite->clipGetPropertySet(inst->dstClip, &clipProps) == kOfxStatOK && clipProps) {
                    gPropSuite->propGetDouble(clipProps, kOfxImageEffectPropFrameRate, 0, &fps);
                    gPropSuite->propGetDoubleN(clipProps, kOfxImageEffectPropFrameRange, 2, frameRange);
                }
                [kv appendFormat:@"host_time_f=%.6f\nhost_fps=%.6f\nhost_clip_start_f=%.6f\nhost_clip_end_f=%.6f\n", time, fps, frameRange[0], frameRange[1]];
            }
        }

        CFAbsoluteTime tStart = bfPerfLogPath() ? CFAbsoluteTimeGetCurrent() : 0.0;
        id<MTLCommandQueue> queue = (__bridge id<MTLCommandQueue>)cmdQPtr;
        id<MTLComputePipelineState> pipe = bfPipelineForQueue(queue);
        id<MTLTexture> frameTex = nil;
        dispatch_group_t frameGroup = nil;
        BOOL cacheHit = NO;

        BOOL ok = pipe != nil && bfRenderOrFetchTexture(
            pdef, postsDir, fontsDir, displayFont, assetOrUrl, backdropImg, kv, texW, texH,
            queue.device, &frameTex, &frameGroup, &cacheHit);

        if (!ok || !frameTex || !frameGroup) {
            if (frameGroup) dispatch_group_leave(frameGroup);
            if (srcImg) gEffectSuite->clipReleaseImage(srcImg);
            gEffectSuite->clipReleaseImage(dstImg);
            return kOfxStatFailed;
        }

        id<MTLBuffer> dstBuf = (__bridge id<MTLBuffer>)dstData;
        id<MTLBuffer> srcBuf = (canComposite && srcData) ? (__bridge id<MTLBuffer>)srcData : dstBuf;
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
