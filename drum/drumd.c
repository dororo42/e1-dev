/*
 * drumd - minimal sample drum machine for the E1 (RK3308, ALSA).
 *
 * Part of the E1 web drum machine experiment (Stage C).
 *  - loads 16 mono/stereo 16-bit 44.1 kHz WAV one-shots per pad.  Each pad
 *    has its own source: a sample from the current kit, a sample from a
 *    named kit/preset, or an arbitrary absolute .wav path.  Sources persist
 *    in <base>/drum.pads.conf.
 *  - mixes up to 64 overlapping voices and writes S16 stereo to ALSA
 *  - reads commands from /tmp/e1-drum.cmd (one line each):
 *        hit <pad 0-15> [velocity]
 *        kit <name>
 *        vol <0-127>
 *        knee <0-100>   soft-knee threshold as % of full scale (100 = off)
 *        trim <50-150>  pre-gain in % applied to the summed mix (100 = as set)
 *        learn <pad 0-15> | learn prev | learn next | learn off
 *        ctrl prev|next <note:N|cc:N|->
 *        snd <pad 0-15> <kit:N|preset:KIT/N|file:/abs/path.wav>
 *        state | quit
 *  - reads canonical BLE-MIDI bytes from /tmp/e1-drum-midi.fifo
 *        (the awk filter re-emits "80 80 <status> <data> [data]" per message)
 *  - persists pad -> "note:N"/"cc:N" bindings in <base>/drum.map.conf, plus
 *        ctrl.prev / ctrl.next transport keys (default cc:25 / cc:26)
 *  - writes /tmp/e1-drum-state.json for the web UI and headless verification
 *
 * Build with the E1 cross recipe (see build-drumd.sh): non-PIE, no stack
 * protector, glibc 2.24 crt1.o, device sysroot for libasound.
 */
#define _GNU_SOURCE
#include <alsa/asoundlib.h>
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define MAX_PADS     16
#define MAX_VOICES   64
#define MAX_EVENTS   32
#define FRAMES       256
#define DRUM_CMD_FIFO  "/tmp/e1-drum.cmd"
#define DRUM_MIDI_FIFO "/tmp/e1-drum-midi.fifo"
#define DRUM_STATE     "/tmp/e1-drum-state.json"
#define MAX_SAMPLE_FRAMES (44100 * 8)
/* P1-5: the ceiling the sound card can play, and where the soft knee starts by
 * default.  The knee is a percentage of full scale rather than a sample count so
 * E1_DRUM_KNEE reads the same way the pad page's volume does.
 *
 * 95% is not an aesthetic choice: a single voice at the shipped default volume
 * can reach DRUM_CEIL * 110 / 127 = 28349 (a full-scale sample, velocity 127),
 * so any knee at or below 86% would start pulling down hits that the old engine
 * never clipped.  95% = 31128 keeps every single voice untouched up to vol 120
 * and only ever engages where two or more voices push the mix at or past the
 * ceiling -- which is the case the hard clamp used to distort.  See the
 * single_voice_cannot_reach_knee assertion in tests/test_drumd_units.c. */
#define DRUM_CEIL      32767
#define DRUM_KNEE_PCT  95
/* Pre-gain bounds: 50% is -6 dB, 150% is +3.5 dB.  Narrow on purpose -- the
 * knee already buys back the headroom, and past this range the knob stops being
 * a trim and becomes a second volume control competing with the page's. */
#define TRIM_MIN       50
#define TRIM_MAX       150
#define MAX_PRESETS  256
#define PRESET_JSON_MAX 24576

/* LAN-side activity stamp shared with api.sh/e1rs: the launcher's idle timer
 * keeps the UI up while a phone is playing.  BLE-MIDI traffic never passes
 * through the HTTP API, so drumd is the only source for it.  Best effort;
 * a blocked/full /tmp must never disturb audio. */
static void note_activity(void)
{
    const char *path = getenv("E1_ACTIVITY_FILE");
    char buf[32];
    int fd, n;
    if (!path || !*path) path = "/tmp/e1-activity";
    fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) return;
    n = snprintf(buf, sizeof(buf), "%ld\n", (long)time(NULL));
    if (n > 0) (void)!write(fd, buf, (size_t)n);
    close(fd);
}

struct sample {
    int16_t *st;          /* interleaved stereo */
    int      frames;
    int      loaded;
};

struct voice {
    int pad;
    int pos;
    int vel;
    int active;
    unsigned long age;
};

static struct sample snd[MAX_PADS];
static struct voice  voices[MAX_VOICES];
/* Kit a bare `drumd` comes up with (no --kit).  It has to agree with the
 * E1_DRUM_KIT fallback in e1web/start-drum.sh and with the <option selected>
 * in e1web/drum.html; test_drum_default_kit_is_dmx pins all three. */
static char   kit_name[64]   = "dmx";
static char   base_dir[256]  = "/mnt/sdcard/e1-linux/drum";
static char   device[64]     = "default";
static int    vol            = 110;
/* P1-5 output shaping.  knee_pct/knee are the soft-knee threshold (percent and
 * the derived sample value), trim_pct is a pre-gain applied to the summed mix --
 * scaling the sum is the same linear operation as scaling every voice before it
 * is added, and it keeps the per-voice product inside int32 (see shape_frame).
 * Both defaults mean "do nothing until the mix really is over the ceiling":
 * trim 100 leaves vol/vel exactly as the pad page sets them, and the knee only
 * touches magnitudes above DRUM_KNEE_PCT of full scale, so normal playing stays
 * bit-identical to the old engine. */
static int    knee_pct       = DRUM_KNEE_PCT;
static int    knee           = (int)((long)DRUM_CEIL * DRUM_KNEE_PCT / 100);
static int    trim_pct       = 100;
static int    learning       = -1;
/* Preset transport: 0 = prev (<), 1 = next (>).  Control keys live in the same
 * exclusive-key space as pad keys but never trigger a sound: drumd only counts
 * triggers, and the page turns the counters into kit steps so the ordered kit
 * list stays in one place (the browser's select). */
static char   ctrl_key[2][16];
static unsigned long ctrl_cnt[2];
static int    learnctl       = -1;
static char   mapping[MAX_PADS][40];
static char   snd_spec[MAX_PADS][512];   /* kit:N / preset:KIT/N / file:/abs */
static char   snd_label[MAX_PADS][160];  /* shown under each pad */
static char   snd_err[MAX_PADS][160];    /* last load error, "" if ok */
static volatile int running  = 1;

struct preset {
    char kit[64];
    int  index;
    char path[512];
};
static struct preset presets[MAX_PRESETS];
static int  preset_n;
static char presets_json[PRESET_JSON_MAX] = "[]";

static pthread_mutex_t vlock = PTHREAD_MUTEX_INITIALIZER; /* voices + samples */
static pthread_mutex_t slock = PTHREAD_MUTEX_INITIALIZER; /* state strings   */

static unsigned long seq_no;
static unsigned long midi_seq;
static unsigned long hit_count;
static unsigned long voice_age;
static int   last_pad = -1;
static char  last_ev[64];
static char  events[MAX_EVENTS][64];
static int   ev_n;
static int   peak_now;
/* Reporting for the shaper, reset with peak_now in write_state_locked():
 * peak_in_now is the loudest sample *before* shaping, so the pad page can show
 * how much headroom the mix actually wanted; shaped_now counts the 16-frame
 * blocks where the knee was entered.  Underrun/peak semantics are unchanged. */
static int   peak_in_now;
static unsigned long shaped_now;

/* ---------- small helpers ---------- */

static long now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long)ts.tv_sec * 1000L + ts.tv_nsec / 1000000L;
}

static int safe_name(const char *s)
{
    const char *p;
    if (!s || !*s) return 0;
    for (p = s; *p; p++)
        if (!((*p >= 'a' && *p <= 'z') || (*p >= 'A' && *p <= 'Z') ||
              (*p >= '0' && *p <= '9') || *p == '_' || *p == '-'))
            return 0;
    return 1;
}

/* Query strings arrive URL-encoded.  Decode %XX and '+' so a pad can point
 * at a path with spaces without splitting the FIFO command line. */
static int hexval(int c)
{
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

static void pct_decode(const char *in, char *out, size_t cap)
{
    size_t o = 0;
    while (in && *in && o + 1 < cap) {
        if (in[0] == '%' && in[1] && in[2]) {
            int a = hexval((unsigned char)in[1]);
            int b = hexval((unsigned char)in[2]);
            if (a >= 0 && b >= 0) {
                out[o++] = (char)((a << 4) | b);
                in += 3;
                continue;
            }
        }
        if (*in == '+') {
            out[o++] = ' ';
            in++;
            continue;
        }
        out[o++] = *in++;
    }
    out[o] = 0;
}

/* caller must hold slock */
static void push_event_locked(const char *src, const char *msg)
{
    char line[64];
    snprintf(line, sizeof(line), "%lu:%s %s", ++midi_seq, src, msg);
    if (ev_n < MAX_EVENTS) {
        snprintf(events[ev_n], sizeof(events[0]), "%s", line);
        ev_n++;
    } else {
        memmove(events[0], events[1], (MAX_EVENTS - 1) * sizeof(events[0]));
        snprintf(events[MAX_EVENTS - 1], sizeof(events[0]), "%s", line);
    }
    snprintf(last_ev, sizeof(last_ev), "%s %s", src, msg);
    seq_no++;
}

static void push_event(const char *src, const char *msg)
{
    pthread_mutex_lock(&slock);
    push_event_locked(src, msg);
    pthread_mutex_unlock(&slock);
}

static void json_escape(char *dst, size_t cap, const char *src)
{
    size_t o = 0;
    for (; src && *src && o + 7 < cap; src++) {
        unsigned char c = (unsigned char)*src;
        if (c == '"' || c == 0x5c) {
            dst[o++] = (char)0x5c; dst[o++] = (char)c;
        } else if (c == 0x0a) {
            dst[o++] = (char)0x5c; dst[o++] = 'n';
        } else if (c == 0x0d) {
            dst[o++] = (char)0x5c; dst[o++] = 'r';
        } else if (c < 0x20) {
            o += (size_t)snprintf(dst + o, cap - o, "%c%c%04x", 0x5c, 'u', c);
        } else {
            dst[o++] = (char)c;
        }
    }
    dst[o] = 0;
}

/* caller holds slock */
static void write_state_locked(void)
{
    FILE *f;
    int i, first;
    char ek[160], el[160];
    f = fopen(DRUM_STATE ".tmp", "w");
    if (!f) return;
    json_escape(ek, sizeof(ek), kit_name);
    json_escape(el, sizeof(el), last_ev);
    fprintf(f, "{\"running\":%d,\"seq\":%lu,\"midi_seq\":%lu,\"kit\":\"%s\","
               "\"vol\":%d,\"learning\":%d,\"learnctl\":\"%s\","
               "\"ctrl\":{\"prev\":\"%s\",\"next\":\"%s\",\"pn\":%lu,\"nn\":%lu},"
               "\"last\":\"%s\",\"last_pad\":%d,"
               "\"hits\":%lu,\"peak\":%d,\"peak_in\":%d,\"shaped\":%lu,"
               "\"knee\":%d,\"trim\":%d,\"map\":[",
            running, seq_no, midi_seq, ek, vol, learning,
            learnctl == 0 ? "prev" : (learnctl == 1 ? "next" : ""),
            ctrl_key[0], ctrl_key[1], ctrl_cnt[0], ctrl_cnt[1],
            el, last_pad, hit_count, peak_now, peak_in_now, shaped_now,
            knee, trim_pct);
    for (i = 0; i < MAX_PADS; i++)
        fprintf(f, "%s\"%s\"", i ? "," : "", mapping[i]);
    fprintf(f, "],\"sounds\":[");
    for (i = 0; i < MAX_PADS; i++) {
        char e[320];
        json_escape(e, sizeof(e), snd_label[i]);
        fprintf(f, "%s\"%s\"", i ? "," : "", e);
    }
    fprintf(f, "],\"specs\":[");
    for (i = 0; i < MAX_PADS; i++) {
        char e[640];
        json_escape(e, sizeof(e), snd_spec[i]);
        fprintf(f, "%s\"%s\"", i ? "," : "", e);
    }
    fprintf(f, "],\"sound_err\":[");
    for (i = 0; i < MAX_PADS; i++) {
        char e[320];
        json_escape(e, sizeof(e), snd_err[i]);
        fprintf(f, "%s\"%s\"", i ? "," : "", e);
    }
    fprintf(f, "],\"presets\":%s,\"events\":[", presets_json);
    first = 1;
    for (i = 0; i < ev_n; i++) {
        char e[160];
        json_escape(e, sizeof(e), events[i]);
        fprintf(f, "%s\"%s\"", first ? "" : ",", e);
        first = 0;
    }
    fprintf(f, "]}");
    fclose(f);
    rename(DRUM_STATE ".tmp", DRUM_STATE);
    peak_now = 0;
    peak_in_now = 0;
    shaped_now = 0;
    seq_no++;
}

static void write_state(void)
{
    pthread_mutex_lock(&slock);
    write_state_locked();
    pthread_mutex_unlock(&slock);
}

/* ---------- WAV loading ---------- */

static uint32_t rd32(const unsigned char *p)
{
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static uint16_t rd16(const unsigned char *p)
{
    return (uint16_t)(p[0] | (p[1] << 8));
}

static int load_wav(const char *path, struct sample *out)
{
    FILE *f = fopen(path, "rb");
    unsigned char *buf = NULL;
    long len;
    size_t got;
    uint32_t pos;
    int have_fmt = 0, have_data = 0;
    int channels = 0, bits = 0, rate = 0, datapos = 0, datalen = 0;

    memset(out, 0, sizeof(*out));
    if (!f) return -1;
    fseek(f, 0, SEEK_END);
    len = ftell(f);
    fseek(f, 0, SEEK_SET);
    if (len < 44 || len > 8 * 1024 * 1024) { fclose(f); return -1; }
    buf = malloc((size_t)len);
    if (!buf) { fclose(f); return -1; }
    got = fread(buf, 1, (size_t)len, f);
    fclose(f);
    if (got != (size_t)len) { free(buf); return -1; }
    if (memcmp(buf, "RIFF", 4) || memcmp(buf + 8, "WAVE", 4)) { free(buf); return -1; }

    pos = 12;
    while (pos + 8 <= (uint32_t)len) {
        uint32_t csz = rd32(buf + pos + 4);
        const unsigned char *c = buf + pos + 8;
        /* Subtract instead of adding: pos + 8 + csz can wrap uint32_t and
         * let a crafted chunk size pass the bound (hang / out-of-bounds read).
         * The loop guard above keeps len - pos - 8 non-negative. */
        if (csz > (uint32_t)len - pos - 8) break;
        if (!memcmp(buf + pos, "fmt ", 4) && csz >= 16) {
            if (rd16(c) != 1) { free(buf); return -1; }         /* PCM only */
            channels = rd16(c + 2);
            rate = (int)rd32(c + 4);
            bits = rd16(c + 14);
            have_fmt = 1;
        } else if (!memcmp(buf + pos, "data", 4)) {
            datapos = (int)(pos + 8);
            datalen = (int)csz;
            have_data = 1;
        }
        pos += 8 + csz + (csz & 1);
    }
    if (!have_fmt || !have_data || bits != 16 || rate != 44100 ||
        (channels != 1 && channels != 2)) {
        free(buf);
        return -1;
    }
    {
        int frames = datalen / (2 * channels);
        int i;
        int16_t *st;
        const unsigned char *d = buf + datapos;
        if (frames <= 0) { free(buf); return -1; }
        if (frames > MAX_SAMPLE_FRAMES) frames = MAX_SAMPLE_FRAMES;
        st = malloc((size_t)frames * 2 * sizeof(int16_t));
        if (!st) { free(buf); return -1; }
        for (i = 0; i < frames; i++) {
            int16_t l = (int16_t)rd16(d + i * 2 * channels);
            int16_t r = channels == 2 ? (int16_t)rd16(d + i * 2 * channels + 2) : l;
            st[i * 2] = l;
            st[i * 2 + 1] = r;
        }
        out->st = st;
        out->frames = frames;
        out->loaded = 1;
    }
    free(buf);
    return 0;
}

static void free_samples(struct sample *s)
{
    int i;
    for (i = 0; i < MAX_PADS; i++) {
        free(s[i].st);
        s[i].st = NULL;
        s[i].frames = 0;
        s[i].loaded = 0;
    }
}

static const char *base_name(const char *p)
{
    const char *s = strrchr(p, '/');
    return s ? s + 1 : p;
}

static int digits_only(const char *s)
{
    if (!s || !*s) return 0;
    for (; *s; s++)
        if (*s < '0' || *s > '9') return 0;
    return 1;
}

/* ---------- P1-5 output shaping ---------- */

/* Read a percentage-valued knob.  The engine is started from ash with values
 * that can be empty or garbage, and both of these defaults matter: an empty
 * E1_DRUM_KNEE must not become knee=0 (which would squash every hit), so a
 * non-numeric value falls back to the default instead of to atoi()'s 0. */
static int env_pct(const char *name, int dflt, int lo, int hi)
{
    const char *v = getenv(name);
    int n;
    if (!digits_only(v)) return dflt;
    n = atoi(v);
    if (n < lo) return lo;
    if (n > hi) return hi;
    return n;
}

/* Knee in samples from knee in percent. */
static void set_knee_pct(int pct)
{
    if (pct < 0) pct = 0;
    if (pct > 100) pct = 100;
    knee_pct = pct;
    knee = (int)((long)DRUM_CEIL * pct / 100);
}

/* Soft knee for one sample magnitude already known to be above the knee.
 *   out = knee + span*ex / (ex + span),  span = DRUM_CEIL - knee
 * Slope is exactly 1 at the knee (so the transition is continuous in value and
 * in derivative, which is why this does not audibly pump the way a hard clip or
 * a fixed-ratio compressor does) and the curve approaches DRUM_CEIL without ever
 * reaching it, so no input can produce a clipped sample.  knee == DRUM_CEIL gives
 * span == 0 and therefore the old hard clamp, which is the "limiter off" corner.
 * Pure and stateless: no lookahead, nothing to warm up, unit-testable as is. */
static int shape_above(int mag)
{
    int span = DRUM_CEIL - knee;
    long ex;
    if (span <= 0) return DRUM_CEIL;
    ex = (long)mag - knee;
    if (ex <= 0) return mag;
    return knee + (int)(((long long)span * ex) / (ex + span));
}

/* Absolute value that stays defined at INT32_MIN.  The 64-voice sum can only
 * reach about 2.1e6, so the special case is unreachable in the mixer; it is
 * here so the unit tests can feed the helper anything. */
static int32_t mag32(int32_t v)
{
    if (v == INT32_MIN) return INT32_MAX;
    return v < 0 ? -v : v;
}

/* Shape one 256-frame block in place.  The two channels are scaled by the same
 * factor, taken from the louder of the pair (linked stereo): scaling each axis
 * on its own would pull a hard-panned hit toward the centre every time only one
 * side saturated, which is audible as the kit moving around while you play.
 * The block's pre-shape demand and the number of shaped pairs come back through
 * the caller's locals, because the audio loop is not allowed to touch the
 * reported counters without slock -- same reason peak is a local below. */
static void shape_frame(int32_t *mix, int *peak_in, unsigned long *shaped)
{
    int i2;
    int hi_seen = 0;
    unsigned long hit = 0;
    for (i2 = 0; i2 < FRAMES * 2; i2 += 2) {
        int32_t l = mix[i2], r = mix[i2 + 1];
        int32_t a = mag32(l), b = mag32(r);
        int32_t hi = a > b ? a : b;
        if (hi > hi_seen) hi_seen = hi;
        if (hi <= knee) continue;          /* below the knee: untouched */
        {
            int soft = shape_above((int)hi);
            /* hi > knee >= 0 means hi >= 1, so the division is safe.  The
             * louder axis lands on soft exactly, the quieter one keeps its
             * ratio to within one LSB, which is what "pan does not drift"
             * means for a 16-bit stream. */
            mix[i2]     = (int32_t)(((long long)l * soft) / hi);
            mix[i2 + 1] = (int32_t)(((long long)r * soft) / hi);
            if (soft < hi) hit++;
        }
    }
    if (peak_in) *peak_in = (int)hi_seen;
    if (shaped)  *shaped  = hit;
}

/* Turn one persisted source spec into a real path.
 *   kit:N            -> current kit's N.wav (follows a kit switch)
 *   preset:KIT/N     -> a fixed sample from any kit on disk
 *   file:/abs/x.wav  -> an arbitrary absolute path
 * Returns 0 on success, -1 for a malformed spec. */
static int resolve_spec(const char *spec, char *path, size_t pcap,
                        char *label, size_t lcap)
{
    if (!strncmp(spec, "kit:", 4)) {
        int n = atoi(spec + 4);
        if (!digits_only(spec + 4) || n < 0 || n > 999) return -1;
        snprintf(path, pcap, "%s/samples/%s/%d.wav", base_dir, kit_name, n);
        snprintf(label, lcap, "%s/%d.wav", kit_name, n);
        return 0;
    }
    if (!strncmp(spec, "preset:", 7)) {
        const char *q = spec + 7;
        const char *slash = strchr(q, '/');
        char kname[64];
        size_t kl;
        int n;
        if (!slash || slash == q) return -1;
        kl = (size_t)(slash - q);
        if (kl >= sizeof(kname)) return -1;
        memcpy(kname, q, kl);
        kname[kl] = 0;
        if (!safe_name(kname)) return -1;
        if (!digits_only(slash + 1)) return -1;
        n = atoi(slash + 1);
        if (n < 0 || n > 999) return -1;
        snprintf(path, pcap, "%s/samples/%s/%d.wav", base_dir, kname, n);
        snprintf(label, lcap, "%s/%d.wav", kname, n);
        return 0;
    }
    if (!strncmp(spec, "file:", 5)) {
        const char *p = spec + 5;
        if (*p != '/') return -1;
        snprintf(path, pcap, "%s", p);
        snprintf(label, lcap, "%s", base_name(p));
        return 0;
    }
    return -1;
}

static void save_pads(void)
{
    char path[512], tmp[520];
    FILE *f;
    int i;
    snprintf(path, sizeof(path), "%s/drum.pads.conf", base_dir);
    snprintf(tmp, sizeof(tmp), "%s.tmp", path);
    f = fopen(tmp, "w");
    if (!f) return;
    for (i = 0; i < MAX_PADS; i++)
        fprintf(f, "pad%d=%s\n", i, snd_spec[i]);
    /* A failed flush (ENOSPC/EIO on sdcard) must not replace the good file
     * with a truncated one: the next load would reseed defaults. */
    if (fclose(f) != 0) { unlink(tmp); return; }
    rename(tmp, path);
}

static void load_sound_cfg(void)
{
    char path[512], line[640];
    FILE *f;
    int i;
    for (i = 0; i < MAX_PADS; i++) snd_spec[i][0] = 0;
    snprintf(path, sizeof(path), "%s/drum.pads.conf", base_dir);
    f = fopen(path, "r");
    if (!f) return;
    while (fgets(line, sizeof(line), f)) {
        char *eq = strchr(line, '=');
        int pad;
        if (!eq || sscanf(line, "pad%d=", &pad) != 1) continue;
        if (pad < 0 || pad >= MAX_PADS) continue;
        eq++;
        eq[strcspn(eq, "\r\n")] = 0;
        if (*eq) snprintf(snd_spec[pad], sizeof(snd_spec[pad]), "%s", eq);
    }
    fclose(f);
}

/* Load one pad.  Failure frees the previous voice and records an explicit
 * error; it never aborts the other pads and never crashes the daemon. */
static int load_pad_spec(int pad, const char *spec, int persist)
{
    char path[512], label[160], err[160], spec_copy[512];
    struct sample tmp;
    int rc;
    if (pad < 0 || pad >= MAX_PADS || !spec || !*spec) return -1;
    /* Callers may pass snd_spec[pad] itself; copy before writing it back. */
    snprintf(spec_copy, sizeof(spec_copy), "%s", spec);
    spec = spec_copy;
    memset(&tmp, 0, sizeof(tmp));
    if (resolve_spec(spec, path, sizeof(path), label, sizeof(label)) != 0) {
        snprintf(label, sizeof(label), "%s", spec);
        snprintf(err, sizeof(err), "bad source");
        rc = -1;
    } else if (load_wav(path, &tmp) != 0) {
        snprintf(err, sizeof(err), "cannot load %s", base_name(path));
        rc = -1;
    } else {
        rc = 0;
    }

    if (rc == 0) {
        pthread_mutex_lock(&vlock);
        free(snd[pad].st);
        snd[pad] = tmp;
        pthread_mutex_unlock(&vlock);
    } else {
        pthread_mutex_lock(&vlock);
        free(snd[pad].st);
        memset(&snd[pad], 0, sizeof(snd[pad]));
        pthread_mutex_unlock(&vlock);
    }

    pthread_mutex_lock(&slock);
    snprintf(snd_spec[pad], sizeof(snd_spec[pad]), "%s", spec);
    snprintf(snd_label[pad], sizeof(snd_label[pad]), "%s", label);
    snprintf(snd_err[pad], sizeof(snd_err[pad]), "%s", rc ? err : "");
    pthread_mutex_unlock(&slock);

    if (persist) save_pads();
    return rc;
}

static int preset_cmp(const void *a, const void *b)
{
    const struct preset *x = a, *y = b;
    int c = strcmp(x->kit, y->kit);
    if (c) return c;
    return x->index - y->index;
}

/* Cache the actual preset list on disk for the web UI.  Rebuilt only at
 * startup and on kit switches, never on every hit. */
static void scan_presets(void)
{
    char dirpath[512], out[PRESET_JSON_MAX];
    DIR *d, *kd;
    struct dirent *de, *ke;
    size_t used = 0, o;
    int i;

    preset_n = 0;
    snprintf(dirpath, sizeof(dirpath), "%s/samples", base_dir);
    d = opendir(dirpath);
    if (!d) { snprintf(presets_json, sizeof(presets_json), "[]"); return; }
    while ((de = readdir(d)) != NULL && preset_n < MAX_PRESETS) {
        char kdir[640];
        size_t kn = strlen(de->d_name);
        if (de->d_name[0] == '.' || !safe_name(de->d_name)) continue;
        if (kn >= sizeof(presets[0].kit)) continue;
        snprintf(kdir, sizeof(kdir), "%s/%s", dirpath, de->d_name);
        kd = opendir(kdir);
        if (!kd) continue;
        while ((ke = readdir(kd)) != NULL && preset_n < MAX_PRESETS) {
            const char *nm = ke->d_name;
            size_t nl = strlen(nm);
            char stem[32];
            size_t sl;
            int n;
            if (nl < 5 || nl > 40) continue;
            if (strcasecmp(nm + nl - 4, ".wav")) continue;
            sl = nl - 4;
            if (sl >= sizeof(stem)) continue;
            memcpy(stem, nm, sl);
            stem[sl] = 0;
            if (!digits_only(stem)) continue;
            n = atoi(stem);
            if (n < 0 || n > 999) continue;
            snprintf(presets[preset_n].kit, sizeof(presets[preset_n].kit), "%s", de->d_name);
            presets[preset_n].index = n;
            snprintf(presets[preset_n].path, sizeof(presets[preset_n].path), "%s/%s", kdir, nm);
            preset_n++;
        }
        closedir(kd);
    }
    closedir(d);
    qsort(presets, (size_t)preset_n, sizeof(presets[0]), preset_cmp);

    o = (size_t)snprintf(out, sizeof(out), "[");
    used = o;
    for (i = 0; i < preset_n; i++) {
        char ek[160], ekey[160];
        size_t left = sizeof(out) - used;
        int n;
        if (left < 64) break;
        json_escape(ek, sizeof(ek), presets[i].kit);
        snprintf(ekey, sizeof(ekey), "%s/%d.wav", ek, presets[i].index);
        n = snprintf(out + used, left,
            "%s{\"kit\":\"%s\",\"index\":%d,\"label\":\"%s\","
            "\"spec\":\"preset:%s/%d\"}",
            i ? "," : "", ek, presets[i].index, ekey,
            ek, presets[i].index);
        if (n < 0 || (size_t)n >= left) break;
        used += (size_t)n;
    }
    snprintf(out + used, sizeof(out) - used, "]");
    snprintf(presets_json, sizeof(presets_json), "%s", out);
}

/* Switch kit: every pad is reloaded from its own source spec.  kit:N specs
 * follow the new kit; preset:/file: specs stay fixed.  Pads that cannot be
 * loaded go silent with an error instead of failing the whole switch. */
static int load_kit(const char *name)
{
    char kname[64];
    int i, loaded = 0;
    if (!safe_name(name)) return -1;
    snprintf(kname, sizeof(kname), "%s", name);
    pthread_mutex_lock(&slock);
    snprintf(kit_name, sizeof(kit_name), "%s", kname);
    pthread_mutex_unlock(&slock);
    for (i = 0; i < MAX_PADS; i++) {
        char def[32];
        if (!snd_spec[i][0]) {
            snprintf(def, sizeof(def), "kit:%d", i % 8);
            snprintf(snd_spec[i], sizeof(snd_spec[i]), "%s", def);
        }
        if (load_pad_spec(i, snd_spec[i], 0) == 0) loaded++;
    }
    pthread_mutex_lock(&vlock);
    memset(voices, 0, sizeof(voices));
    pthread_mutex_unlock(&vlock);
    scan_presets();
    fprintf(stderr, "drumd: kit=%s loaded %d/%d pads\n", kname, loaded, MAX_PADS);
    return loaded ? 0 : -1;
}

/* ---------- map persistence ---------- */

static void save_map(void)
{
    char path[512], tmp[520];
    FILE *f;
    int i;
    snprintf(path, sizeof(path), "%s/drum.map.conf", base_dir);
    snprintf(tmp, sizeof(tmp), "%s.tmp", path);
    f = fopen(tmp, "w");
    if (!f) return;
    for (i = 0; i < MAX_PADS; i++)
        fprintf(f, "pad%d=%s\n", i, mapping[i]);
    /* Older drumd builds skip unknown lines, so these two are backward
     * compatible; a file without them gets the defaults seeded at load. */
    for (i = 0; i < 2; i++)
        fprintf(f, "ctrl.%s=%s\n", i ? "next" : "prev", ctrl_key[i]);
    if (fclose(f) != 0) { unlink(tmp); return; }
    rename(tmp, path);
}

/* A mapping entry is a comma separated list, e.g. "note:52,note:60". */
static int key_ok(const char *k, int len)
{
    int n, v = 0;
    if (len >= 5 && !strncmp(k, "note:", 5)) n = 5;
    else if (len >= 3 && !strncmp(k, "cc:", 3)) n = 3;
    else return 0;
    /* MIDI keys are 0..127: at most three digits.  Without this bound an
     * over-long number passes validation and is then silently truncated by
     * snprintf into ctrl_key[16]/mapping[40], so two owners can share one
     * truncated key and the exclusive-ownership rule breaks. */
    if (len <= n || len - n > 3) return 0;
    for (; n < len; n++) {
        if (k[n] < '0' || k[n] > '9') return 0;
        v = v * 10 + (k[n] - '0');
    }
    return v <= 127;
}

static int map_valid(const char *s)
{
    const char *p = s;
    if (!*s) return 0;
    for (;;) {
        const char *comma = strchr(p, ',');
        int len = comma ? (int)(comma - p) : (int)strlen(p);
        if (!key_ok(p, len)) return 0;
        if (!comma) return 1;
        p = comma + 1;
        if (!*p) return 0;
    }
}

static int pad_has_key(const char *map, const char *key);
static int claim_key_locked(int pad, const char *key);
static int claim_ctrl_locked(int ci, const char *key);

static void load_map(void)
{
    char path[512], line[128];
    FILE *f;
    int i;
    for (i = 0; i < MAX_PADS; i++) mapping[i][0] = 0;
    ctrl_key[0][0] = ctrl_key[1][0] = 0;
    snprintf(path, sizeof(path), "%s/drum.map.conf", base_dir);
    f = fopen(path, "r");
    if (!f) return;
    while (fgets(line, sizeof(line), f)) {
        char *eq = strchr(line, '=');
        int pad;
        if (!eq) continue;
        if (!strncmp(line, "ctrl.prev=", 10) || !strncmp(line, "ctrl.next=", 10)) {
            int ci = line[5] == 'n';
            eq++;
            eq[strcspn(eq, "\r\n")] = 0;
            /* A control holds exactly one key, never a comma list. */
            if (map_valid(eq) && !strchr(eq, ','))
                snprintf(ctrl_key[ci], sizeof(ctrl_key[ci]), "%s", eq);
            continue;
        }
        if (sscanf(line, "pad%d=", &pad) != 1) continue;
        if (pad < 0 || pad >= MAX_PADS) continue;
        eq++;
        eq[strcspn(eq, "\r\n")] = 0;
        if (map_valid(eq))
            snprintf(mapping[pad], sizeof(mapping[pad]), "%s", eq);
    }
    fclose(f);
}

/* A key may belong to only one pad.  Files written by older builds (or by a
 * hand edit) can hold the same note on two pads; find_pad() then always picks
 * the lowest index and the other pad stays silent.  Normalise once at load:
 * the highest pad index keeps the key, every lower holder is released. */
static void dedupe_map(void)
{
    int i, changed = 0;
    for (i = MAX_PADS - 1; i >= 0; i--) {
        char list[40];
        const char *p;
        if (!mapping[i][0]) continue;
        snprintf(list, sizeof(list), "%s", mapping[i]);
        for (p = list;;) {
            const char *comma = strchr(p, ',');
            size_t len = comma ? (size_t)(comma - p) : strlen(p);
            char one[16];
            if (len && len < sizeof(one)) {
                memcpy(one, p, len);
                one[len] = 0;
                if (claim_key_locked(i, one)) changed = 1;
            }
            if (!comma) break;
            p = comma + 1;
        }
    }
    if (changed) {
        save_map();
        fprintf(stderr, "drumd: released duplicate key holders in drum.map.conf"
                        " (highest pad index wins)\n");
    }
}

/* SMC-PAD's 16 pads report notes 52..67.  The new default maps them 1:1
 * (note 52+i -> pad i), so all 16 physical pads are independent.  Older
 * builds paired 52+i and 60+i onto the same 8 pads; that exact seeded map is
 * migrated once.  A learned or hand-edited map is never overwritten. */
static int old_eight_pad_default(void)
{
    int i;
    char want[40];
    for (i = 0; i < 8; i++) {
        snprintf(want, sizeof(want), "note:%d,note:%d", 52 + i, 60 + i);
        if (strcmp(mapping[i], want)) return 0;
    }
    for (i = 8; i < MAX_PADS; i++)
        if (mapping[i][0]) return 0;
    return 1;
}

static void seed_default_map(void)
{
    int i, any = 0;
    for (i = 0; i < MAX_PADS; i++)
        if (mapping[i][0]) { any = 1; break; }
    if (any && !old_eight_pad_default()) return;
    for (i = 0; i < MAX_PADS; i++)
        snprintf(mapping[i], sizeof(mapping[i]), "note:%d", 52 + i);
    save_map();
    fprintf(stderr, "drumd: seeded 16-pad SMC map (note 52-%d)\n",
            52 + MAX_PADS - 1);
}

/* ---------- voices ---------- */

static void trigger_pad(int pad, int vel)
{
    int i, slot = -1;
    unsigned long oldest;
    if (pad < 0 || pad >= MAX_PADS || vel <= 0) return;
    if (vel > 127) vel = 127;
    pthread_mutex_lock(&vlock);
    if (!snd[pad].loaded) { pthread_mutex_unlock(&vlock); return; }
    for (i = 0; i < MAX_VOICES; i++)
        if (!voices[i].active) { slot = i; break; }
    if (slot < 0) {
        oldest = voices[0].age;
        slot = 0;
        for (i = 1; i < MAX_VOICES; i++)
            if (voices[i].age < oldest) { oldest = voices[i].age; slot = i; }
    }
    voices[slot].pad = pad;
    voices[slot].pos = 0;
    voices[slot].vel = vel;
    voices[slot].active = 1;
    voices[slot].age = ++voice_age;
    pthread_mutex_unlock(&vlock);

    pthread_mutex_lock(&slock);
    hit_count++;
    last_pad = pad;
    seq_no++;
    pthread_mutex_unlock(&slock);
}

static int pad_has_key(const char *map, const char *key)
{
    size_t kl = strlen(key);
    const char *p = map;
    for (;;) {
        const char *comma = strchr(p, ',');
        size_t len = comma ? (size_t)(comma - p) : strlen(p);
        if (len == kl && !strncmp(p, key, kl)) return 1;
        if (!comma) return 0;
        p = comma + 1;
    }
}

static int find_pad(const char *key)
{
    int i;
    for (i = 0; i < MAX_PADS; i++)
        if (mapping[i][0] && pad_has_key(mapping[i], key)) return i;
    return -1;
}

/* Remove `key` from one pad's comma list, keeping its other keys.  A pad left
 * with no keys becomes unmapped ("").  Caller holds slock.  1 if changed. */
static int strip_key_locked(int pad, const char *key)
{
    char out[40];
    const char *p;
    size_t used = 0, kl = strlen(key);
    if (pad < 0 || pad >= MAX_PADS || !mapping[pad][0] ||
        !pad_has_key(mapping[pad], key)) return 0;
    out[0] = 0;
    for (p = mapping[pad];;) {
        const char *comma = strchr(p, ',');
        size_t len = comma ? (size_t)(comma - p) : strlen(p);
        if (!(len == kl && !strncmp(p, key, kl))) {
            if (used && used + 1 < sizeof(out)) out[used++] = ',';
            if (used + len < sizeof(out)) {
                memcpy(out + used, p, len);
                used += len;
                out[used] = 0;
            }
        }
        if (!comma) break;
        p = comma + 1;
    }
    snprintf(mapping[pad], sizeof(mapping[pad]), "%s", out);
    return 1;
}

/* Give `key` exclusively to `pad`: strip it from every other pad and from the
 * two transport controls.  Returns how many holders were released. */
static int claim_key_locked(int pad, const char *key)
{
    int i, released = 0;
    if (!key[0] || pad < 0 || pad >= MAX_PADS) return 0;
    for (i = 0; i < MAX_PADS; i++)
        if (i != pad) released += strip_key_locked(i, key);
    for (i = 0; i < 2; i++)
        if (!strcmp(ctrl_key[i], key)) { ctrl_key[i][0] = 0; released++; }
    return released;
}

/* Same exclusive-ownership rule for a transport control: the key leaves every
 * pad and the other control before it is bound here. */
static int claim_ctrl_locked(int ci, const char *key)
{
    int i, released = 0;
    if (!key[0] || ci < 0 || ci > 1) return 0;
    for (i = 0; i < MAX_PADS; i++) released += strip_key_locked(i, key);
    for (i = 0; i < 2; i++)
        if (i != ci && !strcmp(ctrl_key[i], key)) { ctrl_key[i][0] = 0; released++; }
    return released;
}

static int ctrl_match(const char *key)
{
    int i;
    for (i = 0; i < 2; i++)
        if (ctrl_key[i][0] && !strcmp(ctrl_key[i], key)) return i;
    return -1;
}

/* Defaults only when free: a key already held by a pad (or the other control)
 * is never stolen silently at load — the control stays unmapped and the user
 * can bind it explicitly with learn, which is a deliberate preemption. */
static int seed_ctrl(void)
{
    static const char *def[2] = { "cc:25", "cc:26" };
    int i, j, held, changed = 0;
    for (i = 0; i < 2; i++) {
        if (ctrl_key[i][0]) continue;
        held = 0;
        for (j = 0; j < MAX_PADS; j++)
            if (pad_has_key(mapping[j], def[i])) held = 1;
        if (!strcmp(ctrl_key[1 - i], def[i])) held = 1;
        if (held) {
            fprintf(stderr, "drumd: ctrl %s default %s already held, left unmapped\n",
                    i ? "next" : "prev", def[i]);
            continue;
        }
        snprintf(ctrl_key[i], sizeof(ctrl_key[i]), "%s", def[i]);
        changed = 1;
    }
    return changed;
}

static int last_hit_ms[MAX_PADS];

static void midi_note(int note, int vel, int on)
{
    char key[16], msg[32];
    int pad;
    if (on && vel > 0) {
        snprintf(key, sizeof(key), "note:%d", note);
        snprintf(msg, sizeof(msg), "%d %d", note, vel);
        pthread_mutex_lock(&slock);
        if (learnctl >= 0) {
            int ci = learnctl, rel = claim_ctrl_locked(ci, key);
            if (rel) {
                char pm[40];
                snprintf(pm, sizeof(pm), "%s>ctrl%d x%d", key, ci, rel);
                push_event_locked("preempt", pm);
            }
            snprintf(ctrl_key[ci], sizeof(ctrl_key[ci]), "%s", key);
            push_event_locked("learn", msg);
            learnctl = -1;
            pthread_mutex_unlock(&slock);
            save_map();
            write_state();
            return;
        }
        if (learning >= 0) {
            /* Preempt: the struck key belongs to this pad alone.  Any older
             * holder is released first, so the new binding is never shadowed
             * by a lower-index pad and never silently ignored. */
            int lp = learning, rel = claim_key_locked(lp, key);
            if (rel) {
                char pm[40];
                snprintf(pm, sizeof(pm), "%s>%d x%d", key, lp, rel);
                push_event_locked("preempt", pm);
            }
            snprintf(mapping[lp], sizeof(mapping[lp]), "%s", key);
            push_event_locked("learn", msg);
            learning = -1;
            pthread_mutex_unlock(&slock);
            save_map();
            trigger_pad(lp, vel);
            write_state();
            return;
        }
        {
            int ci = ctrl_match(key);
            if (ci >= 0) {
                ctrl_cnt[ci]++;
                push_event_locked("ctrl", ci ? "next" : "prev");
                pthread_mutex_unlock(&slock);
                write_state();
                return;
            }
        }
        pad = find_pad(key);
        push_event_locked("note", msg);
        pthread_mutex_unlock(&slock);
        if (pad >= 0) trigger_pad(pad, vel);
        write_state();
    }
}

static void midi_cc(int cc, int val)
{
    char key[16], msg[32];
    int pad, now;
    if (val <= 0) return;
    snprintf(key, sizeof(key), "cc:%d", cc);
    snprintf(msg, sizeof(msg), "%d %d", cc, val);
    pthread_mutex_lock(&slock);
    if (learnctl >= 0) {
        int ci = learnctl, rel = claim_ctrl_locked(ci, key);
        if (rel) {
            char pm[40];
            snprintf(pm, sizeof(pm), "%s>ctrl%d x%d", key, ci, rel);
            push_event_locked("preempt", pm);
        }
        snprintf(ctrl_key[ci], sizeof(ctrl_key[ci]), "%s", key);
        push_event_locked("learn", msg);
        learnctl = -1;
        pthread_mutex_unlock(&slock);
        save_map();
        write_state();
        return;
    }
    if (learning >= 0) {
        int lp = learning, rel = claim_key_locked(lp, key);
        if (rel) {
            char pm[40];
            snprintf(pm, sizeof(pm), "%s>%d x%d", key, lp, rel);
            push_event_locked("preempt", pm);
        }
        snprintf(mapping[lp], sizeof(mapping[lp]), "%s", key);
        push_event_locked("learn", msg);
        learning = -1;
        pthread_mutex_unlock(&slock);
        save_map();
        trigger_pad(lp, 90);
        write_state();
        return;
    }
    {
        int ci = ctrl_match(key);
        if (ci >= 0) {
            ctrl_cnt[ci]++;
            push_event_locked("ctrl", ci ? "next" : "prev");
            pthread_mutex_unlock(&slock);
            write_state();
            return;
        }
    }
    pad = find_pad(key);
    push_event_locked("cc", msg);
    pthread_mutex_unlock(&slock);
    if (pad >= 0) {
        now = (int)now_ms();
        if (now - last_hit_ms[pad] >= 30) {
            last_hit_ms[pad] = now;
            trigger_pad(pad, 90);
        }
    }
    write_state();
}

/* ---------- BLE-MIDI stream parser ---------- */

static int mstate, mstatus, mneed, mn;
static unsigned char mdata[2];
static time_t mlast;

static void mreset(void)
{
    mstate = 0;
    mstatus = 0;
    mneed = 0;
    mn = 0;
}

static void mdispatch(void)
{
    int st = mstatus & 0xF0;
    if (mn < 1) return;
    /* Any well-formed MIDI message from the BLE bridge is live use. */
    note_activity();
    if (st == 0x90 && mn >= 2)
        midi_note(mdata[0], mdata[1], mdata[1] > 0);
    else if (st == 0xB0 && mn >= 2)
        midi_cc(mdata[0], mdata[1]);
    /* note off / aftertouch / program change: ignored (one-shot pads) */
}

static void mfeed(unsigned char b)
{
    time_t now = time(NULL);
    if (mlast && now > mlast + 1) mreset();
    mlast = now;
    if (b >= 0xF8) return;
    if (b == 0xF0) { mstate = 5; return; }
    if (b == 0xF7) { mreset(); return; }
    if (mstate == 5) return;

    switch (mstate) {
    case 0:
        if (b >= 0x80 && b <= 0xBF) mstate = 1;
        break;
    case 1:
        if (!(b & 0x40)) mstate = 2;
        break;
    case 2:
        if (b >= 0x80 && b <= 0xEF) {
            mstatus = b;
            mneed = ((b & 0xF0) == 0xC0 || (b & 0xF0) == 0xD0) ? 1 : 2;
            mn = 0;
            mstate = 3;
        } else if (b < 0x80 && mstatus) {
            mn = 0;
            mstate = 3;
            mdata[mn++] = b;
            if (mn >= mneed) { mdispatch(); mstate = 0; mn = 0; }
        } else {
            mstate = 0;
        }
        break;
    case 3:
        if (b & 0x80) {
            mreset();
        } else {
            mdata[mn++] = b;
            if (mn >= mneed) { mdispatch(); mstate = 0; mn = 0; }
        }
        break;
    }
}

/* ---------- web command channel ---------- */

static void cmd_hit(int pad, int vel)
{
    char msg[32];
    if (pad < 0 || pad >= MAX_PADS) return;
    snprintf(msg, sizeof(msg), "%d %d", pad, vel);
    push_event("hit", msg);
    trigger_pad(pad, vel);
}

static void cmd_line(char *line)
{
    char *save = NULL, *av[6];
    int ac = 0;
    char *tok;
    for (tok = strtok_r(line, " \t\r\n", &save); tok && ac < 6;
         tok = strtok_r(NULL, " \t\r\n", &save))
        av[ac++] = tok;
    if (ac == 0) return;

    if (!strcmp(av[0], "hit") && ac > 1) {
        int pad = atoi(av[1]);
        int vel = ac > 2 ? atoi(av[2]) : 100;
        cmd_hit(pad, vel);
    } else if (!strcmp(av[0], "kit") && ac > 1) {
        if (load_kit(av[1]) == 0) {
            char msg[80];
            snprintf(msg, sizeof(msg), "%s", av[1]);
            push_event("kit", msg);
        }
    } else if (!strcmp(av[0], "vol") && ac > 1) {
        int v = atoi(av[1]);
        if (v < 0) v = 0;
        if (v > 127) v = 127;
        pthread_mutex_lock(&slock);
        vol = v;
        seq_no++;
        pthread_mutex_unlock(&slock);
    } else if ((!strcmp(av[0], "knee") || !strcmp(av[0], "trim")) && ac > 1) {
        /* P1-5 shaping, tunable live so the pad page can A/B the knee without a
         * restart (a restart would drop the kit and the learned map).  Written
         * under slock like vol: the audio loop reads these every block, and the
         * values are single ints, so the only thing the lock has to keep
         * consistent is knee_pct/knee moving together. */
        if (!digits_only(av[1])) return;
        {
            int v = atoi(av[1]);
            pthread_mutex_lock(&slock);
            if (av[0][0] == 'k') set_knee_pct(v);
            else {
                if (v < TRIM_MIN) v = TRIM_MIN;   /* -6 dB */
                if (v > TRIM_MAX) v = TRIM_MAX;   /* +3.5 dB */
                trim_pct = v;
            }
            seq_no++;
            pthread_mutex_unlock(&slock);
        }
    } else if (!strcmp(av[0], "learn") && ac > 1) {
        int ci = !strcmp(av[1], "prev") ? 0 : (!strcmp(av[1], "next") ? 1 : -1);
        int pad = -1;
        /* Non-numeric input must not silently arm pad 0 (atoi("x") == 0). */
        if (ci < 0 && strcmp(av[1], "off")) {
            if (!digits_only(av[1])) return;
            pad = atoi(av[1]);
        }
        pthread_mutex_lock(&slock);
        if (ci >= 0) { learnctl = ci; learning = -1; }
        else { learning = (pad >= 0 && pad < MAX_PADS) ? pad : -1; learnctl = -1; }
        seq_no++;
        pthread_mutex_unlock(&slock);
        /* "learn off" only leaves learn mode: it saves the map as-is and
         * never discards keys that were already learned or hand-edited. */
        if (pad < 0 && ci < 0) save_map();
    } else if (!strcmp(av[0], "ctrl") && ac > 2) {
        /* Manual transport binding: "ctrl prev|next <key>|-", one key only. */
        int ci = !strcmp(av[1], "prev") ? 0 : (!strcmp(av[1], "next") ? 1 : -1);
        if (ci < 0) return;
        if (strcmp(av[2], "-") && (!map_valid(av[2]) || strchr(av[2], ','))) return;
        pthread_mutex_lock(&slock);
        if (!strcmp(av[2], "-")) ctrl_key[ci][0] = 0;
        else {
            int rel = claim_ctrl_locked(ci, av[2]);
            snprintf(ctrl_key[ci], sizeof(ctrl_key[ci]), "%s", av[2]);
            if (rel) {
                char pm[40];
                snprintf(pm, sizeof(pm), "ctrl%d x%d", ci, rel);
                push_event_locked("preempt", pm);
            }
        }
        learnctl = -1;
        seq_no++;
        pthread_mutex_unlock(&slock);
        save_map();
        write_state();
        return;
    } else if (!strcmp(av[0], "snd") && ac > 2) {
        /* Per-pad source: kit:N | preset:KIT/N | file:/abs/x.wav.  The value
         * is URL-encoded because FIFO fields are space separated. */
        int pad = atoi(av[1]);
        char spec[512], msg[96];
        if (pad < 0 || pad >= MAX_PADS) return;
        pct_decode(av[2], spec, sizeof(spec));
        if (load_pad_spec(pad, spec, 1) == 0)
            snprintf(msg, sizeof(msg), "%d ok %s", pad, snd_label[pad]);
        else
            snprintf(msg, sizeof(msg), "%d failed %s", pad, snd_err[pad]);
        push_event("snd", msg);
        write_state();
        return;
    } else if (!strcmp(av[0], "map") && ac > 2) {
        /* Manual binding: "map <pad> <keys>" with "-" meaning clear.
         * keys is a comma separated note:/cc: list, validated first. */
        int pad = atoi(av[1]);
        if (pad < 0 || pad >= MAX_PADS) return;
        if (strcmp(av[2], "-") &&
            (!map_valid(av[2]) || strlen(av[2]) >= sizeof(mapping[0]))) return;
        pthread_mutex_lock(&slock);
        if (!strcmp(av[2], "-")) mapping[pad][0] = 0;
        else {
            /* Same exclusive-ownership rule as learn: release every other
             * holder of each key before assigning the list to this pad. */
            char list[40], one[16];
            const char *p;
            int rel = 0;
            snprintf(list, sizeof(list), "%s", av[2]);
            for (p = list;;) {
                const char *comma = strchr(p, ',');
                size_t len = comma ? (size_t)(comma - p) : strlen(p);
                if (len && len < sizeof(one)) {
                    memcpy(one, p, len);
                    one[len] = 0;
                    rel += claim_key_locked(pad, one);
                }
                if (!comma) break;
                p = comma + 1;
            }
            snprintf(mapping[pad], sizeof(mapping[pad]), "%s", av[2]);
            if (rel) {
                char pm[40];
                snprintf(pm, sizeof(pm), "pad%d x%d", pad, rel);
                push_event_locked("preempt", pm);
            }
        }
        /* Editing a pad cancels any armed learn, including a transport
         * control learn; otherwise the next MIDI hit binds the control. */
        learning = -1;
        learnctl = -1;
        seq_no++;
        {
            char msg[64];
            snprintf(msg, sizeof(msg), "%d %s", pad,
                     mapping[pad][0] ? mapping[pad] : "-");
            push_event_locked("map", msg);
        }
        pthread_mutex_unlock(&slock);
        save_map();
        write_state();
        return;
    } else if (!strcmp(av[0], "state")) {
        /* the trailing write_state() below already emits the snapshot */
    } else if (!strcmp(av[0], "quit")) {
        running = 0;
    }
    write_state();
}

/* ---------- startup ---------- */

static void on_signal(int sig)
{
    (void)sig;
    running = 0;
}

static void usage(const char *p)
{
    fprintf(stderr, "usage: %s [--device DEV] [--base DIR] [--kit NAME]\n", p);
}

int main(int argc, char **argv)
{
    snd_pcm_t *pcm = NULL;
    struct pollfd pfd[2];
    int cmdfd = -1, midifd = -1;
    int16_t out[FRAMES * 2];
    int i;

    for (i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--device") && i + 1 < argc) snprintf(device, sizeof(device), "%s", argv[++i]);
        else if (!strcmp(argv[i], "--base") && i + 1 < argc) snprintf(base_dir, sizeof(base_dir), "%s", argv[++i]);
        else if (!strcmp(argv[i], "--kit") && i + 1 < argc) snprintf(kit_name, sizeof(kit_name), "%s", argv[++i]);
        else { usage(argv[0]); return 2; }
    }

    signal(SIGTERM, on_signal);
    signal(SIGINT, on_signal);
    signal(SIGPIPE, SIG_IGN);

    /* P1-5: shaping defaults, overridable from the launcher's environment.
     * knee=100 is the old hard clamp and trim=100 is no pre-gain, so leaving
     * both unset reproduces the previous engine exactly. */
    set_knee_pct(env_pct("E1_DRUM_KNEE", DRUM_KNEE_PCT, 0, 100));
    trim_pct = env_pct("E1_DRUM_TRIM", 100, 50, 150);

    load_map();
    dedupe_map();
    seed_default_map();
    if (seed_ctrl()) save_map();
    load_sound_cfg();
    if (load_kit(kit_name) != 0)
        fprintf(stderr, "drumd: starting without samples (kit %s)\n", kit_name);

    mkfifo(DRUM_CMD_FIFO, 0666);
    mkfifo(DRUM_MIDI_FIFO, 0666);
    cmdfd = open(DRUM_CMD_FIFO, O_RDONLY | O_NONBLOCK);
    midifd = open(DRUM_MIDI_FIFO, O_RDONLY | O_NONBLOCK);
    if (cmdfd < 0 || midifd < 0) {
        perror("drumd: fifo");
        return 1;
    }

    if (snd_pcm_open(&pcm, device, SND_PCM_STREAM_PLAYBACK, 0) < 0) {
        fprintf(stderr, "drumd: cannot open ALSA device %s\n", device);
        return 1;
    }
    if (snd_pcm_set_params(pcm, SND_PCM_FORMAT_S16_LE,
                           SND_PCM_ACCESS_RW_INTERLEAVED, 2, 44100, 1, 20000) < 0) {
        fprintf(stderr, "drumd: cannot set ALSA params on %s\n", device);
        snd_pcm_close(pcm);
        return 1;
    }
    snd_pcm_prepare(pcm);

    fprintf(stderr, "drumd: device=%s kit=%s base=%s knee=%d%% (%d) trim=%d%%\n",
            device, kit_name, base_dir, knee_pct, knee, trim_pct);
    push_event("sys", "start");
    write_state();

    pfd[0].fd = cmdfd;  pfd[0].events = POLLIN;
    pfd[1].fd = midifd; pfd[1].events = POLLIN;

    char cmdline[256];
    int cmdlen = 0;
    while (running) {
        int32_t mix[FRAMES * 2];
        int n, v, i2;
        long peak = 0;
        int block_peak_in = 0;
        unsigned long block_shaped = 0;
        /* OPT-01: let ALSA avail bound the idle wait.  A 20 ms poll before
         * every 5.8 ms block wastes ~3.4 blocks of latency when the playback
         * buffer is nearly full; if there is room for at least one block we
         * still wait up to 20 ms for commands (idle CPU stays low), otherwise
         * refill immediately to avoid an xrun. */
        snd_pcm_sframes_t avail = snd_pcm_avail_update(pcm);
        if (avail < 0) {
            snd_pcm_recover(pcm, (int)avail, 1);
            avail = 0;
        }
        int pr = poll(pfd, 2, avail < (snd_pcm_sframes_t)FRAMES ? 0 : 20);

        if (pr > 0) {
            char buf[4096];
            if (pfd[0].revents & POLLIN) {
                n = (int)read(cmdfd, buf, sizeof(buf) - 1);
                if (n > 0) {
                    for (i2 = 0; i2 < n; i2++) {
                        unsigned char c = (unsigned char)buf[i2];
                        if (c == '\n' || c == '\r') {
                            cmdline[cmdlen] = 0;
                            if (cmdlen > 0) cmd_line(cmdline);
                            cmdlen = 0;
                        } else if (cmdlen < (int)sizeof(cmdline) - 1) {
                            cmdline[cmdlen++] = (char)c;
                        } else {
                            cmdlen = 0; /* drop oversized line, resync at next EOL */
                        }
                    }
                }
            }
            if (pfd[1].revents & POLLIN) {
                n = (int)read(midifd, buf, sizeof(buf));
                for (i2 = 0; i2 < n; i2++) mfeed((unsigned char)buf[i2]);
            }
        }

        memset(mix, 0, sizeof(mix));
        pthread_mutex_lock(&vlock);
        for (v = 0; v < MAX_VOICES; v++) {
            struct voice *vc = &voices[v];
            struct sample *s;
            int left;
            if (!vc->active) continue;
            s = &snd[vc->pad];
            left = s->frames - vc->pos;
            if (left <= 0) { vc->active = 0; continue; }
            if (left > FRAMES) left = FRAMES;
            for (i2 = 0; i2 < left; i2++) {
                int32_t gl = s->st[(vc->pos + i2) * 2];
                int32_t gr = s->st[(vc->pos + i2) * 2 + 1];
                mix[i2 * 2]     += gl * vc->vel * vol / (127 * 127);
                mix[i2 * 2 + 1] += gr * vc->vel * vol / (127 * 127);
            }
            vc->pos += left;
            if (vc->pos >= s->frames) vc->active = 0;
        }
        pthread_mutex_unlock(&vlock);

        /* P1-5 pre-gain, then the soft knee.  The trim divides exactly when it
         * is the default 100, so the untouched path is bit-identical; it is
         * applied to the sum rather than per voice so the intermediate product
         * (which already carries vel*vol) stays inside int32. */
        if (trim_pct != 100) {
            for (i2 = 0; i2 < FRAMES * 2; i2++)
                mix[i2] = (int32_t)(((long long)mix[i2] * trim_pct) / 100);
        }
        shape_frame(mix, &block_peak_in, &block_shaped);

        for (i2 = 0; i2 < FRAMES * 2; i2++) {
            int32_t s = mix[i2];
            /* Last-resort guard: shape_frame keeps every sample at or under
             * DRUM_CEIL, so this only ever fires with E1_DRUM_KNEE=100 (the
             * limiter-off corner, which is deliberately the old hard clamp). */
            if (s > 32767) s = 32767;
            if (s < -32768) s = -32768;
            out[i2] = (int16_t)s;
            if (s < 0) s = -s;
            if (s > peak) peak = s;
        }
        if (peak > 0 || block_peak_in > 0) {
            pthread_mutex_lock(&slock);
            if ((int)peak > peak_now) peak_now = (int)peak;
            if (block_peak_in > peak_in_now) peak_in_now = block_peak_in;
            shaped_now += block_shaped;
            pthread_mutex_unlock(&slock);
        }

        {
            /* Handle short writes and recover failures instead of dropping
             * the remainder of a block silently. */
            snd_pcm_sframes_t off = 0, w;
            int tries = 0;
            while (off < (snd_pcm_sframes_t)FRAMES && tries < 8) {
                w = snd_pcm_writei(pcm, out + off * 2,
                                   (snd_pcm_uframes_t)(FRAMES - off));
                if (w == -EAGAIN) {
                    usleep(1000);
                    tries++;
                    continue;
                }
                if (w < 0) {
                    if (snd_pcm_recover(pcm, (int)w, 1) < 0) {
                        fprintf(stderr, "drumd: ALSA recover failed: %s\n",
                                snd_strerror((int)w));
                        break;
                    }
                    tries++;
                    continue;
                }
                if (w == 0) break;
                off += w;
            }
        }

        if (!running) break;
    }

    pthread_mutex_lock(&slock);
    running = 0;
    push_event_locked("sys", "stop");
    write_state_locked();
    pthread_mutex_unlock(&slock);

    snd_pcm_drain(pcm);
    snd_pcm_close(pcm);
    close(cmdfd);
    close(midifd);
    free_samples(snd);
    return 0;
}
