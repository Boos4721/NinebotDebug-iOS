/* SPDX-License-Identifier: GPL-2.0-or-later */
#include "qemu/osdep.h"
#include "qemu/bswap.h"
#include "qemu/main-loop.h"
#include "qemu/rcu.h"
#include "system/system.h"
#include "system/runstate.h"
#include "exec/tb-flush.h"
#include "hw/arm/tft_board.h"
#include "hw/arm/tft_qemu.h"

typedef struct {
    uint8_t *xip, *data;
    size_t xip_size, data_size;
    bool play_intro;
} BootImages;

/* QEMU's module registry and CPU threads are process-wide. Keep one paused
 * machine between sessions. Only the main loop performs transitions. */
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static BootImages pending;
static QEMUBH *control;
static bool started, terminated;
static int state;
static uint64_t generation, active_generation;
static uint32_t screens[2][TFT_LCD_WIDTH * TFT_LCD_HEIGHT];
static unsigned front;
static uint64_t sequence;

static void free_images(BootImages *images)
{
    free(images->xip);
    free(images->data);
    *images = (BootImages){0};
}

static void transition(void *opaque)
{
    static bool loaded;
    pthread_mutex_lock(&lock);
    BootImages images = pending;
    pending = (BootImages){0};
    uint64_t request = generation;
    pthread_mutex_unlock(&lock);

    if (loaded) {
        vm_stop(RUN_STATE_PAUSED);
        tb_flush__exclusive_or_serial();
        tft_board_clear();
        qemu_system_reset(SHUTDOWN_CAUSE_HOST_QMP_SYSTEM_RESET);
        loaded = false;
    }
    if (!images.xip) return;
    loaded = tft_board_boot(images.xip, images.xip_size, images.data, images.data_size, images.play_intro);
    free_images(&images);
    pthread_mutex_lock(&lock);
    bool launch = request == generation && loaded;
    if (request == generation && !loaded) state = TFT_VM_FAILED;
    active_generation = request;
    pthread_mutex_unlock(&lock);
    if (launch) vm_start();
}

static void *run_machine(void *opaque)
{
    const char *options[] = {
        "NinebotTFTQEMU", "-M", "bes2600", "-accel", "tcg,thread=single,tb-size=16,split-wx=off",
        "-display", "none", "-serial", "null", "-monitor", "none", "-nodefaults",
        "-no-user-config", "-no-shutdown", "-S", NULL
    };
    char *args[ARRAY_SIZE(options)] = {0};
    for (size_t i = 0; options[i]; ++i) args[i] = g_strdup(options[i]);
    pthread_setname_np("TFT QEMU");
    rcu_register_thread();
    qemu_init(ARRAY_SIZE(args) - 1, args);
    pthread_mutex_lock(&lock);
    control = qemu_bh_new(transition, NULL);
    if (pending.xip) qemu_bh_schedule(control);
    pthread_mutex_unlock(&lock);
    qemu_main_loop();
    /* Never use the command-line exit path in the host application. */
    pthread_mutex_lock(&lock);
    control = NULL;
    terminated = true;
    state = TFT_VM_FAILED;
    free_images(&pending);
    pthread_mutex_unlock(&lock);
    rcu_unregister_thread();
    return NULL;
}

int tft_vm_start(const uint8_t *xip, size_t xip_size, const uint8_t *data, size_t data_size, bool play_intro)
{
    if (!xip || !data || xip_size < 0x145e8 || xip_size > (8 << 20) + 4 ||
        data_size < 8 || data_size > (0x7e2400 + 4) ||
        ldl_be_p(xip) != xip_size - 4 || ldl_be_p(data) != data_size - 4 ||
        ldl_le_p(xip + 4) != 0xe59ff018 || ldl_le_p(xip + 36) != 0x341145e0) return -1;
    BootImages images = {malloc(xip_size - 4), malloc(data_size - 4), xip_size - 4, data_size - 4, play_intro};
    if (!images.xip || !images.data) {
        free_images(&images);
        return -1;
    }
    memcpy(images.xip, xip + 4, images.xip_size);
    memcpy(images.data, data + 4, images.data_size);
    pthread_mutex_lock(&lock);
    free_images(&pending);
    pending = images;
    ++generation;
    state = TFT_VM_STARTING;
    if (!started) {
        pthread_t worker;
        if (pthread_create(&worker, NULL, run_machine, NULL) == 0) {
            pthread_detach(worker);
            started = true;
        }
    }
    if (!started || terminated) {
        free_images(&pending);
        state = TFT_VM_FAILED;
    } else if (control) {
        qemu_bh_schedule(control);
    }
    int result = state == TFT_VM_FAILED ? -1 : 0;
    pthread_mutex_unlock(&lock);
    return result;
}

void tft_vm_stop(void)
{
    pthread_mutex_lock(&lock);
    ++generation;
    free_images(&pending);
    state = TFT_VM_IDLE;
    if (control) qemu_bh_schedule(control);
    pthread_mutex_unlock(&lock);
}

int tft_vm_state(void)
{
    pthread_mutex_lock(&lock);
    int result = state;
    pthread_mutex_unlock(&lock);
    return result;
}

void tft_display_update(const uint8_t *scanout)
{
    /* The physical panel is mounted sideways. Restore landscape orientation
     * while converting BGR888 to the opaque BGRA format consumed by Swift. */
    uint32_t *back = screens[front ^ 1];
    uint32_t colors = 0;
    const uint8_t *p = scanout;
    for (int x = TFT_LCD_WIDTH - 1; x >= 0; --x) {
        for (int y = 0; y < TFT_LCD_HEIGHT; ++y, p += 3) {
            uint32_t bgr = p[0] | (p[1] << 8) | (p[2] << 16);
            colors |= bgr;
            back[y * TFT_LCD_WIDTH + x] = 0xff000000 | bgr;
        }
    }
    pthread_mutex_lock(&lock);
    if (active_generation == generation && (state == TFT_VM_RUNNING || (state == TFT_VM_STARTING && colors)) &&
        (state == TFT_VM_STARTING || memcmp(screens[front], back, TFT_LCD_BYTES))) {
        front ^= 1;
        ++sequence;
        state = TFT_VM_RUNNING;
    }
    pthread_mutex_unlock(&lock);
}

uint64_t tft_vm_frame(uint64_t last, uint8_t *pixels, size_t size, int *width, int *height)
{
    if (!pixels || !width || !height) return 0;
    uint64_t result = 0;
    pthread_mutex_lock(&lock);
    if (state == TFT_VM_RUNNING && last != sequence && TFT_LCD_BYTES <= size) {
        memcpy(pixels, screens[front], TFT_LCD_BYTES);
        *width = TFT_LCD_WIDTH;
        *height = TFT_LCD_HEIGHT;
        result = sequence;
    }
    pthread_mutex_unlock(&lock);
    return result;
}
