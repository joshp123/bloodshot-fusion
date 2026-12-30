// Native macOS Vision OCR for Bloodshot Fusion (`bf_tweet_ocr_image`).
// Reads an image via ImageIO (honouring EXIF orientation), runs VNRecognizeTextRequest
// (.accurate, language correction off, en-US + zh-Hans), caches JSON atomically in
// `/tmp/bf-ocr/<hash>.json` (or honours an adjacent `<image>.ocr.json` override), and returns
// normalized top-left 0..1 line and word bounding boxes to Blood.

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <Vision/Vision.h>

#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static uint64_t ocr_fnv1a64(const void *data, size_t len, uint64_t seed) {
    const uint8_t *p = (const uint8_t *)data;
    uint64_t h = seed;
    for (size_t i = 0; i < len; i++) {
        h ^= (uint64_t)p[i];
        h *= 1099511628211uLL;
    }
    return h;
}

static inline double ocr_r4(double v) {
    return floor(v * 10000.0 + 0.5) / 10000.0;
}

static NSDictionary *ocr_box_dict(CGRect r) {
    double x = ocr_r4(CGRectGetMinX(r));
    double y = ocr_r4(1.0 - CGRectGetMaxY(r));
    double w = ocr_r4(CGRectGetWidth(r));
    double h = ocr_r4(CGRectGetHeight(r));
    if (x < 0.0) x = 0.0;
    if (y < 0.0) y = 0.0;
    if (w < 0.0) w = 0.0;
    if (h < 0.0) h = 0.0;
    return @{ @"x": @(x), @"y": @(y), @"w": @(w), @"h": @(h) };
}

static bool ocr_is_cjk(unichar ch) {
    return (ch >= 0x4E00 && ch <= 0x9FFF) ||
           (ch >= 0x3400 && ch <= 0x4DBF) ||
           (ch >= 0x3040 && ch <= 0x30FF) ||
           (ch >= 0xAC00 && ch <= 0xD7AF);
}

static NSData *ocr_run_vision(NSString *srcPath) {
    NSURL *srcUrl = [NSURL fileURLWithPath:srcPath];
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)srcUrl, NULL);
    if (!src) return nil;

    NSDictionary *props = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, 0, NULL));
    uint32_t rawOrient = [props[(NSString *)kCGImagePropertyOrientation] unsignedIntValue];
    CGImagePropertyOrientation orient = (rawOrient >= 1 && rawOrient <= 8)
        ? (CGImagePropertyOrientation)rawOrient
        : kCGImagePropertyOrientationUp;

    CGImageRef cg = CGImageSourceCreateImageAtIndex(src, 0, NULL);
    CFRelease(src);
    if (!cg) return nil;

    VNRecognizeTextRequest *req = [[VNRecognizeTextRequest alloc] init];
    req.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
    req.usesLanguageCorrection = YES;
    req.automaticallyDetectsLanguage = YES;
    req.minimumTextHeight = 0.004f;
    req.recognitionLanguages = @[ @"en-US", @"zh-Hans" ];

    VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCGImage:cg
                                                                        orientation:orient
                                                                            options:@{}];
    NSError *err = nil;
    BOOL ok = [handler performRequests:@[ req ] error:&err];
    if (!ok) {
        req.usesCPUOnly = YES;
        err = nil;
        ok = [handler performRequests:@[ req ] error:&err];
    }
    CGImageRelease(cg);
    if (!ok) return nil;

    NSMutableArray<NSDictionary *> *lines = [NSMutableArray new];
    for (VNRecognizedTextObservation *obs in req.results) {
        VNRecognizedText *cand = [obs topCandidates:1].firstObject;
        if (!cand) continue;
        NSString *s = cand.string;
        if (s.length == 0) continue;

        NSMutableArray<NSDictionary *> *words = [NSMutableArray new];
        NSUInteger len = s.length;
        NSUInteger k = 0;
        while (k < len) {
            unichar ch = [s characterAtIndex:k];
            if (ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r') {
                k++;
                continue;
            }
            if (ocr_is_cjk(ch)) {
                NSRange rng = [s rangeOfComposedCharacterSequenceAtIndex:k];
                NSError *bErr = nil;
                VNRectangleObservation *bb = [cand boundingBoxForRange:rng error:&bErr];
                if (bb) {
                    [words addObject:@{
                        @"text": [s substringWithRange:rng],
                        @"box": ocr_box_dict(bb.boundingBox),
                    }];
                }
                k = NSMaxRange(rng);
                continue;
            }
            NSUInteger e = k;
            while (e < len) {
                unichar c2 = [s characterAtIndex:e];
                if (c2 == ' ' || c2 == '\t' || c2 == '\n' || c2 == '\r' || ocr_is_cjk(c2)) break;
                e++;
            }
            NSRange rng = NSMakeRange(k, e - k);
            NSError *bErr = nil;
            VNRectangleObservation *bb = [cand boundingBoxForRange:rng error:&bErr];
            if (bb) {
                [words addObject:@{
                    @"text": [s substringWithRange:rng],
                    @"box": ocr_box_dict(bb.boundingBox),
                }];
            }
            k = e;
        }

        [lines addObject:@{
            @"text": s,
            @"conf": @(ocr_r4((double)cand.confidence)),
            @"box": ocr_box_dict(obs.boundingBox),
            @"words": words,
        }];
    }

    // Sort lines top-to-bottom, then left-to-right for deterministic reading order.
    [lines sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        double ay = [a[@"box"][@"y"] doubleValue];
        double by = [b[@"box"][@"y"] doubleValue];
        if (fabs(ay - by) > 0.006) return ay < by ? NSOrderedAscending : NSOrderedDescending;
        double ax = [a[@"box"][@"x"] doubleValue];
        double bx = [b[@"box"][@"x"] doubleValue];
        if (ax < bx) return NSOrderedAscending;
        if (ax > bx) return NSOrderedDescending;
        return NSOrderedSame;
    }];

    NSDictionary *doc = @{ @"lines": lines };
    NSError *jErr = nil;
    return [NSJSONSerialization dataWithJSONObject:doc options:NSJSONWritingSortedKeys error:&jErr];
}

// Runs or loads cached Vision OCR JSON for `path_ptr[0..path_len]`.
// 2-pass buffer contract: pass `out_cap == 0` to query required byte length, then pass a buffer
// of at least that length to copy the UTF-8 JSON bytes out. Returns 0 on failure.
uint64_t bf_tweet_ocr_image(
    const uint8_t *path_ptr,
    uint64_t path_len,
    uint8_t *out_ptr,
    uint64_t out_cap
) {
    if (!path_ptr || path_len == 0) return 0;

    @autoreleasepool {
        NSString *srcPath = [[NSString alloc] initWithBytes:path_ptr
                                                     length:(NSUInteger)path_len
                                                   encoding:NSUTF8StringEncoding];
        if (!srcPath) return 0;

        // 1. Hand-editable sidecar override `<image>.ocr.json` if present next to the image.
        NSString *sidecar = [srcPath stringByAppendingString:@".ocr.json"];
        NSData *json = [NSData dataWithContentsOfFile:sidecar];

        if (!json) {
            struct stat st;
            if (stat(srcPath.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode)) {
                return 0;
            }
            uint64_t key = ocr_fnv1a64(path_ptr, (size_t)path_len, 14695981039346656037uLL);
            int64_t mt = (int64_t)st.st_mtimespec.tv_sec;
            int64_t sz = (int64_t)st.st_size;
            key = ocr_fnv1a64(&mt, sizeof(mt), key);
            key = ocr_fnv1a64(&sz, sizeof(sz), key);
            mkdir("/tmp/bf-ocr", 0755);
            NSString *cachePath = [NSString stringWithFormat:@"/tmp/bf-ocr/%016llx_v2.json",
                                   (unsigned long long)key];

            json = [NSData dataWithContentsOfFile:cachePath];
            if (!json) {
                json = ocr_run_vision(srcPath);
                if (!json) return 0;
                NSString *tmpPath = [cachePath stringByAppendingFormat:@".tmp.%d", getpid()];
                if ([json writeToFile:tmpPath atomically:NO]) {
                    rename(tmpPath.fileSystemRepresentation, cachePath.fileSystemRepresentation);
                } else {
                    unlink(tmpPath.fileSystemRepresentation);
                }
            }
        }

        uint64_t len = (uint64_t)json.length;
        if (out_ptr && out_cap > 0) {
            uint64_t n = len < out_cap ? len : out_cap;
            memcpy(out_ptr, json.bytes, (size_t)n);
        }
        return len;
    }
}
