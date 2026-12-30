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
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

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
        uint64_t n = strlen(chosen);
        if (n > out_cap) n = out_cap;
        memcpy(out_ptr, chosen, (size_t)n);
        return n;
    }
}
