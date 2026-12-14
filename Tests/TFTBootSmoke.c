/* SPDX-License-Identifier: GPL-2.0-or-later */
#include "tft_qemu.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static uint8_t *read_image(const char *path, size_t *size)
{
    FILE *f = fopen(path, "rb");
    assert(f);
    fseek(f, 0, SEEK_END);
    *size = ftell(f);
    rewind(f);
    uint8_t *image = malloc(*size);
    assert(image && fread(image, 1, *size, f) == *size);
    fclose(f);
    return image;
}

typedef struct { int x, y, width, height; } Region;

static bool update_region(Region region, uint8_t *previous, const uint8_t *pixels)
{
    size_t bytes = region.width * 4;
    bool changed = false;
    for (int y = 0; y < region.height; ++y) {
        const uint8_t *row = pixels + ((region.y + y) * TFT_LCD_WIDTH + region.x) * 4;
        changed |= memcmp(previous, row, bytes) != 0;
        memcpy(previous, row, bytes);
        previous += bytes;
    }
    return changed;
}

static void exercise_key(TFTBackend vm, uint8_t *pixels, uint64_t *last)
{
    enum { WIDTH = 220, HEIGHT = 240 };
    const Region menu = {0, 110, WIDTH, HEIGHT};
    uint8_t previous[WIDTH * HEIGHT * 4] = {0};
    update_region(menu, previous, pixels);
    assert(vm.press(0x2b66a67a, 2));
    uint64_t start = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    for (;;) {
        int width, height;
        uint64_t sequence = vm.frame(*last, pixels, TFT_LCD_BYTES, &width, &height);
        assert(vm.state() == TFT_VM_RUNNING &&
               clock_gettime_nsec_np(CLOCK_MONOTONIC) - start < 60000000000ULL);
        if (sequence) {
            assert(sequence > *last && width == TFT_LCD_WIDTH && height == TFT_LCD_HEIGHT);
            *last = sequence;
            if (update_region(menu, previous, pixels)) {
                fprintf(stderr, "down key response: %.2fs\n",
                        (clock_gettime_nsec_np(CLOCK_MONOTONIC) - start) / 1e9);
                return;
            }
        }
        usleep(20000);
    }
}

static void exercise_display(TFTBackend vm, uint8_t *pixels, uint64_t *last)
{
    // Require a visible response before timing the sweep. The first complete
    // dashboard may arrive before the guest starts consuming speed changes.
    enum { WIDTH = 250, HEIGHT = 115 };
    const Region speed = {300, 205, WIDTH, HEIGHT};
    uint8_t previous[WIDTH * HEIGHT * 4] = {0};
    update_region(speed, previous, pixels);
    assert(vm.set(0x17b28d98, 0));
    assert(vm.set(0x6fe56c44, 610));
    assert(vm.set(0x8ced06ad, 610));
    uint64_t start = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    uint64_t cpu = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID);
    unsigned frames = 0, dial = 0, step = 0;
    bool ready = false;
    for (;;) {
        uint64_t elapsed = clock_gettime_nsec_np(CLOCK_MONOTONIC) - start;
        if (ready && elapsed >= 10000000000ULL) break;
        assert(elapsed < 60000000000ULL && vm.state() == TFT_VM_RUNNING);
        if (ready && elapsed >= step * 190000000ULL) {
            assert(vm.set(0x6fe56c44, ++step * 10));
            assert(vm.set(0x8ced06ad, step * 10));
        }
        int w, h;
        uint64_t seq = vm.frame(*last, pixels, TFT_LCD_BYTES, &w, &h);
        if (seq) {
            assert(seq > *last && w == TFT_LCD_WIDTH && h == TFT_LCD_HEIGHT);
            *last = seq;
            bool changed = update_region(speed, previous, pixels);
            if (ready) {
                ++frames;
                if (changed) ++dial;
            } else if (changed) {
                fprintf(stderr, "first dial response: %.2fs, %.2fs CPU\n", elapsed / 1e9,
                        (clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - cpu) / 1e9);
                ready = true;
                start = clock_gettime_nsec_np(CLOCK_MONOTONIC);
                cpu = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID);
            }
        }
        usleep(20000);
    }
    fprintf(stderr, "10s speed sweep: %u changed frames, %u dial changes, %.2fs CPU\n",
            frames, dial, (clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - cpu) / 1e9);
    assert(dial > 0 && vm.state() == TFT_VM_RUNNING);
}

int main(int argc, char *argv[])
{
    assert(argc == 5);
    const bool alternate = !strcmp(argv[4], "switch");
    assert(alternate || !strcmp(argv[4], "jit") || !strcmp(argv[4], "tci"));
    size_t nx, nd;
    uint8_t *xip = read_image(argv[1], &nx), *data = read_image(argv[2], &nd);
    uint8_t *frame = malloc(TFT_LCD_BYTES);
    assert(frame);
    for (unsigned boot = 0; boot < (alternate ? 3 : 2); ++boot) {
        bool jit = alternate ? boot == 1 : !strcmp(argv[4], "jit");
        const TFTBackend vm = jit ? tft_vm_jit : tft_vm_tci;
        assert(vm.state() == TFT_VM_IDLE);
        assert(!vm.set(0x6fe56c44, 600));
        assert(!vm.press(0x2b66a67a, 2));
        assert(!vm.text(0x3c215092, "Test"));
        assert(vm.start(NULL, nx, data, nd, false) == -1);
        assert(vm.start(xip, nx - 1, data, nd, false) == -1);
        assert(vm.start(xip, nx, data, nd - 1, false) == -1);
        uint64_t last = 0;
        fprintf(stderr, "%s boot %u\n", jit ? "jit" : "tci", boot + 1);
        uint64_t start = clock_gettime_nsec_np(CLOCK_MONOTONIC);
        uint64_t cpu = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID);
        assert(vm.start(xip, nx, data, nd, false) == 0);
        int frames = 0;
        bool dashboard = false;
        for (unsigned tick = 0; tick < 2400; ++tick) {
            usleep(100000);
            int w = 0, h = 0;
            assert(vm.state() != TFT_VM_FAILED);
            assert(vm.frame(0, frame, 4, &w, &h) == 0);
            uint64_t seq = vm.frame(last, frame, TFT_LCD_BYTES, &w, &h);
            if (!seq) continue;
            assert(seq > last && w > 0 && w <= TFT_LCD_WIDTH && h > 0 && h <= TFT_LCD_HEIGHT);
            last = seq;
            ++frames;
            assert(w == TFT_LCD_WIDTH && h == TFT_LCD_HEIGHT);
            unsigned left = 0, right = 0, center = 0, top = 0, bottom = 0, navigation = 0;
            for (int y = 0; y < h; y += 3) {
                for (int x = 0; x < w; x += 3) {
                    const uint8_t *p = frame + 4 * (y * w + x);
                    if (p[0] <= 128 && p[1] <= 128 && p[2] <= 128) continue;
                    if (y < 60) ++top;
                    if (y >= 420) ++bottom;
                    if (y >= 370 && y < 420) ++navigation;
                    if (y >= 120 && y < 340 && x < 220) ++left;
                    if (y >= 120 && y < 340 && x >= 634) ++right;
                    if (y >= 110 && y < 370 && x >= 240 && x < 614) ++center;
                }
            }
            /* Custom dashboards may pair a sparse left menu with a navigation
             * strip above the status bar instead of the stock trip counters. */
            bool left_panel = left > 150 || (left > 60 && navigation > 250);
            dashboard = left_panel && right > 150 && top > 150 && bottom > 400 && center > 250;
            fprintf(stderr, "t=%.1fs seq=%llu %dx%d left=%u nav=%u center=%u dashboard=%d\n",
                    (clock_gettime_nsec_np(CLOCK_MONOTONIC) - start) / 1e9,
                    (unsigned long long)seq, w, h, left, navigation, center, dashboard);
            if (!dashboard) continue;
            FILE *f = fopen(argv[3], "wb");
            assert(f && fwrite(frame, 1, TFT_LCD_BYTES, f) == TFT_LCD_BYTES);
            fclose(f);
            break;
        }
        fprintf(stderr, "distinct frames=%d, CPU=%.2fs\n", frames,
                (clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - cpu) / 1e9);
        assert(dashboard);
        if (!boot || alternate) {
            exercise_display(vm, frame, &last);
        }
        /* A rendered key-down can still occupy a slot until its key-up.
         * Test queue capacity on a separate boot with no previous presses. */
        if (boot == 0) {
            for (int i = 0; i < 12; ++i) assert(vm.press(0x2b66a67a, 2));
            assert(!vm.press(0x2b66a67a, 2));
            vm.cancel_presses();
            assert(vm.press(0x2b66a67a, 1));
        } else {
            exercise_key(vm, frame, &last);
        }
        assert(!vm.press(0x2b66a67a, 6));
        assert(!vm.press(0x16875240, 0));
        assert(!vm.press(0, 1));
        assert(!vm.text(0xab8a0cc5, "01234567890123456789"));
        assert(!vm.text(0x3c215092, NULL));
        assert(!vm.text(0, "unknown"));
        assert(!vm.set(0, 1));
        assert(vm.text(0x3c215092, "Test"));
        assert(vm.set(0x6fe56c44, 600));
        vm.stop();
        assert(vm.state() == TFT_VM_IDLE);
        assert(!vm.press(0x2b66a67a, 1));
        int width, height;
        assert(!vm.frame(0, frame, TFT_LCD_BYTES, &width, &height));
    }
    free(frame);
    free(xip);
    free(data);
    return 0;
}
