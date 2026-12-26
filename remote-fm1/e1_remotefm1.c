/* SPDX-License-Identifier: MPL-2.0
 * Copyright (C) 2026 RemoteFM1 contributors, E1 port */
/* e1-remotefm1: headless RemoteFM1 panel host for the RK3308 E1.
 *
 * Keeps the 240x240 RGB565 panel model RemoteFM1's firmware expects, encodes
 * changes with RemoteFM1's own TILES encoder (rfm_screen_encode), and streams
 * TILES bodies to a LAN browser over SSE.  Browser key/knob events come back
 * through POST /event and update the same panel; canonical BLE-MIDI bytes on
 * /tmp/e1-drum-midi.fifo also light up the keys when the SMC-PAD is played.
 *
 * Build on GitHub with RemoteFM1's host/src/{screen,codec,tiles_ref}.c and
 * proto/rfm1.h + firmware/src/remote_proto.h (pinned RemoteFM1 ef126587).
 * C99, no external libraries, glibc <= 2.26. */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <netinet/in.h>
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

#define WEB_DEFAULT "/mnt/sdcard/e1-linux/e1web/remotefm1/index.html"
#define TOKEN_FILE  "/mnt/sdcard/e1-linux/e1web/token"
#define MIDI_FIFO   "/tmp/e1-drum-midi.fifo"
#define MAX_CLIENTS 8
#define BUF_MAX     8192
#define TILES_HEX_MAX 65536

static volatile sig_atomic_t g_running = 1;
static uint16_t g_lcd[RFM_NPIX];        /* BE RGB565 slots, as emu_hal_t.lcd stores them */
static uint8_t g_shadow[RFM_NPIX * 2];  /* reference TILES decoder shadow */
static rfm_screen_t *g_enc;
static uint16_t g_frame;
static int g_dirty = 1;
static uint32_t g_frames_sent, g_decode_errs, g_events;
static char g_token[64];

static int g_key_down[16];
static int g_knob[7] = {64, 64, 64, 64, 64, 64, 64};
static char g_status[40] = "REMOTE FM1 / E1 HEADLESS";

static char g_tiles_hex[TILES_HEX_MAX];
static size_t g_tiles_len;

typedef struct {
    int fd;
    int sse;
    size_t len;
    char buf[BUF_MAX];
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

static void draw_panel(void)
{
    int i, active, x, y;
    rect(0, 0, RFM_W, RFM_H, C_BACK);
    rect(0, 0, RFM_W, 24, C_BAR);
    rect(0, 24, RFM_W, 1, C_BORDER);
    text(8, 8, "REMOTE FM1 / E1", C_TEXT, 1);
    /* 11 LED columns */
    for (i = 0; i < 11; i++)
        rect(166 + i * 6, 9, 4, 6, (i < 8) ? C_LED : C_DIM);

    /* 7 knobs */
    for (i = 0; i < 7; i++) {
        int cx = 24 + i * 32, cy = 48;
        disc(cx, cy, 11, C_BORDER);
        disc(cx, cy, 9, C_BAR);
        {
            double ang = 3.14159265 * (0.75 + 1.5 * (g_knob[i] / 127.0));
            int kx = cx + (int)(7.0 * (double)cos(ang));
            int ky = cy - (int)(7.0 * (double)sin(ang));
            rect(kx - 1, ky - 1, 3, 3, C_ACCENT);
        }
    }

    /* display box */
    rect(12, 72, 216, 58, C_BAR);
    rect(12, 72, 216, 1, C_BORDER);
    rect(12, 129, 216, 1, C_BORDER);
    text(18, 82, g_status, C_TEXT, 2);

    /* 16 piano keys across two octaves; white keys with black overlays */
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
    while (n > 0) {
        ssize_t w = write(fd, p, n);
        if (w < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (w == 0) return -1;
        p += w; n -= (size_t)w;
    }
    return 0;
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
            close(g_clients[i].fd);
            g_clients[i].fd = -1;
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

static int client_open(int fd)
{
    int i;
    for (i = 0; i < MAX_CLIENTS; i++) {
        if (g_clients[i].fd < 0) {
            memset(&g_clients[i], 0, sizeof g_clients[i]);
            g_clients[i].fd = fd;
            return 1;
        }
    }
    return 0;
}

static int has_token(const char *req, const char *body)
{
    char qtok[80] = "", ck[80] = "";
    const char *p;
    (void)body;
    p = strstr(req, "token=");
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
    /* LAN-open read/view: a bare http://<ip>:18098/ URL needs no token.
     * A token supplied in the query or cookie must still match, so old QR
     * links keep working and an invalid token is rejected.  Writes are gated
     * by the same-origin check in handle_client. */
    if (qtok[0] == '\0' && ck[0] == '\0') return 1;
    return (g_token[0] && (strcmp(qtok, g_token) == 0 || strcmp(ck, g_token) == 0));
}

static int write_resp(int fd, int code, const char *ct, const char *body)
{
    char hdr[256];
    int n = snprintf(hdr, sizeof hdr,
        "HTTP/1.1 %d %s\r\nContent-Type: %s\r\nContent-Length: %zu\r\n"
        "Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n",
        code, code == 200 ? "OK" : (code == 401 ? "Unauthorized" : "Bad Request"),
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
    fprintf(stderr, "e1-remotefm1: event body=[%s] key=%d val=%d events=%u\n",
            body, n, v, g_events);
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

static void handle_client(client_t *c)
{
    char *hdr_end, *line, *q = NULL;
    size_t body_off, cl = 0;
    int is_post, is_stream, is_status, is_stop;
    char body[4096];

    hdr_end = strstr(c->buf, "\r\n\r\n");
    if (!hdr_end) return;
    note_activity(c->fd);
    line = c->buf;
    is_post = strncmp(line, "POST ", 5) == 0;
    is_stop = strncmp(line, "POST /stop", 10) == 0;
    is_stream = strncmp(line, "GET /stream", 11) == 0;
    is_status = strncmp(line, "GET /status", 11) == 0;
    (void)q;
    {
        /* Content-Length is before the blank line, so search from the start. */
        char *hp = strcasestr(c->buf, "Content-Length:");
        if (hp) cl = (size_t)atoi(hp + 15);
        if (cl > sizeof body - 1) cl = sizeof body - 1;
    }
    body_off = (size_t)(hdr_end + 4 - c->buf);
    if (c->len < body_off + cl) return;   /* wait for full body */
    if (cl) memcpy(body, c->buf + body_off, cl);
    body[cl] = 0;

    if (!has_token(c->buf, body)) {
        write_resp(c->fd, 401, "text/plain", "bad token\n");
        goto done;
    }
    if (is_post) {
        /* Same-origin / same-device write gate, mirroring api.sh lan_write_ok. */
        if (!strcasestr(c->buf, "X-E1-Request: 1") ||
            !strcasestr(c->buf, "Host:")) {
            write_resp(c->fd, 403, "text/plain", "bad request origin\n");
            goto done;
        }
        {
            const char *org = strcasestr(c->buf, "Origin:");
            if (org) {
                char host[128] = "", oh[128] = "";
                const char *hp = strcasestr(c->buf, "Host:");
                if (hp) sscanf(hp + 5, " %127[^ \r]", host);
                sscanf(org + 7, " http://%127[^/\r]", oh);
                if (strcmp(host, oh) != 0) {
                    write_resp(c->fd, 403, "text/plain", "bad origin\n");
                    goto done;
                }
            }
        }
        if (is_stop) {
            g_running = 0;
            write_resp(c->fd, 200, "application/json", "{\"ok\":true}\n");
            goto done;
        }
        handle_event(body);
        write_resp(c->fd, 200, "application/json", "{\"ok\":true}\n");
        goto done;
    }
    if (is_stream) {
        char hdr[256];
        int n = snprintf(hdr, sizeof hdr,
            "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n"
            "Cache-Control: no-store\r\nConnection: keep-alive\r\n\r\n");
        if (write_all(c->fd, hdr, (size_t)n)) { close(c->fd); c->fd = -1; return; }
        c->sse = 1;
        c->len = 0;
        rfm_screen_invalidate(g_enc);
        g_dirty = 1;
        return;
    }
    if (is_status) {
        char out[256];
        int i, cc = 0;
        for (i = 0; i < MAX_CLIENTS; i++) if (g_clients[i].sse && g_clients[i].fd >= 0) cc++;
        snprintf(out, sizeof out,
            "{\"ok\":true,\"running\":1,\"clients\":%d,\"frames\":%u,\"events\":%u,"
            "\"decode_errs\":%u,\"pending\":%u}\n",
            cc, g_frames_sent, g_events, g_decode_errs, rfm_screen_pending(g_enc));
        write_resp(c->fd, 200, "application/json", out);
        goto done;
    }
    if (strncmp(line, "GET / ", 6) == 0 || strncmp(line, "GET /?", 6) == 0) {
        const char *wpath = getenv("E1_RFM_WEB");
        FILE *f;
        char buf[8192];
        size_t n;
        if (!wpath || !*wpath) wpath = WEB_DEFAULT;
        f = fopen(wpath, "rb");
        if (f) {
            n = fread(buf, 1, sizeof buf, f);
            fclose(f);
            static const char h[] = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nConnection: close\r\n\r\n";
            write_all(c->fd, h, sizeof h - 1);
            write_all(c->fd, buf, n);
        } else {
            write_resp(c->fd, 200, "text/html; charset=utf-8",
                "<!doctype html><meta charset=utf-8><h1>RemoteFM1 E1</h1><p>web assets missing</p>\n");
        }
        goto done;
    }
    write_resp(c->fd, 404, "text/plain", "not found\n");
done:
    close(c->fd);
    c->fd = -1;
    c->len = 0;
}

static void read_midi_fifo(int *fd, time_t *next_open)
{
    uint8_t buf[512];
    ssize_t n;
    ssize_t i;
    time_t now;
    if (*fd < 0) {
        now = time(NULL);
        if (now < *next_open) return;
        *fd = open(MIDI_FIFO, O_RDONLY | O_NONBLOCK);
        *next_open = now + 2;
        if (*fd < 0) return;
    }
    while ((n = read(*fd, buf, sizeof buf)) > 0) {
        /* Canonical frames from the BLE-MIDI filter: "80 80 <status> <d1> <d2>". */
        for (i = 0; i + 4 < n; i++) {
            uint8_t st;
            if (buf[i] != 0x80u || buf[i + 1] != 0x80u) continue;
            st = buf[i + 2];
            if ((st & 0xF0) == 0x90 && buf[i + 3] >= 52 && buf[i + 3] < 68 && buf[i + 4] > 0) {
                g_key_down[(buf[i + 3] - 52) % 16] = 1;
                snprintf(g_status, sizeof g_status, "MIDI NOTE %d ON", buf[i + 3]);
                g_dirty = 1;
            } else if ((st & 0xF0) == 0x80 && buf[i + 3] >= 52 && buf[i + 3] < 68) {
                g_key_down[(buf[i + 3] - 52) % 16] = 0;
                g_dirty = 1;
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

    g_enc = rfm_screen_new();
    if (!g_enc) {
        fprintf(stderr, "e1-remotefm1: rfm_screen_new failed\n");
        return 1;
    }
    memset(g_lcd, 0, sizeof g_lcd);
    memset(g_shadow, 0, sizeof g_shadow);
    rfm_screen_invalidate(g_enc);
    draw_panel();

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
    fprintf(stderr, "e1-remotefm1: listening on 0.0.0.0:%d\n", port);

    while (g_running) {
        int nfds = 0, n;
        pfd[nfds].fd = srv; pfd[nfds].events = POLLIN; nfds++;
        for (i = 0; i < MAX_CLIENTS; i++) {
            if (g_clients[i].fd < 0) continue;
            pfd[nfds].fd = g_clients[i].fd;
            pfd[nfds].events = POLLIN;
            nfds++;
        }
        n = poll(pfd, (nfds_t)nfds, 100);
        if (n < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (n > 0 && (pfd[0].revents & POLLIN)) {
            int fd = accept(srv, NULL, NULL);
            if (fd >= 0) {
                if (!client_open(fd)) close(fd);
                else fcntl(fd, F_SETFL, O_NONBLOCK);
            }
        }
        for (i = 0; i < MAX_CLIENTS; i++) {
            client_t *c = &g_clients[i];
            if (c->fd < 0 || c->sse) continue;
            {
                int k, found = 0;
                for (k = 1; k < nfds; k++)
                    if (pfd[k].fd == c->fd) { found = 1; break; }
                if (!found) continue;
                if (pfd[k].revents & (POLLIN | POLLHUP | POLLERR)) {
                    ssize_t r = read(c->fd, c->buf + c->len, BUF_MAX - 1 - c->len);
                    if (r > 0) {
                        c->len += (size_t)r;
                        c->buf[c->len] = 0;
                        handle_client(c);
                    } else if (r == 0 || (errno != EAGAIN && errno != EWOULDBLOCK)) {
                        close(c->fd);
                        c->fd = -1;
                        c->len = 0;
                    }
                }
            }
        }
        read_midi_fifo(&midi_fd, &next_midi_open);
        if (g_dirty || rfm_screen_pending(g_enc))
            encode_and_broadcast();
    }

    if (midi_fd >= 0) close(midi_fd);
    for (i = 0; i < MAX_CLIENTS; i++) if (g_clients[i].fd >= 0) close(g_clients[i].fd);
    close(srv);
    rfm_screen_free(g_enc);
    fprintf(stderr, "e1-remotefm1: exit frames=%u events=%u decode_errs=%u\n",
            g_frames_sent, g_events, g_decode_errs);
    return 0;
}
