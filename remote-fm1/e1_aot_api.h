/* SPDX-License-Identifier: MPL-2.0
 * Common ABI between e1_core.c host and wasm2c-generated AOT modules (.so).
 * F_* enum values must match e1_core.c. */
#ifndef E1_AOT_API_H
#define E1_AOT_API_H
#include <stdint.h>

enum {
    F_INITIALIZE = 0, F_VERSION, F_GET, F_LAYOUT, F_ALLOC, F_FREE,
    F_OPTIONS, F_BOOT_OPTIONS, F_INIT, F_TICK, F_FRAME, F_IDLE,
    F_AUDIO, F_MIDI_IN, F_MIDI_OUT_TAKE, F_HALTED, F_SHUTDOWN,
    F_FLASH_STAGE, F_FLASH, F_FLASH_DIRTY, F_FLASH_SYNC, F_N
};

typedef struct e1_aot_vtable {
    uint32_t abi;                 /* 1 */
    void *(*instantiate)(void *wasi);
    void (*free)(void *inst);
    uint32_t (*call)(void *inst, int f, uint32_t a0, uint32_t a1, uint32_t a2, uint32_t a3);
    uint8_t *(*mem)(void *inst, uint32_t *size);
    uint32_t (*memsize)(void *inst);
} e1_aot_vtable_t;

const e1_aot_vtable_t *e1_aot_vtable(void);

/* WASI imports provided by the host (linked with -rdynamic). */
struct w2c_wasi__snapshot__preview1;
uint32_t w2c_wasi__snapshot__preview1_clock_time_get(struct w2c_wasi__snapshot__preview1 *,
                                                    uint32_t, uint64_t, uint32_t);
uint32_t w2c_wasi__snapshot__preview1_fd_write(struct w2c_wasi__snapshot__preview1 *,
                                              uint32_t, uint32_t, uint32_t, uint32_t);
uint32_t w2c_wasi__snapshot__preview1_fd_read(struct w2c_wasi__snapshot__preview1 *,
                                             uint32_t, uint32_t, uint32_t, uint32_t);
uint32_t w2c_wasi__snapshot__preview1_fd_close(struct w2c_wasi__snapshot__preview1 *, uint32_t);
uint32_t w2c_wasi__snapshot__preview1_fd_seek(struct w2c_wasi__snapshot__preview1 *,
                                             uint32_t, uint64_t, uint32_t, uint32_t);
uint32_t w2c_wasi__snapshot__preview1_random_get(struct w2c_wasi__snapshot__preview1 *,
                                                uint32_t, uint32_t);
void w2c_wasi__snapshot__preview1_proc_exit(struct w2c_wasi__snapshot__preview1 *, uint32_t);
#endif
