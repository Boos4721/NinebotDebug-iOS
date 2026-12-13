/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef NINEBOT_TFT_QEMU_H
#define NINEBOT_TFT_QEMU_H

#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>

#define TFT_LCD_WIDTH 854
#define TFT_LCD_HEIGHT 480
#define TFT_LCD_BYTES (TFT_LCD_WIDTH * TFT_LCD_HEIGHT * 4)

enum {
    TFT_VM_IDLE,
    TFT_VM_STARTING,
    TFT_VM_RUNNING,
    TFT_VM_FAILED,
};

// The input is copied before this function returns. Each image includes its length header.
int tft_vm_start(const uint8_t *xip, size_t xip_size, const uint8_t *data, size_t data_size, bool play_intro);
void tft_vm_stop(void);
int tft_vm_state(void);
// Copies the latest opaque BGRA frame. Pass the last delivered sequence to avoid repeat copies.
uint64_t tft_vm_frame(uint64_t sequence, uint8_t *pixels, size_t size, int *width, int *height);

#endif
