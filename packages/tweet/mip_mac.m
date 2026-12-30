// Linear-light Lanczos5 mipmap generator for Bloodshot Tweet photos and avatars on macOS.
// Bloodshot's UI image shader uses non-mipmapped bilinear sampling; pre-filtering 0.5x and 0.25x
// levels in linear float32 with Apple Accelerate (vImageScale_ARGBFFFF + kvImageHighQualityResampling)
// guarantees the GPU downscale ratio stays in [1.0, 2.0] at every BoxWidth and TextSize.

#import <Accelerate/Accelerate.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#include <math.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

enum { BF_MIP_MEMO_CAP = 512 };

typedef struct {
    uint64_t hash;
    uint32_t raw_divisor;
    int64_t mt_sec;
    int64_t mt_nsec;
    int64_t size;
    uint64_t w;
    uint64_t h;
    char src[512];
    char dst[512];
    bool valid;
} BfMipMemoEntry;

static pthread_mutex_t g_mip_memo_mu = PTHREAD_MUTEX_INITIALIZER;
static BfMipMemoEntry g_mip_memo[BF_MIP_MEMO_CAP];

static uint64_t fnv1a64(const void *data, size_t len, uint64_t seed);

static bool mip_memo_lookup(
    const char *src_path,
    uint32_t raw_divisor,
    const struct stat *st,
    char *dst_out,
    size_t dst_cap,
    uint64_t *w_out,
    uint64_t *h_out
) {
    size_t slen = strlen(src_path);
    if (slen >= sizeof(g_mip_memo[0].src)) return false;
    uint64_t h = fnv1a64(src_path, slen, 14695981039346656037uLL);
    h = fnv1a64(&raw_divisor, sizeof(raw_divisor), h);
    uint32_t idx = (uint32_t)(h % BF_MIP_MEMO_CAP);
    bool hit = false;
    pthread_mutex_lock(&g_mip_memo_mu);
    const BfMipMemoEntry *e = &g_mip_memo[idx];
    if (e->valid && e->hash == h && e->raw_divisor == raw_divisor &&
        e->mt_sec == (int64_t)st->st_mtimespec.tv_sec &&
        e->mt_nsec == (int64_t)st->st_mtimespec.tv_nsec &&
        e->size == (int64_t)st->st_size &&
        strcmp(e->src, src_path) == 0) {
        size_t dlen = strlen(e->dst);
        if (dlen < dst_cap) {
            memcpy(dst_out, e->dst, dlen + 1);
            *w_out = e->w;
            *h_out = e->h;
            hit = true;
        }
    }
    pthread_mutex_unlock(&g_mip_memo_mu);
    if (hit && strcmp(dst_out, src_path) != 0) {
        struct stat dstSt;
        if (stat(dst_out, &dstSt) != 0 || dstSt.st_size <= 0) return false;
    }
    return hit;
}

static void mip_memo_store(
    const char *src_path,
    uint32_t raw_divisor,
    const struct stat *st,
    const char *dst_path,
    uint64_t w,
    uint64_t h
) {
    size_t slen = strlen(src_path);
    size_t dlen = strlen(dst_path);
    if (slen >= sizeof(g_mip_memo[0].src) || dlen >= sizeof(g_mip_memo[0].dst)) return;
    uint64_t hash = fnv1a64(src_path, slen, 14695981039346656037uLL);
    hash = fnv1a64(&raw_divisor, sizeof(raw_divisor), hash);
    uint32_t idx = (uint32_t)(hash % BF_MIP_MEMO_CAP);
    pthread_mutex_lock(&g_mip_memo_mu);
    BfMipMemoEntry *e = &g_mip_memo[idx];
    e->hash = hash;
    e->raw_divisor = raw_divisor;
    e->mt_sec = (int64_t)st->st_mtimespec.tv_sec;
    e->mt_nsec = (int64_t)st->st_mtimespec.tv_nsec;
    e->size = (int64_t)st->st_size;
    e->w = w;
    e->h = h;
    memcpy(e->src, src_path, slen + 1);
    memcpy(e->dst, dst_path, dlen + 1);
    e->valid = true;
    pthread_mutex_unlock(&g_mip_memo_mu);
}

static inline float srgb_to_lin(float c) {
    return (c <= 0.04045f) ? (c / 12.92f) : powf((c + 0.055f) / 1.055f, 2.4f);
}

static inline float lin_to_srgb(float c) {
    if (c <= 0.0f) return 0.0f;
    if (c >= 1.0f) return 1.0f;
    return (c <= 0.0031308f) ? (c * 12.92f) : (1.055f * powf(c, 1.0f / 2.4f) - 0.055f);
}

static uint64_t fnv1a64(const void *data, size_t len, uint64_t seed) {
    const uint8_t *p = (const uint8_t *)data;
    uint64_t h = seed;
    for (size_t i = 0; i < len; i++) {
        h ^= (uint64_t)p[i];
        h *= 1099511628211uLL;
    }
    return h;
}

static bool write_rgba_png(NSString *dstPath, const uint8_t *rgba, size_t w, size_t h) {
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (!cs) return false;
    CGBitmapInfo bi = (CGBitmapInfo)(kCGBitmapByteOrder32Big | kCGImageAlphaPremultipliedLast);
    CGContextRef ctx = CGBitmapContextCreate((void *)rgba, w, h, 8, w * 4, cs, bi);
    CGColorSpaceRelease(cs);
    if (!ctx) return false;
    CGImageRef cg = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    if (!cg) return false;

    NSString *tmpPath = [dstPath stringByAppendingFormat:@".tmp.%d", getpid()];
    NSURL *tmpUrl = [NSURL fileURLWithPath:tmpPath];
    CGImageDestinationRef dest = CGImageDestinationCreateWithURL(
        (__bridge CFURLRef)tmpUrl, (__bridge CFStringRef)UTTypePNG.identifier, 1, NULL);
    bool ok = false;
    if (dest) {
        CGImageDestinationAddImage(dest, cg, NULL);
        ok = CGImageDestinationFinalize(dest);
        CFRelease(dest);
    }
    CGImageRelease(cg);
    if (ok) {
        rename(tmpPath.fileSystemRepresentation, dstPath.fileSystemRepresentation);
    } else {
        unlink(tmpPath.fileSystemRepresentation);
    }
    return ok;
}

// Ensures a linear-light Lanczos5 downscaled mip PNG exists for `path` at `divisor` (2 or 4).
// Writes the resolved file path into `out_ptr` and returns its byte length, plus `native_w` in `meta[0]`.
// Falls back cleanly to returning the original path if image is already small or unreadable.
uint64_t bf_tweet_ensure_mip(
    const uint8_t *path_ptr,
    uint64_t path_len,
    uint32_t divisor,
    uint8_t *out_ptr,
    uint64_t out_cap,
    uint64_t *meta_ptr,
    uint64_t meta_len
) {
    if (!path_ptr || path_len == 0 || !out_ptr || out_cap == 0) return 0;
    if (meta_ptr && meta_len >= 1) meta_ptr[0] = 0;

    @autoreleasepool {
        NSString *srcPath = [[NSString alloc] initWithBytes:path_ptr length:(NSUInteger)path_len encoding:NSUTF8StringEncoding];
        if (!srcPath) return 0;

        struct stat st;
        if (stat(srcPath.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode)) {
            uint64_t n = path_len < out_cap ? path_len : out_cap;
            memcpy(out_ptr, path_ptr, (size_t)n);
            return n;
        }

        const uint32_t raw_divisor = divisor;
        char memo_dst[512];
        uint64_t memo_w = 0, memo_h = 0;
        if (mip_memo_lookup(srcPath.fileSystemRepresentation, raw_divisor, &st, memo_dst, sizeof(memo_dst), &memo_w, &memo_h)) {
            if (meta_ptr && meta_len >= 1) meta_ptr[0] = memo_w;
            if (meta_ptr && meta_len >= 2) meta_ptr[1] = memo_h;
            uint64_t n = strlen(memo_dst);
            if (n > out_cap) n = out_cap;
            memcpy(out_ptr, memo_dst, (size_t)n);
            return n;
        }

        NSURL *srcUrl = [NSURL fileURLWithPath:srcPath];
        CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)srcUrl, NULL);
        if (!src) {
            uint64_t n = path_len < out_cap ? path_len : out_cap;
            memcpy(out_ptr, path_ptr, (size_t)n);
            return n;
        }
        NSString *utype = (__bridge NSString *)CGImageSourceGetType(src);
        NSDictionary *props = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, 0, NULL));
        size_t w = [props[(NSString *)kCGImagePropertyPixelWidth] unsignedLongValue];
        size_t h = [props[(NSString *)kCGImagePropertyPixelHeight] unsignedLongValue];
        uint32_t orient = [props[(NSString *)kCGImagePropertyOrientation] unsignedIntValue];
        if (orient < 1 || orient > 8) orient = 1;
        if (orient >= 5 && orient <= 8) { size_t tmp = w; w = h; h = tmp; }
        if (meta_ptr && meta_len >= 1) meta_ptr[0] = (uint64_t)w;
        if (meta_ptr && meta_len >= 2) meta_ptr[1] = (uint64_t)h;

        // Bit 0x100 requests an anti-aliased inscribed circular alpha mask (used for X avatars).
        // Bit 0x200 requests an anti-aliased rounded-square alpha mask (used for X company badges).
        const bool circle = (divisor & 0x100u) != 0;
        const bool rounded_sq = !circle && (divisor & 0x200u) != 0;
        divisor = divisor & 0xFFu;
        if (divisor == 0) divisor = 1;

        const bool native_ok = utype && ([utype isEqualToString:@"public.png"] || [utype isEqualToString:@"public.jpeg"]) && orient == 1;
        const bool too_small = (divisor > 1) && (w < (size_t)divisor * 64 || h < (size_t)divisor * 64);
        if (!circle && !rounded_sq && native_ok && (divisor <= 1 || too_small)) {
            CFRelease(src);
            mip_memo_store(srcPath.fileSystemRepresentation, raw_divisor, &st, srcPath.UTF8String, (uint64_t)w, (uint64_t)h);
            uint64_t n = path_len < out_cap ? path_len : out_cap;
            memcpy(out_ptr, path_ptr, (size_t)n);
            return n;
        }
        if (too_small) {
            divisor = 1;
        }

        // Deterministic cache filename in /tmp/bf-mips keyed by path + mtime + size + divisor + orient + shape.
        uint64_t key = fnv1a64(path_ptr, (size_t)path_len, 14695981039346656037uLL);
        int64_t mt = (int64_t)st.st_mtimespec.tv_sec;
        int64_t sz = (int64_t)st.st_size;
        key = fnv1a64(&mt, sizeof(mt), key);
        key = fnv1a64(&sz, sizeof(sz), key);
        mkdir("/tmp/bf-mips", 0755);
        const char *shape_tag = circle ? "_c" : (rounded_sq ? "_r" : "");
        NSString *dstPath = [NSString stringWithFormat:@"/tmp/bf-mips/%016llx_d%u_o%u%s.png",
                             (unsigned long long)key, divisor, orient, shape_tag];

        struct stat dstSt;
        if (stat(dstPath.fileSystemRepresentation, &dstSt) == 0 && dstSt.st_size > 0) {
            CFRelease(src);
            const char *utf8 = dstPath.UTF8String;
            mip_memo_store(srcPath.fileSystemRepresentation, raw_divisor, &st, utf8, (uint64_t)w, (uint64_t)h);
            uint64_t n = strlen(utf8);
            if (n > out_cap) n = out_cap;
            memcpy(out_ptr, utf8, (size_t)n);
            return n;
        }

        CGImageRef cg = CGImageSourceCreateImageAtIndex(src, 0, NULL);
        CFRelease(src);
        if (!cg) {
            uint64_t n = path_len < out_cap ? path_len : out_cap;
            memcpy(out_ptr, path_ptr, (size_t)n);
            return n;
        }

        const size_t rawW = CGImageGetWidth(cg);
        const size_t rawH = CGImageGetHeight(cg);
        w = (orient >= 5 && orient <= 8) ? rawH : rawW;
        h = (orient >= 5 && orient <= 8) ? rawW : rawH;
        const size_t dw2 = w / divisor;
        const size_t dh2 = h / divisor;
        uint8_t *srcRgba = (uint8_t *)calloc(w * h, 4);
        if (!srcRgba) {
            CGImageRelease(cg);
            uint64_t n = path_len < out_cap ? path_len : out_cap;
            memcpy(out_ptr, path_ptr, (size_t)n);
            return n;
        }

        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGBitmapInfo bi = (CGBitmapInfo)(kCGBitmapByteOrder32Big | kCGImageAlphaPremultipliedLast);
        CGContextRef ctx = CGBitmapContextCreate(srcRgba, w, h, 8, w * 4, cs, bi);
        CGColorSpaceRelease(cs);
        if (!ctx) {
            free(srcRgba);
            CGImageRelease(cg);
            uint64_t n = path_len < out_cap ? path_len : out_cap;
            memcpy(out_ptr, path_ptr, (size_t)n);
            return n;
        }
        if (circle) {
            CGContextSetAllowsAntialiasing(ctx, true);
            CGContextSetShouldAntialias(ctx, true);
            CGContextAddEllipseInRect(ctx, CGRectMake(0.0, 0.0, (CGFloat)w, (CGFloat)h));
            CGContextClip(ctx);
        } else if (rounded_sq) {
            CGContextSetAllowsAntialiasing(ctx, true);
            CGContextSetShouldAntialias(ctx, true);
            CGFloat rad = fmin((CGFloat)rawW, (CGFloat)rawH) * 0.22;
            CGPathRef rp = CGPathCreateWithRoundedRect(CGRectMake(0.0, 0.0, (CGFloat)rawW, (CGFloat)rawH), rad, rad, NULL);
            if (rp) {
                CGContextAddPath(ctx, rp);
                CGContextClip(ctx);
                CGPathRelease(rp);
            }
        }
        // Apply EXIF orientation into the upright (w x h) CoreGraphics bitmap context.
        switch (orient) {
            case 2: CGContextTranslateCTM(ctx, (CGFloat)w, 0.0); CGContextScaleCTM(ctx, -1.0, 1.0); break;
            case 3: CGContextTranslateCTM(ctx, (CGFloat)w, (CGFloat)h); CGContextRotateCTM(ctx, M_PI); break;
            case 4: CGContextTranslateCTM(ctx, 0.0, (CGFloat)h); CGContextScaleCTM(ctx, 1.0, -1.0); break;
            case 5: CGContextTranslateCTM(ctx, (CGFloat)w, (CGFloat)h); CGContextRotateCTM(ctx, M_PI_2); CGContextScaleCTM(ctx, -1.0, 1.0); break;
            case 6: CGContextTranslateCTM(ctx, 0.0, (CGFloat)h); CGContextRotateCTM(ctx, -M_PI_2); break;
            case 7: CGContextTranslateCTM(ctx, (CGFloat)w, 0.0); CGContextRotateCTM(ctx, M_PI_2); CGContextScaleCTM(ctx, 1.0, -1.0); break;
            case 8: CGContextTranslateCTM(ctx, (CGFloat)w, 0.0); CGContextRotateCTM(ctx, M_PI_2); break;
            default: break;
        }
        CGContextSetBlendMode(ctx, kCGBlendModeCopy);
        CGContextDrawImage(ctx, CGRectMake(0, 0, rawW, rawH), cg);
        CGContextRelease(ctx);
        CGImageRelease(cg);

        if (divisor == 1) {
            bool ok1 = write_rgba_png(dstPath, srcRgba, w, h);
            free(srcRgba);
            const char *chosen = ok1 ? dstPath.UTF8String : srcPath.UTF8String;
            if (ok1) mip_memo_store(srcPath.fileSystemRepresentation, raw_divisor, &st, chosen, (uint64_t)w, (uint64_t)h);
            uint64_t n = strlen(chosen);
            if (n > out_cap) n = out_cap;
            memcpy(out_ptr, chosen, (size_t)n);
            return n;
        }

        // Convert premultiplied sRGB RGBA8 -> linear premultiplied float32 RGBA for Lanczos5 downscale.
        float *srcLin = (float *)malloc(w * h * 4 * sizeof(float));
        float *dstLin = (float *)malloc(dw2 * dh2 * 4 * sizeof(float));
        uint8_t *dstRgba = (uint8_t *)malloc(dw2 * dh2 * 4);
        bool ok = false;
        if (srcLin && dstLin && dstRgba) {
            const size_t nSrc = w * h;
            for (size_t i = 0; i < nSrc; i++) {
                const uint8_t *p = srcRgba + i * 4;
                const float a = (float)p[3] * (1.0f / 255.0f);
                float *q = srcLin + i * 4;
                if (a > 1e-5f) {
                    const float inv = 1.0f / (255.0f * a);
                    q[0] = srgb_to_lin(fminf(1.0f, (float)p[0] * inv)) * a;
                    q[1] = srgb_to_lin(fminf(1.0f, (float)p[1] * inv)) * a;
                    q[2] = srgb_to_lin(fminf(1.0f, (float)p[2] * inv)) * a;
                    q[3] = a;
                } else {
                    q[0] = q[1] = q[2] = q[3] = 0.0f;
                }
            }
            vImage_Buffer vSrc = { srcLin, (vImagePixelCount)h, (vImagePixelCount)w, w * 4 * sizeof(float) };
            vImage_Buffer vDst = { dstLin, (vImagePixelCount)dh2, (vImagePixelCount)dw2, dw2 * 4 * sizeof(float) };
            if (vImageScale_ARGBFFFF(&vSrc, &vDst, NULL, kvImageHighQualityResampling) == kvImageNoError) {
                const size_t nDst = dw2 * dh2;
                for (size_t i = 0; i < nDst; i++) {
                    const float *p = dstLin + i * 4;
                    const float a = fminf(1.0f, fmaxf(0.0f, p[3]));
                    uint8_t *q = dstRgba + i * 4;
                    if (a > 1e-5f) {
                        const float inv = 1.0f / a;
                        const float sr = lin_to_srgb(p[0] * inv) * a;
                        const float sg = lin_to_srgb(p[1] * inv) * a;
                        const float sb = lin_to_srgb(p[2] * inv) * a;
                        q[0] = (uint8_t)lroundf(fminf(1.0f, fmaxf(0.0f, sr)) * 255.0f);
                        q[1] = (uint8_t)lroundf(fminf(1.0f, fmaxf(0.0f, sg)) * 255.0f);
                        q[2] = (uint8_t)lroundf(fminf(1.0f, fmaxf(0.0f, sb)) * 255.0f);
                        q[3] = (uint8_t)lroundf(a * 255.0f);
                    } else {
                        q[0] = q[1] = q[2] = q[3] = 0;
                    }
                }
                ok = write_rgba_png(dstPath, dstRgba, dw2, dh2);
            }
        }
        free(srcRgba);
        free(srcLin);
        free(dstLin);
        free(dstRgba);

        const char *chosen = ok ? dstPath.UTF8String : srcPath.UTF8String;
        if (ok) mip_memo_store(srcPath.fileSystemRepresentation, raw_divisor, &st, chosen, (uint64_t)w, (uint64_t)h);
        uint64_t n = strlen(chosen);
        if (n > out_cap) n = out_cap;
        memcpy(out_ptr, chosen, (size_t)n);
        return n;
    }
}

static inline float cb_luma(const uint8_t *px) {
    return (0.2126f * px[0] + 0.7152f * px[1] + 0.0722f * px[2]) * (1.0f / 255.0f);
}

static inline float cb_chroma(const uint8_t *px) {
    uint8_t hi = px[0] > px[1] ? (px[0] > px[2] ? px[0] : px[2]) : (px[1] > px[2] ? px[1] : px[2]);
    uint8_t lo = px[0] < px[1] ? (px[0] < px[2] ? px[0] : px[2]) : (px[1] < px[2] ? px[1] : px[2]);
    return (float)(hi - lo) * (1.0f / 255.0f);
}

static inline bool cb_is_light_margin_px(const uint8_t *px) {
    // Pure white outer margin or neutral grey drop shadow (macOS window captures on white can drop
    // to ~#AEAEAE / luma 0.68 immediately under the window bottom edge with near-zero chroma).
    if (px[3] < 20) return true;
    return cb_luma(px) > 0.60f && cb_chroma(px) < 0.06f;
}

static inline bool cb_is_alpha_margin_px(const uint8_t *px) {
    return px[3] < 140;
}

// Detects an empty outer margin (transparent window shadow or uniform white surround around a framed
// window/picture) and writes normalized [x0, y0, x1, y1] into `out_rect` (len >= 4).
// Returns 1 if a real outer margin was trimmed, 0 if the image should remain full-bleed (0,0,1,1).
uint64_t bf_tweet_content_bounds(
    const uint8_t *path_ptr,
    uint64_t path_len,
    float *out_rect,
    uint64_t out_len
) {
    if (!out_rect || out_len < 4) return 0;
    out_rect[0] = 0.0f;
    out_rect[1] = 0.0f;
    out_rect[2] = 1.0f;
    out_rect[3] = 1.0f;
    if (!path_ptr || path_len == 0) return 0;

    @autoreleasepool {
        NSString *srcPath = [[NSString alloc] initWithBytes:path_ptr length:(NSUInteger)path_len encoding:NSUTF8StringEncoding];
        if (!srcPath) return 0;

        NSURL *srcUrl = [NSURL fileURLWithPath:srcPath];
        CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)srcUrl, NULL);
        if (!src) return 0;
        NSDictionary *props = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, 0, NULL));
        uint32_t orient = [props[(NSString *)kCGImagePropertyOrientation] unsignedIntValue];
        if (orient < 1 || orient > 8) orient = 1;
        CGImageRef cg = CGImageSourceCreateImageAtIndex(src, 0, NULL);
        CFRelease(src);
        if (!cg) return 0;

        const size_t rawW = CGImageGetWidth(cg);
        const size_t rawH = CGImageGetHeight(cg);
        const size_t fullW = (orient >= 5 && orient <= 8) ? rawH : rawW;
        const size_t fullH = (orient >= 5 && orient <= 8) ? rawW : rawH;
        if (fullW < 64 || fullH < 64) {
            CGImageRelease(cg);
            return 0;
        }

        // Downsample to at most 512px on the longest edge for fast, sub-millisecond border analysis.
        const size_t maxDim = 512;
        size_t sw = fullW, sh = fullH;
        if (fullW > maxDim || fullH > maxDim) {
            if (fullW >= fullH) {
                sw = maxDim;
                sh = (size_t)llround((double)fullH * (double)maxDim / (double)fullW);
            } else {
                sh = maxDim;
                sw = (size_t)llround((double)fullW * (double)maxDim / (double)fullH);
            }
        }
        if (sw < 32) sw = 32;
        if (sh < 32) sh = 32;

        uint8_t *rgba = (uint8_t *)calloc(sw * sh, 4);
        if (!rgba) {
            CGImageRelease(cg);
            return 0;
        }
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGBitmapInfo bi = (CGBitmapInfo)(kCGBitmapByteOrder32Big | kCGImageAlphaPremultipliedLast);
        CGContextRef ctx = CGBitmapContextCreate(rgba, sw, sh, 8, sw * 4, cs, bi);
        CGColorSpaceRelease(cs);
        if (!ctx) {
            free(rgba);
            CGImageRelease(cg);
            return 0;
        }
        CGContextSetInterpolationQuality(ctx, kCGInterpolationMedium);
        switch (orient) {
            case 2: CGContextTranslateCTM(ctx, (CGFloat)sw, 0.0); CGContextScaleCTM(ctx, -1.0, 1.0); break;
            case 3: CGContextTranslateCTM(ctx, (CGFloat)sw, (CGFloat)sh); CGContextRotateCTM(ctx, M_PI); break;
            case 4: CGContextTranslateCTM(ctx, 0.0, (CGFloat)sh); CGContextScaleCTM(ctx, 1.0, -1.0); break;
            case 5: CGContextTranslateCTM(ctx, (CGFloat)sw, (CGFloat)sh); CGContextRotateCTM(ctx, M_PI_2); CGContextScaleCTM(ctx, -1.0, 1.0); break;
            case 6: CGContextTranslateCTM(ctx, 0.0, (CGFloat)sh); CGContextRotateCTM(ctx, -M_PI_2); break;
            case 7: CGContextTranslateCTM(ctx, (CGFloat)sw, 0.0); CGContextRotateCTM(ctx, M_PI_2); CGContextScaleCTM(ctx, 1.0, -1.0); break;
            case 8: CGContextTranslateCTM(ctx, 0.0, (CGFloat)sh); CGContextRotateCTM(ctx, M_PI_2); break;
            default: break;
        }
        CGContextSetBlendMode(ctx, kCGBlendModeCopy);
        const CGFloat drawW = (orient >= 5 && orient <= 8) ? (CGFloat)sh : (CGFloat)sw;
        const CGFloat drawH = (orient >= 5 && orient <= 8) ? (CGFloat)sw : (CGFloat)sh;
        CGContextDrawImage(ctx, CGRectMake(0, 0, drawW, drawH), cg);
        CGContextRelease(ctx);
        CGImageRelease(cg);

        // Inspect all 4 corners to classify empty outer surround:
        //   Mode 1: transparent outer surround (PNG window capture with shadow)
        //   Mode 2: uniform near-white outer surround (JPEG/PNG window capture on white paper)
        const uint8_t *c0 = rgba + (0 * sw + 0) * 4;
        const uint8_t *c1 = rgba + (0 * sw + (sw - 1)) * 4;
        const uint8_t *c2 = rgba + ((sh - 1) * sw + 0) * 4;
        const uint8_t *c3 = rgba + ((sh - 1) * sw + (sw - 1)) * 4;

        bool alpha_mode = (c0[3] < 20 && c1[3] < 20 && c2[3] < 20 && c3[3] < 20);
        bool white_mode = !alpha_mode &&
            (c0[3] > 240 && c1[3] > 240 && c2[3] > 240 && c3[3] > 240) &&
            (cb_luma(c0) > 0.94f && cb_chroma(c0) < 0.04f) &&
            (cb_luma(c1) > 0.94f && cb_chroma(c1) < 0.04f) &&
            (cb_luma(c2) > 0.94f && cb_chroma(c2) < 0.04f) &&
            (cb_luma(c3) > 0.94f && cb_chroma(c3) < 0.04f);

        if (!alpha_mode && !white_mode) {
            free(rgba);
            return 0;
        }

        // Scan inward from each edge while >= 96% of pixels along the row/column are empty margin.
        size_t y0 = 0, y1 = sh, x0 = 0, x1 = sw;
        const size_t maxTrimY = sh / 4;
        const size_t maxTrimX = sw / 4;

        while (y0 < maxTrimY) {
            size_t nonMargin = 0;
            for (size_t x = 0; x < sw; x++) {
                const uint8_t *p = rgba + (y0 * sw + x) * 4;
                if (!(alpha_mode ? cb_is_alpha_margin_px(p) : cb_is_light_margin_px(p))) nonMargin++;
            }
            if (nonMargin * 25 >= sw) break; // >= 4% content pixels
            y0++;
        }
        while (y1 > sh - maxTrimY && y1 > y0 + 16) {
            size_t nonMargin = 0;
            const size_t ry = y1 - 1;
            for (size_t x = 0; x < sw; x++) {
                const uint8_t *p = rgba + (ry * sw + x) * 4;
                if (!(alpha_mode ? cb_is_alpha_margin_px(p) : cb_is_light_margin_px(p))) nonMargin++;
            }
            if (nonMargin * 25 >= sw) break;
            y1--;
        }
        while (x0 < maxTrimX) {
            size_t nonMargin = 0;
            for (size_t y = y0; y < y1; y++) {
                const uint8_t *p = rgba + (y * sw + x0) * 4;
                if (!(alpha_mode ? cb_is_alpha_margin_px(p) : cb_is_light_margin_px(p))) nonMargin++;
            }
            if (nonMargin * 25 >= (y1 - y0)) break;
            x0++;
        }
        while (x1 > sw - maxTrimX && x1 > x0 + 16) {
            size_t nonMargin = 0;
            const size_t rx = x1 - 1;
            for (size_t y = y0; y < y1; y++) {
                const uint8_t *p = rgba + (y * sw + rx) * 4;
                if (!(alpha_mode ? cb_is_alpha_margin_px(p) : cb_is_light_margin_px(p))) nonMargin++;
            }
            if (nonMargin * 25 >= (y1 - y0)) break;
            x1--;
        }

        // For white-surround mode, require a real framed boundary (solid window/photo edge, NOT text
        // sitting directly on white paper) by confirming high content density just inside all 4 edges.
        bool valid = false;
        const size_t bw = (x1 > x0) ? (x1 - x0) : 0;
        const size_t bh = (y1 > y0) ? (y1 - y0) : 0;
        const bool meaningful_trim = (x0 >= sw / 60 || (sw - x1) >= sw / 60 || y0 >= sh / 60 || (sh - y1) >= sh / 60);
        if (meaningful_trim && bw * 10 >= sw * 5 && bh * 10 >= sh * 5) {
            if (alpha_mode) {
                valid = true;
            } else {
                // Sample a 3-pixel band just inside each trimmed edge across the middle 70% of the span.
                size_t mx0 = x0 + bw * 15 / 100;
                size_t mx1 = x1 - bw * 15 / 100;
                size_t my0 = y0 + bh * 15 / 100;
                size_t my1 = y1 - bh * 15 / 100;
                size_t topHits = 0, botHits = 0, leftHits = 0, rightHits = 0;
                size_t spanX = (mx1 > mx0) ? (mx1 - mx0) : 1;
                size_t spanY = (my1 > my0) ? (my1 - my0) : 1;
                for (size_t x = mx0; x < mx1; x++) {
                    size_t ty = (y0 + 3 < y1) ? (y0 + 3) : y0;
                    size_t by = (y1 >= y0 + 4) ? (y1 - 4) : (y1 - 1);
                    if (!cb_is_light_margin_px(rgba + (ty * sw + x) * 4)) topHits++;
                    if (!cb_is_light_margin_px(rgba + (by * sw + x) * 4)) botHits++;
                }
                for (size_t y = my0; y < my1; y++) {
                    size_t lx = (x0 + 3 < x1) ? (x0 + 3) : x0;
                    size_t rx = (x1 >= x0 + 4) ? (x1 - 4) : (x1 - 1);
                    if (!cb_is_light_margin_px(rgba + (y * sw + lx) * 4)) leftHits++;
                    if (!cb_is_light_margin_px(rgba + (y * sw + rx) * 4)) rightHits++;
                }
                if (topHits * 10 >= spanX * 5 && botHits * 10 >= spanX * 5 &&
                    leftHits * 10 >= spanY * 5 && rightHits * 10 >= spanY * 5) {
                    valid = true;
                }
            }
        }

        free(rgba);
        if (!valid) return 0;

        // Inset by 1 downsampled pixel on each trimmed edge to clear any residual anti-aliased fringe.
        float fx0 = (x0 > 0) ? ((float)(x0 + 1) / (float)sw) : 0.0f;
        float fy0 = (y0 > 0) ? ((float)(y0 + 1) / (float)sh) : 0.0f;
        float fx1 = (x1 < sw) ? ((float)(x1 - 1) / (float)sw) : 1.0f;
        float fy1 = (y1 < sh) ? ((float)(y1 - 1) / (float)sh) : 1.0f;
        if (fx1 - fx0 < 0.4f || fy1 - fy0 < 0.4f) return 0;
        out_rect[0] = fx0;
        out_rect[1] = fy0;
        out_rect[2] = fx1;
        out_rect[3] = fy1;
        return 1;
    }
}
