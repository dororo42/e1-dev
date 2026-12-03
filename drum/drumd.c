/*
 * drumd - minimal sample drum machine for the E1 (RK3308, ALSA).
 *
 * Part of the E1 web drum machine experiment (Stage C).
 *  - loads 8 mono/stereo 16-bit 44.1 kHz WAV one-shots from <base>/samples/<kit>/{0..7}.wav
 *  - mixes up to 32 overlapping voices and writes S16 stereo to ALSA
 *  - reads commands from /tmp/e1-drum.cmd (one line each):
 *        hit <pad 0-7> [velocity]
 *        kit <name>
 *        vol <0-127>
 *        learn <pad 0-7> | learn off
 *        state | quit
 *  - reads canonical BLE-MIDI bytes from /tmp/e1-drum-midi.fifo
 *        (the awk filter re-emits "80 80 <status> <data> [data]" per message)
 *  - persists pad -> "note:N"/"cc:N" bindings in <base>/drum.map.conf
 *  - writes /tmp/e1-drum-state.json for the web UI and headless verification
 *
 * Build with the E1 cross recipe (see build-drumd.sh): non-PIE, no stack
 * protector, glibc 2.24 crt1.o, device sysroot for libasound.
 */
#define _GNU_SOURCE
#include <alsa/asoundlib.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define MAX_PADS     8
#define MAX_VOICES   32
#define MAX_EVENTS   32
#define FRAMES       256
#define DRUM_CMD_FIFO  "/tmp/e1-drum.cmd"
#define DRUM_MIDI_FIFO "/tmp/e1-drum-midi.fifo"
#define DRUM_STATE     "/tmp/e1-drum-state.json"
#define MAX_SAMPLE_FRAMES (44100 * 8)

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
static char   kit_name[64]   = "r808";
static char   base_dir[256]  = "/mnt/sdcard/e1-linux/drum";
static char   device[64]     = "default";
static int    vol            = 110;
static int    learning       = -1;
static char   mapping[MAX_PADS][40];
static volatile int running  = 1;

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

/* caller holds slock */
static void write_state_locked(void)
{
    FILE *f;
    int i, first;
    f = fopen(DRUM_STATE ".tmp", "w");
    if (!f) return;
    fprintf(f, "{\"running\":%d,\"seq\":%lu,\"midi_seq\":%lu,\"kit\":\"%s\","
               "\"vol\":%d,\"learning\":%d,\"last\":\"%s\",\"last_pad\":%d,"
               "\"hits\":%lu,\"peak\":%d,\"map\":[",
            running, seq_no, midi_seq, kit_name, vol, learning, last_ev,
            last_pad, hit_count, peak_now);
    for (i = 0; i < MAX_PADS; i++)
        fprintf(f, "%s\"%s\"", i ? "," : "", mapping[i]);
    fprintf(f, "],\"events\":[");
    first = 1;
    for (i = 0; i < ev_n; i++) {
        fprintf(f, "%s\"%s\"", first ? "" : ",", events[i]);
        first = 0;
    }
    fprintf(f, "]}");
    fclose(f);
    rename(DRUM_STATE ".tmp", DRUM_STATE);
    peak_now = 0;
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
        if (pos + 8 + csz > (uint32_t)len) break;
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

static int load_kit(const char *name)
{
    struct sample tmp[MAX_PADS];
    char path[512];
    char kname[64];
    int i;
    if (!safe_name(name)) return -1;
    /* name may point at kit_name itself; copy before overwriting it */
    snprintf(kname, sizeof(kname), "%s", name);
    memset(tmp, 0, sizeof(tmp));
    for (i = 0; i < MAX_PADS; i++) {
        snprintf(path, sizeof(path), "%s/samples/%s/%d.wav", base_dir, kname, i);
        if (load_wav(path, &tmp[i]) != 0) {
            fprintf(stderr, "drumd: cannot load %s\n", path);
            free_samples(tmp);
            return -1;
        }
    }
    pthread_mutex_lock(&vlock);
    free_samples(snd);
    for (i = 0; i < MAX_PADS; i++) snd[i] = tmp[i];
    memset(voices, 0, sizeof(voices));
    snprintf(kit_name, sizeof(kit_name), "%s", kname);
    pthread_mutex_unlock(&vlock);
    return 0;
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
    fclose(f);
    rename(tmp, path);
}

/* A mapping entry is a comma separated list, e.g. "note:52,note:60". */
static int key_ok(const char *k, int len)
{
    int n;
    if (len >= 5 && !strncmp(k, "note:", 5)) n = 5;
    else if (len >= 3 && !strncmp(k, "cc:", 3)) n = 3;
    else return 0;
    if (len <= n) return 0;
    for (; n < len; n++)
        if (k[n] < '0' || k[n] > '9') return 0;
    return 1;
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

static void load_map(void)
{
    char path[512], line[128];
    FILE *f;
    int i;
    for (i = 0; i < MAX_PADS; i++) mapping[i][0] = 0;
    snprintf(path, sizeof(path), "%s/drum.map.conf", base_dir);
    f = fopen(path, "r");
    if (!f) return;
    while (fgets(line, sizeof(line), f)) {
        char *eq = strchr(line, '=');
        int pad;
        if (!eq || sscanf(line, "pad%d=", &pad) != 1) continue;
        if (pad < 0 || pad >= MAX_PADS) continue;
        eq++;
        eq[strcspn(eq, "\r\n")] = 0;
        if (map_valid(eq))
            snprintf(mapping[pad], sizeof(mapping[pad]), "%s", eq);
    }
    fclose(f);
}

/* SMC-PAD's 16 pads report notes 52..67.  drumd has 8 voices, so pair the
 * two note blocks onto the same 8 pads (52+i and 60+i) to make every
 * physical pad audible out of the box.  Only applies when nothing at all
 * is mapped; a learned mapping (or any hand edit) is never overwritten. */
static void seed_default_map(void)
{
    int i, any = 0;
    for (i = 0; i < MAX_PADS; i++)
        if (mapping[i][0]) { any = 1; break; }
    if (any) return;
    for (i = 0; i < MAX_PADS; i++)
        snprintf(mapping[i], sizeof(mapping[i]), "note:%d,note:%d", 52 + i, 60 + i);
    save_map();
    fprintf(stderr, "drumd: seeded default SMC-PAD map (note 52-%d / 60-%d)\n",
            52 + MAX_PADS - 1, 60 + MAX_PADS - 1);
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

static int last_hit_ms[MAX_PADS];

static void midi_note(int note, int vel, int on)
{
    char key[16], msg[32];
    int pad;
    if (on && vel > 0) {
        snprintf(key, sizeof(key), "note:%d", note);
        snprintf(msg, sizeof(msg), "%d %d", note, vel);
        pthread_mutex_lock(&slock);
        if (learning >= 0) {
            snprintf(mapping[learning], sizeof(mapping[learning]), "%s", key);
            push_event_locked("learn", msg);
            learning = -1;
            pthread_mutex_unlock(&slock);
            save_map();
            trigger_pad(find_pad(key), vel);
            write_state();
            return;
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
    if (learning >= 0) {
        snprintf(mapping[learning], sizeof(mapping[learning]), "%s", key);
        push_event_locked("learn", msg);
        learning = -1;
        pthread_mutex_unlock(&slock);
        save_map();
        trigger_pad(find_pad(key), 90);
        write_state();
        return;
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
    } else if (!strcmp(av[0], "learn") && ac > 1) {
        int pad = (!strcmp(av[1], "off")) ? -1 : atoi(av[1]);
        pthread_mutex_lock(&slock);
        learning = (pad >= 0 && pad < MAX_PADS) ? pad : -1;
        seq_no++;
        pthread_mutex_unlock(&slock);
        /* "learn off" only leaves learn mode: it saves the map as-is and
         * never discards keys that were already learned or hand-edited. */
        if (pad < 0) save_map();
    } else if (!strcmp(av[0], "map") && ac > 2) {
        /* Manual binding: "map <pad> <keys>" with "-" meaning clear.
         * keys is a comma separated note:/cc: list, validated first. */
        int pad = atoi(av[1]);
        if (pad < 0 || pad >= MAX_PADS) return;
        if (strcmp(av[2], "-") && !map_valid(av[2])) return;
        pthread_mutex_lock(&slock);
        if (!strcmp(av[2], "-")) mapping[pad][0] = 0;
        else snprintf(mapping[pad], sizeof(mapping[pad]), "%s", av[2]);
        learning = -1;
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

    load_map();
    seed_default_map();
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

    fprintf(stderr, "drumd: device=%s kit=%s base=%s\n",
            device, kit_name, base_dir);
    push_event("sys", "start");
    write_state();

    pfd[0].fd = cmdfd;  pfd[0].events = POLLIN;
    pfd[1].fd = midifd; pfd[1].events = POLLIN;

    while (running) {
        int32_t mix[FRAMES * 2];
        int n, v, i2;
        long peak = 0;
        int pr = poll(pfd, 2, 20);

        if (pr > 0) {
            char buf[4096];
            if (pfd[0].revents & POLLIN) {
                n = (int)read(cmdfd, buf, sizeof(buf) - 1);
                if (n > 0) {
                    int start = 0;
                    buf[n] = 0;
                    for (i2 = 0; i2 < n; i2++) {
                        if (buf[i2] == '\n') {
                            buf[i2] = 0;
                            cmd_line(buf + start);
                            start = i2 + 1;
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

        for (i2 = 0; i2 < FRAMES * 2; i2++) {
            int32_t s = mix[i2];
            if (s > 32767) s = 32767;
            if (s < -32768) s = -32768;
            out[i2] = (int16_t)s;
            if (s < 0) s = -s;
            if (s > peak) peak = s;
        }
        if (peak > 0) {
            pthread_mutex_lock(&slock);
            if ((int)peak > peak_now) peak_now = (int)peak;
            pthread_mutex_unlock(&slock);
        }

        {
            snd_pcm_sframes_t w = snd_pcm_writei(pcm, out, FRAMES);
            if (w < 0) snd_pcm_recover(pcm, (int)w, 1);
        }

        if (!running) break;
    }

    pthread_mutex_lock(&slock);
    running = 0;
    push_event("sys", "stop");
    write_state_locked();
    pthread_mutex_unlock(&slock);

    snd_pcm_drain(pcm);
    snd_pcm_close(pcm);
    close(cmdfd);
    close(midifd);
    free_samples(snd);
    return 0;
}
