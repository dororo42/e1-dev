/* SPDX-License-Identifier: MPL-2.0
 * Template for a single wasm2c-generated AOT module .so.
 * Built with -DE1_AOT_HDR=\"<id>.h\" -DE1_AOT_TYPE=w2c_<id> -DE1_AOT_PREFIX=w2c_<id>. */
#include "e1_aot_api.h"
#include "wasm-rt.h"
#include E1_AOT_HDR

#define E1_JOIN2(a, b) a##b
#define E1_JOIN(a, b) E1_JOIN2(a, b)
#define MOD_FN(name) E1_JOIN(E1_AOT_PREFIX, E1_JOIN(_, name))
#define MOD_INIT_FN E1_JOIN(E1_AOT_INIT, _instantiate)
#define MOD_FREE_FN E1_JOIN(E1_AOT_INIT, _free)

static int g_rt_init_done;
static void *mod_instantiate(void *wasi)
{
    if (!g_rt_init_done) { wasm_rt_init(); g_rt_init_done = 1; }
    E1_AOT_TYPE *inst = (E1_AOT_TYPE *)calloc(1, sizeof(E1_AOT_TYPE));
    if (!inst) return NULL;
    MOD_INIT_FN(inst, (struct w2c_wasi__snapshot__preview1 *)wasi);
    return inst;
}
static void mod_free(void *p)
{
    E1_AOT_TYPE *inst = (E1_AOT_TYPE *)p;
    if (!inst) return;
    MOD_FREE_FN(inst);
    free(inst);
    if (g_rt_init_done) { wasm_rt_free(); g_rt_init_done = 0; }
}
static uint8_t *mod_mem(void *p, uint32_t *size)
{
    E1_AOT_TYPE *inst = (E1_AOT_TYPE *)p;
    if (size) *size = (uint32_t)inst->w2c_memory.size;
    return inst->w2c_memory.data;
}
static uint32_t mod_memsize(void *p)
{
    E1_AOT_TYPE *inst = (E1_AOT_TYPE *)p;
    return (uint32_t)inst->w2c_memory.size;
}
static uint32_t mod_call(void *p, int f, uint32_t a0, uint32_t a1, uint32_t a2, uint32_t a3)
{
    E1_AOT_TYPE *inst = (E1_AOT_TYPE *)p;
    (void)a2; (void)a3;
    switch (f) {
    case F_INITIALIZE: MOD_FN(0x5Finitialize)(inst); return 0;
    case F_VERSION: return MOD_FN(rfm1_version)(inst);
    case F_GET: return MOD_FN(rfm1_get)(inst, a0);
    case F_LAYOUT: return MOD_FN(rfm1_layout)(inst, a0);
    case F_ALLOC: return MOD_FN(rfm1_alloc)(inst, a0);
    case F_FREE: MOD_FN(rfm1_free)(inst, a0); return 0;
    case F_OPTIONS: MOD_FN(rfm1_options)(inst, a0, a1, a2, a3); return 0;
    case F_BOOT_OPTIONS: return MOD_FN(rfm1_boot_options)(inst, a0, a1, a2);
    case F_INIT: MOD_FN(rfm1_init)(inst, a0); return 0;
    case F_TICK: MOD_FN(rfm1_tick)(inst, a0); return 0;
    case F_FRAME: MOD_FN(rfm1_frame)(inst); return 0;
    case F_IDLE: MOD_FN(rfm1_idle)(inst); return 0;
    case F_AUDIO: MOD_FN(rfm1_audio)(inst, a0, a1); return 0;
    case F_MIDI_IN: return MOD_FN(rfm1_midi_in)(inst, a0);
    case F_MIDI_OUT_TAKE: return MOD_FN(rfm1_midi_out_take)(inst, a0);
    case F_HALTED: return MOD_FN(rfm1_halted)(inst);
    case F_SHUTDOWN: MOD_FN(rfm1_shutdown)(inst); return 0;
    case F_FLASH_STAGE: return MOD_FN(rfm1_flash_stage)(inst, a0, a1);
    case F_FLASH: return MOD_FN(rfm1_flash)(inst);
    case F_FLASH_DIRTY: return MOD_FN(rfm1_flash_dirty)(inst);
    case F_FLASH_SYNC: return MOD_FN(rfm1_flash_sync)(inst);
    default: return 0;
    }
}

static const e1_aot_vtable_t g_vtable = {
    1, mod_instantiate, mod_free, mod_call, mod_mem, mod_memsize
};
const e1_aot_vtable_t *e1_aot_vtable(void) { return &g_vtable; }
