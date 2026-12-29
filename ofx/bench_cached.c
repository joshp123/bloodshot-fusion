#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

typedef uint64_t (*fn_open)(const uint8_t*, size_t, const uint8_t*, size_t, const uint8_t*, size_t, const uint8_t*, size_t, uint32_t, uint32_t);
typedef int32_t (*fn_render)(uint64_t, const uint8_t*, size_t, uint8_t*, size_t);
typedef int32_t (*fn_close)(uint64_t);
typedef int32_t (*fn_enter)(void);

static double now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1000.0 + ts.tv_nsec / 1e6;
}

int main(int argc, char** argv) {
    if (argc < 5) {
        fprintf(stderr, "usage: %s <dylib> <posts_dir> <fonts_dir> <url> [backdrop_img]\n", argv[0]);
        return 1;
    }
    const char* dylib = argv[1];
    const char* posts = argv[2];
    const char* fonts = argv[3];
    const char* url = argv[4];
    const char* backdrop = (argc >= 6) ? argv[5] : "";

    void* dl = dlopen(dylib, RTLD_NOW);
    if (!dl) { fprintf(stderr, "dlopen: %s\n", dlerror()); return 1; }
    fn_open f_open = (fn_open)dlsym(dl, "bf_tweet_open");
    fn_render f_render = (fn_render)dlsym(dl, "bf_tweet_render");
    fn_close f_close = (fn_close)dlsym(dl, "bf_tweet_close");
    fn_enter f_enter = (fn_enter)dlsym(dl, "blood_thread_enter");
    if (f_enter) f_enter();

    const uint32_t W = 3840, H = 2160;
    const size_t N = (size_t)W * H * 4;
    uint8_t* buf = (uint8_t*)malloc(N);

    double t0 = now_ms();
    uint64_t h = f_open((const uint8_t*)posts, strlen(posts),
                        (const uint8_t*)fonts, strlen(fonts),
                        (const uint8_t*)url, strlen(url),
                        (const uint8_t*)backdrop, strlen(backdrop), W, H);
    double t1 = now_ms();
    printf("open (4K, resident SceneReader): %.2f ms (handle=%llu)\n", t1 - t0, (unsigned long long)h);
    if (!h) return 2;

    for (int i = 0; i < 12; i++) {
        char ctrl[512];
        double scroll = i / 11.0;
        double text_sz = (i >= 6) ? 48.0 : 40.0;
        double box_w = (i >= 9) ? 920.0 : 1360.0;
        snprintf(ctrl, sizeof(ctrl),
            "url=%s\nbox_width=%.1f\ntext_size=%.1f\nmax_height=846\npos_x=0\npos_y=-90\n"
            "corners=18\nbackdrop=%s\nbackdrop_image=%s\ninclude_quoted_tweet=true\n"
            "include_picture=true\ninclude_community_note=true\nshow_view_metrics=true\nscroll=%.4f\n",
            url, box_w, text_sz, (backdrop[0] ? "image" : "clear"), backdrop, scroll);
        double a = now_ms();
        int rc = f_render(h, (const uint8_t*)ctrl, strlen(ctrl), buf, N);
        double b = now_ms();
        printf("frame %2d (box=%.0f text=%.0f scroll=%.2f): %.2f ms (rc=%d, px0=%u,%u,%u,%u)\n",
               i, box_w, text_sz, scroll, b - a, rc, buf[0], buf[1], buf[2], buf[3]);
    }
    f_close(h);
    free(buf);
    return 0;
}
