#import <Metal/Metal.h>
#include <unordered_map>
#include <mutex>
#include <stdio.h>
#include <string.h>

static const char* kBFTweetKernelSource = R"METAL(
#include <metal_stdlib>
using namespace metal;

inline float srgb_to_linear(float v) {
    v = clamp(v, 0.0f, 1.0f);
    return (v <= 0.04045f) ? (v / 12.92f) : pow((v + 0.055f) / 1.055f, 2.4f);
}

kernel void BFTweetCompositeKernel(
    constant int& p_Width          [[buffer(11)]],
    constant int& p_Height         [[buffer(12)]],
    constant int& p_ColorSpace     [[buffer(13)]], // 0 = Linear DWG, 1 = Linear Rec.709, 2 = sRGB Direct
    constant int& p_CompositeOver  [[buffer(14)]], // 0 = Output card alpha directly, 1 = Over p_Input
    const device float* p_Input    [[buffer(0)]],
    const device uchar4* p_Bgra    [[buffer(1)]],
    device float* p_Output         [[buffer(8)]],
    uint2 id                       [[thread_position_in_grid]])
{
    if (int(id.x) >= p_Width || int(id.y) >= p_Height) return;

    // OpenFX buffer origin is bottom-left; Bloodshot BGRA8 origin is top-left.
    const int srcY = (p_Height - 1) - int(id.y);
    const uchar4 px = p_Bgra[srcY * p_Width + int(id.x)];

    const float a = float(px.w) * (1.0f / 255.0f);
    float3 rgb = float3(0.0f);
    if (a > 1e-5f) {
        // Unpremultiply sRGB BGRA8 -> straight sRGB.
        const float invA = 1.0f / (255.0f * a);
        const float3 srgb = clamp(float3(float(px.z), float(px.y), float(px.x)) * invA, 0.0f, 1.0f);
        if (p_ColorSpace == 2) {
            rgb = srgb;
        } else {
            const float lr = srgb_to_linear(srgb.x);
            const float lg = srgb_to_linear(srgb.y);
            const float lb = srgb_to_linear(srgb.z);
            if (p_ColorSpace == 0) {
                // Verified Rec.709 linear -> DaVinci Wide Gamut linear matrix.
                rgb = float3(
                    0.562767456f * lr + 0.323516589f * lg + 0.113715955f * lb,
                    0.077754635f * lr + 0.749577346f * lg + 0.172668019f * lb,
                    0.064669200f * lr + 0.191998692f * lg + 0.743332108f * lb
                );
            } else {
                rgb = float3(lr, lg, lb);
            }
        }
    }

    const float3 fgPremul = rgb * a;
    const int outIdx = (int(id.y) * p_Width + int(id.x)) * 4;

    if (p_CompositeOver != 0) {
        const float br = p_Input[outIdx + 0];
        const float bg = p_Input[outIdx + 1];
        const float bb = p_Input[outIdx + 2];
        const float ba = p_Input[outIdx + 3];
        const float inv = 1.0f - a;
        p_Output[outIdx + 0] = fgPremul.x + br * inv;
        p_Output[outIdx + 1] = fgPremul.y + bg * inv;
        p_Output[outIdx + 2] = fgPremul.z + bb * inv;
        p_Output[outIdx + 3] = a + ba * inv;
    } else {
        p_Output[outIdx + 0] = fgPremul.x;
        p_Output[outIdx + 1] = fgPremul.y;
        p_Output[outIdx + 2] = fgPremul.z;
        p_Output[outIdx + 3] = a;
    }
}
)METAL";

static std::mutex s_PipelineMutex;
static std::unordered_map<id<MTLCommandQueue>, id<MTLComputePipelineState>> s_Pipelines;

// Per-device shared BGRA upload buffer cache so Apple Silicon CPU/GPU share zero-copy memory.
struct SharedUpload {
    id<MTLBuffer> buf = nil;
    size_t capacity = 0;
};
static std::unordered_map<id<MTLDevice>, SharedUpload> s_UploadBufs;

extern "C" uint8_t* BFTweetAcquireMetalUploadBuffer(void* p_CmdQ, size_t byteLen, void** outMtlBuf) {
    id<MTLCommandQueue> queue = static_cast<id<MTLCommandQueue>>(p_CmdQ);
    id<MTLDevice> device = queue.device;
    std::lock_guard<std::mutex> lock(s_PipelineMutex);
    auto& entry = s_UploadBufs[device];
    if (!entry.buf || entry.capacity < byteLen) {
        if (entry.buf) {
            [entry.buf release];
            entry.buf = nil;
        }
        entry.buf = [device newBufferWithLength:byteLen options:MTLResourceStorageModeShared];
        entry.capacity = entry.buf ? byteLen : 0;
    }
    if (outMtlBuf) *outMtlBuf = static_cast<void*>(entry.buf);
    return entry.buf ? static_cast<uint8_t*>(entry.buf.contents) : nullptr;
}

extern "C" void BFTweetRunMetalComposite(
    void* p_CmdQ,
    int p_Width,
    int p_Height,
    int p_ColorSpace,
    int p_CompositeOver,
    const float* p_Input,
    void* p_BgraMtlBuf,
    float* p_Output)
{
    id<MTLCommandQueue> queue = static_cast<id<MTLCommandQueue>>(p_CmdQ);
    id<MTLDevice> device = queue.device;
    id<MTLComputePipelineState> pipeline = nil;

    {
        std::lock_guard<std::mutex> lock(s_PipelineMutex);
        auto it = s_Pipelines.find(queue);
        if (it == s_Pipelines.end()) {
            NSError* err = nil;
            MTLCompileOptions* opts = [MTLCompileOptions new];
            opts.fastMathEnabled = YES;
            id<MTLLibrary> lib = [device newLibraryWithSource:@(kBFTweetKernelSource) options:opts error:&err];
            [opts release];
            if (!lib) {
                fprintf(stderr, "BFTweetMetal: library compile failed: %s\n", err ? err.localizedDescription.UTF8String : "unknown");
                return;
            }
            id<MTLFunction> fn = [lib newFunctionWithName:@"BFTweetCompositeKernel"];
            if (!fn) {
                fprintf(stderr, "BFTweetMetal: missing kernel function\n");
                [lib release];
                return;
            }
            pipeline = [device newComputePipelineStateWithFunction:fn error:&err];
            [fn release];
            [lib release];
            if (!pipeline) {
                fprintf(stderr, "BFTweetMetal: pipeline failed: %s\n", err ? err.localizedDescription.UTF8String : "unknown");
                return;
            }
            s_Pipelines[queue] = pipeline;
        } else {
            pipeline = it->second;
        }
    }

    id<MTLBuffer> srcBuf = reinterpret_cast<id<MTLBuffer>>(const_cast<float*>(p_Input));
    id<MTLBuffer> bgraBuf = static_cast<id<MTLBuffer>>(p_BgraMtlBuf);
    id<MTLBuffer> dstBuf = reinterpret_cast<id<MTLBuffer>>(p_Output);

    id<MTLCommandBuffer> cmdBuf = [queue commandBuffer];
    cmdBuf.label = @"BFTweetCompositeKernel";
    id<MTLComputeCommandEncoder> enc = [cmdBuf computeCommandEncoder];
    [enc setComputePipelineState:pipeline];

    NSUInteger exeW = pipeline.threadExecutionWidth;
    MTLSize tgSize = MTLSizeMake(exeW, 1, 1);
    MTLSize tgGrid = MTLSizeMake((p_Width + exeW - 1) / exeW, p_Height, 1);

    [enc setBuffer:srcBuf offset:0 atIndex:0];
    [enc setBuffer:bgraBuf offset:0 atIndex:1];
    [enc setBuffer:dstBuf offset:0 atIndex:8];
    [enc setBytes:&p_Width length:sizeof(int) atIndex:11];
    [enc setBytes:&p_Height length:sizeof(int) atIndex:12];
    [enc setBytes:&p_ColorSpace length:sizeof(int) atIndex:13];
    [enc setBytes:&p_CompositeOver length:sizeof(int) atIndex:14];

    [enc dispatchThreadgroups:tgGrid threadsPerThreadgroup:tgSize];
    [enc endEncoding];
    [cmdBuf commit];
    // Wait only if caller immediately mutates bgraBuf on next frame; here our mutex guards bgraBuf.
    [cmdBuf waitUntilCompleted];
}
