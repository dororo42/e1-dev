/* SPDX-License-Identifier: MPL-2.0
 * Copyright (C) 2026 RemoteFM1 contributors, E1 port */
/* e1-remotefm1: headless RemoteFM1 panel host and local firmware library for E1.
 *
 * E1 runs the firmware core; the LAN browser is a firmware library / switcher
 * (web-side control is secondary).  The local library lives under WEB_DIR:
 *   catalog.json  compact catalog derived from RemoteFM1's upstream catalog
 *   tiles.png     sprite of upstream 240x240 firmware tile screenshots
 *   fw/<id>.rfm1  firmware binaries imported from the browser (E1 has no WAN)
 *   index.html    upstream-styled firmware browser + TILES canvas preview
 *
 * The 240x240 RGB565 panel model uses RemoteFM1's rfm_screen_encode and
 * rfm_tiles_apply, streamed as TILES bodies over SSE.  Every non-loopback LAN
 * request writes /tmp/e1-activity for the launcher's idle timer.
 * C99, no external libraries, glibc <= 2.26. */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#include "rfm/screen.h"
#include "rfm/tiles_ref.h"

/* E1 .rfm1 core host (e1_core.c) */
int e1_core_load(const char *path, char *err, size_t errn);
void e1_core_unload(void);
const char *e1_core_id(void);
uint32_t e1_core_xruns(void);
void e1_core_stats(uint32_t *avg_us, uint32_t *max_us, uint32_t *audio_avg_us,
                   uint32_t *slow, uint32_t *max_at_ms, int *fifo,
                   uint32_t *tick_us, uint32_t *frame_us, uint32_t *waudio_us,
                   uint32_t *tick_n, uint32_t *frame_n, uint32_t *audio_n,
                   uint32_t *silence, uint32_t *drops);
void e1_core_get_panel(uint16_t lcd[240 * 240], uint8_t led[11][4],
                       uint8_t *play_green, uint32_t *writes);
uint32_t e1_core_writes(void);
void e1_core_set_snapshot(int on);
void e1_core_audio_stats(uint32_t *sil_frames, uint32_t *sil_max, uint32_t *drop_frames,
                         uint32_t *a_short, uint32_t *a_eagain, uint32_t *a_epipe,
                         uint32_t *a_recov, uint32_t *rb_used, uint32_t *rb_used_max);
void e1_core_set_key(int k, int down);
void e1_core_set_button(int b, int down);
void e1_core_set_enc(int e, int delta);
void e1_core_set_master(int v);

#define WEB_DEFAULT   "/mnt/sdcard/e1-linux/e1web/remotefm1/index.html"
#define TOKEN_FILE    "/mnt/sdcard/e1-linux/e1web/token"
#define MIDI_FIFO     "/tmp/e1-drum-midi.fifo"
#define MAX_CLIENTS   8
/* P2-05: a non-SSE client that stops making progress (slow request, half-open
 * peer) must not hold one of the 8 slots forever.  TCP keepalive catches the
 * peer that vanished without a FIN; the deadline catches the one that is
 * still there but never finishes its request. */
#define CLIENT_DEADLINE_S 15
#define CLIENT_INIT   8192u
#define CLIENT_MAX    (16u * 1024u * 1024u)   /* library upload cap */
#define TILES_HEX_MAX 65536
#define FW_ID_MAX     48

static volatile sig_atomic_t g_running = 1;
static uint16_t g_lcd[RFM_NPIX];        /* BE RGB565 slots, as emu_hal_t.lcd stores them */
static uint8_t g_shadow[RFM_NPIX * 2];  /* reference TILES decoder shadow */
static rfm_screen_t *g_enc;
static uint16_t g_frame;
static int g_dirty = 1;
static uint32_t g_frames_sent, g_decode_errs, g_events;
static char g_token[64], g_web_dir[512];
static char g_fw_id[FW_ID_MAX] = "none";
static char g_status[40] = "REMOTE FM1 / E1";
static int g_core_mode = 0;
static int g_headless = 0;   /* 1: skip TILES encoding entirely (headless / static thumbnail) */
static time_t g_lib_stat_at;   /* /library stats TTL cache; invalidated on writes */
static void invalidate_lib_stats(void) { g_lib_stat_at = 0; }
static uint32_t g_core_writes = 0;

static char *g_catalog;
static size_t g_catalog_len;

static int g_key_down[16];
static int g_knob[7] = {64, 64, 64, 64, 64, 64, 64};

static char g_tiles_hex[TILES_HEX_MAX];
static size_t g_tiles_len;

typedef struct {
    int fd;
    int sse;
    time_t since;          /* last progress (accept, bytes read) */
    char *buf;
    size_t len, cap;
} client_t;
static client_t g_clients[MAX_CLIENTS];

static void on_sig(int sig) { (void)sig; g_running = 0; }

/* Store a pixel as two big-endian bytes in memory (the panel's wire order). */
static uint16_t px(uint8_t r, uint8_t g, uint8_t b)
{
    uint16_t v = (uint16_t)(((r >> 3) << 11) | ((g >> 2) << 5) | (b >> 3));
    return (uint16_t)((v >> 8) | (v << 8));
}

static uint16_t C_BG, C_BACK, C_BAR, C_BORDER, C_TEXT, C_DIM, C_KEY, C_KEYACT, C_LED, C_ACCENT;

static void rect(int x, int y, int w, int h, uint16_t c)
{
    int xx, yy;
    if (x < 0) { w += x; x = 0; }
    if (y < 0) { h += y; y = 0; }
    if (x + w > (int)RFM_W) w = (int)RFM_W - x;
    if (y + h > (int)RFM_H) h = (int)RFM_H - y;
    for (yy = y; yy < y + h; yy++)
        for (xx = x; xx < x + w; xx++)
            g_lcd[yy * RFM_W + xx] = c;
}

static void disc(int cx, int cy, int r, uint16_t c)
{
    int dx, dy;
    for (dy = -r; dy <= r; dy++)
        for (dx = -r; dx <= r; dx++)
            if (dx * dx + dy * dy <= r * r)
                rect(cx + dx, cy + dy, 1, 1, c);
}

static const uint8_t FONT[][5] = {
    {' ', 0,0,0,0,0}, {'-', 0,0,0x1f,0,0}, {':', 0,0x04,0,0x04,0}, {'/', 0x01,0x02,0x04,0x08,0x10},
    {'0', 0x0e,0x11,0x13,0x15,0x0e}, {'1', 0x04,0x0c,0x04,0x04,0x0e},
    {'2', 0x0e,0x11,0x02,0x04,0x1f}, {'3', 0x1e,0x01,0x0e,0x01,0x1e},
    {'4', 0x02,0x06,0x0a,0x1f,0x02}, {'5', 0x1f,0x10,0x1e,0x01,0x1e},
    {'6', 0x06,0x10,0x1e,0x11,0x0e}, {'7', 0x1f,0x01,0x02,0x04,0x04},
    {'8', 0x0e,0x11,0x0e,0x11,0x0e}, {'9', 0x0e,0x11,0x0f,0x01,0x0e},
    {'A', 0x0e,0x11,0x1f,0x11,0x11}, {'B', 0x1e,0x11,0x1e,0x11,0x1e},
    {'C', 0x0e,0x11,0x10,0x11,0x0e}, {'D', 0x1e,0x11,0x11,0x11,0x1e},
    {'E', 0x1f,0x10,0x1e,0x10,0x1f}, {'F', 0x1f,0x10,0x1e,0x10,0x10},
    {'G', 0x0e,0x11,0x17,0x11,0x0f}, {'H', 0x11,0x11,0x1f,0x11,0x11},
    {'I', 0x0e,0x04,0x04,0x04,0x0e}, {'J', 0x07,0x02,0x02,0x12,0x0c},
    {'K', 0x11,0x12,0x1c,0x12,0x11}, {'L', 0x10,0x10,0x10,0x10,0x1f},
    {'M', 0x11,0x1b,0x15,0x11,0x11}, {'N', 0x11,0x19,0x15,0x13,0x11},
    {'O', 0x0e,0x11,0x11,0x11,0x0e}, {'P', 0x1e,0x11,0x1e,0x10,0x10},
    {'Q', 0x0e,0x11,0x11,0x15,0x0f}, {'R', 0x1e,0x11,0x1e,0x12,0x11},
    {'S', 0x0f,0x10,0x0e,0x01,0x1e}, {'T', 0x1f,0x04,0x04,0x04,0x04},
    {'U', 0x11,0x11,0x11,0x11,0x0e}, {'V', 0x11,0x11,0x11,0x0a,0x04},
    {'W', 0x11,0x11,0x15,0x1b,0x11}, {'X', 0x11,0x0a,0x04,0x0a,0x11},
    {'Y', 0x11,0x0a,0x04,0x04,0x04}, {'Z', 0x1f,0x02,0x04,0x08,0x1f}
};

static int font_idx(char c)
{
    if (c >= 'a' && c <= 'z') c = (char)(c - 'a' + 'A');
    if (c == ' ') return 0;
    if (c == '-') return 1;
    if (c == ':') return 2;
    if (c == '/') return 3;
    if (c >= '0' && c <= '9') return 4 + (c - '0');
    if (c >= 'A' && c <= 'Z') return 14 + (c - 'A');
    return 0;
}

static void text(int x, int y, const char *s, uint16_t c, int scale)
{
    while (*s) {
        int idx = font_idx(*s++), r, col;
        for (r = 0; r < 7; r++)
            for (col = 0; col < 5; col++)
                if (FONT[idx][r] & (1u << (4 - col)))
                    rect(x + col * scale, y + r * scale, scale, scale, c);
        x += 6 * scale;
    }
}

/* A firmware's id picks its panel accent (like the upstream iOS hue rule). */
static void theme_for_fw(const char *id)
{
    uint32_t h = 2166136261u;
    const unsigned char *p = (const unsigned char *)id;
    uint8_t r, g, b;
    while (*p) { h ^= *p++; h *= 16777619u; }
    r = (uint8_t)(110 + (h & 127));
    g = (uint8_t)(110 + ((h >> 8) & 127));
    b = (uint8_t)(110 + ((h >> 16) & 127));
    C_ACCENT = px(r, g, b);
    C_LED    = px((uint8_t)(r / 2 + 60), (uint8_t)(g / 2 + 90), (uint8_t)(b / 2 + 60));
}

static void draw_panel(void)
{
    int i, active, x, y;
    rect(0, 0, RFM_W, RFM_H, C_BACK);
    rect(0, 0, RFM_W, 24, C_BAR);
    rect(0, 24, RFM_W, 1, C_BORDER);
    text(8, 8, g_fw_id, C_TEXT, 1);
    for (i = 0; i < 11; i++)
        rect(166 + i * 6, 9, 4, 6, (i < 8) ? C_LED : C_DIM);

    for (i = 0; i < 7; i++) {
        int cx = 24 + i * 32, cy = 48;
        disc(cx, cy, 11, C_BORDER);
        disc(cx, cy, 9, C_BAR);
        {
            double ang = 3.14159265 * (0.75 + 1.5 * (g_knob[i] / 127.0));
            int kx = cx + (int)(7.0 * cos(ang));
            int ky = cy - (int)(7.0 * sin(ang));
            rect(kx - 1, ky - 1, 3, 3, C_ACCENT);
        }
    }

    rect(12, 72, 216, 58, C_BAR);
    rect(12, 72, 216, 1, C_BORDER);
    rect(12, 129, 216, 1, C_BORDER);
    text(18, 82, g_status, C_TEXT, 2);
    text(18, 108, "FW / E1 HEADLESS", C_DIM, 1);

    for (i = 0; i < 16; i++) {
        int octave = i / 8, step = i % 8;
        const int white_x[8] = {0, 13, 26, 39, 52, 65, 78, 91};
        const int black_after[8] = {1, 1, 0, 1, 1, 1, 0, 0};
        if (black_after[step] && step < 7) {
            x = 18 + octave * 104 + white_x[step] + 10;
            y = 144;
            rect(x, y, 8, 48, g_key_down[i] ? C_KEYACT : C_BG);
            rect(x, y, 8, 1, C_BORDER);
        }
    }
    for (i = 0; i < 16; i++) {
        int octave = i / 8, step = i % 8;
        const int white_x[8] = {0, 13, 26, 39, 52, 65, 78, 91};
        const int black_after[8] = {1, 1, 0, 1, 1, 1, 0, 0};
        if (!black_after[step] || step == 7) {
            x = 18 + octave * 104 + white_x[step];
            y = 144;
            rect(x, y, 12, 80, g_key_down[i] ? C_KEYACT : C_KEY);
            rect(x, y, 12, 1, C_BORDER);
        }
    }
    active = 0;
    for (i = 0; i < 16; i++) active += g_key_down[i];
    rect(12, 230, 216, 4, C_DIM);
    rect(12, 230, 216 * active / 16, 4, C_ACCENT);
    g_dirty = 1;
}

static void emit_tiles(void *ctx, const uint8_t *body, uint32_t n, int last)
{
    rfm_tiles_info_t info;
    uint32_t i;
    (void)ctx; (void)last;
    if (rfm_tiles_apply(g_shadow, body, n, 1, &info) != RFM_REF_OK)
        g_decode_errs++;
    for (i = 0; i < n && g_tiles_len + 2 < TILES_HEX_MAX; i++) {
        static const char hex[] = "0123456789abcdef";
        g_tiles_hex[g_tiles_len++] = hex[body[i] >> 4];
        g_tiles_hex[g_tiles_len++] = hex[body[i] & 15];
    }
}

static int write_all(int fd, const char *p, size_t n)
{
    /* Short deadline: a stalled SSE client must not starve the MIDI/encode
     * loop (one slow browser used to be able to block this thread 10 s). */
    time_t deadline = time(NULL) + 2;
    while (n > 0) {
        ssize_t w = write(fd, p, n);
        if (w < 0) {
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                struct pollfd pfd;
                pfd.fd = fd; pfd.events = POLLOUT; pfd.revents = 0;
                if (poll(&pfd, 1, 500) <= 0 && time(NULL) > deadline) return -1;
                continue;
            }
            return -1;
        }
        if (w == 0) return -1;
        p += w; n -= (size_t)w;
    }
    return 0;
}

/* P2-06: one owner for client fd + buffer teardown; prevents SSE buf leaks. */
static void client_close(int i)
{
    client_t *c = &g_clients[i];
    if (c->fd >= 0) close(c->fd);
    c->fd = -1;
    free(c->buf);
    c->buf = NULL;
    c->cap = c->len = 0;
    c->sse = 0;
    c->since = 0;
}
/* P2-05: detect a peer that disappeared (phone left Wi-Fi, NAT timeout)
 * without a FIN, so the slot is freed instead of being held forever. */
static void client_set_keepalive(int fd)
{
    int one = 1, idle = 30, intvl = 10, cnt = 3;
    (void)setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof one);
    (void)setsockopt(fd, IPPROTO_TCP, TCP_KEEPIDLE, &idle, sizeof idle);
    (void)setsockopt(fd, IPPROTO_TCP, TCP_KEEPINTVL, &intvl, sizeof intvl);
    (void)setsockopt(fd, IPPROTO_TCP, TCP_KEEPCNT, &cnt, sizeof cnt);
}
static void broadcast_tiles(void)
{
    char hdr[64];
    size_t hlen;
    int i;
    if (g_tiles_len == 0) return;
    hlen = (size_t)snprintf(hdr, sizeof hdr, "event: tiles\ndata: ");
    for (i = 0; i < MAX_CLIENTS; i++) {
        if (!g_clients[i].sse || g_clients[i].fd < 0) continue;
        if (write_all(g_clients[i].fd, hdr, hlen) ||
            write_all(g_clients[i].fd, g_tiles_hex, g_tiles_len) ||
            write_all(g_clients[i].fd, "\n\n", 2)) {
            client_close(i);
        }
    }
}

static void encode_and_broadcast(void)
{
    g_tiles_len = 0;
    rfm_screen_submit(g_enc, g_lcd);
    while (rfm_screen_pending(g_enc)) {
        if (g_tiles_len + 4096 >= TILES_HEX_MAX)
            return;   /* never broadcast a partial frame */
        if (rfm_screen_encode(g_enc, g_frame++, 14000, 1024, emit_tiles, NULL, NULL) == 0)
            break;
        g_frames_sent++;
    }
    g_dirty = 0;
    broadcast_tiles();
}

static char *join_path(const char *name)
{
    char *out = (char *)malloc(strlen(g_web_dir) + strlen(name) + 2);
    if (!out) return NULL;
    sprintf(out, "%s/%s", g_web_dir, name);
    return out;
}

static int safe_id(const char *s)
{
    size_t i, n;
    if (!s || !*s) return 0;
    n = strlen(s);
    if (n > FW_ID_MAX) return 0;
    for (i = 0; i < n; i++) {
        char c = s[i];
        if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
              (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.'))
            return 0;
    }
    return 1;
}

static int catalog_has_id(const char *id)
{
    char needle[FW_ID_MAX + 16];
    if (!g_catalog || !safe_id(id)) return 0;
    snprintf(needle, sizeof needle, "\"id\":\"%s\"", id);
    if (strstr(g_catalog, needle)) return 1;
    snprintf(needle, sizeof needle, "\"id\": \"%s\"", id);
    return strstr(g_catalog, needle) != NULL;
}

static int load_catalog(void)
{
    char *path = join_path("catalog.json");
    FILE *f;
    long n;
    char *tmp;
    if (!path) return 0;
    f = fopen(path, "rb");
    free(path);
    if (!f) return 0;
    fseek(f, 0, SEEK_END);
    n = ftell(f);
    fseek(f, 0, SEEK_SET);
    if (n < 16 || n > 2 * 1024 * 1024) { fclose(f); return 0; }
    tmp = (char *)malloc((size_t)n + 1);
    if (!tmp) { fclose(f); return 0; }
    if (fread(tmp, 1, (size_t)n, f) != (size_t)n) { free(tmp); fclose(f); return 0; }
    tmp[n] = 0;
    fclose(f);
    if (!strstr(tmp, "\"firmwares\"")) { free(tmp); return 0; }
    free(g_catalog);
    g_catalog = tmp;
    g_catalog_len = (size_t)n;
    return 1;
}

static int write_atomic(const char *name, const uint8_t *data, size_t n)
{
    char *path = join_path(name), *tmp;
    FILE *f;
    int ok = 0;
    if (!path) return 0;
    tmp = (char *)malloc(strlen(path) + 16);
    if (!tmp) { free(path); return 0; }
    sprintf(tmp, "%s.%d", path, (int)getpid());
    f = fopen(tmp, "wb");
    if (f) {
        int wok = fwrite(data, 1, n, f) == n;
        int cok = fclose(f) == 0;              /* P2-07: never leak fd on short write */
        ok = wok && cok;
        if (ok) ok = rename(tmp, path) == 0;
        if (!ok) unlink(tmp);
    }
    free(tmp);
    free(path);
    return ok;
}
static int fw_select(const char *id);
static int fw_select_core(const char *id);
void e1_sha256_hex(const uint8_t *data, size_t len, char hex[65]);
/* P2-09: escape untrusted metadata before embedding in .meta JSON. */
static void json_esc(const char *s, char *out, size_t cap)
{
    size_t o = 0;
    if (!s) s = "";
    for (; *s && o + 7 < cap; s++) {
        unsigned char ch = (unsigned char)*s;
        if (ch == '"' || ch == '\\') { out[o++] = '\\'; out[o++] = (char)ch; }
        else if (ch < 32) o += (size_t)snprintf(out + o, cap - o, "\\u%04x", ch);
        else out[o++] = (char)ch;
    }
    out[o] = 0;
}
/* Shared firmware install: staged write + SHA check + rollback on reload failure. */
static int install_fw_bytes(const char *id, const char *fmt, const char *ver,
                            const char *sha, const uint8_t *buf, size_t n,
                            char *out_name, size_t out_cap)
{
    char name[320], mp[320], meta[640], got[65], vesc[128], shesc[160];
    char *pname, *pbak, *pstage;
    FILE *sf;
    int active, have_bak = 0;
    if (!safe_id(id) || n <= 8 || n > 15u * 1024u * 1024u) return 0;
    if (strcmp(fmt, "fwsc") != 0) {
        fmt = "rfm1";
        if (memcmp(buf, "\0asm", 4) != 0) return 0;   /* reject invalid wasm */
    }
    if (sha && sha[0]) {                              /* verify declared SHA-256 */
        size_t i, sl = strlen(sha);
        if (sl != 64) return 0;
        for (i = 0; i < sl; i++) if (!isxdigit((unsigned char)sha[i])) return 0;
        e1_sha256_hex(buf, n, got);
        if (strcasecmp(sha, got) != 0) return 0;
    }
    snprintf(name, sizeof name, "fw/%s.%s", id, fmt);
    pname = join_path(name);
    {
        char bname[360], sname[360];
        snprintf(bname, sizeof bname, "%s.bak", name);
        snprintf(sname, sizeof sname, "%s.stage", name);
        pbak = join_path(bname);
        pstage = join_path(sname);
    }
    if (!pname || !pbak || !pstage) { free(pname); free(pbak); free(pstage); return 0; }
    active = (strcmp(id, g_fw_id) == 0 && strcmp(fmt, "rfm1") == 0);
    sf = fopen(pstage, "wb");
    if (!sf) { free(pname); free(pbak); free(pstage); return 0; }
    {
        int wok = fwrite(buf, 1, n, sf) == n;
        int cok = fclose(sf) == 0;
        if (!wok || !cok) { unlink(pstage); free(pname); free(pbak); free(pstage); return 0; }
    }
    if (active) {
        /* Keep the known-good core file so a failed reload can restore it. */
        unlink(pbak);
        if (access(pname, R_OK) == 0 && rename(pname, pbak) == 0) have_bak = 1;
        if (!have_bak) { unlink(pstage); free(pname); free(pbak); free(pstage); return 0; }
    }
    if (rename(pstage, pname) != 0) {
        if (have_bak) rename(pbak, pname);
        unlink(pstage); free(pname); free(pbak); free(pstage); return 0;
    }
    if (active && !fw_select_core(id)) {
        /* P1-04: bad update must not leave the active core broken. */
        unlink(pname);
        rename(pbak, pname);
        (void)fw_select(id);
        free(pname); free(pbak); free(pstage);
        return 0;
    }
    if (have_bak) unlink(pbak);
    free(pname); free(pbak); free(pstage);
    invalidate_lib_stats();   /* installed count must be fresh on next GET /library */
    if (out_name) snprintf(out_name, out_cap, "%s", name);
    if (ver && ver[0]) {
        snprintf(mp, sizeof mp, "fw/%s.meta", id);
        json_esc(ver, vesc, sizeof vesc);
        json_esc(sha ? sha : "", shesc, sizeof shesc);
        snprintf(meta, sizeof meta,
                 "{\"id\":\"%s\",\"version\":\"%s\",\"sha256\":\"%s\",\"bytes\":%zu}\n",
                 id, vesc, shesc, n);
        (void)write_atomic(mp, (const uint8_t *)meta, strlen(meta));
    }
    return 1;
}



/* Persist last used firmware and favorites alongside the library files. */
static void remember_last_fw(const char *id)
{
    char *path = join_path("last-fw.txt");
    if (!path || !safe_id(id)) { free(path); return; }
    {
        char body[FW_ID_MAX + 8];
        int n = snprintf(body, sizeof body, "%s\n", id);
        (void)write_atomic("last-fw.txt", (const uint8_t *)body, (size_t)n);
    }
    free(path);
}
static void load_last_fw(char *out, size_t cap)
{
    char *path = join_path("last-fw.txt");
    FILE *f;
    out[0] = 0;
    if (!path) return;
    f = fopen(path, "rb");
    free(path);
    if (!f) return;
    if (fgets(out, (int)cap, f)) {
        size_t l = strlen(out);
        while (l && (out[l - 1] == '\n' || out[l - 1] == '\r')) out[--l] = 0;
    }
    fclose(f);
    if (!safe_id(out)) out[0] = 0;
}
static void favorites_json(char *out, size_t cap)
{
    char *path = join_path("favorites.txt");
    FILE *tf = path ? fopen(path, "rb") : NULL;
    size_t len = 0;
    free(path);
    out[0] = 0;
    len += (size_t)snprintf(out + len, cap - len, "{\"ok\":true,\"ids\":[");
    if (tf) {
        char id[128];
        int first = 1;
        while (fgets(id, sizeof id, tf) && len + 200 < cap) {
            size_t l = strlen(id);
            while (l && (id[l - 1] == '\n' || id[l - 1] == '\r')) id[--l] = 0;
            if (!safe_id(id)) continue;
            len += (size_t)snprintf(out + len, cap - len, "%s\"%s\"", first ? "" : ",", id);
            first = 0;
        }
        fclose(tf);
    }
    snprintf(out + len, cap - len, "]}\n");
}
static void favorite_set(const char *id, int on)
{
    char *path = join_path("favorites.txt");
    FILE *f = path ? fopen(path, "rb") : NULL;
    char keep[64][FW_ID_MAX + 1];
    int n = 0, found = 0, i;
    char body[4096];
    size_t len = 0;
    free(path);
    if (!safe_id(id)) return;
    if (f) {
        char line[128];
        while (fgets(line, sizeof line, f) && n < 64) {
            size_t l = strlen(line);
            while (l && (line[l - 1] == '\n' || line[l - 1] == '\r')) line[--l] = 0;
            if (!safe_id(line)) continue;
            if (strcmp(line, id) == 0) { found = 1; if (!on) continue; }
            snprintf(keep[n++], sizeof keep[0], "%s", line);
        }
        fclose(f);
    }
    if (on && !found && n < 64) snprintf(keep[n++], sizeof keep[0], "%s", id);
    for (i = 0; i < n && len + 80 < sizeof body; i++)
        len += (size_t)snprintf(body + len, sizeof body - len, "%s\n", keep[i]);
    (void)write_atomic("favorites.txt", (const uint8_t *)body, len);
}
static int fw_select_core(const char *id)
{
    char path[640], err[256] = "";
    if (!catalog_has_id(id)) return 0;
    snprintf(path, sizeof path, "%s/fw/%s.rfm1", g_web_dir, id);
    if (access(path, R_OK) == 0) {
        if (!e1_core_load(path, err, sizeof err)) {
            fprintf(stderr, "e1-remotefm1: core %s failed: %s (demo panel fallback)\n", id, err);
            g_core_mode = 0;
            e1_core_unload();
            {
                /* still populate demo panel state, but report failure to
                 * install_fw_bytes() so a bad update rolls back (P1-04) */
                snprintf(g_fw_id, sizeof g_fw_id, "%s", id);
                snprintf(g_status, sizeof g_status, "FW %s", id);
                theme_for_fw(g_fw_id);
                draw_panel();
                rfm_screen_invalidate(g_enc);
                return 0;
            }
        } else {
            g_core_mode = 1;
            g_core_writes = 0;
            snprintf(g_fw_id, sizeof g_fw_id, "%s", e1_core_id()[0] ? e1_core_id() : id);
            snprintf(g_status, sizeof g_status, "FW %s", id);
            theme_for_fw(g_fw_id);
            rfm_screen_invalidate(g_enc);
            remember_last_fw(g_fw_id);
            fprintf(stderr, "e1-remotefm1: firmware=%s core=%s\n", id, g_fw_id);
            return 1;
        }
    } else {
        e1_core_unload();
        g_core_mode = 0;
    }
    snprintf(g_fw_id, sizeof g_fw_id, "%s", id);
    snprintf(g_status, sizeof g_status, "FW %s", id);
    theme_for_fw(g_fw_id);
    remember_last_fw(g_fw_id);
    draw_panel();
    rfm_screen_invalidate(g_enc);
    fprintf(stderr, "e1-remotefm1: firmware=%s (demo panel)\n", id);
    return 1;
}
static int fw_select(const char *id)
{
    /* Demo-panel fallback is allowed when the user picks a catalog-only core;
     * install_fw_bytes() uses fw_select_core() to detect bad updates. */
    (void)fw_select_core(id);
    return 1;
}

/* Find a JSON string field inside the same object as "id":"<id>". */
static int json_field_near(const char *json, const char *field, const char *id,
                           char *out, size_t outn)
{
    char needle[FW_ID_MAX + 16], fkey[48];
    const char *p, *end, *s;
    size_t i = 0;
    if (!json || !id) return 0;
    snprintf(needle, sizeof needle, "\"id\":\"%s\"", id);
    p = strstr(json, needle);
    if (!p) return 0;
    end = strchr(p, '}');
    if (!end || end - p > 2048) end = p + 1024;
    snprintf(fkey, sizeof fkey, "\"%s\":\"", field);
    s = p;
    while (s < end && !(s = strstr(s, fkey))) {}
    if (!s || s >= end) return 0;
    s += strlen(fkey);
    while (*s && *s != '"' && s < end && i + 1 < outn) out[i++] = *s++;
    out[i] = 0;
    return 1;
}

static void library_stats(uint32_t *fw_count, uint64_t *fw_bytes,
                          uint32_t *installed, uint32_t *updates)
{
    char *dir = join_path("fw");
    DIR *d;
    struct dirent *e;
    *fw_count = 0; *fw_bytes = 0; *installed = 0; *updates = 0;
    if (!dir) return;
    d = opendir(dir);
    if (d) {
        while ((e = readdir(d))) {
            char p[640], id[FW_ID_MAX + 1] = "", ext[16] = "", mp[640];
            struct stat st;
            const char *dot;
            size_t il;
            if (e->d_name[0] == '.') continue;
            snprintf(p, sizeof p, "%s/%s", dir, e->d_name);
            if (stat(p, &st) != 0 || !S_ISREG(st.st_mode)) continue;
            dot = strrchr(e->d_name, '.');
            if (!dot) continue;
            snprintf(ext, sizeof ext, "%s", dot);
            if (strcmp(ext, ".rfm1") != 0 && strcmp(ext, ".fwsc") != 0) continue;
            (*fw_count)++;
            *fw_bytes += (uint64_t)st.st_size;
            il = (size_t)(dot - e->d_name);
            if (il == 0 || il >= sizeof id) continue;
            memcpy(id, e->d_name, il); id[il] = 0;
            if (!safe_id(id)) continue;
            snprintf(mp, sizeof mp, "%s/%s.meta", dir, id);
            {
                FILE *mf = fopen(mp, "rb");
                char mbuf[512], cur_ver[96] = "", cat_ver[96] = "";
                size_t mn = mf ? fread(mbuf, 1, sizeof mbuf - 1, mf) : 0;
                if (mf) { mbuf[mn] = 0; fclose(mf); }
                if (json_field_near(g_catalog, "version", id, cat_ver, sizeof cat_ver)) {
                    (*installed)++;
                    if (mn && json_field_near(mbuf, "version", id, cur_ver, sizeof cur_ver) &&
                        strcmp(cur_ver, cat_ver) != 0)
                        (*updates)++;
                }
            }
        }
        closedir(d);
    }
    free(dir);
}

/* Proxy a BT status/action request to the drummed /api/bt endpoint on 18080.
 * Using a loopback socket keeps X-E1-Request and Origin internal and avoids
 * browser CORS restrictions between :18098 and :18080. */
static int api_proxy(const char *path, const char *post_body, char *out, size_t outn)
{
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in sa;
    struct timeval tv = {30, 0};
    char req[1024], hdr[2048], *body;
    size_t sent = 0, got = 0;
    ssize_t r;
    int ok = 0;
    if (fd < 0) return 0;
    memset(&sa, 0, sizeof sa);
    sa.sin_family = AF_INET;
    sa.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    sa.sin_port = htons(18080);
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
    if (connect(fd, (struct sockaddr *)&sa, sizeof sa) != 0) { close(fd); return 0; }
    if (post_body) {
        snprintf(req, sizeof req,
            "POST %s HTTP/1.1\r\nHost: 127.0.0.1:18080\r\n"
            "X-E1-Request: 1\r\nOrigin: http://127.0.0.1:18080\r\n"
            "Content-Type: application/x-www-form-urlencoded\r\n"
            "Content-Length: %zu\r\nConnection: close\r\n\r\n%s",
            path, strlen(post_body), post_body);
    } else {
        snprintf(req, sizeof req,
            "GET %s HTTP/1.1\r\nHost: 127.0.0.1:18080\r\nConnection: close\r\n\r\n", path);
    }
    while (sent < strlen(req)) {
        r = write(fd, req + sent, strlen(req) - sent);
        if (r <= 0) { close(fd); return 0; }
        sent += (size_t)r;
    }
    while (got < sizeof hdr - 1 && (r = read(fd, hdr + got, sizeof hdr - 1 - got)) > 0)
        got += (size_t)r;
    hdr[got] = 0;
    body = strstr(hdr, "\r\n\r\n");
    if (body) {
        body += 4;
        snprintf(out, outn, "%s", body);
        ok = 1;
    }
    close(fd);
    return ok;
}

/* Mirror api.sh note_activity: a non-loopback LAN client using this panel
 * counts as user activity for the launcher's idle timer.  The launcher polls
 * /api/radio every 3 s, which aggregates /tmp/e1-activity. */
static void note_activity(int fd)
{
    struct sockaddr_storage sa;
    socklen_t sl = sizeof sa;
    const char *path = getenv("E1_ACTIVITY_FILE");
    char tmp[128], buf[32];
    time_t now;
    FILE *f;
    int loopback = 0;

    if (getpeername(fd, (struct sockaddr *)&sa, &sl) < 0) return;
    if (sa.ss_family == AF_INET) {
        uint32_t a = ntohl(((struct sockaddr_in *)&sa)->sin_addr.s_addr);
        loopback = (a >> 24) == 127u;
    } else if (sa.ss_family == AF_INET6) {
        static const uint8_t lo6[16] = {0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,1};
        loopback = memcmp(((struct sockaddr_in6 *)&sa)->sin6_addr.s6_addr, lo6, 16) == 0;
    } else {
        return;
    }
    if (loopback) return;
    if (!path || !*path) path = "/tmp/e1-activity";
    now = time(NULL);
    snprintf(buf, sizeof buf, "%ld\n", (long)now);
    snprintf(tmp, sizeof tmp, "%s.%d", path, (int)getpid());
    f = fopen(tmp, "w");
    if (!f) return;
    fputs(buf, f);
    fclose(f);
    rename(tmp, path);
}

static int has_token(const char *req)
{
    char qtok[80] = "", ck[80] = "";
    const char *p = strstr(req, "token=");
    if (p) {
        size_t n = 0;
        p += 6;
        while (*p && *p != '&' && *p != ' ' && *p != '\r' && n < sizeof qtok - 1)
            qtok[n++] = *p++;
        qtok[n] = 0;
    }
    p = strcasestr(req, "Cookie:");
    if (p) {
        const char *c = strstr(p, "e1tok=");
        if (c) {
            size_t n = 0;
            c += 6;
            while (*c && *c != ';' && *c != '\r' && n < sizeof ck - 1)
                ck[n++] = *c++;
            ck[n] = 0;
        }
    }
    if (qtok[0] == '\0' && ck[0] == '\0') return 1;
    return (g_token[0] && (strcmp(qtok, g_token) == 0 || strcmp(ck, g_token) == 0));
}

static const char *content_type(const char *name)
{
    if (strstr(name, ".json")) return "application/json; charset=utf-8";
    if (strstr(name, ".png"))  return "image/png";
    if (strstr(name, ".css"))  return "text/css; charset=utf-8";
    if (strstr(name, ".woff")) return "font/woff";
    if (strstr(name, ".rfm1") || strstr(name, ".fwsc")) return "application/octet-stream";
    return "text/html; charset=utf-8";
}

static int serve_file(int fd, const char *name)
{
    char *path = join_path(name);
    FILE *f;
    struct stat st;
    char hdr[256];
    int n;
    if (!path) return -1;
    f = fopen(path, "rb");
    free(path);
    if (!f) return -1;
    if (fstat(fileno(f), &st) != 0 || !S_ISREG(st.st_mode) || st.st_size > 16 * 1024 * 1024) {
        fclose(f); return -1;
    }
    n = snprintf(hdr, sizeof hdr,
        "HTTP/1.1 200 OK\r\nContent-Type: %s\r\nContent-Length: %lld\r\n"
        "Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n",
        content_type(name), (long long)st.st_size);
    if (write_all(fd, hdr, (size_t)n)) { fclose(f); return -1; }
    for (;;) {
        uint8_t buf[8192];
        size_t r = fread(buf, 1, sizeof buf, f);
        if (r == 0) break;
        if (write_all(fd, (const char *)buf, r)) { fclose(f); return -1; }
    }
    fclose(f);
    return 0;
}

static int write_resp(int fd, int code, const char *ct, const char *body)
{
    char hdr[256];
    int n = snprintf(hdr, sizeof hdr,
        "HTTP/1.1 %d %s\r\nContent-Type: %s\r\nContent-Length: %zu\r\n"
        "Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n",
        code, code == 200 ? "OK" : (code == 401 ? "Unauthorized" :
              (code == 403 ? "Forbidden" : (code == 404 ? "Not Found" : "Bad Request"))),
        ct, strlen(body));
    if (write_all(fd, hdr, (size_t)n)) return -1;
    return write_all(fd, body, strlen(body));
}

static void handle_event(const char *body)
{
    char kind[16] = "", val[16] = "";
    int n = 0, v = 0;
    if (sscanf(body, "key=%15[^&]&down=%15s", kind, val) == 2) {
        n = atoi(kind); v = atoi(val);
        if (n >= 0 && n < 16) {
            g_key_down[n] = !!v;
            snprintf(g_status, sizeof g_status, "KEY %d %s", n, v ? "ON" : "OFF");
            g_events++;
            g_dirty = 1;
        }
    } else if (sscanf(body, "knob=%15[^&]&val=%15s", kind, val) == 2) {
        n = atoi(kind); v = atoi(val);
        if (n >= 0 && n < 7) {
            g_knob[n] = (v < 0) ? 0 : (v > 127 ? 127 : v);
            snprintf(g_status, sizeof g_status, "ENC %d %03d", n, g_knob[n]);
            g_events++;
            g_dirty = 1;
        }
    }
    if (g_core_mode) {
        if (sscanf(body, "key=%15[^&]&down=%15s", kind, val) == 2) {
            n = atoi(kind); v = atoi(val);
            if (n >= 0 && n < 27) e1_core_set_key(n, v);
        } else if (sscanf(body, "button=%15[^&]&down=%15s", kind, val) == 2) {
            n = atoi(kind); v = atoi(val);
            if (n >= 0 && n < 14) e1_core_set_button(n, v);
        } else if (sscanf(body, "knob=%15[^&]&val=%15s", kind, val) == 2) {
            n = atoi(kind); v = atoi(val);
            if (n >= 0 && n < 7) e1_core_set_enc(n, v - 64);
        } else if (sscanf(body, "master=%15s", val) == 1) {
            e1_core_set_master(atoi(val));
        }
    }
    (void)n; (void)v;
    /* No per-event stderr write: key/knob streams hit this dozens per
     * second and the log lives on SD; g_events is the observable counter. */
}

/* Extract a single header value into out (case-insensitive header name). */
static int get_header(const char *req, const char *name, char *out, size_t outn)
{
    const char *p = strcasestr(req, name);
    size_t i = 0;
    if (!p) return 0;
    p += strlen(name);
    while (*p == ' ' || *p == '\t') p++;
    while (*p && *p != '\r' && *p != '\n' && i + 1 < outn) out[i++] = *p++;
    out[i] = 0;
    return 1;
}

static void handle_client(client_t *c)
{
    char *hdr_end, *line;
    size_t body_off, cl = 0, n;
    int is_post, is_stream, is_status, is_stop, is_fw_post, is_fw_get, is_lib_get, is_preview;
    int is_lib_cat, is_lib_tiles, is_lib_fw, is_lib_fw_path, is_fav_get, is_fav_post, is_bt_get, is_bt_dev_get, is_bt_post;
    char host[128] = "", oh[128] = "", org_hdr[256] = "";

    if (c->len < 4) return;
    hdr_end = strstr(c->buf, "\r\n\r\n");
    if (!hdr_end) return;
    note_activity(c->fd);

    line = c->buf;
    is_post = strncmp(line, "POST ", 5) == 0;
    is_stream = strncmp(line, "GET /stream", 11) == 0;
    is_status = strncmp(line, "GET /status", 11) == 0;
    is_stop = strncmp(line, "POST /stop", 10) == 0;
    is_fw_post = strncmp(line, "POST /firmware", 14) == 0;
    is_preview = strncmp(line, "POST /preview", 13) == 0;
    is_fw_get = strncmp(line, "GET /firmware", 13) == 0;
    is_lib_get = strncmp(line, "GET /library", 12) == 0;
    is_lib_cat = strncmp(line, "POST /library/catalog", 21) == 0;
    is_lib_tiles = strncmp(line, "POST /library/tiles", 19) == 0;
    is_lib_fw = strncmp(line, "POST /library/fw", 16) == 0 && line[16] != '/';
    is_lib_fw_path = strncmp(line, "POST /library/fw/path", 21) == 0;
    is_fav_get = strncmp(line, "GET /favorites", 14) == 0;
    is_fav_post = strncmp(line, "POST /favorite", 14) == 0;
    is_bt_get = strncmp(line, "GET /bt", 7) == 0;
    is_bt_dev_get = strncmp(line, "GET /bt/devices", 15) == 0;
    is_bt_post = strncmp(line, "POST /bt", 8) == 0;
    {
        /* Content-Length is before the blank line, so search from the start. */
        char *hp = strcasestr(c->buf, "Content-Length:");
        if (hp) cl = (size_t)atoi(hp + 15);
        if (cl > CLIENT_MAX - 4096u) cl = CLIENT_MAX - 4096u;
    }
    body_off = (size_t)(hdr_end + 4 - c->buf);
    if (c->len < body_off + cl) return;   /* wait for full body */
    if (body_off + cl < c->cap) c->buf[body_off + cl] = 0;
    n = cl;

    if (!has_token(c->buf)) {
        write_resp(c->fd, 401, "text/plain", "bad token\n");
        goto done;
    }
    if (is_post) {
        /* Same-origin / same-device write gate, mirroring api.sh lan_write_ok. */
        if (!strcasestr(c->buf, "X-E1-Request: 1") ||
            !get_header(c->buf, "Host:", host, sizeof host)) {
            write_resp(c->fd, 403, "text/plain", "bad request origin\n");
            goto done;
        }
        if (get_header(c->buf, "Origin:", org_hdr, sizeof org_hdr) &&
            sscanf(org_hdr, " http://%127[^/\r]", oh) == 1 &&
            strcmp(host, oh) != 0) {
            write_resp(c->fd, 403, "text/plain", "bad origin\n");
            goto done;
        }
        if (is_stop) {
            g_running = 0;
            write_resp(c->fd, 200, "application/json", "{\"ok\":true}\n");
            goto done;
        }
        if (is_preview) {
            g_headless = (strstr(c->buf + body_off, "mode=headless") != NULL ||
                          strstr(c->buf + body_off, "mode=off") != NULL);
            if (!g_headless) rfm_screen_invalidate(g_enc);
            write_resp(c->fd, 200, "application/json",
                       g_headless ? "{\"ok\":true,\"headless\":true}\n"
                                  : "{\"ok\":true,\"headless\":false}\n");
            goto done;
        }
        if (is_fw_post) {
            char id[FW_ID_MAX + 32] = "";
            if (sscanf(c->buf + body_off, "id=%47[^&\r\n]", id) != 1 || !fw_select(id)) {
                write_resp(c->fd, 400, "application/json", "{\"ok\":false,\"error\":\"bad_firmware\"}\n");
                goto done;
            }
            {
                char out[128];
                snprintf(out, sizeof out, "{\"ok\":true,\"firmware\":\"%s\"}\n", g_fw_id);
                write_resp(c->fd, 200, "application/json", out);
            }
            goto done;
        }
        if (is_lib_cat && n > 16 && memmem(c->buf + body_off, n, "\"firmwares\"", 11)) {
            if (write_atomic("catalog.json", (const uint8_t *)(c->buf + body_off), n)
                && load_catalog()) {
                if (!catalog_has_id(g_fw_id)) fw_select("none");
                write_resp(c->fd, 200, "application/json", "{\"ok\":true,\"updated\":\"catalog.json\"}\n");

                invalidate_lib_stats();
            } else {
                write_resp(c->fd, 500, "application/json", "{\"ok\":false,\"error\":\"catalog_write\"}\n");
            }
            goto done;
        }
        if (is_lib_tiles && n > 8 && n <= 4u * 1024u * 1024u &&
            memcmp(c->buf + body_off, "\x89PNG\r\n\x1a\n", 8) == 0) {
            if (write_atomic("tiles.png", (const uint8_t *)(c->buf + body_off), n)) {
                write_resp(c->fd, 200, "application/json", "{\"ok\":true,\"updated\":\"tiles.png\"}\n");
            } else {
                write_resp(c->fd, 500, "application/json", "{\"ok\":false,\"error\":\"tiles_write\"}\n");
            }
            goto done;
        }
        if (is_lib_fw && n > 8 && n <= 15u * 1024u * 1024u) {
            char id[FW_ID_MAX + 1] = "", fmt[16] = "", name[320] = "";
            char ver[64] = "", sha[80] = "";
            if (!get_header(c->buf, "X-E1-Fw-Id:", id, sizeof id) || !safe_id(id)) {
                write_resp(c->fd, 400, "application/json", "{\"ok\":false,\"error\":\"bad_id\"}\n");
                goto done;
            }
            if (!get_header(c->buf, "X-E1-Fw-Format:", fmt, sizeof fmt) || strcmp(fmt, "fwsc") != 0)
                snprintf(fmt, sizeof fmt, "rfm1");
            (void)get_header(c->buf, "X-E1-Fw-Version:", ver, sizeof ver);
            (void)get_header(c->buf, "X-E1-Fw-SHA256:", sha, sizeof sha);
            if (install_fw_bytes(id, fmt, ver, sha, (const uint8_t *)(c->buf + body_off), n, name, sizeof name)) {
                char out[160];
                snprintf(out, sizeof out,
                         "{\"ok\":true,\"firmware\":\"%s\",\"file\":\"%s\",\"bytes\":%zu}\n",
                         id, name, n);
                write_resp(c->fd, 200, "application/json", out);
            } else {
                write_resp(c->fd, 500, "application/json", "{\"ok\":false,\"error\":\"fw_write\"}\n");
            }
            goto done;
        }
        if (is_lib_fw_path) {
            char path[512] = "", id[FW_ID_MAX + 1] = "", fmt[16] = "", name[320] = "";
            char ver[64] = "", sha[80] = "", *base, *dot;
            struct stat st;
            uint8_t *buf;
            size_t n;
            FILE *f;
            if (!get_header(c->buf, "X-E1-Fw-Path:", path, sizeof path) ||
                (strncmp(path, "/mnt/sdcard/", 12) != 0 && strncmp(path, "/tmp/", 5) != 0) ||
                strstr(path, "..") || stat(path, &st) != 0 || !S_ISREG(st.st_mode) ||
                st.st_size <= 8 || st.st_size > 15u * 1024u * 1024u) {
                write_resp(c->fd, 400, "application/json", "{\"ok\":false,\"error\":\"bad_path\"}\n");
                goto done;
            }
            base = strrchr(path, '/'); base = base ? base + 1 : path;
            if (!get_header(c->buf, "X-E1-Fw-Id:", id, sizeof id)) {
                snprintf(id, sizeof id, "%s", base);
                dot = strrchr(id, '.'); if (dot) *dot = 0;
                dot = strrchr(id, '-'); if (dot) *dot = 0;  /* strip -<version> */
            }
            if (!safe_id(id)) {
                write_resp(c->fd, 400, "application/json", "{\"ok\":false,\"error\":\"bad_id\"}\n");
                goto done;
            }
            snprintf(fmt, sizeof fmt, "%s",
                     strlen(base) > 5 && strcmp(base + strlen(base) - 5, ".fwsc") == 0 ? "fwsc" : "rfm1");
            (void)get_header(c->buf, "X-E1-Fw-Version:", ver, sizeof ver);
            (void)get_header(c->buf, "X-E1-Fw-SHA256:", sha, sizeof sha);
            buf = (uint8_t *)malloc((size_t)st.st_size);
            f = buf ? fopen(path, "rb") : NULL;
            if (!f) {
                free(buf);
                write_resp(c->fd, 500, "application/json", "{\"ok\":false,\"error\":\"read_path\"}\n");
                goto done;
            }
            n = fread(buf, 1, (size_t)st.st_size, f);
            fclose(f);
            if (n != (size_t)st.st_size ||
                !install_fw_bytes(id, fmt, ver, sha, buf, n, name, sizeof name)) {
                free(buf);
                write_resp(c->fd, 500, "application/json", "{\"ok\":false,\"error\":\"fw_write\"}\n");
                goto done;
            }
            free(buf);
            {
                char out[160];
                snprintf(out, sizeof out,
                         "{\"ok\":true,\"firmware\":\"%s\",\"file\":\"%s\",\"bytes\":%zu}\n",
                         id, name, n);
                write_resp(c->fd, 200, "application/json", out);
            }
            goto done;
        }
        if (is_bt_post) {
            char act[24] = "", mac[24] = "", safe[96];
            char *am;
            if (sscanf(c->buf + body_off, "action=%23[^&\r\n]", act) != 1) act[0] = 0;
            am = strstr(c->buf + body_off, "mac=");
            if (am) sscanf(am + 4, "%23[^&\r\n]", mac);
            if (strcmp(act, "scan") != 0 && strcmp(act, "connect") != 0 &&
                strcmp(act, "disconnect") != 0 && strcmp(act, "trust") != 0 &&
                strcmp(act, "untrust") != 0) {
                write_resp(c->fd, 400, "application/json", "{\"ok\":false,\"error\":\"bad_action\"}\n");
                goto done;
            }
            if (strcmp(act, "scan") != 0) {
                size_t i;
                if (strlen(mac) != 17) {
                    write_resp(c->fd, 400, "application/json", "{\"ok\":false,\"error\":\"bad_mac\"}\n");
                    goto done;
                }
                for (i = 0; i < 17; i++) {
                    if (i == 2 || i == 5 || i == 8 || i == 11 || i == 14) {
                        if (mac[i] != ':') { write_resp(c->fd, 400, "application/json", "{\"ok\":false,\"error\":\"bad_mac\"}\n"); goto done; }
                    } else if (!isxdigit((unsigned char)mac[i])) {
                        write_resp(c->fd, 400, "application/json", "{\"ok\":false,\"error\":\"bad_mac\"}\n"); goto done;
                    }
                }
            }
            snprintf(safe, sizeof safe, "action=%s%s%s", act, mac[0] ? "&mac=" : "", mac);
            {
                char out[4096];
                if (api_proxy("/api/bt", safe, out, sizeof out))
                    write_resp(c->fd, 200, "application/json", out);
                else
                    write_resp(c->fd, 502, "application/json", "{\"ok\":false,\"error\":\"bt_api_unavailable\"}\n");
            }
            goto done;
        }
        if (is_fav_post) {
            char id[FW_ID_MAX + 32] = "", onv[16] = "";
            const char *onp;
            (void)sscanf(c->buf + body_off, "id=%47[^&\r\n]", id);
            onp = strstr(c->buf + body_off, "on=");
            if (onp) (void)sscanf(onp + 3, "%15[^&\r\n]", onv);
            favorite_set(id, (atoi(onv) != 0 || strcmp(onv, "true") == 0));
            {
                char out[4096];
                favorites_json(out, sizeof out);
                write_resp(c->fd, 200, "application/json", out);
            }
            goto done;
        }
        if (is_fw_post || is_lib_cat || is_lib_tiles || is_lib_fw || is_lib_fw_path || is_fav_post) {
            write_resp(c->fd, 400, "application/json", "{\"ok\":false,\"error\":\"bad_request\"}\n");
            goto done;
        }
        handle_event(c->buf + body_off);
        write_resp(c->fd, 200, "application/json", "{\"ok\":true}\n");
        goto done;
    }
    if (is_bt_get || is_bt_dev_get) {
        char out[4096];
        const char *path = is_bt_dev_get ? "/api/bt/devices" : "/api/bt";
        if (api_proxy(path, NULL, out, sizeof out))
            write_resp(c->fd, 200, "application/json", out);
        else
            write_resp(c->fd, 502, "application/json", "{\"ok\":false,\"error\":\"bt_api_unavailable\"}\n");
        goto done;
    }
    if (is_stream) {
        char hdr[256];
        int m = snprintf(hdr, sizeof hdr,
            "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n"
            "Cache-Control: no-store\r\nConnection: keep-alive\r\n\r\n");
        if (write_all(c->fd, hdr, (size_t)m)) { close(c->fd); c->fd = -1; return; }
        c->sse = 1;
        c->len = 0;
        rfm_screen_invalidate(g_enc);
        g_dirty = 1;
        return;
    }
    if (is_fav_get) {
        char out[4096];
        favorites_json(out, sizeof out);
        write_resp(c->fd, 200, "application/json", out);
        goto done;
    }
    if (is_status) {
        char out[640];
        int i, cc = 0;
        uint32_t su = 0, smu = 0, sau = 0, slow = 0, mat = 0, tu = 0, fu = 0, wu = 0, tn = 0, fn = 0, an = 0, sil = 0, drp = 0; int fifo = 0;
        uint32_t silf = 0, silm = 0, drpf = 0, ash = 0, aea = 0, aep = 0, are = 0, rbu = 0, rbum = 0;
        for (i = 0; i < MAX_CLIENTS; i++) if (g_clients[i].sse && g_clients[i].fd >= 0) cc++;
        if (g_core_mode) {
            e1_core_stats(&su, &smu, &sau, &slow, &mat, &fifo, &tu, &fu, &wu, &tn, &fn, &an, &sil, &drp);
            e1_core_audio_stats(&silf, &silm, &drpf, &ash, &aea, &aep, &are, &rbu, &rbum);
        }
        snprintf(out, sizeof out,
            "{\"ok\":true,\"running\":1,\"clients\":%d,\"frames\":%u,\"events\":%u,"
            "\"decode_errs\":%u,\"pending\":%u,\"firmware\":\"%s\",\"core\":\"%s\",\"xruns\":%u,"
            "\"step_us\":%u,\"max_us\":%u,\"audio_us\":%u,\"slow\":%u,\"max_ms\":%u,\"fifo\":%d,"
            "\"tick_us\":%u,\"frame_us\":%u,\"waudio_us\":%u,\"tick_n\":%u,\"frame_n\":%u,\"audio_n\":%u,"
            "\"silence\":%u,\"drops\":%u,\"headless\":%d,"
            "\"sil_frames\":%u,\"sil_max\":%u,\"drop_frames\":%u,"
            "\"alsa_short\":%u,\"alsa_eagain\":%u,\"alsa_epipe\":%u,\"alsa_recov\":%u,"
            "\"rb_used\":%u,\"rb_used_max\":%u}\n",
            cc, g_frames_sent, g_events, g_decode_errs, rfm_screen_pending(g_enc), g_fw_id,
            g_core_mode ? e1_core_id() : "demo", g_core_mode ? e1_core_xruns() : 0u,
            su, smu, sau, slow, mat, fifo, tu, fu, wu, tn, fn, an, sil, drp, g_headless,
            silf, silm, drpf, ash, aea, aep, are, rbu, rbum);
        write_resp(c->fd, 200, "application/json", out);
        goto done;
    }
    if (strncmp(line, "GET /library/state", 18) == 0) {
        const size_t cap = 65536;
        char *dir = join_path("fw"), *out = (char *)malloc(cap);
        DIR *d;
        struct dirent *e;
        size_t len = 0;
        if (!out) { if (dir) free(dir); write_resp(c->fd, 500, "text/plain", "oom\n"); goto done; }
        out[0] = 0;
        if (dir) {
            d = opendir(dir);
            if (d) {
                while ((e = readdir(d)) && len + 300 < cap) {
                    char p[640], buf[256];
                    size_t bn;
                    FILE *f;
                    if (strlen(e->d_name) < 5 || strcmp(e->d_name + strlen(e->d_name) - 5, ".meta") != 0)
                        continue;
                    snprintf(p, sizeof p, "%s/%s", dir, e->d_name);
                    f = fopen(p, "rb");
                    if (!f) continue;
                    bn = fread(buf, 1, sizeof buf - 1, f);
                    fclose(f);
                    buf[bn] = 0;
                    if (len > 0 && out[len - 1] == '\n') len--;
                    len += (size_t)snprintf(out + len, cap - len, "%s%s", len ? "," : "", buf);
                }
                closedir(d);
            }
            free(dir);
        }
        {
            char hdr[256];
            int m = snprintf(hdr, sizeof hdr,
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %zu\r\n"
                "Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n",
                len + 23);
            if (write_all(c->fd, hdr, (size_t)m) ||
                write_all(c->fd, "{\"ok\":true,\"items\":[", 20) ||
                write_all(c->fd, out, len) ||
                write_all(c->fd, "]}\n", 3)) { free(out); goto done; }
        }
        free(out);
        goto done;
    }
    if (is_lib_get) {
        uint32_t fc = 0; uint64_t fb = 0;
        uint32_t cat_n = 0, installed = 0, updates = 0;
        const char *p;
        /* library_stats is O(files x catalog-scan) (~344 x 600 KB strstr on
         * the 679-entry catalog); the web re-reads it after every action, so
         * serve a 5 s cached result. */
        static uint32_t s_fc, s_inst, s_upd;
        static uint64_t s_fb;
        time_t now = time(NULL);
        if (g_lib_stat_at == 0 || now - g_lib_stat_at >= 5 || g_catalog_len == 0) {
            library_stats(&s_fc, &s_fb, &s_inst, &s_upd);
            g_lib_stat_at = now ? now : 1;
        }
        fc = s_fc; fb = s_fb; installed = s_inst; updates = s_upd;
        for (p = g_catalog; p && *p; p++) if (strncmp(p, "\"id\"", 4) == 0) cat_n++;
        {
            char out[320];
            snprintf(out, sizeof out,
                "{\"ok\":true,\"catalog_firmwares\":%u,\"local_fw\":%u,"
                "\"local_bytes\":%llu,\"active\":\"%s\",\"catalog_size\":%zu,"
                "\"installed\":%u,\"updates\":%u}\n",
                cat_n, fc, (unsigned long long)fb, g_fw_id, g_catalog_len, installed, updates);
            write_resp(c->fd, 200, "application/json", out);
        }
        goto done;
    }
    if (is_fw_get) {
        char hdr[256];
        int m = snprintf(hdr, sizeof hdr,
            "HTTP/1.1 200 OK\r\nContent-Type: application/json; charset=utf-8\r\n"
            "X-E1-Active-Firmware: %s\r\nContent-Length: %zu\r\n"
            "Cache-Control: no-store\r\nConnection: close\r\n\r\n",
            g_fw_id, g_catalog_len);
        if (write_all(c->fd, hdr, (size_t)m) ||
            write_all(c->fd, g_catalog ? g_catalog : "{}", g_catalog_len)) {
            close(c->fd); c->fd = -1; return;
        }
        goto done;
    }
    if (strncmp(line, "GET / ", 6) == 0 || strncmp(line, "GET /?", 6) == 0) {
        if (serve_file(c->fd, "index.html") == 0) goto done;
        write_resp(c->fd, 404, "text/plain", "web assets missing\n");
        goto done;
    }
    if (strncmp(line, "GET /fw-cache/", 14) == 0 ||
        strncmp(line, "GET /fw/", 8) == 0 ||
        strncmp(line, "GET /catalog.json", 17) == 0 ||
        strncmp(line, "GET /tiles.png", 14) == 0 ||
        strncmp(line, "GET /logos.png", 14) == 0 ||
        strncmp(line, "GET /matrix-te.html", 19) == 0 ||
        strncmp(line, "GET /site.css", 13) == 0 ||
        strncmp(line, "GET /fw-browser.css", 19) == 0 ||
        strncmp(line, "GET /LICENSES.txt", 17) == 0) {
        char name[256] = "", *q;
        sscanf(line + 4, "%255[^ \r]", name);
        q = strchr(name, '?'); if (q) *q = 0;
        while (name[0] == '/') memmove(name, name + 1, strlen(name));
        if (strstr(name, "..") || (strchr(name, '/') &&
            strncmp(name, "fw/", 3) != 0 && strncmp(name, "fw-cache/", 9) != 0)) {
            write_resp(c->fd, 403, "text/plain", "bad path\n");
            goto done;
        }
        if (serve_file(c->fd, name) == 0) goto done;
        write_resp(c->fd, 404, "text/plain", "not found\n");
        goto done;
    }
    write_resp(c->fd, 404, "text/plain", "not found\n");
done:
    close(c->fd);
    free(c->buf);
    c->buf = NULL;
    c->fd = -1;
    c->len = c->cap = 0;
}

static uint8_t g_midi_master_msb;
static void read_midi_fifo(int *fd, time_t *next_open)
{
    uint8_t buf[512];
    ssize_t n, i;
    time_t now;
    if (*fd < 0) {
        now = time(NULL);
        if (now < *next_open) return;
        *fd = open(MIDI_FIFO, O_RDONLY | O_NONBLOCK);
        *next_open = now + 2;
        if (*fd < 0) return;
    }
    while ((n = read(*fd, buf, sizeof buf)) > 0) {
        for (i = 0; i + 4 < n; i++) {
            uint8_t st, ch, d1, d2;
            if (buf[i] != 0x80u || buf[i + 1] != 0x80u) continue;
            st = buf[i + 2]; d1 = buf[i + 3]; d2 = buf[i + 4];
            ch = st & 0x0Fu;
            /* Upstream RemoteFM1 plain-MIDI panel mapping (proto/rfm1.h,
             * docs/PROTOCOL.md section 4, host/src/panel.c):
             * keys:   9F 53+k / 8F 53+k  (ch16, k=0..26)
             * buttons:9E b / 8E b        (ch15, b=0..13)
             * encs:   BE (16+e) (64+d)   (ch15, e=0..6)
             * master: BE 07 msb, BE 27 lsb -> adc = (v14 = msb<<7|lsb) >> 4 */
            if (ch == 15u && (st & 0xF0u) == 0x90u && d1 >= 53u && d1 < 53u + 27u) {
                int k = (int)(d1 - 53u);
                int down = d2 > 0;
                g_key_down[k % 16] = down ? 1u : 0u;
                if (g_core_mode) e1_core_set_key(k, down);
                g_events++;
                snprintf(g_status, sizeof g_status, "MIDI KEY %d %s", k, down ? "ON" : "OFF");
                g_dirty = 1;
            } else if (ch == 15u && (st & 0xF0u) == 0x80u && d1 >= 53u && d1 < 53u + 27u) {
                int k = (int)(d1 - 53u);
                g_key_down[k % 16] = 0;
                if (g_core_mode) e1_core_set_key(k, 0);
                g_events++;
                g_dirty = 1;
            } else if (ch == 14u && ((st & 0xF0u) == 0x90u || (st & 0xF0u) == 0x80u) && d1 < 14u) {
                int down = (st & 0xF0u) == 0x90u && d2 > 0;
                if (g_core_mode) e1_core_set_button((int)d1, down);
                g_events++;
                snprintf(g_status, sizeof g_status, "MIDI BTN %d %s", d1, down ? "ON" : "OFF");
                g_dirty = 1;
            } else if (ch == 14u && (st & 0xF0u) == 0xB0u) {
                if (d1 >= 16u && d1 < 16u + 7u) {
                    if (g_core_mode) e1_core_set_enc((int)(d1 - 16u), (int)d2 - 64);
                    g_events++;
                    g_dirty = 1;
                } else if (d1 == 7u) {
                    g_midi_master_msb = d2;
                } else if (d1 == 39u) {
                    int adc = (int)((((uint32_t)g_midi_master_msb << 7) | d2) >> 4);
                    if (g_core_mode) e1_core_set_master(adc);
                    g_events++;
                    g_dirty = 1;
                }
            }
            i += 4;
        }
    }
    if (n < 0 && errno != EAGAIN) {
        close(*fd);
        *fd = -1;
    }
}

int main(void)
{
    const char *port_env = getenv("E1_RFM_PORT");
    const char *web_env = getenv("E1_RFM_WEB");
    const char *fw_env = getenv("E1_RFM_FW");
    int port = port_env ? atoi(port_env) : 18098;
    int srv, opt = 1, midi_fd = -1;
    time_t next_midi_open = 0;
    struct sockaddr_in addr;
    struct pollfd pfd[MAX_CLIENTS + 2];
    FILE *tf;
    int i;

    signal(SIGTERM, on_sig);
    signal(SIGINT, on_sig);
    signal(SIGPIPE, SIG_IGN);

    C_BG     = px(14, 22, 30);
    C_BACK   = px(14, 22, 30);
    C_BAR    = px(24, 38, 50);
    C_BORDER = px(54, 84, 104);
    C_TEXT   = px(210, 232, 244);
    C_DIM    = px(40, 62, 78);
    C_KEY    = px(232, 236, 240);
    C_KEYACT = px(80, 210, 160);
    C_LED    = px(70, 220, 150);
    C_ACCENT = px(255, 180, 70);

    snprintf(g_web_dir, sizeof g_web_dir, "%s",
             (web_env && *web_env) ? web_env : WEB_DEFAULT);
    {
        char *slash = strrchr(g_web_dir, '/');
        if (slash) *slash = 0;
    }
    {
        char *fwd = join_path("fw");
        if (fwd) { mkdir(fwd, 0755); free(fwd); }
    }
    tf = fopen(TOKEN_FILE, "r");
    if (tf) {
        if (fgets(g_token, sizeof g_token, tf)) {
            size_t l = strlen(g_token);
            while (l && (g_token[l - 1] == '\n' || g_token[l - 1] == '\r')) g_token[--l] = 0;
        }
        fclose(tf);
    }
    if (!g_token[0]) {
        fprintf(stderr, "e1-remotefm1: cannot read %s\n", TOKEN_FILE);
        return 1;
    }

    if (!load_catalog()) {
        fprintf(stderr, "e1-remotefm1: cannot load local catalog.json\n");
        return 1;
    }
    if (fw_env && *fw_env && catalog_has_id(fw_env))
        snprintf(g_fw_id, sizeof g_fw_id, "%s", fw_env);
    else {
        char last[FW_ID_MAX + 1];
        load_last_fw(last, sizeof last);
        if (last[0] && catalog_has_id(last)) snprintf(g_fw_id, sizeof g_fw_id, "%s", last);
        else {
        const char *p = strstr(g_catalog, "\"id\":");
        if (p) sscanf(p + 5, " \"%47[^ \",]", g_fw_id);
        }
    }
    theme_for_fw(g_fw_id);
    snprintf(g_status, sizeof g_status, "FW %s", g_fw_id);

    g_enc = rfm_screen_new();
    if (!g_enc) {
        fprintf(stderr, "e1-remotefm1: rfm_screen_new failed\n");
        return 1;
    }
    memset(g_lcd, 0, sizeof g_lcd);
    memset(g_shadow, 0, sizeof g_shadow);
    rfm_screen_invalidate(g_enc);
    draw_panel();
    /* If the active firmware has a local .rfm1, boot its real core now. */
    (void)fw_select(g_fw_id);

    for (i = 0; i < MAX_CLIENTS; i++) g_clients[i].fd = -1;

    srv = socket(AF_INET, SOCK_STREAM, 0);
    if (srv < 0 || setsockopt(srv, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof opt) < 0) {
        perror("e1-remotefm1: socket");
        return 1;
    }
    memset(&addr, 0, sizeof addr);
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    addr.sin_port = htons((uint16_t)port);
    if (bind(srv, (struct sockaddr *)&addr, sizeof addr) < 0 || listen(srv, 8) < 0) {
        perror("e1-remotefm1: bind/listen");
        close(srv);
        return 1;
    }
    fprintf(stderr, "e1-remotefm1: listening on 0.0.0.0:%d dir=%s fw=%s\n",
            port, g_web_dir, g_fw_id);

    while (g_running) {
        int nfds = 0, n, midi_slot = -1;
        pfd[nfds].fd = srv; pfd[nfds].events = POLLIN; nfds++;
        if (midi_fd >= 0) {
            midi_slot = nfds;
            pfd[nfds].fd = midi_fd; pfd[nfds].events = POLLIN; nfds++;
        }
        for (i = 0; i < MAX_CLIENTS; i++) {
            if (g_clients[i].fd < 0) continue;
            pfd[nfds].fd = g_clients[i].fd;
            pfd[nfds].events = POLLIN;
            nfds++;
        }
        /* 20 ms keeps MIDI drain latency low even when the writer never
         * triggers POLLIN (fifo open races). */
        n = poll(pfd, (nfds_t)nfds, 20);
        if (n < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (n > 0 && (pfd[0].revents & POLLIN)) {
            int fd = accept(srv, NULL, NULL);
            if (fd >= 0) {
                client_t *c = NULL;
                for (i = 0; i < MAX_CLIENTS; i++) if (g_clients[i].fd < 0) { c = &g_clients[i]; break; }
                if (!c) close(fd);
                else {
                    c->buf = (char *)malloc(CLIENT_INIT);
                    if (!c->buf) { close(fd); }
                    else {
                        c->cap = CLIENT_INIT; c->len = 0; c->sse = 0; c->fd = fd;
                        c->since = time(NULL);
                        client_set_keepalive(fd);
                        fcntl(fd, F_SETFL, O_NONBLOCK);
                    }
                }
            }
        }
        for (i = 0; i < MAX_CLIENTS; i++) {
            client_t *c = &g_clients[i];
            if (c->fd < 0 || c->sse) continue;
            if (time(NULL) - c->since > CLIENT_DEADLINE_S) {
                client_close(i);             /* request never completed */
                continue;
            }
            {
                int k, found = 0;
                for (k = 1; k < nfds; k++)
                    if (pfd[k].fd == c->fd) { found = 1; break; }
                if (!found) continue;
                if (pfd[k].revents & (POLLIN | POLLHUP | POLLERR)) {
                    ssize_t r;
                    if (c->len + 4096 > c->cap && c->cap < CLIENT_MAX) {
                        size_t nc = c->cap * 2;
                        char *nb;
                        if (nc > CLIENT_MAX) nc = CLIENT_MAX;
                        nb = (char *)realloc(c->buf, nc);
                        if (nb) { c->buf = nb; c->cap = nc; }
                    }
                    if (c->len >= c->cap - 1) {
                        client_close(i);
                        continue;
                    }
                    r = read(c->fd, c->buf + c->len, c->cap - 1 - c->len);
                    if (r > 0) {
                        c->len += (size_t)r;
                        c->buf[c->len] = 0;
                        c->since = time(NULL);
                        handle_client(c);
                    } else if (r == 0 || (errno != EAGAIN && errno != EWOULDBLOCK)) {
                        client_close(i);
                    }
                }
            }
        }
        if (midi_slot >= 0 && (pfd[midi_slot].revents & (POLLIN | POLLHUP | POLLERR))) {
            if (pfd[midi_slot].revents & (POLLHUP | POLLERR)) {
                close(midi_fd);
                midi_fd = -1;
                next_midi_open = time(NULL) + 1;
            }
            read_midi_fifo(&midi_fd, &next_midi_open);
        } else if (midi_fd < 0)
            read_midi_fifo(&midi_fd, &next_midi_open);   /* retry open only */
        int sse_clients = 0;
        for (i = 0; i < MAX_CLIENTS; i++)
            if (g_clients[i].sse && g_clients[i].fd >= 0) sse_clients++;
        int want_snap = g_core_mode && !g_headless && sse_clients > 0;
        e1_core_set_snapshot(want_snap);
        if (want_snap) {
            uint32_t w = 0;
            e1_core_get_panel(g_lcd, NULL, NULL, &w);
            if (w != g_core_writes) { g_core_writes = w; g_dirty = 1; }
        }
        if (!g_headless && sse_clients > 0 && (g_dirty || rfm_screen_pending(g_enc)))
            encode_and_broadcast();
        else if (g_headless || sse_clients == 0)
            g_dirty = 0;
    }

    if (midi_fd >= 0) close(midi_fd);
    for (i = 0; i < MAX_CLIENTS; i++) client_close(i);
    close(srv);
    e1_core_unload();
    free(g_catalog);
    rfm_screen_free(g_enc);
    fprintf(stderr, "e1-remotefm1: exit frames=%u events=%u decode_errs=%u fw=%s\n",
            g_frames_sent, g_events, g_decode_errs, g_fw_id);
    return 0;
}
