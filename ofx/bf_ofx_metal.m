// Pure C / Objective-C Metal OpenFX 1.4 host for Bloodshot Fusion.
// Zero C++, zero Blackmagic C++ SDK wrappers, zero CPU pixel readbacks.
// Reads the plugin catalogue and parameter schema from `libbf_host.dylib` (`bf_ofx_schema_json`)
// and composites Bloodshot's 16-bit linear float GPU `MTLTexture` directly onto Resolve's Metal
// queue asynchronously with per-ring-slot dispatch_group completion fencing and byte-budgeted LRU.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <dlfcn.h>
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
"    int width;\n"
"    int height;\n"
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
"    if (int(id.x) >= u.width || int(id.y) >= u.height) return;\n"
"    // OpenFX buffer origin is bottom-left; Bloodshot MTLTexture origin is top-left.\n"
"    const uint2 srcCoord = uint2(id.x, uint((u.height - 1) - int(id.y)));\n"
"    // Bloodshot deep canvas stores premultiplied linear Rec.709 float.\n"
"    const float4 px = p_Tex.read(srcCoord);\n"
"    const float a = clamp(px.a, 0.0f, 1.0f);\n"
"    float3 fgPremul = float3(0.0f);\n"
"    if (a > 1e-6f) {\n"
"        if (u.colorSpace == 0) {\n"
"            // Linear 3x3 Rec.709 -> DaVinci Wide Gamut matrix commutes with premultiplied alpha.\n"
"            fgPremul = float3(\n"
"                0.562767456f * px.r + 0.323516589f * px.g + 0.113715955f * px.b,\n"
"                0.077754635f * px.r + 0.749577346f * px.g + 0.172668019f * px.b,\n"
"                0.064669200f * px.r + 0.191998692f * px.g + 0.743332108f * px.b);\n"
"        } else {\n"
"            fgPremul = px.rgb;\n"
"        }\n"
"    }\n"
"    const int outIdx = int(id.y) * u.dstRowFloats + int(id.x) * 4;\n"
"    if (u.compositeOver != 0) {\n"
"        const int inIdx = int(id.y) * u.srcRowFloats + int(id.x) * 4;\n"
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
    int width;
    int height;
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
@property (nonatomic, strong) NSMutableArray<id<MTLTexture>> *ring;
@property (nonatomic, strong) NSMutableArray<dispatch_group_t> *ringGroups;
@property (nonatomic, assign) NSUInteger ringIdx;
@property (nonatomic, assign) uint64_t lastUsed;
@end
@implementation BFSession
@end

static pthread_mutex_t gRenderMu = PTHREAD_MUTEX_INITIALIZER;
static NSMutableDictionary<NSString *, BFSession *> *gSessions = nil;
static uint64_t gTotalVramBytes = 0;
static uint64_t gClock = 0;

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

static void bfCloseSessionLocked(BFSession *v) {
    if (!v) return;
    dispatch_time_t waitLim = dispatch_time(DISPATCH_TIME_NOW, 10LL * NSEC_PER_SEC);
    for (dispatch_group_t grp in v.ringGroups) {
        dispatch_group_wait(grp, waitLim);
    }
    if (v.handle != 0) {
        if (gFnThreadEnter) gFnThreadEnter();
        if (v.isTweet) gFnTweetClose(v.handle); else gFnGraphicClose(v.handle);
        v.handle = 0;
    }
    if (gTotalVramBytes >= v.vramBytes) gTotalVramBytes -= v.vramBytes;
    else gTotalVramBytes = 0;
}

static void bfEvictToFitLocked(uint64_t incomingBytes) {
    uint64_t budget = bfVramBudgetBytes();
    while (gSessions.count > 0 && (gTotalVramBytes + incomingBytes) > budget) {
        NSString *victimKey = nil;
        uint64_t oldest = UINT64_MAX;
        for (NSString *k in gSessions) {
            BFSession *s = gSessions[k];
            if (s.lastUsed < oldest) { oldest = s.lastUsed; victimKey = k; }
        }
        if (!victimKey) break;
        BFSession *v = gSessions[victimKey];
        [gSessions removeObjectForKey:victimKey];
        bfCloseSessionLocked(v);
    }
}

// Acquires a ready-to-read texture and enters its `dispatch_group_t` while holding `gRenderMu`.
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
    dispatch_group_t __strong *outGroup)
{
    NSString *kind = pdef[@"kind"];
    BOOL isTweet = [kind isEqualToString:@"tweet"];
    NSString *sKey = [NSString stringWithFormat:@"%@|%@|%@|%@|%@|%@|%dx%d",
        kind, postsDir ?: @"", fontsDir ?: @"", displayFont ?: @"", assetOrUrl ?: @"", backdropImg ?: @"", w, h];

    pthread_mutex_lock(&gRenderMu);
    if (!gSessions) gSessions = [NSMutableDictionary new];
    if (gFnThreadEnter) gFnThreadEnter();

    BFSession *sess = gSessions[sKey];
    if (!sess) {
        uint64_t ringBytes = (uint64_t)w * (uint64_t)h * 8uLL * (uint64_t)BF_RING_SIZE;
        bfEvictToFitLocked(ringBytes);

        uint64_t hnd = 0;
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
        if (hnd == 0) { pthread_mutex_unlock(&gRenderMu); return NO; }

        sess = [BFSession new];
        sess.handle = hnd;
        sess.isTweet = isTweet;
        sess.w = w;
        sess.h = h;
        sess.vramBytes = ringBytes;
        sess.ring = [NSMutableArray arrayWithCapacity:BF_RING_SIZE];
        sess.ringGroups = [NSMutableArray arrayWithCapacity:BF_RING_SIZE];
        for (int i = 0; i < BF_RING_SIZE; ++i) {
            id<MTLTexture> t = bfAllocPrivateTex(dev, w, h);
            if (!t) {
                if (isTweet) gFnTweetClose(hnd); else gFnGraphicClose(hnd);
                pthread_mutex_unlock(&gRenderMu);
                return NO;
            }
            [sess.ring addObject:t];
            [sess.ringGroups addObject:dispatch_group_create()];
        }
        sess.ringIdx = 0;
        sess.lastUsed = ++gClock;
        gSessions[sKey] = sess;
        gTotalVramBytes += ringBytes;
    }

    sess.lastUsed = ++gClock;
    NSString *fKey = [NSString stringWithFormat:@"%@||%@", sKey, controls];
    if (![sess.frameKey isEqualToString:fKey]) {
        NSUInteger nextIdx = (sess.ringIdx + 1) % BF_RING_SIZE;
        dispatch_group_t nextGrp = sess.ringGroups[nextIdx];
        // Wait for any in-flight Resolve Metal consumer on this ring slot before overwriting it (bounded timeout).
        if (dispatch_group_wait(nextGrp, dispatch_time(DISPATCH_TIME_NOW, 10LL * NSEC_PER_SEC)) != 0) {
            pthread_mutex_unlock(&gRenderMu);
            return NO;
        }

        id<MTLTexture> dstTex = sess.ring[nextIdx];
        const char *cstr = controls.UTF8String ?: "";
        int32_t rc = isTweet
            ? gFnTweetRenderGpu(sess.handle, (const uint8_t *)cstr, strlen(cstr), (uint64_t)(uintptr_t)(__bridge void *)dstTex)
            : gFnGraphicRenderGpu(sess.handle, (const uint8_t *)cstr, strlen(cstr), (uint64_t)(uintptr_t)(__bridge void *)dstTex);
        if (rc != 0) { pthread_mutex_unlock(&gRenderMu); return NO; }
        sess.ringIdx = nextIdx;
        sess.frameKey = fKey;
    }

    id<MTLTexture> resultTex = sess.ring[sess.ringIdx];
    dispatch_group_t resultGrp = sess.ringGroups[sess.ringIdx];
    dispatch_group_enter(resultGrp);
    *outTex = resultTex;
    *outGroup = resultGrp;
    pthread_mutex_unlock(&gRenderMu);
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

        int bounds[4] = {0, 0, 0, 0};
        int dstRowBytes = 0, srcRowBytes = 0;
        void *dstData = NULL, *srcData = NULL;
        gPropSuite->propGetIntN(dstImg, kOfxImagePropBounds, 4, bounds);
        gPropSuite->propGetInt(dstImg, kOfxImagePropRowBytes, 0, &dstRowBytes);
        gPropSuite->propGetPointer(dstImg, kOfxImagePropData, 0, &dstData);
        if (srcImg) {
            gPropSuite->propGetInt(srcImg, kOfxImagePropRowBytes, 0, &srcRowBytes);
            gPropSuite->propGetPointer(srcImg, kOfxImagePropData, 0, &srcData);
        }

        const int w = bounds[2] - bounds[0];
        const int h = bounds[3] - bounds[1];
        if (w <= 0 || h <= 0 || !dstData) {
            if (srcImg) gEffectSuite->clipReleaseImage(srcImg);
            gEffectSuite->clipReleaseImage(dstImg);
            return kOfxStatFailed;
        }
        const int dstRowFloats = (dstRowBytes > 0) ? (dstRowBytes / (int)sizeof(float)) : (w * 4);
        const int srcRowFloats = (srcRowBytes > 0) ? (srcRowBytes / (int)sizeof(float)) : (w * 4);

        NSDictionary *pdef = gSchema[(NSUInteger)idx];
        NSString *assetParamName = pdef[@"asset_param"] ?: @"";
        NSString *postsParamName = pdef[@"posts_param"] ?: @"";
        NSString *backdropParamName = pdef[@"backdrop_param"] ?: @"";
        NSString *displayFontParamName = pdef[@"display_font_param"] ?: @"DisplayFont";

        NSString *postsDir = @"", *fontsDir = @"", *displayFont = @"", *assetOrUrl = @"", *backdropImg = @"";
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
                if (displayFontParamName.length && [pname isEqualToString:displayFontParamName]) displayFont = clean;
                if (postsParamName.length && [pname isEqualToString:postsParamName]) postsDir = clean;
                if (assetParamName.length && [pname isEqualToString:assetParamName]) assetOrUrl = clean;
                if (backdropParamName.length && [pname isEqualToString:backdropParamName]) backdropImg = clean;
                if (pkey.length) [kv appendFormat:@"%@=%@\n", pkey, clean];
            } else if ([pkind isEqualToString:@"double"]) {
                double v = 0.0;
                gParamSuite->paramGetValueAtTime(ph, time, &v);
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
            [kv appendFormat:@"host_time_f=%.6f\nhost_fps=%.6f\nhost_clip_start_f=%.6f\n", time, fps, frameRange[0]];
        }

        id<MTLCommandQueue> queue = (__bridge id<MTLCommandQueue>)cmdQPtr;
        id<MTLComputePipelineState> pipe = bfPipelineForQueue(queue);
        id<MTLTexture> frameTex = nil;
        dispatch_group_t frameGroup = nil;

        BOOL ok = pipe != nil && bfRenderOrFetchTexture(
            pdef, postsDir, fontsDir, displayFont, assetOrUrl, backdropImg, kv, w, h,
            queue.device, &frameTex, &frameGroup);

        if (!ok || !frameTex || !frameGroup) {
            if (frameGroup) dispatch_group_leave(frameGroup);
            if (srcImg) gEffectSuite->clipReleaseImage(srcImg);
            gEffectSuite->clipReleaseImage(dstImg);
            return kOfxStatFailed;
        }

        id<MTLBuffer> dstBuf = (__bridge id<MTLBuffer>)dstData;
        id<MTLBuffer> srcBuf = srcData ? (__bridge id<MTLBuffer>)srcData : dstBuf;
        BFCompUniforms uni = {
            .width = w,
            .height = h,
            .dstRowFloats = dstRowFloats,
            .srcRowFloats = srcRowFloats,
            .colorSpace = colorSpace,
            .compositeOver = (srcData && compositeOver) ? 1 : 0,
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
        MTLSize grid = MTLSizeMake(((NSUInteger)w + exeW - 1) / exeW, (NSUInteger)h, 1);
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
