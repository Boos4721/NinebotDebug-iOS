/* SPDX-License-Identifier: GPL-2.0-or-later */
#include "tft_qemu.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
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

int main(int argc, char *argv[])
{
    assert(argc == 4);
    size_t nx, nd;
    uint8_t *xip = read_image(argv[1], &nx), *data = read_image(argv[2], &nd);
    uint8_t *frame = malloc(TFT_LCD_BYTES);
    assert(frame && tft_vm_state() == TFT_VM_IDLE);
    assert(!tft_vm_set(0x6fe56c44, 600));
    assert(!tft_vm_press(0x2b66a67a, 2));
    assert(!tft_vm_text(0x3c215092, "Test"));
    assert(tft_vm_start(NULL, nx, data, nd, false) != 0);
    assert(tft_vm_start(xip, nx - 1, data, nd, false) != 0);
    assert(tft_vm_start(xip, nx, data, nd - 1, false) != 0);
    uint64_t last = 0;
    for (unsigned boot = 0; boot < 2; ++boot) {
        fprintf(stderr, "Boot %u\n", boot + 1);
        assert(tft_vm_start(xip, nx, data, nd, false) == 0);
        int frames = 0;
        bool dashboard = false;
        for (unsigned tick = 0; tick < 1200; ++tick) {
            usleep(100000);
            int w = 0, h = 0;
            assert(tft_vm_state() != TFT_VM_FAILED);
            assert(tft_vm_frame(0, frame, 4, &w, &h) == 0);
            uint64_t seq = tft_vm_frame(last, frame, TFT_LCD_BYTES, &w, &h);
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
                    (tick + 1) / 10.0, (unsigned long long)seq, w, h, left, navigation, center, dashboard);
            if (!dashboard) continue;
            FILE *f = fopen(argv[3], "wb");
            assert(f && fwrite(frame, 1, TFT_LCD_BYTES, f) == TFT_LCD_BYTES);
            fclose(f);
            break;
        }
        fprintf(stderr, "distinct frames=%d\n", frames);
        assert(dashboard);
        assert(!tft_vm_press(0x2b66a67a, 6));
        assert(!tft_vm_press(0x16875240, 0));
        assert(!tft_vm_press(0, 1));
        assert(!tft_vm_text(0xab8a0cc5, "01234567890123456789"));
        assert(!tft_vm_text(0x3c215092, NULL));
        assert(!tft_vm_text(0, "unknown"));
        assert(!tft_vm_set(0, 1));
        assert(tft_vm_text(0x3c215092, "Test"));
        assert(tft_vm_set(0x6fe56c44, 600));
        for (int i = 0; i < 12; ++i) assert(tft_vm_press(0x2b66a67a, 2));
        assert(!tft_vm_press(0x2b66a67a, 2));
        tft_vm_cancel_presses();
        assert(tft_vm_press(0x2b66a67a, 1));
        tft_vm_stop();
        assert(tft_vm_state() == TFT_VM_IDLE);
        assert(!tft_vm_press(0x2b66a67a, 1));
        int width, height;
        assert(!tft_vm_frame(0, frame, TFT_LCD_BYTES, &width, &height));
    }
    free(frame);
    free(xip);
    free(data);
    return 0;
}
