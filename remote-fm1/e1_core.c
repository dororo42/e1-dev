/* SPDX-License-Identifier: MPL-2.0
 * Copyright (C) 2026 RemoteFM1 contributors, E1 port */
/* e1_core.c: E1 headless .rfm1 core host (RemoteFM1 .rfm1 format v1, ABI 6).
 *
 * Runs a .rfm1 WebAssembly module in wasm3 v0.5.0 (MIT), drives the ABI's
 * device clock (tick 1 ms, frame every 15 ms, audio 128 stereo frames at
 * 44.1 kHz into ALSA), exchanges panel input/output with e1_remotefm1.c, and
 * persists the core's flash image next to the .rfm1 file.
 *
 * The layout constants below are the ABI facts from FM1VST core-api/fm1core.h
 * (GPL-3.0-only); no code from that header or rfm1_run.c is copied here.
 */
#define _GNU_SOURCE
#include <alsa/asoundlib.h>
#include <errno.h>
#include <pthread.h>
#include <sched.h>
#include <sys/resource.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "wasm3.h"
#include "m3_api_defs.h"
#include "m3_env.h"
#include "e1_aot_api.h"


#define E1_LCD_W 240
#define E1_LCD_H 240
#define E1_BLOCK 128
#define E1_FS 44100
#define E1_NKEY 27
#define E1_NBTN 14
#define E1_NENC 7
#define E1_NCOL 11
#define E1_NLINE 4
#define E1_NB 14
#define E1_NE 8
#define E1_ABI 6u
#define E1_SCRATCH 8192u

/* fm1panel_t layout (wasm32, identical on host arm64: all fields are u32/i32/u8/u16) */
typedef struct {
    volatile uint32_t keys, buttons, keys_tap, buttons_tap;
    volatile int32_t enc[E1_NENC];
    volatile int32_t master;
    volatile uint8_t key_vel[E1_NKEY], key_lean[E1_NKEY];
    uint8_t led[E1_NCOL][E1_NLINE];
    uint8_t led_play_green;
    uint16_t lcd[E1_LCD_W * E1_LCD_H];
    volatile uint32_t lcd_writes;
    uint8_t btn_id[E1_NB], enc_id[E1_NE - 1];
    int8_t enc_dir[E1_NE - 1];
    uint8_t ready;
} e1_panel_t;

/* fm1core_t as wasm32 lays it out */
typedef struct {
    uint32_t abi_version, id, name, version, source_url, family, license, gated, flash_size;
    uint32_t button_names[E1_NB];
    uint32_t params, nparams, panel, keymap;
    uint32_t options, boot_options, init, tick, frame, idle, audio, midi_in, midi_out_take, dump, stats, ui_info,
        shutdown, halted, flash_stage, flash, flash_dirty, flash_sync, param_epoch, knob_target, credits;
} e1_desc_w32;

static const int32_t E1_LAYOUT[] = {
    sizeof(e1_panel_t),
    (int32_t)__builtin_offsetof(e1_panel_t, keys),
    (int32_t)__builtin_offsetof(e1_panel_t, buttons),
    (int32_t)__builtin_offsetof(e1_panel_t, keys_tap),
    (int32_t)__builtin_offsetof(e1_panel_t, buttons_tap),
    (int32_t)__builtin_offsetof(e1_panel_t, enc),
    (int32_t)__builtin_offsetof(e1_panel_t, master),
    (int32_t)__builtin_offsetof(e1_panel_t, key_vel),
    (int32_t)__builtin_offsetof(e1_panel_t, key_lean),
    (int32_t)__builtin_offsetof(e1_panel_t, led),
    (int32_t)__builtin_offsetof(e1_panel_t, led_play_green),
    (int32_t)__builtin_offsetof(e1_panel_t, lcd),
    (int32_t)__builtin_offsetof(e1_panel_t, lcd_writes),
    (int32_t)__builtin_offsetof(e1_panel_t, btn_id),
    (int32_t)__builtin_offsetof(e1_panel_t, enc_id),
    (int32_t)__builtin_offsetof(e1_panel_t, enc_dir),
    (int32_t)__builtin_offsetof(e1_panel_t, ready),
    sizeof(e1_desc_w32),
    (int32_t)__builtin_offsetof(e1_desc_w32, abi_version),
    (int32_t)__builtin_offsetof(e1_desc_w32, id),
    (int32_t)__builtin_offsetof(e1_desc_w32, name),
    (int32_t)__builtin_offsetof(e1_desc_w32, version),
    (int32_t)__builtin_offsetof(e1_desc_w32, source_url),
    (int32_t)__builtin_offsetof(e1_desc_w32, family),
    (int32_t)__builtin_offsetof(e1_desc_w32, license),
    (int32_t)__builtin_offsetof(e1_desc_w32, gated),
    (int32_t)__builtin_offsetof(e1_desc_w32, flash_size),
    (int32_t)__builtin_offsetof(e1_desc_w32, button_names),
    (int32_t)__builtin_offsetof(e1_desc_w32, params),
    (int32_t)__builtin_offsetof(e1_desc_w32, nparams),
    (int32_t)__builtin_offsetof(e1_desc_w32, panel),
    (int32_t)__builtin_offsetof(e1_desc_w32, keymap),
    (int32_t)__builtin_offsetof(e1_desc_w32, options),
    (int32_t)__builtin_offsetof(e1_desc_w32, credits),
};
#define NLAYOUT ((int)(sizeof E1_LAYOUT / sizeof E1_LAYOUT[0]))

static const struct { const char *name; int nargs, nret; } FN[F_N] = {
    {"_initialize",0,0}, {"rfm1_version",0,1}, {"rfm1_get",1,1}, {"rfm1_layout",1,1},
    {"rfm1_alloc",1,1}, {"rfm1_free",1,0}, {"rfm1_options",4,0}, {"rfm1_boot_options",3,1},
    {"rfm1_init",1,0}, {"rfm1_tick",1,0}, {"rfm1_frame",0,0}, {"rfm1_idle",0,0},
    {"rfm1_audio",2,0}, {"rfm1_midi_in",1,1}, {"rfm1_midi_out_take",1,1}, {"rfm1_halted",0,1},
    {"rfm1_shutdown",0,0}, {"rfm1_flash_stage",2,1}, {"rfm1_flash",0,1},
    {"rfm1_flash_dirty",0,1}, {"rfm1_flash_sync",0,1}
};


static IM3Environment g_env;
static IM3Runtime g_rt;
static IM3Module g_mod;
static IM3Function g_fn[F_N];
static uint32_t g_panel_off, g_desc_off, g_scratch, g_audio_off, g_flash_size;
static char g_core_id[64] = "", g_err[256] = "";
static char g_flash_path[640] = "";
static pthread_t g_thread;
static int g_thread_on = 0;
static volatile int g_run = 0;

#ifdef E1_AOT
#include <dlfcn.h>
static void *g_aot_lib;
static const e1_aot_vtable_t *g_aot_vt;
static void *g_aot_inst;
static int g_aot_on;
static struct w2c_wasi__snapshot__preview1 { int unused; } g_wasi;

static uint32_t aot_memsize(void) { return g_aot_vt ? g_aot_vt->memsize(g_aot_inst) : 0; }
static uint32_t aot_call(int f, uint32_t a0, uint32_t a1, uint32_t a2, uint32_t a3)
{
    return g_aot_vt ? g_aot_vt->call(g_aot_inst, f, a0, a1, a2, a3) : 0;
}
static uint8_t *aot_memp(uint32_t *size)
{
    return g_aot_vt ? g_aot_vt->mem(g_aot_inst, size) : NULL;
}
/* ---- AOT-06: bind an AOT .so to the exact firmware bytes it was built from.
 * CI writes <id>.rfm1.sha256 next to each module; the host hashes the loaded
 * .rfm1 and refuses the module on any mismatch (falling back to wasm3), so a
 * stale .so can never run newer firmware.  SHA-256 here is only exercised on
 * the one-shot load path, never in the RT thread. */
static void e1_sha256_block(uint32_t h[8], const uint8_t p[64])
{
    static const uint32_t K[64] = {
        0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
        0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
        0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
        0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
        0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
        0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
        0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
        0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2
    };
    uint32_t w[64], a, b, c, d, e, f, g, hh, t1, t2;
    int i;
    for (i = 0; i < 16; i++)
        w[i] = ((uint32_t)p[i*4] << 24) | ((uint32_t)p[i*4+1] << 16) |
               ((uint32_t)p[i*4+2] << 8) | p[i*4+3];
    for (i = 16; i < 64; i++) {
        uint32_t s0 = ((w[i-15] >> 7) | (w[i-15] << 25)) ^ ((w[i-15] >> 18) | (w[i-15] << 14)) ^ (w[i-15] >> 3);
        uint32_t s1 = ((w[i-2] >> 17) | (w[i-2] << 15)) ^ ((w[i-2] >> 19) | (w[i-2] << 13)) ^ (w[i-2] >> 10);
        w[i] = w[i-16] + s0 + w[i-7] + s1;
    }
    a = h[0]; b = h[1]; c = h[2]; d = h[3]; e = h[4]; f = h[5]; g = h[6]; hh = h[7];
    for (i = 0; i < 64; i++) {
        uint32_t S1 = ((e >> 6) | (e << 26)) ^ ((e >> 11) | (e << 21)) ^ ((e >> 25) | (e << 7));
        uint32_t ch = (e & f) ^ ((~e) & g);
        uint32_t S0 = ((a >> 2) | (a << 30)) ^ ((a >> 13) | (a << 19)) ^ ((a >> 22) | (a << 10));
        uint32_t mj = (a & b) ^ (a & c) ^ (b & c);
        t1 = hh + S1 + ch + K[i] + w[i];
        t2 = S0 + mj;
        hh = g; g = f; f = e; e = d + t1;
        d = c; c = b; b = a; a = t1 + t2;
    }
    h[0] += a; h[1] += b; h[2] += c; h[3] += d;
    h[4] += e; h[5] += f; h[6] += g; h[7] += hh;
}
void e1_sha256_hex(const uint8_t *data, size_t len, char hex[65])
{
    uint32_t h[8] = {0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,
                     0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19};
    uint8_t tail[128];
    size_t off, rem = len % 64, tl;
    uint64_t bits = (uint64_t)len * 8u;
    int i;
    for (off = 0; off + 64 <= len; off += 64) e1_sha256_block(h, data + off);
    memset(tail, 0, sizeof tail);
    memcpy(tail, data + off, rem);
    tail[rem] = 0x80;
    tl = (rem < 56) ? 64 : 128;
    for (i = 0; i < 8; i++) tail[tl - 1 - i] = (uint8_t)(bits >> (8 * i));
    e1_sha256_block(h, tail);
    if (tl == 128) e1_sha256_block(h, tail + 64);
    for (i = 0; i < 8; i++) sprintf(hex + i * 8, "%08x", h[i]);
    hex[64] = 0;
}
/* Host WASI imports exported via -rdynamic for wasm2c AOT .so modules. */
uint32_t w2c_wasi__snapshot__preview1_clock_time_get(struct w2c_wasi__snapshot__preview1 *inst,
                                                    uint32_t id, uint64_t precision, uint32_t out)
{
    (void)inst; (void)id; (void)precision;
    struct timespec t;
    uint32_t sz = 0;
    uint8_t *m = aot_memp(&sz);
    if (!m || (uint64_t)out + 8u > sz) return 28;
    clock_gettime(CLOCK_MONOTONIC, &t);
    uint64_t ns = (uint64_t)t.tv_sec * 1000000000u + (uint64_t)t.tv_nsec;
    memcpy(m + out, &ns, 8);
    return 0;
}
uint32_t w2c_wasi__snapshot__preview1_fd_write(struct w2c_wasi__snapshot__preview1 *inst,
                                              uint32_t fd, uint32_t iovs, uint32_t niov, uint32_t nwritten)
{
    (void)inst;
    uint32_t sz = 0, total = 0;
    uint8_t *m = aot_memp(&sz);
    if (fd != 1 && fd != 2) return 8;
    if (!m) return 28;
    for (uint32_t i = 0; i < niov; i++) {
        uint32_t p, n;
        if ((uint64_t)iovs + 8u * i + 8u > sz) return 28;
        memcpy(&p, m + iovs + 8u * i, 4);
        memcpy(&n, m + iovs + 8u * i + 4, 4);
        if ((uint64_t)p + n > sz) return 28;
        total += n;
    }
    if ((uint64_t)nwritten + 4u <= sz) memcpy(m + nwritten, &total, 4);
    return 0;
}
uint32_t w2c_wasi__snapshot__preview1_fd_read(struct w2c_wasi__snapshot__preview1 *inst,
                                             uint32_t fd, uint32_t iovs, uint32_t niov, uint32_t nread)
{
    (void)inst; (void)fd; (void)iovs; (void)niov; (void)nread; return 8;
}
uint32_t w2c_wasi__snapshot__preview1_fd_close(struct w2c_wasi__snapshot__preview1 *inst, uint32_t fd)
{
    (void)inst; (void)fd; return 8;
}
uint32_t w2c_wasi__snapshot__preview1_fd_seek(struct w2c_wasi__snapshot__preview1 *inst,
                                             uint32_t fd, uint64_t off, uint32_t whence, uint32_t out)
{
    (void)inst; (void)fd; (void)off; (void)whence; (void)out; return 8;
}
uint32_t w2c_wasi__snapshot__preview1_random_get(struct w2c_wasi__snapshot__preview1 *inst,
                                                uint32_t buf, uint32_t n)
{
    (void)inst; (void)buf; (void)n; return 8;
}
void w2c_wasi__snapshot__preview1_proc_exit(struct w2c_wasi__snapshot__preview1 *inst, uint32_t code)
{
    (void)inst;
    snprintf(g_err, sizeof g_err, "proc_exit %u", code);
    g_run = 0;
}
static void aot_close(void)
{
    if (g_aot_vt && g_aot_inst) g_aot_vt->free(g_aot_inst);
    g_aot_inst = NULL;
    g_aot_vt = NULL;
    g_aot_on = 0;
    if (g_aot_lib) { dlclose(g_aot_lib); g_aot_lib = NULL; }
}
static int aot_open(const char *path, const uint8_t *bytes, size_t n)
{
    const char *base = strrchr(path, '/');
    char sp[512], full[128] = "", short_id[128] = "", want[80], got[65], line[96];
    const char *cand[2];
    const e1_aot_vtable_t *(*get_vt)(void);
    int ci;
    base = base ? base + 1 : path;
    snprintf(full, sizeof full, "%s", base);
    {
        char *dot = strrchr(full, '.');
        if (dot) *dot = 0;
    }
    snprintf(short_id, sizeof short_id, "%s", full);
    {
        char *dash = strrchr(short_id, '-');
        if (dash) *dash = 0;   /* strip -<version> */
    }
    cand[0] = full; cand[1] = short_id;
    /* AOT-06: only run a module built from exactly these firmware bytes.
     * Try the full stem first, then the short_id id (CI emits both names). */
    e1_sha256_hex(bytes, n, got);
    for (ci = 0; ci < 2; ci++) {
        char side[512];
        FILE *sf;
        if (ci == 1 && strcmp(full, short_id) == 0) break;
        snprintf(side, sizeof side,
                 "/mnt/sdcard/e1-linux/e1web/remotefm1/aot/%s.rfm1.sha256", cand[ci]);
        sf = fopen(side, "r");
        if (!sf) continue;
        want[0] = 0;
        if (!fgets(line, sizeof line, sf)) line[0] = 0;
        fclose(sf);
        sscanf(line, "%79s", want);
        if (strcmp(want, got) != 0) {
            fprintf(stderr, "e1-core: AOT %s refused (fw sha mismatch)\n", cand[ci]);
            return 0;
        }
        snprintf(sp, sizeof sp, "/mnt/sdcard/e1-linux/e1web/remotefm1/aot/%s.so", cand[ci]);
        g_aot_lib = dlopen(sp, RTLD_NOW);
        if (g_aot_lib) break;
        fprintf(stderr, "e1-core: AOT %s dlopen failed: %s\n", cand[ci], dlerror());
    }
    if (!g_aot_lib) return 0;
    get_vt = (const e1_aot_vtable_t *(*)(void))dlsym(g_aot_lib, "e1_aot_vtable");
    if (!get_vt) {
        fprintf(stderr, "e1-core: AOT %s dlsym failed: %s\n", sp, dlerror());
        aot_close(); return 0;
    }
    g_aot_vt = get_vt();
    if (!g_aot_vt || g_aot_vt->abi != 1) {
        fprintf(stderr, "e1-core: AOT %s bad vtable\n", sp);
        aot_close(); return 0;
    }
    g_aot_inst = g_aot_vt->instantiate(&g_wasi);
    if (!g_aot_inst) {
        fprintf(stderr, "e1-core: AOT %s instantiate failed\n", sp);
        aot_close(); return 0;
    }
    g_aot_on = 1;
    return 1;
}
#endif
static snd_pcm_t *g_pcm;
static uint32_t g_xruns;
/* Fine-grained audio-loss diagnostics (DIAG-05): events alone could not
 * distinguish 34 one-frame pads from 34 half-second gaps.  Declared here,
 * before the ring/alsa code that updates them. */
static uint32_t g_rb_sil_frames, g_rb_sil_max, g_rb_drop_frames;
static uint32_t g_rb_used, g_rb_used_max;
static uint32_t g_alsa_short, g_alsa_eagain, g_alsa_epipe, g_alsa_recov;
#define RB_FRAMES 16384
static int16_t g_rb[RB_FRAMES * 2];
static uint32_t g_rb_head, g_rb_tail, g_rb_silence, g_rb_drops;
/* PI mutex (RT-04): both RB threads run SCHED_FIFO; a plain mutex could
 * invert priorities against a normal-priority holder.  Initialised once in
 * e1_core_load before any thread exists. */
static pthread_mutex_t g_rb_lock;
static int g_rb_lock_ready;
static pthread_t g_alsa_thread;
static int g_alsa_thread_on;

static void rb_push(const int16_t *frames, int n)
{
    pthread_mutex_lock(&g_rb_lock);
    uint32_t h = g_rb_head, t = g_rb_tail;
    uint32_t used = (h + RB_FRAMES - t) % RB_FRAMES;
    /* Capacity is RB_FRAMES-1 because head==tail means empty (AUD-03).  The
     * old code set the tail to the new head on overflow, which made the
     * queue read as EMPTY — dropping every queued frame, not just the
     * oldest.  Drop exactly the surplus from the tail instead. */
    uint32_t cap = RB_FRAMES - 1;
    if ((uint32_t)n > cap) n = (int)cap;
    if (used + (uint32_t)n > cap) {
        uint32_t overflow = used + (uint32_t)n - cap;
        t = (t + overflow) % RB_FRAMES;
        g_rb_drops++;
        g_rb_drop_frames += overflow;
    }
    uint32_t first = RB_FRAMES - h;
    if ((uint32_t)n <= first)
        memcpy(&g_rb[h * 2], frames, (size_t)n * 4);
    else {
        memcpy(&g_rb[h * 2], frames, (size_t)first * 4);
        memcpy(g_rb, frames + first * 2, (size_t)(n - (int)first) * 4);
    }
    g_rb_head = (h + (uint32_t)n) % RB_FRAMES;
    g_rb_tail = t;
    used = (g_rb_head + RB_FRAMES - g_rb_tail) % RB_FRAMES;
    g_rb_used = used;
    if (used > g_rb_used_max) g_rb_used_max = used;
    pthread_mutex_unlock(&g_rb_lock);
}
static int rb_pop(int16_t *out, int want)
{
    pthread_mutex_lock(&g_rb_lock);
    uint32_t h = g_rb_head, t = g_rb_tail;
    uint32_t used = (h + RB_FRAMES - t) % RB_FRAMES;
    int n = want < (int)used ? want : (int)used;
    uint32_t first = RB_FRAMES - t;
    uint32_t c1 = (uint32_t)n <= first ? (uint32_t)n : first;
    memcpy(out, &g_rb[t * 2], (size_t)c1 * 4);
    if ((uint32_t)n > c1)
        memcpy(out + c1 * 2, g_rb, (size_t)((uint32_t)n - c1) * 4);
    g_rb_tail = (t + (uint32_t)n) % RB_FRAMES;
    g_rb_used = (h + RB_FRAMES - g_rb_tail) % RB_FRAMES;
    pthread_mutex_unlock(&g_rb_lock);
    return n;
}
/* Dedicated ALSA consumer: only copies from the ring, never runs wasm3.
 * AUD-02: writes go through a pending-block state machine — a short write,
 * -EAGAIN, -EPIPE or -ESTRPIPE keeps the un-accepted tail and retries it
 * after wait/recover, so popped PCM is never dropped silently. */
static void *alsa_thread(void *arg)
{
    struct sched_param sp;
    static int16_t blk[512 * 2];
    int pending_n = 0, pending_off = 0;
    (void)arg;
    memset(&sp, 0, sizeof sp);
    sp.sched_priority = 20;
    if (pthread_setschedparam(pthread_self(), SCHED_FIFO, &sp) != 0)
        (void)setpriority(PRIO_PROCESS, 0, -14);
    while (g_run && g_pcm) {
        if (pending_n == 0) {
            /* Pace writes to the hardware clock: never burst-fill the whole hw
             * buffer (that would drain the ring in one shot and substitute
             * silence).  A failed delay query is not "empty": only skip pacing
             * on unknown errors, and re-prepare explicitly after -EPIPE. */
            snd_pcm_sframes_t delay = 0;
            int drc = snd_pcm_delay(g_pcm, &delay);
            if (drc == 0 && delay > 4096) {
                struct timespec sl = {0, 5000000};
                nanosleep(&sl, NULL);
                continue;
            }
            if (drc == -EPIPE) {
                g_xruns++; g_alsa_epipe++;
                (void)snd_pcm_prepare(g_pcm);
                continue;
            }
            int n = rb_pop(blk, 512);
            /* Short grace before substituting silence: core may be in a catch-up burst. */
            for (int retry = 0; n < 512 && retry < 4 && g_run; retry++) {
                struct timespec sl = {0, 250000};
                nanosleep(&sl, NULL);
                int more = rb_pop(blk + n * 2, 512 - n);
                n += more;
            }
            if (n < 512) {
                memset(blk + n * 2, 0, (size_t)(512 - n) * 4);
                g_rb_silence++;
                g_rb_sil_frames += (uint32_t)(512 - n);
                if (512 - n > g_rb_sil_max) g_rb_sil_max = (uint32_t)(512 - n);
            }
            pending_n = 512;
            pending_off = 0;
        }
        int rc = snd_pcm_writei(g_pcm, blk + pending_off * 2, (snd_pcm_uframes_t)(pending_n - pending_off));
        if (rc > 0) {
            pending_off += (int)rc;
            if (pending_off < pending_n) g_alsa_short++;
            else { pending_n = 0; pending_off = 0; }
            continue;
        }
        if (rc == 0) {   /* defensive: zero-frame write must not busy-spin */
            struct timespec sl = {0, 1000000};
            nanosleep(&sl, NULL);
            continue;
        }
        if (rc == -EAGAIN) {
            g_alsa_eagain++;
            (void)snd_pcm_wait(g_pcm, 50);
            continue;   /* retry the same pending tail */
        }
        if (rc == -EPIPE) {
            g_xruns++; g_alsa_epipe++;
            (void)snd_pcm_prepare(g_pcm);
            continue;   /* hardware buffer was dropped; replay pending */
        }
        if (rc == -ESTRPIPE) {
            int r;
            while ((r = snd_pcm_resume(g_pcm)) == -EAGAIN) {
                struct timespec sl = {0, 100000000};
                nanosleep(&sl, NULL);
                if (!g_run) break;
            }
            if (r < 0) { (void)snd_pcm_recover(g_pcm, r, 1); }
            g_xruns++; g_alsa_recov++;
            continue;
        }
        if (rc < 0) {
            g_xruns++; g_alsa_recov++;
            (void)snd_pcm_recover(g_pcm, rc, 1);
        }
    }
    return NULL;
}
static uint64_t g_last_xrun_ms;
static uint64_t g_step_us_sum, g_audio_us_sum;
static uint64_t g_tick_us_sum, g_frame_us_sum, g_waudio_us_sum, g_idle_us_sum;
static uint32_t g_step_count, g_step_us_max, g_slow_steps, g_max_ms;
static int g_sched_fifo;
/* Windowed-stats state: averages cover only steps since the previous
 * e1_core_stats() call, so /status keeps reflecting current behaviour after
 * long uptimes (lifetime averages diluted every spike). */
static uint64_t ls_step_us, ls_audio_us, ls_tick_us, ls_frame_us, ls_waudio_us;
static uint32_t ls_count, ls_slow;
/* 44100 -> 48000 stateful linear resampler (AUD-01).  The old per-block
 * version floored 128*48000/44100 to 139 every block (47889.8 output fps vs
 * the 48000 the ALSA side consumes: a guaranteed ~110 frame/s ring drain ->
 * recurring silence padding) and restarted its phase every block (a time
 * discontinuity at every 128-frame boundary).  This one keeps a global
 * output counter: output m belongs at input time m*147/160, interpolated
 * between the two surrounding input frames, with the last frame of each
 * block carried over.  Long-term rate is exact to <1 output frame. */
static uint64_t res_m, res_k;
static int16_t res_prev_l, res_prev_r;

/* Cheap 44100 -> 48000 stereo linear resampler: avoids ALSA's speexrate_medium
 * plug chain on E1 (default -> plug/softvol/dmix -> loopback at 48 kHz).
 * Stateful (see the block comment at res_m/res_k): exact long-term 160/147
 * rate, continuous phase across blocks.  out_cap must be >= 141 for the
 * n_in == 128 caller (139.32 average + deferred tail). */
static int resample_44100_48000(const int16_t *in, int n_in, int16_t *out, int out_cap)
{
    int o = 0;
    int k;
    if (n_in <= 0) return 0;
    /* 1) Deferred outputs from the previous block: global interval
     *    [res_k-1, res_k), interpolating the previous block's last sample
     *    (res_prev) with this block's in[0].  At least one output is pending
     *    here on every block after the first (128 inputs cover 139.32
     *    outputs; the fractional remainder carries over). */
    while (o < out_cap && res_m * 147u < 160u * res_k) {
        double t = ((double)res_m * 147.0 - 160.0 * (double)(res_k - 1)) / 160.0;
        out[2 * o]     = (int16_t)(res_prev_l + (in[0] - res_prev_l) * t);
        out[2 * o + 1] = (int16_t)(res_prev_r + (in[1] - res_prev_r) * t);
        o++; res_m++;
    }
    /* 2) Whole intervals inside this block: global interval [res_k+k,
     *    res_k+k+1), interpolating in[k] and in[k+1]. */
    for (k = 0; k + 1 < n_in && o < out_cap; k++) {
        while (o < out_cap && res_m * 147u < 160u * (res_k + (uint64_t)k + 1u)) {
            double t = ((double)res_m * 147.0 - 160.0 * (double)(res_k + (uint64_t)k)) / 160.0;
            out[2 * o]     = (int16_t)(in[2 * k]     + (in[2 * (k + 1)]     - in[2 * k]) * t);
            out[2 * o + 1] = (int16_t)(in[2 * k + 1] + (in[2 * (k + 1) + 1] - in[2 * k + 1]) * t);
            o++; res_m++;
        }
    }
    /* 3) The interval [res_k+n_in-1, res_k+n_in) needs the next block's first
     *    frame; step 1 of the next call emits it.  Carry the boundary sample. */
    res_prev_l = in[2 * (n_in - 1)];
    res_prev_r = in[2 * (n_in - 1) + 1];
    res_k += (uint64_t)n_in;
    return o;
}
static uint8_t *g_wasm_bytes;   /* wasm3 keeps pointers into the module bytes until unload */

/* Host input pending (written by the HTTP/MIDI thread, consumed by the core thread). */
static uint32_t p_keys, p_buttons, p_keys_tap, p_buttons_tap;
static int32_t p_enc[E1_NENC], p_master = -1;
/* Panel snapshot for the HTTP thread (lcd is already BE RGB565).
 * g_snap_want gates the 115 KB copy: without an SSE viewer (headless or no
 * clients) the core thread must not pay for it every 66 ms. */
static uint16_t snap_lcd[E1_LCD_W * E1_LCD_H];
static uint8_t snap_led[E1_NCOL][E1_NLINE], snap_play;
static uint32_t snap_writes;
static volatile int g_snap_want = 0;
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;

static uint32_t memsize(void)
{
#ifdef E1_AOT
    if (g_aot_on) return aot_memsize();
#endif
    uint32_t sz = 0;
    /* m3_GetMemory returns the memory POINTER and writes the size; the old
     * code returned the pointer itself as a size (truncated address on
     * arm64), which silently broke every in_mem() bounds check on the wasm3
     * path — the same path the AOT-fallback now relies on. */
    (void)m3_GetMemory(g_rt, &sz, 0);
    return sz;
}
static uint8_t *memp(uint32_t *size)
{
#ifdef E1_AOT
    if (g_aot_on) return aot_memp(size);
#endif
    return m3_GetMemory(g_rt, size, 0);
}
static int in_mem(uint32_t off, uint32_t n)
{
    return (uint64_t)off + n <= memsize();
}
static uint32_t rd32(uint32_t off)
{
    uint32_t v = 0;
    if (in_mem(off, 4)) memcpy(&v, memp(NULL) + off, 4);
    return v;
}
static void wr32(uint32_t off, uint32_t v)
{
    if (in_mem(off, 4)) memcpy(memp(NULL) + off, &v, 4);
}
static void wr8(uint32_t off, uint8_t v)
{
    if (in_mem(off, 1)) memcpy(memp(NULL) + off, &v, 1);
}
static uint32_t call(int f, uint32_t a0, uint32_t a1, uint32_t a2, uint32_t a3)
{
#ifdef E1_AOT
    if (g_aot_on) return aot_call(f, a0, a1, a2, a3);
#endif
    const uint32_t a[4] = {a0, a1, a2, a3};
    const void *ap[4] = {&a[0], &a[1], &a[2], &a[3]};
    uint32_t r = 0;
    if (!g_fn[f] || g_err[0]) return 0;
    M3Result res = m3_Call(g_fn[f], FN[f].nargs, ap);
    if (res) {
        M3ErrorInfo info;
        memset(&info, 0, sizeof info);
        m3_GetErrorInfo(g_rt, &info);
        snprintf(g_err, sizeof g_err, "%s: %s %s", FN[f].name, res,
                 info.message ? info.message : "");
        return 0;
    }
    if (FN[f].nret) {
        const void *rp[1] = {&r};
        if (m3_GetResults(g_fn[f], 1, rp)) return 0;
    }
    return r;
}
#define C0(f) call(f,0,0,0,0)
#define C1(f,a) call(f,(uint32_t)(a),0,0,0)
#define C2(f,a,b) call(f,(uint32_t)(a),(uint32_t)(b),0,0)

/* ---- WASI imports (RFM1-FORMAT.md section 3) ---- */
static m3ApiRawFunction(w_fd_write)
{
    m3ApiReturnType(int32_t);
    m3ApiGetArg(uint32_t, fd);
    m3ApiGetArg(uint32_t, iovs);
    m3ApiGetArg(uint32_t, niov);
    m3ApiGetArg(uint32_t, nwritten);
    const uint32_t size = m3_GetMemorySize(runtime);
    uint8_t *m = (uint8_t *)_mem;
    uint32_t total = 0;
    (void)_ctx;
    if (fd != 1 && fd != 2) m3ApiReturn(8);        /* EBADF */
    for (uint32_t i = 0; i < niov; i++) {
        uint32_t p, n;
        if ((uint64_t)iovs + 8u * i + 8u > size) m3ApiReturn(28);
        memcpy(&p, m + iovs + 8u * i, 4);
        memcpy(&n, m + iovs + 8u * i + 4, 4);
        if ((uint64_t)p + n > size) m3ApiReturn(28);
        total += n;
    }
    if ((uint64_t)nwritten + 4u <= size) memcpy(m + nwritten, &total, 4);
    m3ApiReturn(0);
}
static m3ApiRawFunction(w_ebadf)
{
    m3ApiReturnType(int32_t);
    (void)runtime; (void)_ctx; (void)_mem;
    m3ApiReturn(8);
}
static m3ApiRawFunction(w_clock_time_get)
{
    m3ApiReturnType(int32_t);
    m3ApiGetArg(uint32_t, id);
    m3ApiGetArg(uint64_t, precision);
    m3ApiGetArg(uint32_t, out);
    (void)id; (void)precision; (void)_ctx;
    if ((uint64_t)out + 8u > m3_GetMemorySize(runtime)) m3ApiReturn(28);
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    uint64_t ns = (uint64_t)t.tv_sec * 1000000000u + (uint64_t)t.tv_nsec;
    memcpy((uint8_t *)_mem + out, &ns, 8);
    m3ApiReturn(0);
}
static m3ApiRawFunction(w_proc_exit)
{
    m3ApiGetArg(uint32_t, code);
    (void)runtime; (void)_ctx; (void)_mem;
    snprintf(g_err, sizeof g_err, "proc_exit %u", code);
    g_run = 0;
    m3ApiTrap(m3Err_trapExit);
}
/* rfm1_host_1 (fs1): no shared folder on E1 yet -> FS_ENOFOLDER (-8). */
static m3ApiRawFunction(w_fs_enofolder)
{
    m3ApiReturnType(int32_t);
    (void)runtime; (void)_ctx; (void)_mem;
    m3ApiReturn(-8);
}
static m3ApiRawFunction(w_fs_cancel)
{
    (void)runtime; (void)_ctx; (void)_mem;
}

static int link_imports(void)
{
    static const struct { const char *mod, *name, *sig; const void *fn; } imp[] = {
        {"wasi_snapshot_preview1","fd_write","i(iiii)",w_fd_write},
        {"wasi_snapshot_preview1","fd_read","i(iiii)",w_ebadf},
        {"wasi_snapshot_preview1","fd_close","i(i)",w_ebadf},
        {"wasi_snapshot_preview1","fd_seek","i(iIii)",w_ebadf},
        {"wasi_snapshot_preview1","clock_time_get","i(iIi)",w_clock_time_get},
        {"wasi_snapshot_preview1","proc_exit","v(i)",w_proc_exit},
        {"rfm1_host_1","fs_request","i(iiiIii)",w_fs_enofolder},
        {"rfm1_host_1","fs_poll","i(i)",w_fs_enofolder},
        {"rfm1_host_1","fs_cancel","v(i)",w_fs_cancel},
        {"rfm1_host_1","fs_changed","i()",w_fs_enofolder},
    };
    for (size_t i = 0; i < sizeof imp / sizeof imp[0]; i++) {
        M3Result r = m3_LinkRawFunction(g_mod, imp[i].mod, imp[i].name, imp[i].sig, imp[i].fn);
        if (r && r != m3Err_functionLookupFailed) {
            snprintf(g_err, sizeof g_err, "import %s.%s: %s", imp[i].mod, imp[i].name, r);
            return 0;
        }
    }
    return 1;
}

static volatile int g_flash_writing = 0;
struct flash_job { char path[640]; uint32_t n; uint8_t *data; };
static void *flash_writer(void *arg)
{
    struct flash_job *j = (struct flash_job *)arg;
    FILE *f = fopen(j->path, "wb");
    if (f) { (void)fwrite(j->data, 1, j->n, f); fclose(f); }
    free(j->data);
    free(j);
    g_flash_writing = 0;
    return NULL;
}
/* Never block the real-time core thread on SD-card I/O (1 MiB write ~300-600 ms). */
static void save_flash_async(void)
{
    struct flash_job *j;
    uint32_t ptr;
    pthread_t t;
    if (!g_flash_size || !g_flash_path[0] || g_flash_writing) return;
    ptr = C0(F_FLASH);
    if (!ptr || !in_mem(ptr, g_flash_size)) return;
    j = (struct flash_job *)malloc(sizeof *j);
    if (!j) return;
    j->data = (uint8_t *)malloc(g_flash_size);
    if (!j->data) { free(j); return; }
    memcpy(j->data, memp(NULL) + ptr, g_flash_size);
    j->n = g_flash_size;
    snprintf(j->path, sizeof j->path, "%s", g_flash_path);
    g_flash_writing = 1;
    if (pthread_create(&t, NULL, flash_writer, j) != 0) {
        free(j->data); free(j); g_flash_writing = 0;
    } else
        pthread_detach(t);
}
static void save_flash(void)
{
    char tmp[640];
    FILE *f;
    int wok, cok;
    if (!g_flash_size || !g_flash_path[0]) return;
    uint32_t ptr = C0(F_FLASH);
    if (!ptr || !in_mem(ptr, g_flash_size)) return;
    /* P2-10: atomic replace so a short/failed write never truncates the
     * persisted flash image (the old complete file stays intact). */
    snprintf(tmp, sizeof tmp, "%s.tmp.%ld", g_flash_path, (long)getpid());
    f = fopen(tmp, "wb");
    if (!f) return;
    wok = fwrite(memp(NULL) + ptr, 1, g_flash_size, f) == g_flash_size;
    cok = fclose(f) == 0;
    if (wok && cok && rename(tmp, g_flash_path) == 0) return;
    unlink(tmp);
}

static void *core_thread(void *arg)
{
    struct timespec start, next;
    uint32_t ms = 0;
    uint64_t frames_done = 0;
    int16_t in_blk[E1_BLOCK * 2], out_blk[E1_BLOCK * 3];
    (void)arg;
    {
        struct sched_param sp;
        memset(&sp, 0, sizeof sp);
        sp.sched_priority = 22;
        g_sched_fifo = (pthread_setschedparam(pthread_self(), SCHED_FIFO, &sp) == 0);
        if (!g_sched_fifo) (void)setpriority(PRIO_PROCESS, 0, -15);
    }
    clock_gettime(CLOCK_MONOTONIC, &start);
    next = start;
    while (g_run && !g_err[0]) {
        struct timespec now;
        clock_gettime(CLOCK_MONOTONIC, &now);
        int64_t elapsed = (int64_t)(now.tv_sec - start.tv_sec) * 1000 +
                          (now.tv_nsec - start.tv_nsec) / 1000000;
        if (elapsed < 0) elapsed = 0;
        /* Catch up to real device time (bounded so a long stall cannot spiral). */
        if ((int64_t)ms + 20 < elapsed) ms = (uint32_t)(elapsed - 20);
        while (g_run && !g_err[0] && (int64_t)ms <= elapsed) {
            /* Apply host input between entry points (ABI threading contract). */
            pthread_mutex_lock(&g_lock);
            uint32_t keys = p_keys, buttons = p_buttons, kt = p_keys_tap, bt = p_buttons_tap;
            int32_t enc[E1_NENC]; memcpy(enc, p_enc, sizeof enc);
            int32_t master = p_master;
            p_keys_tap = p_buttons_tap = 0;
            memset(p_enc, 0, sizeof p_enc);
            pthread_mutex_unlock(&g_lock);
            uint32_t p = g_panel_off;
            wr32(p + __builtin_offsetof(e1_panel_t, keys), keys);
            wr32(p + __builtin_offsetof(e1_panel_t, buttons), buttons);
            wr32(p + __builtin_offsetof(e1_panel_t, keys_tap), kt);
            wr32(p + __builtin_offsetof(e1_panel_t, buttons_tap), bt);
            for (int i = 0; i < E1_NENC; i++)
                wr32(p + __builtin_offsetof(e1_panel_t, enc) + 4u * i, (uint32_t)enc[i]);
            if (master >= 0) wr32(p + __builtin_offsetof(e1_panel_t, master), (uint32_t)master);

            struct timespec ts0, ts1;
            clock_gettime(CLOCK_MONOTONIC, &ts0);
            struct timespec t0, t1, t2, t3;
            clock_gettime(CLOCK_MONOTONIC, &t0);
            C1(F_TICK, ms);
            clock_gettime(CLOCK_MONOTONIC, &t1);
            g_tick_us_sum += (uint64_t)((t1.tv_sec - t0.tv_sec) * 1000000 +
                                        (t1.tv_nsec - t0.tv_nsec) / 1000);
            if (ms % 50 == 0) C0(F_FRAME);
            clock_gettime(CLOCK_MONOTONIC, &t2);
            g_frame_us_sum += (uint64_t)((t2.tv_sec - t1.tv_sec) * 1000000 +
                                         (t2.tv_nsec - t1.tv_nsec) / 1000);
            if (g_err[0]) break;

            while (frames_done + E1_BLOCK <= (uint64_t)(ms + 1u) * E1_FS / 1000u) {
                struct timespec w0, w1;
                clock_gettime(CLOCK_MONOTONIC, &w0);
                C2(F_AUDIO, g_audio_off, E1_BLOCK);
                clock_gettime(CLOCK_MONOTONIC, &w1);
                g_waudio_us_sum += (uint64_t)((w1.tv_sec - w0.tv_sec) * 1000000 +
                                              (w1.tv_nsec - w0.tv_nsec) / 1000);
                if (g_pcm && in_mem(g_audio_off, E1_BLOCK * 4u)) {
                    memcpy(in_blk, memp(NULL) + g_audio_off, sizeof in_blk);
                    int n = resample_44100_48000(in_blk, E1_BLOCK, out_blk,
                                                 (int)(sizeof out_blk / 4));
                    struct timespec a0, a1;
                clock_gettime(CLOCK_MONOTONIC, &a0);
                rb_push(out_blk, n);
                clock_gettime(CLOCK_MONOTONIC, &a1);
                int64_t au = (int64_t)(a1.tv_sec - a0.tv_sec) * 1000000 +
                             (a1.tv_nsec - a0.tv_nsec) / 1000;
                if (au > 0) g_audio_us_sum += (uint64_t)au;
            }
                frames_done += E1_BLOCK;
                if (g_err[0]) break;
            }
            clock_gettime(CLOCK_MONOTONIC, &ts1);
            {
                int64_t du = (int64_t)(ts1.tv_sec - ts0.tv_sec) * 1000000 +
                             (ts1.tv_nsec - ts0.tv_nsec) / 1000;
                if (du < 0) du = 0;
                g_step_us_sum += (uint64_t)du;
                g_step_count++;
                if (du > 5000) g_slow_steps++;
                if (du > g_step_us_max) { g_step_us_max = (uint32_t)du; g_max_ms = ms; }
            }
            if (g_snap_want && ms % 66 == 0) {
                uint32_t cur = rd32(p + __builtin_offsetof(e1_panel_t, lcd_writes));
                if (cur != snap_writes) {
                    pthread_mutex_lock(&g_lock);
                    memcpy(snap_lcd, memp(NULL) + p + __builtin_offsetof(e1_panel_t, lcd), sizeof snap_lcd);
                    memcpy(snap_led, memp(NULL) + p + __builtin_offsetof(e1_panel_t, led), sizeof snap_led);
                    snap_play = *((uint8_t *)(memp(NULL) + p + __builtin_offsetof(e1_panel_t, led_play_green)));
                    snap_writes = cur;
                    pthread_mutex_unlock(&g_lock);
                }
            }
            ms++;
        }
        next.tv_sec = start.tv_sec + (time_t)(ms / 1000u);
        next.tv_nsec = start.tv_nsec + (long)(ms % 1000u) * 1000000L;
        if (next.tv_nsec >= 1000000000L) { next.tv_sec++; next.tv_nsec -= 1000000000L; }
        clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &next, NULL);
    }
    if (C0(F_FLASH_SYNC)) save_flash();
    if (g_fn[F_SHUTDOWN]) C0(F_SHUTDOWN);
    return NULL;
}

void e1_core_unload(void)
{
    g_run = 0;
    if (g_thread_on) { pthread_join(g_thread, NULL); g_thread_on = 0; }
    if (g_alsa_thread_on) { pthread_join(g_alsa_thread, NULL); g_alsa_thread_on = 0; }
    if (g_pcm) { snd_pcm_close(g_pcm); g_pcm = NULL; }
    /* m3_FreeRuntime frees every loaded module; never call m3_FreeModule here. */
    if (g_rt) { m3_FreeRuntime(g_rt); g_rt = NULL; }
    g_mod = NULL;
    if (g_env) { m3_FreeEnvironment(g_env); g_env = NULL; }
#ifdef E1_AOT
    aot_close();
#endif
    free(g_wasm_bytes); g_wasm_bytes = NULL;
    memset(g_fn, 0, sizeof g_fn);
    g_core_id[0] = 0;
    g_flash_path[0] = 0;
    g_flash_size = 0;
    snap_writes = 0;
    g_snap_want = 0;
    ls_step_us = ls_audio_us = ls_tick_us = ls_frame_us = ls_waudio_us = 0;
    ls_count = 0; ls_slow = 0;
}

#ifdef E1_AOT
static int g_aot_disable;
#endif
static int core_load_impl(const char *path, char *err, size_t errn, int allow_aot)
{
    FILE *f;
    long n;
    uint8_t *bytes;
    uint32_t ver, desc, memsz;
    const char *id;

    e1_core_unload();
    g_err[0] = 0;
    f = fopen(path, "rb");
    if (!f) { snprintf(err, errn, "no firmware file"); return 0; }
    fseek(f, 0, SEEK_END); n = ftell(f); fseek(f, 0, SEEK_SET);
    if (n < 64 || n > 32 * 1024 * 1024) { fclose(f); snprintf(err, errn, "bad file size"); return 0; }
    bytes = (uint8_t *)malloc((size_t)n);
    if (!bytes || fread(bytes, 1, (size_t)n, f) != (size_t)n) {
        free(bytes); fclose(f); snprintf(err, errn, "read failed"); return 0;
    }
    fclose(f);
    if (memcmp(bytes, "\0asm", 4) != 0) { free(bytes); snprintf(err, errn, "not wasm"); return 0; }

#ifdef E1_AOT
    if (allow_aot && !g_aot_disable && aot_open(path, bytes, (size_t)n)) { free(bytes); goto common_boot; }
#endif
    g_env = m3_NewEnvironment();
    g_rt = m3_NewRuntime(g_env, 1024 * 1024, NULL);
    if (!g_env || !g_rt) { free(bytes); e1_core_unload(); snprintf(err, errn, "wasm3 init failed"); return 0; }
    g_wasm_bytes = bytes;
    M3Result r = m3_ParseModule(g_env, &g_mod, bytes, (uint32_t)n);
    if (r) { snprintf(err, errn, "parse: %s", r); goto fail; }
    r = m3_LoadModule(g_rt, g_mod);
    if (r) { snprintf(err, errn, "load: %s", r); goto fail; }
    if (!link_imports()) goto fail;
    r = m3_CompileModule(g_mod);
    if (r) { snprintf(err, errn, "compile: %s", r); goto fail; }
    for (int i = 0; i < F_N; i++) {
        r = m3_FindFunction(&g_fn[i], g_rt, FN[i].name);
        if (r) {
            g_fn[i] = NULL;
            if (i != F_BOOT_OPTIONS && i != F_FLASH_STAGE && i != F_FLASH && i != F_FLASH_DIRTY &&
                i != F_FLASH_SYNC && i != F_SHUTDOWN && i != F_MIDI_OUT_TAKE) {
                snprintf(err, errn, "export %s: %s", FN[i].name, r); goto fail;
            }
            continue;
        }
        if ((int)m3_GetArgCount(g_fn[i]) != FN[i].nargs ||
            (int)m3_GetRetCount(g_fn[i]) != FN[i].nret) {
            snprintf(err, errn, "export %s signature", FN[i].name); goto fail;
        }
    }
common_boot:
    C0(F_INITIALIZE);
    ver = C0(F_VERSION);
    if (ver != 1) { snprintf(err, errn, "rfm1_version=%u", ver); goto fail; }
    desc = C1(F_GET, E1_ABI);
    if (!desc) { snprintf(err, errn, "rfm1_get(%u)=0", E1_ABI); goto fail; }
    for (int i = 0; i <= NLAYOUT; i++) {
        int32_t v = (int32_t)C1(F_LAYOUT, (uint32_t)i);
        int32_t want = i < NLAYOUT ? E1_LAYOUT[i] : -1;
        if (v != want) { snprintf(err, errn, "layout[%d]=%d want %d", i, v, want); goto fail; }
    }
    memsz = memsize();
    if (!in_mem(desc, sizeof(e1_desc_w32)) || rd32(desc + 0) != E1_ABI) {
        snprintf(err, errn, "bad descriptor"); goto fail;
    }
    g_desc_off = desc;
    g_panel_off = rd32(desc + __builtin_offsetof(e1_desc_w32, panel));
    g_flash_size = rd32(desc + __builtin_offsetof(e1_desc_w32, flash_size));
    if (!in_mem(g_panel_off, sizeof(e1_panel_t))) { snprintf(err, errn, "panel outside memory"); goto fail; }
    {
        /* ABI-10: the 64-byte window proves nothing about NUL termination;
         * reject unterminated ids instead of letting %s run past the window. */
        uint32_t id_off = rd32(desc + __builtin_offsetof(e1_desc_w32, id));
        const char *idp = NULL;
        if (id_off && in_mem(id_off, 64) && memchr(memp(NULL) + id_off, 0, 64))
            idp = (const char *)memp(NULL) + id_off;
        snprintf(g_core_id, sizeof g_core_id, "%s", idp ? idp : "rfm1");
    }

    g_scratch = C1(F_ALLOC, E1_SCRATCH);
    g_audio_off = g_scratch + 1024u;
    if (!in_mem(g_scratch, E1_SCRATCH)) { snprintf(err, errn, "alloc scratch failed"); goto fail; }
    snprintf(g_flash_path, sizeof g_flash_path, "%s.bin", path);
    if (g_fn[F_FLASH_STAGE]) C2(F_FLASH_STAGE, 0, 0);
    memcpy(memp(NULL) + g_scratch, "fm1core:staged", sizeof "fm1core:staged");
    call(F_OPTIONS, g_scratch, 0, 0, 1);
    call(F_BOOT_OPTIONS, (uint32_t)-1, 0, (uint32_t)-1, 0);
    wr8(g_panel_off + __builtin_offsetof(e1_panel_t, ready), 2);
    C1(F_INIT, 0);
    if (g_err[0]) { snprintf(err, errn, "%s", g_err); goto fail; }
    (void)memsz;

    g_xruns = 0; g_last_xrun_ms = 0; g_slow_steps = 0; g_max_ms = 0;
    /* Reset resampler phase so every firmware starts with a clean 44.1->48k
     * time base (a stale counter from a previous core would misplace frames). */
    res_m = 0; res_k = 0; res_prev_l = res_prev_r = 0;
    g_rb_sil_frames = g_rb_sil_max = g_rb_drop_frames = 0;
    g_rb_used = g_rb_used_max = 0;
    g_alsa_short = g_alsa_eagain = g_alsa_epipe = g_alsa_recov = 0;
    /* Open the loopback device directly to bypass default's plug+softvol+dmix
     * chain (which caps buffer at 4096 frames = 85 ms).  A ~0.5 s buffer
     * absorbs wasm3/SD scheduling spikes without audible xruns. */
    if (snd_pcm_open(&g_pcm, "hw:7,0,0", SND_PCM_STREAM_PLAYBACK, SND_PCM_NONBLOCK) == 0) {
        snd_pcm_hw_params_t *hw;
        unsigned int rate = 48000;
        snd_pcm_uframes_t period = 4096, buffer = 16384;
        snd_pcm_hw_params_alloca(&hw);
        if (snd_pcm_hw_params_any(g_pcm, hw) < 0 ||
            snd_pcm_hw_params_set_access(g_pcm, hw, SND_PCM_ACCESS_RW_INTERLEAVED) < 0 ||
            snd_pcm_hw_params_set_format(g_pcm, hw, SND_PCM_FORMAT_S16_LE) < 0 ||
            snd_pcm_hw_params_set_channels(g_pcm, hw, 2) < 0 ||
            snd_pcm_hw_params_set_rate_near(g_pcm, hw, &rate, 0) < 0 ||
            snd_pcm_hw_params_set_period_size_near(g_pcm, hw, &period, 0) < 0 ||
            snd_pcm_hw_params_set_buffer_size_near(g_pcm, hw, &buffer) < 0 ||
            snd_pcm_hw_params(g_pcm, hw) < 0) {
            snd_pcm_close(g_pcm); g_pcm = NULL;
        } else {
            /* ALSA-09: log what the hardware actually agreed to, not what we
             * asked for ("near" calls may negotiate different values). */
            snd_pcm_uframes_t aperiod = 0, abuffer = 0;
            unsigned int arate = 0;
            snd_pcm_hw_params_get_rate(hw, &arate, 0);
            snd_pcm_hw_params_get_period_size(hw, &aperiod, 0);
            snd_pcm_hw_params_get_buffer_size(hw, &abuffer);
            fprintf(stderr, "e1-core: alsa hw:7,0,0 rate=%u period=%lu buffer=%lu\n",
                    arate, (unsigned long)aperiod, (unsigned long)abuffer);
        }
    }
    if (!g_pcm && snd_pcm_open(&g_pcm, "default", SND_PCM_STREAM_PLAYBACK, SND_PCM_NONBLOCK) == 0) {
        if (snd_pcm_set_params(g_pcm, SND_PCM_FORMAT_S16_LE, SND_PCM_ACCESS_RW_INTERLEAVED,
                               2, 48000, 0, 300000) != 0) {
            snd_pcm_close(g_pcm); g_pcm = NULL;
        }
    }
    pthread_mutex_lock(&g_lock);
    p_keys = p_buttons = p_keys_tap = p_buttons_tap = 0;
    memset(p_enc, 0, sizeof p_enc); p_master = -1;
    memset(snap_lcd, 0, sizeof snap_lcd);
    snap_writes = 0;
    pthread_mutex_unlock(&g_lock);

    g_rb_head = g_rb_tail = g_rb_silence = g_rb_drops = 0;
    g_last_xrun_ms = 0;
    if (!g_rb_lock_ready) {
        pthread_mutexattr_t ma;
        pthread_mutexattr_init(&ma);
        /* RT-04: priority inheritance so a SCHED_FIFO thread waiting on the
         * ring lock cannot be inverted by a normal-priority holder.  Falls
         * back to a default mutex if the kernel/glibc refuses. */
        if (pthread_mutexattr_setprotocol(&ma, PTHREAD_PRIO_INHERIT) != 0 ||
            pthread_mutex_init(&g_rb_lock, &ma) != 0)
            pthread_mutex_init(&g_rb_lock, NULL);
        pthread_mutexattr_destroy(&ma);
        g_rb_lock_ready = 1;
    }
    g_run = 1;
    if (pthread_create(&g_thread, NULL, core_thread, NULL) != 0) {
        g_run = 0; snprintf(err, errn, "pthread_create failed"); goto fail;
    }
    g_thread_on = 1;
    /* Pre-render before starting the ALSA consumer.  The consumer must also
     * fill the 16384-frame hardware buffer (pacing only lets it run ahead to
     * delay<=4096), and steady-state production exactly equals consumption,
     * so that fill comes out of the ring: 8192 prefill covers the 4096 hw
     * fill + margin without a startup burst of silence (measured 725 silence
     * frames at 4096 prefill, all before steady state). */
    for (int spin = 0; spin < 400; spin++) {
        uint32_t used;
        pthread_mutex_lock(&g_rb_lock);
        used = (g_rb_head + RB_FRAMES - g_rb_tail) % RB_FRAMES;
        pthread_mutex_unlock(&g_rb_lock);
        if (used >= 8192) break;
        struct timespec sl = {0, 1000000};
        nanosleep(&sl, NULL);
    }
    if (g_pcm) {
        if (pthread_create(&g_alsa_thread, NULL, alsa_thread, NULL) == 0)
            g_alsa_thread_on = 1;
        else
            fprintf(stderr, "e1-core: alsa_thread failed\n");
    }
    fprintf(stderr, "e1-core: loaded %s (id=%s mem=%uB flash=%uB alsa=%s 48k fifo=%d %s)\n",
            path, g_core_id, memsz, g_flash_size, g_pcm ? "on" : "off", g_sched_fifo,
#ifdef E1_AOT
            g_aot_on ? "AOT" : "wasm3");
#else
            "wasm3");
#endif
    return 1;
fail:
#ifdef E1_AOT
    /* AOT-07: an AOT .so that loads but fails the firmware self-check
     * (version/descriptor/layout/init) must fall back to wasm3, not take the
     * firmware down.  Retry once with AOT disabled. */
    if (g_aot_on) {
        fprintf(stderr, "e1-core: AOT self-check failed, retrying with wasm3\n");
        e1_core_unload();
        return core_load_impl(path, err, errn, 0);
    }
#endif
    if (g_err[0] && err && errn) snprintf(err, errn, "%s", g_err);
    e1_core_unload();
    return 0;
}

int e1_core_load(const char *path, char *err, size_t errn)
{
    int r;
#ifdef E1_AOT
    g_aot_disable = 0;   /* fresh firmware: AOT gets a new chance */
    r = core_load_impl(path, err, errn, 1);
    /* core_load_impl already retried once on AOT failure; nothing more here. */
#else
    r = core_load_impl(path, err, errn, 0);
#endif
    return r;
}

const char *e1_core_id(void) { return g_core_id; }
uint32_t e1_core_xruns(void) { return g_xruns; }
uint32_t e1_core_ring_silence(void) { return g_rb_silence; }
uint32_t e1_core_ring_drops(void) { return g_rb_drops; }
/* Fine-grained loss diagnostics (DIAG-05): frames, not just events. */
void e1_core_audio_stats(uint32_t *sil_frames, uint32_t *sil_max, uint32_t *drop_frames,
                         uint32_t *a_short, uint32_t *a_eagain, uint32_t *a_epipe,
                         uint32_t *a_recov, uint32_t *rb_used, uint32_t *rb_used_max)
{
    if (sil_frames) *sil_frames = g_rb_sil_frames;
    if (sil_max) *sil_max = g_rb_sil_max;
    if (drop_frames) *drop_frames = g_rb_drop_frames;
    if (a_short) *a_short = g_alsa_short;
    if (a_eagain) *a_eagain = g_alsa_eagain;
    if (a_epipe) *a_epipe = g_alsa_epipe;
    if (a_recov) *a_recov = g_alsa_recov;
    if (rb_used) *rb_used = g_rb_used;
    if (rb_used_max) *rb_used_max = g_rb_used_max;
}
/* Windowed stats: averages cover only the steps since the previous call, so
 * /status keeps reflecting current behaviour after long uptimes (lifetime
 * averages diluted every spike).  max/slow reset per window as well. */
void e1_core_stats(uint32_t *avg_us, uint32_t *max_us, uint32_t *audio_avg_us,
                   uint32_t *slow, uint32_t *max_at_ms, int *fifo,
                   uint32_t *tick_us, uint32_t *frame_us, uint32_t *waudio_us,
                   uint32_t *tick_n, uint32_t *frame_n, uint32_t *audio_n,
                   uint32_t *silence, uint32_t *drops)
{
    uint32_t dn = g_step_count - ls_count;
    uint32_t n = dn ? dn : 1;
    if (avg_us) *avg_us = (uint32_t)((g_step_us_sum - ls_step_us) / n);
    if (max_us) *max_us = g_step_us_max;
    if (audio_avg_us) *audio_avg_us = (uint32_t)((g_audio_us_sum - ls_audio_us) / n);
    if (slow) *slow = g_slow_steps - ls_slow;
    if (max_at_ms) *max_at_ms = g_max_ms;
    if (fifo) *fifo = g_sched_fifo;
    if (tick_us) *tick_us = (uint32_t)((g_tick_us_sum - ls_tick_us) / n);
    if (frame_us) *frame_us = (uint32_t)((g_frame_us_sum - ls_frame_us) / n);
    if (waudio_us) *waudio_us = (uint32_t)((g_waudio_us_sum - ls_waudio_us) / n);
    if (tick_n) *tick_n = dn;
    if (frame_n) *frame_n = dn / 50 + 1;
    if (audio_n) *audio_n = dn * 44100 / 1000 / E1_BLOCK + 1;
    if (silence) *silence = g_rb_silence;
    if (drops) *drops = g_rb_drops;
    ls_step_us = g_step_us_sum; ls_audio_us = g_audio_us_sum;
    ls_tick_us = g_tick_us_sum; ls_frame_us = g_frame_us_sum;
    ls_waudio_us = g_waudio_us_sum;
    ls_count = g_step_count; ls_slow = g_slow_steps;
    g_step_us_max = 0;
}

/* Lightweight freshness check for the HTTP loop: no 115 KB copy unless the
 * caller actually wants the frame (SSE client present, not headless). */
uint32_t e1_core_writes(void)
{
    if (!g_run || !g_panel_off) return 0;
    return rd32(g_panel_off + __builtin_offsetof(e1_panel_t, lcd_writes));
}

void e1_core_set_snapshot(int on)
{
    g_snap_want = on;
    if (on) snap_writes = 0;   /* force a fresh copy for the new viewer */
}

void e1_core_get_panel(uint16_t lcd[E1_LCD_W * E1_LCD_H], uint8_t led[E1_NCOL][E1_NLINE],
                       uint8_t *play_green, uint32_t *writes)
{
    pthread_mutex_lock(&g_lock);
    if (lcd) memcpy(lcd, snap_lcd, sizeof snap_lcd);
    if (led) memcpy(led, snap_led, sizeof snap_led);
    if (play_green) *play_green = snap_play;
    if (writes) *writes = snap_writes;
    pthread_mutex_unlock(&g_lock);
}

void e1_core_set_key(int k, int down)
{
    if (k < 0 || k >= E1_NKEY) return;
    pthread_mutex_lock(&g_lock);
    uint32_t bit = 1u << k;
    if (down) { p_keys |= bit; p_keys_tap |= bit; }
    else p_keys &= ~bit;
    pthread_mutex_unlock(&g_lock);
}
void e1_core_set_button(int b, int down)
{
    if (b < 0 || b >= E1_NBTN) return;
    pthread_mutex_lock(&g_lock);
    uint32_t bit = 1u << b;
    if (down) { p_buttons |= bit; p_buttons_tap |= bit; }
    else p_buttons &= ~bit;
    pthread_mutex_unlock(&g_lock);
}
void e1_core_set_enc(int e, int delta)
{
    if (e < 0 || e >= E1_NENC) return;
    pthread_mutex_lock(&g_lock);
    p_enc[e] += delta;
    pthread_mutex_unlock(&g_lock);
}
void e1_core_set_master(int v)
{
    pthread_mutex_lock(&g_lock);
    p_master = v;
    pthread_mutex_unlock(&g_lock);
}
