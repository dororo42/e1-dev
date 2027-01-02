/* SPDX-License-Identifier: MIT
 * Copyright (C) 2026 Drift-E1 contributors */
/* driftd: headless Drift ambient mixer for E1 (port of probably-oxy/drift-audio).
 *
 * Eleven CC0/public-domain ambient sounds (30 MP3 segments) are decoded once
 * into a 48 kHz S16 PCM cache under /userdata/drift/pcm/ and mixed in up to 8
 * layers: equal-power crossfades between random non-repeating segments
 * (4500 ms, never earlier than the segment midpoint), 1500 ms layer fade-in,
 * 800 ms fade-out, FREQUENCY variants that sleep a random gap between
 * segments, a 3-band RBJ EQ with per-output factory curves, a tanh soft
 * limiter, and per-output factory EQ curves (SPEAKER +4/-3, STEREO/PHONES flat).
 * Stereo output goes to E1_DRIFT_PCM (default hw:0,0 via driftctl.sh; set to
 * hw:7,0,0 to route through the native loopback daemon).  A small HTTP server (default port 18099) serves the single
 * page UI, catalog.json and a status JSON, and takes commands as form posts.
 * C99, no external libraries beyond ALSA; glibc <= 2.26. */
#define _GNU_SOURCE
#include <alsa/asoundlib.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <dirent.h>
#include <math.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <ifaddrs.h>
#include <pthread.h>
#include <poll.h>
#include <sched.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#define DR_MP3_IMPLEMENTATION
#include "dr_mp3.h"

/* ---- tuning (mirrors drift-audio Mixer.kt / Dsp.kt / EqCurve.kt) ---- */
#define SR          48000
#define CH          2
#define PERIOD      1024
#define NPERIODS    4
#define MAX_LAYERS  8
#define CROSSFADE_MS 4500
#define FADE_IN_MS   1500
#define REMOVE_FADE_MS 800
#define RAMP_MS       50
#define LIM_THRES  27000.0f
#define LIM_KNEE    5000.0f
#define EQ_MIN_DB -12.0f
#define EQ_MAX_DB   6.0f
#define EQ_LOW_HZ  150.0f
#define EQ_MID_HZ  1000.0f
#define EQ_MID_Q    0.7f
#define EQ_HIGH_HZ 6000.0f
#define WEB_DEFAULT "/mnt/sdcard/e1-linux/drift/web"
#define CACHE_DIR   "/userdata/drift/pcm"
#define AUDIO_DIR   "/mnt/sdcard/e1-linux/drift/audio"
#define TOKEN_FILE  "/mnt/sdcard/e1-linux/e1web/token"
/* overridable via E1_DRIFT_CACHE / E1_DRIFT_AUDIO / E1_DRIFT_WEB for tests */
static char g_cache_dir_env[512], g_audio_dir_env[512];
static const char *cache_dir(void) { return g_cache_dir_env[0] ? g_cache_dir_env : CACHE_DIR; }
static const char *audio_dir(void) { return g_audio_dir_env[0] ? g_audio_dir_env : AUDIO_DIR; }

/* ---- catalog (translated from Catalogue.kt) ---- */
typedef struct { const char *id, *label; int gap_min, gap_max; } VarDef;
typedef struct {
    const char *id, *name, *desc;
    int segments;
    float gain_trim;
    const VarDef *vars; int nvars;
    const char *def_var;
} SoundDef;
static const VarDef V_RAIN[] = {{"openair","AIR",0,0},{"ondeck","DECK",0,0},{"below","HULL",0,0},{"distant","FAR",0,0}};
static const VarDef V_THU[]  = {{"busy","BUSY",0,0},{"normal","NORM",8000,25000},{"rare","RARE",20000,90000}};
static const VarDef V_PLA[]  = {{"raw","RAW",0,0},{"drift","DRIFT",0,0}};
static const VarDef V_THR[]  = {{"busy","BUSY",0,0},{"rare","RARE",15000,60000}};
static const VarDef V_WHALE[] = {{"busy","BUSY",0,0},{"normal","NORM",10000,40000},{"rare","RARE",45000,120000}};
#define NOSOUND NULL, 0, NULL
static const SoundDef CATALOG[] = {
    {"rain","Rain","Forest rain",3,0.750f,V_RAIN,4,"openair"},
    {"brook","Brook","Flowing stream",2,1.0f,NOSOUND},
    {"fire","Fireplace","Crackling fire",4,1.076f,NOSOUND},
    {"wind","Wind","Forest wind",3,0.947f,NOSOUND},
    {"crickets","Crickets","Night insect chorus",1,0.944f,NOSOUND},
    {"thunder","Thunder","Distant storm claps",4,0.803f,V_THU,3,"busy"},
    {"interstellarplasma","Interstellar Plasma","Voyager 1 plasma waves",2,1.259f,V_PLA,2,"raw"},
    {"marswind","Mars Wind","InSight lander recording",3,1.0f,NOSOUND},
    {"lifesupport","Life Support","Vents and machinery humming below decks",3,1.0f,NOSOUND},
    {"thruster","Thruster","Ship engine roar",3,0.844f,V_THR,2,"busy"},
    {"spaceWhale","Space Whale","Something vast nearby",3,0.794f,V_WHALE,3,"normal"},
};
#define NCAT ((int)(sizeof CATALOG / sizeof CATALOG[0]))
#define MAX_USER 12
static SoundDef g_user_defs[MAX_USER];
static char g_user_ids[MAX_USER][40];
static char g_user_stems[MAX_USER][32];
static int g_nuser;
static const char *user_dir(void)
{
    const char *d = getenv("E1_DRIFT_USER_DIR");
    return d && *d ? d : "/userdata/drift/user";
}
static int valid_stem(const char *s)
{
    size_t i, n;
    if (!s) return 0;
    n = strlen(s);
    if (n < 1 || n > 20) return 0;
    for (i = 0; i < n; i++)
        if (!isalnum((unsigned char)s[i]) && s[i] != '_' && s[i] != '-') return 0;
    return 1;
}
static void queue_cmd(const char *fmt, ...);
static void seg_mark_garbage(void);
static int str_ptr_cmp(const void *a, const void *b)
{
    return strcmp((const char *)a, (const char *)b);
}
/* HTTP thread only: re-index the MP3 files in the user directory into
 * g_user_defs[].  Entries
 * are sorted by stem so listings and indices no longer depend on readdir()
 * order, and a name is length-checked before it is copied (a 36+ character
 * file name used to smash the stack). */
static void user_registry_refresh(void)
{
    DIR *d = opendir(user_dir());
    struct dirent *e;
    char stems[MAX_USER * 4][32];
    int n = 0, i;
    g_nuser = 0;
    if (!d) return;
    while ((e = readdir(d)) && n < (int)(sizeof stems / sizeof stems[0])) {
        size_t len = strlen(e->d_name);
        if (len < 5 || len - 4 >= sizeof stems[0] || strcmp(e->d_name + len - 4, ".mp3")) continue;
        if (e->d_type != DT_UNKNOWN && e->d_type != DT_REG) continue;
        memcpy(stems[n], e->d_name, len - 4);
        stems[n][len - 4] = 0;
        if (!valid_stem(stems[n])) continue;
        n++;
    }
    closedir(d);
    qsort(stems, (size_t)n, sizeof stems[0], str_ptr_cmp);
    for (i = 0; i < n && g_nuser < MAX_USER; i++) {
        snprintf(g_user_stems[g_nuser], sizeof g_user_stems[0], "%s", stems[i]);
        memset(&g_user_defs[g_nuser], 0, sizeof g_user_defs[0]);
        snprintf(g_user_ids[g_nuser], sizeof g_user_ids[0], "user:%s", stems[i]);
        g_user_defs[g_nuser].id = g_user_ids[g_nuser];
        g_user_defs[g_nuser].name = g_user_stems[g_nuser];
        g_user_defs[g_nuser].desc = "User sound";
        g_user_defs[g_nuser].segments = 1;
        g_user_defs[g_nuser].gain_trim = 1.0f;
        g_nuser++;
    }    seg_mark_garbage();
}
static int is_user_id(const char *id)
{
    return id && !strncmp(id, "user:", 5) && valid_stem(id + 5);
}
/* By-value definition of a user sound for the audio thread: no directory
 * access and no pointer into g_user_defs[], which every registry refresh
 * re-indexes (a playing layer used to follow whatever stem landed on its
 * old index). */
static SoundDef user_sound_def(const char *id, char *idbuf, size_t idcap)
{
    SoundDef sd;
    memset(&sd, 0, sizeof sd);
    snprintf(idbuf, idcap, "%s", id);
    sd.id = idbuf;
    sd.name = sd.desc = "User sound";
    sd.segments = 1;
    sd.gain_trim = 1.0f;
    return sd;
}
/* Snapshot of active layers captured by status_json() (HTTP thread) so
 * preset_save can persist exactly what the user hears. */
static float g_eq[3];
static char g_active_preset[64];
static const char *user_preset_path(void)
{
    static char path[640];
    snprintf(path, sizeof path, "%s/presets.txt", user_dir());
    return path;
}
static int valid_preset_name(const char *s)
{
    size_t i, n;
    if (!s) return 0;
    n = strlen(s);
    if (n < 1 || n > 24) return 0;
    for (i = 0; i < n; i++)
        if (!isalnum((unsigned char)s[i]) && s[i] != '_' && s[i] != '-' && s[i] != ' ') return 0;
    return 1;
}
static const SoundDef *cat_find(const char *id)
{
    int i;
    for (i = 0; i < NCAT; i++) if (!strcmp(CATALOG[i].id, id)) return &CATALOG[i];
    if (id && !strncmp(id, "user:", 5)) {
        user_registry_refresh();
        for (i = 0; i < g_nuser; i++)
            if (!strcmp(g_user_defs[i].id, id)) return &g_user_defs[i];
    }
    return NULL;
}
typedef struct { const char *name, *blurb; const char *l1, *v1; float vol1;
                 const char *l2, *v2; float vol2; } PresetDef;
static const PresetDef PRESETS[] = {
    {"Hull Storm","Rain below decks","rain","below",0.65f,"wind",NULL,0.30f},
    {"Planetfall","Wind over water","wind",NULL,0.22f,"brook",NULL,0.45f},
    {"Contact","Something vast nearby","spaceWhale","normal",0.65f,"interstellarplasma","raw",0.45f},
    {"Green Sector","Stream at midday","brook",NULL,0.40f,"rain","openair",0.35f},
    {"Canopy Dark","Rain on the hull","rain","below",0.45f,"brook",NULL,0.35f},
    {"Drift Orbit","Mars wind, vents humming","marswind",NULL,0.35f,"lifesupport",NULL,0.40f},
    {"Atmospheric Cruise","Engine roar, vents below decks","thruster",NULL,0.30f,"lifesupport",NULL,0.35f},
};
#define NPRESET ((int)(sizeof PRESETS / sizeof PRESETS[0]))

/* ---- segment cache ---- */
/* g_segs[] is a fixed table of (id, segment) slots: 31 for the catalog, the
 * rest for user sounds.  seg_get() returns NULL when it is full and every
 * caller must survive that (the audio thread drops the layer, the HTTP thread
 * reports failure) instead of dereferencing it. */
typedef struct {
    char id[32]; int seg;
    int16_t *pcm;          /* mmap of the cached raw file, NULL until decoded */
    size_t frames;
    int ready;             /* decoded and mapped */
    int failed;
    int remap;             /* HTTP thread replaced the cache: audio thread
                            * must drop the stale mapping before next use
                            * (only it may munmap: it may be reading it) */
    int garbage;           /* HTTP thread: the sound no longer exists; the
                            * audio thread frees the slot once unreferenced */
} Seg;
static Seg g_segs[NCAT * 4];
static int g_nseg;
static pthread_mutex_t g_seg_lock = PTHREAD_MUTEX_INITIALIZER;

static long cache_frame_count(const char *path)
{
    struct stat st;
    if (stat(path, &st) != 0 || !S_ISREG(st.st_mode)) return -1;
    return (long)(st.st_size / 4);   /* S16 stereo = 4 bytes per frame */
}
/* 44100 -> 48000 offline windowed-sinc polyphase resampler, ported from
 * upstream Resampler.kt (HALF_TAPS=32 Blackman, CUTOFF=0.95, 160 phases).
 * Runs once in the HTTP thread while caching a segment, never on the RT
 * audio path; treats the segment as a loop so its seam stays seamless. */
#define RS_HALF_TAPS 32
#define RS_UP        160
#define RS_DOWN      147
#define RS_TAPS      (2 * RS_HALF_TAPS)
static double g_rs_tab[RS_UP][RS_TAPS];
static int g_rs_ready;
static double rs_sinc(double x) { return x == 0.0 ? 1.0 : sin(M_PI * x) / (M_PI * x); }
static double rs_blackman(double t)
{
    double a;
    if (t <= -1.0 || t >= 1.0) return 0.0;
    a = M_PI * (t + 1.0);
    return 0.42 - 0.5 * cos(a) + 0.08 * cos(2.0 * a);
}
static void rs_table_init(void)
{
    static const double cutoff = 0.95;
    int phase, j;
    if (g_rs_ready) return;
    for (phase = 0; phase < RS_UP; phase++) {
        double frac = (double)phase / RS_UP, sum = 0.0;
        for (j = 0; j < RS_TAPS; j++) {
            double x = (j - RS_HALF_TAPS + 1) - frac;
            double c = cutoff * rs_sinc(cutoff * x) * rs_blackman(x / RS_HALF_TAPS);
            g_rs_tab[phase][j] = c;
            sum += c;
        }
        for (j = 0; j < RS_TAPS; j++) g_rs_tab[phase][j] /= sum;
    }
    g_rs_ready = 1;
}
/* Resample interleaved stereo S16 (44100 -> 48000) as a seamless loop. */
static int16_t *rs_resample_loop(const int16_t *in, size_t in_frames, size_t *out_frames)
{
    size_t nout = (size_t)((double)in_frames * SR / 44100.0 + 0.5);
    int16_t *out = (int16_t *)malloc(nout * 2 * sizeof(int16_t));
    size_t i;
    int ch;
    if (!out) return NULL;
    rs_table_init();
    for (i = 0; i < nout; i++) {
        size_t pos = i * RS_DOWN, base = pos / RS_UP;
        int phase = (int)(pos % RS_UP), j;
        for (ch = 0; ch < 2; ch++) {
            double acc = 0.0;
            for (j = 0; j < RS_TAPS; j++) {
                /* floor-mod wrap so the loop seam is seamless */
                long long k = (long long)base - RS_HALF_TAPS + 1 + j;
                k %= (long long)in_frames;
                if (k < 0) k += (long long)in_frames;
                acc += in[k * 2 + ch] * g_rs_tab[phase][j];
            }
            { double v = acc < -32768.0 ? -32768.0 : (acc > 32767.0 ? 32767.0 : acc);
              out[i * 2 + ch] = (int16_t)lrint(v); }
        }
    }
    *out_frames = nout;
    return out;
}
static void cache_name(const char *id, int seg, char *out, size_t cap);
static int decode_segment(const SoundDef *sd, int seg)
{
    char mp3[640], raw[640], tmp[680], low[32];
    drmp3 mp;
    FILE *f;
    size_t total = 0;
    int i;
    if (seg < 0 || seg >= sd->segments) return 0;
    /* upstream res/raw names are all-lowercase (aud_spacewhale_0.mp3) */
    for (i = 0; sd->id[i] && i < (int)sizeof low - 1; i++)
        low[i] = (char)tolower((unsigned char)sd->id[i]);
    low[i] = 0;
    if (!strncmp(sd->id, "user:", 5))
        snprintf(mp3, sizeof mp3, "%s/%s.mp3", user_dir(), sd->id + 5);
    else
        snprintf(mp3, sizeof mp3, "%s/aud_%s_%d.mp3", audio_dir(), low, seg);
    cache_name(sd->id, seg, raw, sizeof raw);
    if (cache_frame_count(raw) > 0) return 1;
    if (drmp3_init_file(&mp, mp3, NULL) == 0) {
        fprintf(stderr, "driftd: cannot open %s\n", mp3);
        return 0;
    }
    {
        total = drmp3_get_pcm_frame_count(&mp);
        fprintf(stderr, "driftd: decoding %s (%zu frames @%uHz)\n", mp3, total, mp.sampleRate);
    }
    snprintf(tmp, sizeof tmp, "%s.tmp", raw);
    f = fopen(tmp, "wb");
    if (!f) {
        fprintf(stderr, "driftd: cannot write %s: %s\n", tmp, strerror(errno));
        drmp3_uninit(&mp);
        return 0;
    }
    {
        size_t cap = (total ? total : 4096) + 2048, n = 0, got = 0, out_frames = 0;
        int16_t *pcm = (int16_t *)malloc(cap * 4), *out = NULL;
        int okout = pcm != NULL;
        int passthrough = (mp.sampleRate == SR);
        if (!passthrough && mp.sampleRate != 44100) {
            fprintf(stderr, "driftd: unsupported sample rate %u in %s\n",
                    mp.sampleRate, mp3);
            free(pcm); fclose(f); unlink(tmp); drmp3_uninit(&mp);
            return 0;
        }
        /* Upstream res/raw MP3s are 48 kHz MONO; decoding them into a
         * stereo-strided buffer left every other 2048-frame slot zero,
         * producing a ~23 Hz pulse train.  Always expand to stereo here. */
        {
            int16_t raw[2048 * 2];
            size_t ch = mp.channels ? mp.channels : 1;
            while (okout && (n = drmp3_read_pcm_frames_s16(&mp, 2048, raw)) > 0) {
                size_t j;
                if (got + n > cap) {
                    int16_t *bigger;
                    cap = got + n + 2048;
                    bigger = (int16_t *)realloc(pcm, cap * 4);
                    if (!bigger) { okout = 0; break; }
                    pcm = bigger;
                }
                for (j = 0; j < n; j++) {
                    pcm[(got + j) * 2] = raw[j * ch];
                    pcm[(got + j) * 2 + 1] = ch > 1 ? raw[j * ch + 1] : raw[j * ch];
                }
                got += n;
            }
        }
        if (okout && got > 0) {
            if (passthrough) { out = pcm; pcm = NULL; out_frames = got; }
            else out = rs_resample_loop(pcm, got, &out_frames);
        }
        if (okout && out && fwrite(out, 4, out_frames, f) == out_frames) {
            if (fflush(f) == 0 && fclose(f) == 0) {
                f = NULL;
                if (rename(tmp, raw) == 0) {
                    fprintf(stderr, "driftd: decoded %zu/%zu pcm frames @%uHz -> %zu frames -> %s\n",
                            got, total, mp.sampleRate, out_frames, raw);
                    free(out); free(pcm); drmp3_uninit(&mp);
                    return cache_frame_count(raw) > 0;
                }
            }
        }
        free(out); free(pcm);
        if (f) fclose(f);
        unlink(tmp);
        drmp3_uninit(&mp);
        return 0;
    }
}
static Seg *seg_get(const SoundDef *sd, int seg)
{
    int i;
    Seg *s = NULL;
    pthread_mutex_lock(&g_seg_lock);
    for (i = 0; i < g_nseg; i++)
        if (g_segs[i].id[0] && g_segs[i].seg == seg && !strcmp(g_segs[i].id, sd->id)) {
            pthread_mutex_unlock(&g_seg_lock);
            return &g_segs[i];
        }
    for (i = 0; i < g_nseg && !s; i++) if (!g_segs[i].id[0]) s = &g_segs[i];
    if (!s && g_nseg < (int)(sizeof g_segs / sizeof g_segs[0])) s = &g_segs[g_nseg++];
    if (s) {
        snprintf(s->id, sizeof s->id, "%s", sd->id);
        s->seg = seg; s->pcm = NULL; s->frames = 0; s->ready = 0; s->failed = 0; s->remap = 0;
        s->garbage = 0;
    }
    pthread_mutex_unlock(&g_seg_lock);
    return s;
}
static void seg_set_failed(Seg *s, int failed)
{
    pthread_mutex_lock(&g_seg_lock);
    s->failed = failed;
    pthread_mutex_unlock(&g_seg_lock);
}
/* HTTP thread (owns g_user_defs[]): mark slots whose sound is gone so the
 * audio thread can free them once no layer references them.  Without this,
 * churn through user sounds (adb delete + upload) filled the fixed table for
 * the lifetime of the process. */
static void seg_mark_garbage(void)
{
    int i, j, known, marked = 0;
    pthread_mutex_lock(&g_seg_lock);
    for (i = 0; i < g_nseg; i++) {
        if (!g_segs[i].id[0]) continue;
        known = 0;
        for (j = 0; j < NCAT; j++) if (!strcmp(CATALOG[j].id, g_segs[i].id)) known = 1;
        for (j = 0; !known && j < g_nuser; j++)
            if (!strcmp(g_user_defs[j].id, g_segs[i].id)) known = 1;
        if (!known && !g_segs[i].garbage) { g_segs[i].garbage = 1; marked = 1; }
    }
    pthread_mutex_unlock(&g_seg_lock);
    if (marked) queue_cmd("gc");
}
/* Sanitise ':' in user: IDs so cache filenames stay portable. */
static void cache_name(const char *id, int seg, char *out, size_t cap)
{
    char *p;
    snprintf(out, cap, "%s/%s_%d.s16", cache_dir(), id, seg);
    p = out + strlen(cache_dir()) + 1;
    for (; *p; p++) if (*p == ':') *p = '_';
}
/* mmap on demand; called from the HTTP thread after decode, or as fallback.
 * Both threads may race to map the same slot: the mapping is made outside
 * g_seg_lock (no I/O under the lock) and only the first one is kept. */
static int seg_map(Seg *s)
{
    char raw[640], id[32];
    long frames;
    int fd, seg, lost;
    void *m;
    if (!s) return 0;
    pthread_mutex_lock(&g_seg_lock);
    if (s->ready) { pthread_mutex_unlock(&g_seg_lock); return 1; }
    if (s->failed) { pthread_mutex_unlock(&g_seg_lock); return 0; }
    memcpy(id, s->id, sizeof id);
    seg = s->seg;
    pthread_mutex_unlock(&g_seg_lock);
    cache_name(id, seg, raw, sizeof raw);
    frames = cache_frame_count(raw);
    if (frames <= 0) return 0;
    fd = open(raw, O_RDONLY);
    if (fd < 0) return 0;
    m = mmap(NULL, (size_t)frames * 4, PROT_READ, MAP_PRIVATE, fd, 0);
    close(fd);
    if (m == MAP_FAILED) return 0;
    madvise(m, (size_t)frames * 4, MADV_WILLNEED);
    pthread_mutex_lock(&g_seg_lock);
    lost = s->ready || !s->id[0];   /* other thread mapped it first, or the
                                     * slot was freed (gc) while we mapped */
    if (!lost) { s->pcm = m; s->frames = (size_t)frames; s->ready = 1; }
    pthread_mutex_unlock(&g_seg_lock);
    if (lost) munmap(m, (size_t)frames * 4);
    return 1;
}
/* HTTP thread: the cache file of this slot was replaced. */
static void seg_request_remap(Seg *s)
{
    if (!s) return;
    pthread_mutex_lock(&g_seg_lock);
    s->remap = 1;
    pthread_mutex_unlock(&g_seg_lock);
}
static void seg_unmap(Seg *s)
{
    int16_t *pcm;
    if (!s) return;
    pthread_mutex_lock(&g_seg_lock);
    pcm = s->pcm;
    s->pcm = NULL;
    s->ready = 0;
    pthread_mutex_unlock(&g_seg_lock);
    if (pcm) munmap(pcm, s->frames * 4);
}
/* Audio thread only: honour a pending remap request (unmap + map again). */
static void seg_refresh(Seg *s)
{
    int remap;
    if (!s) return;
    pthread_mutex_lock(&g_seg_lock);
    remap = s->remap;
    s->remap = 0;
    pthread_mutex_unlock(&g_seg_lock);
    if (!remap) return;
    seg_unmap(s);
    (void)seg_map(s);
}

/* ---- mixer ---- */
typedef enum { L_WAIT, L_FADEIN, L_PLAY, L_XFADE, L_GAP, L_FADEOUT } LState;
typedef struct {
    int used;
    char id[32];
    const SoundDef *sd;
    /* A user sound is defined by value: g_user_defs[] is re-indexed by every
     * registry refresh, so a layer must not keep a pointer into it. */
    SoundDef udef;
    char uid[40];
    const VarDef *var;               /* NULL for sounds without variants */
    float vol, vol_target;           /* 0..1, vol_target already scaled by gain_trim */
    LState state;
    int cur, nxt;                    /* segment indices */
    Seg *cur_s, *nxt_s;
    size_t pos, xstart;              /* frames into current segment */
    long long phase;                 /* frames since crossfade start */
    long long xlen, fin_len, fout_len;
    long long gap_left;
    int prev_seg;
    int respawn;                     /* FADEOUT leads into GAP, not removal */
    int reload;                      /* FADEOUT leads into FADEIN (file replaced) */
    float rms;                       /* smoothed level for the UI */
} Layer;
static Layer g_layer[MAX_LAYERS];
/* Mixer state below is owned by the audio thread.  The HTTP thread only ever
 * reads the copy published once per block in publish_status(). */
static int g_output_speaker = 1;
static int g_muted;
static long long g_timer_end_ms;     /* 0 = off; CLOCK_MONOTONIC based */
static unsigned g_xruns;
static unsigned g_slow, g_max_us, g_alsa_short, g_alsa_eagain, g_alsa_recov, g_blocks;
static uint32_t g_state_v = 1;
static pthread_mutex_t g_cmd_lock = PTHREAD_MUTEX_INITIALIZER;
static char *g_cmds[32]; static int g_ncmd;

static unsigned s_xor = 0x1234567u;
static unsigned rnd(void) { s_xor ^= s_xor << 13; s_xor ^= s_xor >> 17; s_xor ^= s_xor << 5; return s_xor; }

static long long ms_to_frames(long long ms) { return ms * SR / 1000; }

static void eq_coeffs(float *b0, float *b1, float *b2, float *a1, float *a2, int band)
{
    /* RBJ cookbook; band 0=lowShelf 150, 1=peaking 1k Q.7, 2=highShelf 6k */
    float db = g_eq[band];
    float f0 = band == 0 ? EQ_LOW_HZ : (band == 1 ? EQ_MID_HZ : EQ_HIGH_HZ);
    double w0 = 2.0 * M_PI * f0 / SR, cw = cos(w0), sw = sin(w0);
    double A = pow(10.0, db / 40.0), alpha, a0;
    if (band == 1) {
        alpha = sw / (2.0 * EQ_MID_Q);
        b0[0] = (float)(1 + alpha * A); b1[0] = (float)(-2 * cw);
        b2[0] = (float)(1 - alpha * A);
        a0 = 1 + alpha / A; *a1 = (float)(-2 * cw); *a2 = (float)(1 - alpha / A);
    } else {
        /* RBJ lowShelf / highShelf (S=1): alpha = sin(w0)/2 * sqrt(2),
         * so 2*sqrt(A)*alpha = sqrt(A)*sin(w0)*sqrt(2).  The old formula
         * omitted sqrt(2) and used the wrong sign for a0/a2 on highShelf,
         * placing a pole outside the unit circle -> NaN -> int16 all zeros
         * (no sound output). */
        double t = sqrt(A) * sw * sqrt(2.0);
        int high = band == 2;
        double sgn = high ? 1.0 : -1.0;
        b0[0] = (float)(A * ((A + 1) + sgn * (A - 1) * cw + t));
        b1[0] = (float)(high ? -2 * A * ((A - 1) + (A + 1) * cw)
                             :  2 * A * ((A - 1) - (A + 1) * cw));
        b2[0] = (float)(A * ((A + 1) + sgn * (A - 1) * cw - t));
        a0 = (A + 1) - sgn * (A - 1) * cw + t;
        *a1 = (float)(high ? 2 * ((A - 1) - (A + 1) * cw)
                           : -2 * ((A - 1) + (A + 1) * cw));
        *a2 = (float)((A + 1) - sgn * (A - 1) * cw - t);
        (void)alpha;
    }
    b0[0] /= (float)a0; b1[0] /= (float)a0; b2[0] /= (float)a0;
    *a1 /= (float)a0;  *a2 /= (float)a0;
}
typedef struct { float x1, x2, y1, y2; } BqState;
static float bq(float x, float b0, float b1, float b2, float a1, float a2, BqState *s)
{
    float y = b0 * x + b1 * s->x1 + b2 * s->x2 - a1 * s->y1 - a2 * s->y2;
    s->x2 = s->x1; s->x1 = x; s->y2 = s->y1; s->y1 = y;
    return y;
}

static int pick_next(const SoundDef *sd, int prev)
{
    int s = (int)(rnd() % (unsigned)sd->segments);
    if (sd->segments > 1 && s == prev) s = (s + 1) % sd->segments;
    return s;
}
static int layer_find(const char *id)
{
    int i;
    for (i = 0; i < MAX_LAYERS; i++)
        if (g_layer[i].used && !strcmp(g_layer[i].id, id)) return i;
    return -1;
}
static int layer_free(void)
{
    int i;
    for (i = 0; i < MAX_LAYERS; i++) if (!g_layer[i].used) return i;
    return -1;
}
/* Fade-in must finish no later than the segment's crossfade start; otherwise
 * L->pos runs past seg->frames and seg_frame() returns silence for the rest of
 * the fade-in (audible gaps/clicks on short segments). */
/* Crossfade start: 4500 ms before the end, never before the midpoint.
 * Written without `len - cf`: for a segment shorter than the crossfade
 * (every user upload under 4.5 s) that subtraction underflowed, the start
 * became a huge number and the layer played silence after its first fade-in. */
static size_t xfade_start(size_t len)
{
    size_t cf = (size_t)ms_to_frames(CROSSFADE_MS);
    return len > cf * 2 ? len - cf : len / 2;
}
static long fadein_len(Seg *s)
{
    long f = ms_to_frames(FADE_IN_MS);
    if (s && s->frames > 0) {
        size_t start = xfade_start((size_t)s->frames);
        if ((size_t)f > start) f = (long)start;
    }
    return f > 0 ? f : 1;
}
static void layer_setup(Layer *L, const SoundDef *sd, const VarDef *var, float vol)
{
    memset(L, 0, sizeof *L);
    L->used = 1;
    snprintf(L->id, sizeof L->id, "%s", sd->id);
    if (is_user_id(sd->id)) {
        L->udef = user_sound_def(sd->id, L->uid, sizeof L->uid);
        sd = &L->udef;
    }
    L->sd = sd; L->var = var;
    L->vol = L->vol_target = vol;
    L->state = L_FADEIN;
    L->fout_len = ms_to_frames(REMOVE_FADE_MS);
    L->cur = pick_next(sd, -1);
    L->cur_s = seg_get(sd, L->cur);
    seg_refresh(L->cur_s);               /* replacement upload while idle */
    L->fin_len = fadein_len(L->cur_s);   /* must follow cur_s (report E) */
}
/* Decode every missing segment of a sound.  Called from the HTTP thread
 * before an add/preset is queued: the audio thread must never block on MP3
 * decoding (it would drain the ALSA buffer and underrun).  A failed decode is
 * recorded on the segment so the audio thread can skip it without touching
 * the file itself.  Returns 1 when every segment is playable. */
static int decode_sound_segments(const SoundDef *sd)
{
    int s, ok = 1;
    for (s = 0; s < sd->segments; s++) {
        Seg *sg = seg_get(sd, s);
        int good;
        if (!sg) { ok = 0; continue; }
        good = decode_segment(sd, s);
        seg_set_failed(sg, !good);
        if (good) {
            /* OPT-01: map segments on the HTTP thread so the RT audio thread
             * never blocks on open/mmap/madvise during a segment switch. */
            (void)seg_map(sg);
        }
    }
    return ok;
}
/* Audio-thread playable check: the HTTP thread decodes, so the RT thread only
 * looks at the segment slot (no file access at all). */
static int seg_playable(const SoundDef *sd, int seg)
{
    Seg *sg = seg_get(sd, seg);
    int ok;
    if (!sg) return 0;
    pthread_mutex_lock(&g_seg_lock);
    ok = !sg->failed;
    pthread_mutex_unlock(&g_seg_lock);
    return ok;
}

/* True when at least one segment of the sound is decoded: such a sound is
 * worth adding even if another segment failed to decode. */
static int seg_any_playable(const SoundDef *sd)
{
    int s;
    for (s = 0; s < sd->segments; s++)
        if (seg_playable(sd, s)) return 1;
    return 0;
}

/* P1-02: one transition into fade-out, always clearing respawn so stop /
 * timer / preset really terminate FREQUENCY variants. */
static void layer_begin_fadeout(Layer *L)
{
    if (!L->used || L->state == L_FADEOUT) return;
    L->state = L_FADEOUT;
    L->phase = 0;
    L->respawn = 0;
}
/* Audio thread only: free garbage slots no layer references.  Runs between
 * blocks, so layer -> Seg pointers are stable while it scans. */
static void seg_gc(void)
{
    int i, j, ref;
    for (i = 0; i < g_nseg; i++) {
        Seg *s = &g_segs[i];
        int16_t *pcm;
        size_t frames;
        pthread_mutex_lock(&g_seg_lock);
        if (!s->id[0] || !s->garbage) { pthread_mutex_unlock(&g_seg_lock); continue; }
        ref = 0;
        for (j = 0; j < MAX_LAYERS; j++)
            if (g_layer[j].used && (g_layer[j].cur_s == s || g_layer[j].nxt_s == s)) ref = 1;
        pcm = s->pcm; frames = s->frames;
        if (!ref) {
            s->pcm = NULL; s->ready = 0; s->frames = 0; s->remap = 0; s->garbage = 0;
            s->id[0] = 0;
        }
        pthread_mutex_unlock(&g_seg_lock);
        if (!ref && pcm) munmap(pcm, frames * 4);
    }
}

static void cmd_add(const char *id, const char *variant, float vol)
{
    SoundDef tdef;
    char tid[40];
    const SoundDef *sd;
    const VarDef *var = NULL;
    Layer *L;
    int li;
    /* user sounds: resolve from the id alone.  The HTTP thread has already
     * validated the file against the registry and decoded it; touching the
     * directory here would be I/O on the RT thread. */
    if (is_user_id(id)) { tdef = user_sound_def(id, tid, sizeof tid); sd = &tdef; }
    else sd = cat_find(id);
    if (!sd) return;
    /* NaN/inf from atof(): clamp with the negated form so NaN fails too */
    if (!(vol >= 0)) vol = 0;
    if (!(vol <= 1)) vol = 1;
    vol *= sd->gain_trim;            /* upstream Mixer: volume * gainTrim */
    g_active_preset[0] = 0;   /* manual layer change leaves preset state */
    if ((li = layer_find(id)) >= 0) {           /* re-add: update or revive */
        Layer *L = &g_layer[li];
        L->vol_target = vol;
        if (variant && variant[0] && sd->nvars) {
            int i;
            for (i = 0; i < sd->nvars; i++)
                if (!strcmp(sd->vars[i].id, variant)) L->var = &sd->vars[i];
        }
        if (L->state == L_FADEOUT || L->state == L_GAP) {
            /* revive a layer that was fading out or waiting in a gap */
            if (L->cur_s) seg_unmap(L->cur_s);
            if (L->nxt_s) seg_unmap(L->nxt_s);
            L->nxt_s = NULL;
            L->respawn = 0; L->reload = 0; L->gap_left = 0;
            L->state = L_FADEIN; L->phase = 0; L->pos = 0;
            L->vol = 0;
        }
        return;
    }
    if (sd->nvars) {
        int i;
        const char *want = variant && variant[0] ? variant : sd->def_var;
        for (i = 0; i < sd->nvars; i++) if (!strcmp(sd->vars[i].id, want)) var = &sd->vars[i];
        if (!var) var = &sd->vars[0];
    }
    if (layer_free() < 0) return;   /* full */
    li = layer_free();
    L = &g_layer[li];
    layer_setup(L, sd, var, vol);
    {
        /* first segment must actually be playable: random pick may hit a
         * segment whose decode failed (partial audio set) */
        int try, pick = -1;
        for (try = 0; try < sd->segments && pick < 0; try++) {
            int cand = pick_next(sd, L->prev_seg);
            if (!L->cur_s || !seg_playable(sd, cand)) continue;
            pick = cand;
        }
        if (pick < 0) {
            L->used = 0;
            fprintf(stderr, "driftd: %s has no playable audio, layer rejected\n", sd->id);
            return;
        }
        L->cur = pick; L->prev_seg = pick;
        L->cur_s = seg_get(sd, pick);
        L->fin_len = fadein_len(L->cur_s);
    }
}
/* A re-uploaded user sound replaced its cache file.  Fade the running layer
 * out (which releases the old mapping) and back in from the new file. */
static void cmd_reload(const char *id)
{
    int li = layer_find(id);
    if (li < 0) return;
    if (g_layer[li].state == L_FADEOUT) return;   /* already leaving */
    g_layer[li].reload = 1;
    layer_begin_fadeout(&g_layer[li]);
}
static void cmd_remove(const char *id)
{
    int li = layer_find(id);
    if (li >= 0) layer_begin_fadeout(&g_layer[li]);
}
static void cmd_preset(const char *name)
{
    int i, k;
    for (i = 0; i < NPRESET; i++) {
        if (strcmp(PRESETS[i].name, name)) continue;
        for (k = 0; k < MAX_LAYERS; k++) layer_begin_fadeout(&g_layer[k]);
        cmd_add(PRESETS[i].l1, PRESETS[i].v1, PRESETS[i].vol1);
        if (PRESETS[i].l2) cmd_add(PRESETS[i].l2, PRESETS[i].v2, PRESETS[i].vol2);
        snprintf(g_active_preset, sizeof g_active_preset, "%s", name);
        return;
    }
}

/* ---- audio thread ---- */
static snd_pcm_t *g_pcm;
static volatile int g_run = 1;
static BqState g_bq[3][2];
static float g_bqc[3][5];

static void eq_recalc(void)
{
    int b;
    for (b = 0; b < 3; b++) {
        float b0, b1, b2, a1, a2;
        eq_coeffs(&b0, &b1, &b2, &a1, &a2, b);
        g_bqc[b][0] = b0; g_bqc[b][1] = b1; g_bqc[b][2] = b2; g_bqc[b][3] = a1; g_bqc[b][4] = a2;
        memset(&g_bq[b][0], 0, sizeof(BqState));
        memset(&g_bq[b][1], 0, sizeof(BqState));
    }
}
static float pre_gain(void)
{
    float m = g_eq[0];
    if (g_eq[1] > m) m = g_eq[1];
    if (g_eq[2] > m) m = g_eq[2];
    return m > 0 ? (float)pow(10.0, -m / 20.0) : 1.0f;
}
static float soft_limit(float x)
{
    float m = fabsf(x);
    if (m <= LIM_THRES) return x;
    return (x < 0 ? -1.0f : 1.0f) * (LIM_THRES + LIM_KNEE * tanhf((m - LIM_THRES) / LIM_KNEE));
}
static int seg_frame(Seg *s, size_t pos, int16_t *l, int16_t *r)
{
    if (!s || !s->ready || pos >= s->frames) { *l = *r = 0; return 0; }
    *l = s->pcm[2 * pos]; *r = s->pcm[2 * pos + 1];
    return 1;
}
static void layer_step(Layer *L, long long n, float *acc, int gap_mode)
{
    /* Render n frames of this layer into acc[] (stereo float).  Advances the
     * segment state machine; equal-power crossfade 4500 ms before the segment
     * end (never before midpoint); FREQUENCY gaps sleep then pick anew. */
    int i;
    float g_step = n > 0 ? (L->vol_target - L->vol) / (float)n : 0;
    float g0 = L->vol;
    double s = 0;                       /* this layer's own energy (VU) */
    for (i = 0; i < n; i++) {
        float env = 1;
        int16_t a_l, a_r, b_l, b_r;
        float xl, xr, v = g0 + g_step * i;
        if (L->state == L_FADEOUT) {
            env = cosf((float)L->phase / L->fout_len * (float)M_PI * 0.5f);
            if (env < 0) env = 0;
            seg_frame(L->cur_s, L->pos, &a_l, &a_r);
            xl = a_l * env * v; xr = a_r * env * v;
            L->pos++; L->phase++;
            if ((long long)L->pos >= (long long)(L->cur_s ? L->cur_s->frames : 0) ||
                L->phase >= L->fout_len) {
                if (L->cur_s) seg_unmap(L->cur_s);
                if (L->reload) {
                    /* cache file replaced: map the new one, fade back in */
                    L->reload = 0;
                    seg_refresh(L->cur_s);
                    L->state = L_FADEIN; L->phase = 0; L->pos = 0; L->vol = 0;
                    L->fin_len = fadein_len(L->cur_s);
                } else if (L->respawn) {
                    L->respawn = 0;
                    L->state = L_GAP;   /* gap_left was set at fade-out start */
                    L->pos = 0; L->phase = 0;
                } else {
                    L->used = 0;
                    acc[2*i] += xl; acc[2*i+1] += xr;
                    L->vol += g_step * (i + 1);
                    return;
                }
            }
        } else if (L->state == L_GAP) {
            L->gap_left -= 1;
            if (L->gap_left <= 0) {
                int cand, t = 0;
                Seg *sg;
                do {
                    cand = pick_next(L->sd, L->prev_seg);
                    sg = seg_get(L->sd, cand);
                } while (sg && sg->failed && ++t < 4);
                L->cur = cand; L->prev_seg = cand;
                L->cur_s = sg;            /* NULL when the table is full: FADEIN drops the layer */
                L->pos = 0; L->fin_len = fadein_len(L->cur_s); L->state = L_FADEIN; L->phase = 0;
            }
            continue;
        } else if (L->state == L_FADEIN) {
            if (!seg_map(L->cur_s)) {
                /* segment vanished (decode failed mid-flight): end the layer
                 * rather than spin silently forever */
                fprintf(stderr, "driftd: %s segment unavailable, dropping layer\n", L->id);
                L->used = 0;
                return;
            }
            env = sinf((float)L->phase / L->fin_len * (float)M_PI * 0.5f);
            if (env > 1) env = 1;
            seg_frame(L->cur_s, L->pos, &a_l, &a_r);
            xl = a_l * env * v; xr = a_r * env * v;
            L->pos++; L->phase++;
            if (L->phase >= L->fin_len) { L->state = L_PLAY; L->phase = 0; }
        } else {
            /* L_PLAY / L_XFADE */
            seg_frame(L->cur_s, L->pos + (L->state == L_XFADE ? L->phase : 0), &a_l, &a_r);
            if (L->state == L_XFADE) {
                float t = (float)L->phase / L->xlen;         /* 0..1 */
                float og = cosf(t * (float)M_PI * 0.5f), ig = sinf(t * (float)M_PI * 0.5f);
                seg_frame(L->nxt_s, L->phase, &b_l, &b_r);
                xl = (a_l * og + b_l * ig) * v; xr = (a_r * og + b_r * ig) * v;
                L->phase++;
                if ((long long)L->phase >= L->xlen) {
                    /* A one-segment sound (crickets, every user upload)
                     * crossfades into its own segment object: keep that
                     * mapping, unmap only a genuinely different outgoing
                     * segment.  Unmapping the shared one silenced the layer
                     * until the next crossfade. */
                    if (L->cur_s != L->nxt_s) seg_unmap(L->cur_s);
                    L->cur = L->nxt; L->prev_seg = L->cur;
                    L->cur_s = L->nxt_s; L->nxt_s = NULL;
                    L->pos = L->phase; L->fin_len = fadein_len(L->cur_s); L->state = L_PLAY; L->phase = 0;
                }
            } else {
                xl = a_l * v; xr = a_r * v;
                L->pos++;
            }
        }
        acc[2*i] += xl; acc[2*i+1] += xr; s += xl * xl;
        {
            size_t len = L->cur_s ? L->cur_s->frames : 0;
            size_t start = xfade_start(len);
            int gap = L->var && (L->var->gap_min || L->var->gap_max);
            if (L->state == L_PLAY && len && L->pos >= start) {
                if (gap) {
                    /* FREQUENCY variant with a real gap: fade out, sleep, respawn */
                    unsigned span = (unsigned)(L->var->gap_max - L->var->gap_min);
                    L->gap_left = ms_to_frames(L->var->gap_min +
                        (span ? (long)(rnd() % (span + 1)) : 0));
                    L->fout_len = ms_to_frames(REMOVE_FADE_MS);
                    L->phase = 0;
                    L->state = L_FADEOUT;
                    L->respawn = 1;
                } else {
                    L->nxt = pick_next(L->sd, L->prev_seg);
                    L->nxt_s = seg_get(L->sd, L->nxt);
                    if (!seg_map(L->nxt_s)) {
                        /* incoming segment unavailable: fade out and respawn */
                        unsigned span = (unsigned)(L->var && (L->var->gap_max - L->var->gap_min) > 0
                            ? L->var->gap_max - L->var->gap_min : 0);
                        L->gap_left = L->var ? ms_to_frames(L->var->gap_min +
                            (span ? (long)(rnd() % (span + 1)) : 0)) : 0;
                        L->fout_len = ms_to_frames(REMOVE_FADE_MS);
                        L->phase = 0;
                        L->state = L_FADEOUT;
                        L->respawn = 1;
                    } else {
                        L->xlen = (long long)(len - start);
                        L->xlen = L->xlen > ms_to_frames(CROSSFADE_MS) ? ms_to_frames(CROSSFADE_MS) : L->xlen;
                        L->state = L_XFADE; L->phase = 0;
                    }
                }
            }
        }
    }
    L->vol += g_step * n;   /* linear ramp toward target over the block */
    if (n > 0) {
        /* Peak-hold VU with gentle decay so a poll landing in a brief gap
         * does not read zero for an audible layer: 0.85 per second (the old
         * per-poll decay) spread over the 1024-frame blocks of this render. */
        float cur = (float)sqrt(s / (double)n) / 32768.0f;
        float decay = (float)pow(0.85, (double)n / SR);
        L->rms = cur > L->rms ? cur : L->rms * decay;
    }
    (void)gap_mode;
}

/* Status published by the audio thread once per block (under g_ui_lock) and
 * only ever read by the HTTP thread: the HTTP side never touches Layer or
 * mixer state, so /status cannot race the RT thread or reset its meters. */
typedef struct {
    char id[32], var[32];
    float vol, vol_target, trim, rms;
    int fading;                      /* on its way out, not part of the mix */
} LayerSnap;
typedef struct {
    int muted, speaker, nlayer;
    float eq[3];
    unsigned xruns, slow, max_us, alsa_short, alsa_eagain, alsa_recov, blocks;
    long long timer_remaining_s;      /* -1 = off */
    char preset[64];
    LayerSnap lay[MAX_LAYERS];
} StatusSnap;
static pthread_mutex_t g_ui_lock = PTHREAD_MUTEX_INITIALIZER;
static StatusSnap g_snap;
static char g_status_json[4096];

static void publish_status(void)
{
    StatusSnap s;
    int i, n = 0;
    memset(&s, 0, sizeof s);
    s.muted = g_muted;
    s.speaker = g_output_speaker;
    memcpy(s.eq, g_eq, sizeof s.eq);
    s.xruns = g_xruns; s.slow = g_slow; s.max_us = g_max_us;
    s.alsa_short = g_alsa_short; s.alsa_eagain = g_alsa_eagain; s.alsa_recov = g_alsa_recov;
    s.blocks = g_blocks;
    s.timer_remaining_s = -1;
    if (g_timer_end_ms) {
        struct timespec ts;
        long long rem;
        clock_gettime(CLOCK_MONOTONIC, &ts);
        rem = g_timer_end_ms - ((long long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000);
        if (rem < 0) rem = 0;
        s.timer_remaining_s = (rem + 999) / 1000;   /* whole seconds, ceil */
    }
    snprintf(s.preset, sizeof s.preset, "%s", g_active_preset);
    for (i = 0; i < MAX_LAYERS; i++) {
        Layer *L = &g_layer[i];
        if (!L->used || n >= MAX_LAYERS) continue;
        snprintf(s.lay[n].id, sizeof s.lay[n].id, "%s", L->id);
        snprintf(s.lay[n].var, sizeof s.lay[n].var, "%s", L->var ? L->var->id : "");
        s.lay[n].vol = L->vol;
        s.lay[n].vol_target = L->vol_target;
        s.lay[n].trim = L->sd ? L->sd->gain_trim : 1.0f;
        s.lay[n].rms = L->rms;
        s.lay[n].fading = L->state == L_FADEOUT && !L->respawn && !L->reload;
        n++;
    }
    s.nlayer = n;
    pthread_mutex_lock(&g_ui_lock);
    g_snap = s;
    pthread_mutex_unlock(&g_ui_lock);
}

static void *audio_thread(void *arg)
{
    int16_t out[PERIOD * 2];
    float acc[PERIOD * 2];
    (void)arg;
    eq_recalc();
    while (g_run) {
        struct timespec t0, t1;
        g_blocks++;
        unsigned long long dt;
        int i, li;
        clock_gettime(CLOCK_MONOTONIC, &t0);
        memset(acc, 0, sizeof acc);
        for (li = 0; li < MAX_LAYERS; li++)
            if (g_layer[li].used) layer_step(&g_layer[li], PERIOD, acc, 0);
        {
            int active = 0;
            float pg = pre_gain(), headroom;
            for (li = 0; li < MAX_LAYERS; li++) active += g_layer[li].used ? 1 : 0;
            headroom = active > 1 ? 1.0f / sqrtf((float)active) : 1.0f;
            pg *= headroom;   /* report B: leave bus headroom for multi-layer mixes */
            for (i = 0; i < PERIOD; i++) {
                float l = acc[2*i] * pg, r = acc[2*i+1] * pg;
                int b;
                for (b = 0; b < 3; b++) {
                    l = bq(l, g_bqc[b][0], g_bqc[b][1], g_bqc[b][2], g_bqc[b][3], g_bqc[b][4], &g_bq[b][0]);
                    r = bq(r, g_bqc[b][0], g_bqc[b][1], g_bqc[b][2], g_bqc[b][3], g_bqc[b][4], &g_bq[b][1]);
                }
                l = soft_limit(l); r = soft_limit(r);
                if (l > 32767) l = 32767; if (l < -32768) l = -32768;
                if (r > 32767) r = 32767; if (r < -32768) r = -32768;
                out[2*i] = g_muted ? 0 : (int16_t)l;
                out[2*i+1] = g_muted ? 0 : (int16_t)r;
            }
        }
        clock_gettime(CLOCK_MONOTONIC, &t1);
        {
            long long ds = t1.tv_sec - t0.tv_sec, dns = t1.tv_nsec - t0.tv_nsec;
            if (dns < 0) { ds--; dns += 1000000000LL; }
            /* render cost of this block; the old expression reported 0 for
             * anything under a second, so max_us/slow never moved */
            dt = (unsigned long long)(ds * 1000000LL + dns / 1000LL);
        }
        if (dt > g_max_us) g_max_us = (unsigned)dt;
        if (dt > 20000) g_slow++;
        {
            snd_pcm_sframes_t rc;
            if (snd_pcm_avail_update(g_pcm) < (snd_pcm_sframes_t)PERIOD &&
                snd_pcm_wait(g_pcm, 100) <= 0) g_alsa_short++;
            rc = snd_pcm_writei(g_pcm, out, PERIOD);
            if (rc == -EAGAIN) { g_alsa_eagain++; }
            else if (rc == -EPIPE) { g_xruns++; snd_pcm_prepare(g_pcm); }
            else if (rc < 0) { g_xruns++; g_alsa_recov++; snd_pcm_recover(g_pcm, (int)rc, 1); }
        }
        /* apply queued commands between blocks (never mid-render) */
        pthread_mutex_lock(&g_cmd_lock);
        for (i = 0; i < g_ncmd; i++) {
            char *c = g_cmds[i];
            char a1[40] = "", a2[32] = "", a3[32] = "";
            /* format: verb|arg1|arg2|arg3 */
            {
                char *p1 = strchr(c, '|'), *p2 = NULL, *p3 = NULL;
                if (p1) { *p1 = 0; p2 = strchr(p1+1, '|'); if (p2) { *p2 = 0; p3 = strchr(p2+1, '|'); if (p3) *p3 = 0; } }
                if (p1) snprintf(a1, sizeof a1, "%s", p1+1);
                if (p2) snprintf(a2, sizeof a2, "%s", p2+1);
                if (p3) snprintf(a3, sizeof a3, "%s", p3+1);
            }
            if (!strcmp(c, "add")) cmd_add(a1, a2, (float)atof(a3));
            else if (!strcmp(c, "reload")) cmd_reload(a1);
            else if (!strcmp(c, "gc")) seg_gc();
            else if (!strcmp(c, "vol")) {
                int li = layer_find(a1);
                if (li >= 0) {
                    /* Same unit as add: the user's volume, scaled by gain_trim */
                    float v = (float)atof(a2);
                    if (!(v >= 0)) v = 0; if (!(v <= 1)) v = 1;
                    g_layer[li].vol_target = v * (g_layer[li].sd ? g_layer[li].sd->gain_trim : 1.0f);
                }
            }
            else if (!strcmp(c, "remove")) cmd_remove(a1);
            else if (!strcmp(c, "eq")) {
                float lo = (float)atof(a1), mi = (float)atof(a2), hi = (float)atof(a3);
                /* clamps written as negated comparisons so NaN/inf land in range too */
                if (!(lo >= EQ_MIN_DB)) lo = EQ_MIN_DB; if (!(lo <= EQ_MAX_DB)) lo = EQ_MAX_DB;
                if (!(mi >= EQ_MIN_DB)) mi = EQ_MIN_DB; if (!(mi <= EQ_MAX_DB)) mi = EQ_MAX_DB;
                if (!(hi >= EQ_MIN_DB)) hi = EQ_MIN_DB; if (!(hi <= EQ_MAX_DB)) hi = EQ_MAX_DB;
                g_eq[0] = lo; g_eq[1] = mi; g_eq[2] = hi; eq_recalc();
            }
            else if (!strcmp(c, "output")) {
                /* report C / upstream EqCurve.factory: SPEAKER=+4/-3, others flat */
                g_output_speaker = !strcmp(a1, "speaker");
                g_eq[0] = g_output_speaker ? 4 : 0;
                g_eq[1] = 0;
                g_eq[2] = g_output_speaker ? -3 : 0;
                eq_recalc();
            }
            else if (!strcmp(c, "mute")) g_muted = atoi(a1);
            else if (!strcmp(c, "stop")) {
                int k;
                g_active_preset[0] = 0;
                for (k = 0; k < MAX_LAYERS; k++) layer_begin_fadeout(&g_layer[k]);
            }
            else if (!strcmp(c, "preset")) cmd_preset(a1);
            else if (!strcmp(c, "timer")) {
                if (atoi(a1) > 0) {
                    struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
                    g_timer_end_ms = (long long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000
                                   + (long long)atoi(a1) * 60000;
                } else g_timer_end_ms = 0;
            }
            free(c);
        }
        g_ncmd = 0;
        pthread_mutex_unlock(&g_cmd_lock);
        if (g_timer_end_ms) {
            struct timespec ts; long long now;
            clock_gettime(CLOCK_MONOTONIC, &ts);
            now = (long long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
            if (now >= g_timer_end_ms) {
                int k, any = 0;
                for (k = 0; k < MAX_LAYERS; k++)
                    if (g_layer[k].used && g_layer[k].state != L_FADEOUT) {
                        layer_begin_fadeout(&g_layer[k]); any = 1;
                    }
                if (!any) g_timer_end_ms = 0;
            }
        }
        publish_status();
    }
    return NULL;
}

/* ---- command queue + status ---- */
static void queue_cmd(const char *fmt, ...)
{
    char buf[160];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    pthread_mutex_lock(&g_cmd_lock);
    if (g_ncmd < (int)(sizeof g_cmds / sizeof g_cmds[0])) {
        char *dup = strdup(buf);
        if (dup) g_cmds[g_ncmd++] = dup;
    }
    pthread_mutex_unlock(&g_cmd_lock);
    g_state_v++;
}

/* Append formatted text to a bounded buffer without ever running past the
 * end: snprintf returns the length it would have written, so the old
 * `p += snprintf(p, end - p, ...)` pattern turned into an overflow once a
 * buffer filled up. */
static void appendf(char **p, char *end, const char *fmt, ...)
{
    va_list ap;
    int n;
    size_t left = (size_t)(end - *p);
    if (left == 0) return;
    va_start(ap, fmt);
    n = vsnprintf(*p, left, fmt, ap);
    va_end(ap);
    if (n < 0) { **p = 0; return; }
    *p += (size_t)n >= left ? left - 1 : (size_t)n;
}
static size_t cache_dir_bytes(void)
{
    DIR *d = opendir(cache_dir());
    struct dirent *e;
    size_t total = 0;
    if (!d) return 0;
    while ((e = readdir(d)) != NULL) {
        char path[640];
        struct stat st;
        if (e->d_type != DT_UNKNOWN && e->d_type != DT_REG) continue;
        snprintf(path, sizeof path, "%s/%s", cache_dir(), e->d_name);
        if (stat(path, &st) == 0 && S_ISREG(st.st_mode)) total += (size_t)st.st_size;
    }
    closedir(d);
    return total;
}

#define MAX_USER_PRESETS 32
/* Persist the live mix under `name`, replacing an older preset of the same
 * name.  At most MAX_USER_PRESETS presets are kept; the oldest one beyond
 * that is evicted and reported through *evicted.  Written via a temp file +
 * rename so a power loss cannot leave a half-written list.  Returns 0, or -1
 * when nothing could be written (the previous file stays intact). */
static int user_preset_save(const char *name, char *evicted, size_t evcap)
{
    StatusSnap s;
    FILE *f, *out;
    char path[640], tmp[680], line[1024], cur[64];
    static char keep[MAX_USER_PRESETS][1024];
    int n = 0, i, ok = -1;
    pthread_mutex_lock(&g_ui_lock);
    s = g_snap;                    /* live mix from the audio thread, <= 1 block old */
    pthread_mutex_unlock(&g_ui_lock);
    if (evicted && evcap) evicted[0] = 0;
    mkdir(user_dir(), 0755);
    snprintf(path, sizeof path, "%s", user_preset_path());
    snprintf(tmp, sizeof tmp, "%s.tmp", path);
    f = fopen(path, "r");
    if (f) {
        while (fgets(line, sizeof line, f)) {
            if (sscanf(line, "%63[^|]", cur) == 1 && !strcmp(cur, name)) continue;
            if (n == MAX_USER_PRESETS - 1) {        /* + the new one = cap: the
                                                    * file is newest-first, so the
                                                    * lines past the cap are the
                                                    * oldest ones */
                if (evicted && evcap && !evicted[0] && sscanf(line, "%63[^|]", cur) == 1)
                    snprintf(evicted, evcap, "%s", cur);
                continue;
            }
            snprintf(keep[n++], sizeof keep[0], "%s", line);
        }
        fclose(f);
    }
    out = fopen(tmp, "w");
    if (!out) return -1;
    fprintf(out, "%s|%g,%g,%g|", name, s.eq[0], s.eq[1], s.eq[2]);
    {
        int first = 1;
        for (i = 0; i < s.nlayer; i++) {
            float trim = s.lay[i].trim > 0 ? s.lay[i].trim : 1.0f;
            if (s.lay[i].fading) continue;      /* removed just before Save */
            /* user volume (the unit add/vol take), not the gain_trim-scaled
             * target: storing the scaled value applied the trim twice on load */
            fprintf(out, "%s%s:%s:%g", first ? "" : ";", s.lay[i].id, s.lay[i].var,
                    s.lay[i].vol_target / trim);
            first = 0;
        }
    }
    fprintf(out, "\n");
    for (i = 0; i < n; i++) if (fputs(keep[i], out) == EOF) break;
    if (i == n && fflush(out) == 0 && fclose(out) == 0) {
        out = NULL;
        if (rename(tmp, path) == 0) ok = 0;
    }
    if (out) fclose(out);
    if (ok != 0) unlink(tmp);
    return ok;
}

/* HTTP thread: format the last published snapshot.  Never touches Layer or
 * mixer state (P2-01). */
static void status_json(void)
{
    StatusSnap s;
    char buf[sizeof g_status_json], *p = buf, *end = buf + sizeof buf;
    int i;
    pthread_mutex_lock(&g_ui_lock);
    s = g_snap;
    pthread_mutex_unlock(&g_ui_lock);
    appendf(&p, end,
        "{\"v\":%u,\"muted\":%d,\"output\":\"%s\",\"eq\":{\"low\":%d,\"mid\":%d,\"high\":%d},"
        "\"xruns\":%u,\"cache_bytes\":%zu,\"max_us\":%u,\"slow\":%u,"
        "\"alsa_short\":%u,\"alsa_eagain\":%u,\"alsa_recov\":%u,\"blocks\":%u,\"layers\":[",
        g_state_v, s.muted, s.speaker ? "speaker" : "phones",
        (int)s.eq[0], (int)s.eq[1], (int)s.eq[2], s.xruns, cache_dir_bytes(),
        s.max_us, s.slow, s.alsa_short, s.alsa_eagain, s.alsa_recov, s.blocks);
    for (i = 0; i < s.nlayer; i++)
        appendf(&p, end, "%s{\"id\":\"%s\",\"variant\":\"%s\",\"vol\":%.2f,\"rms\":%.3f}",
                i ? "," : "", s.lay[i].id, s.lay[i].var, s.lay[i].vol, s.lay[i].rms);
    appendf(&p, end, "],\"playing\":%d,\"timer_remaining_s\":%lld,\"preset\":\"%s\"}",
            s.nlayer, s.timer_remaining_s, s.preset);
    pthread_mutex_lock(&g_ui_lock);
    memcpy(g_status_json, buf, (size_t)(p - buf) + 1);
    pthread_mutex_unlock(&g_ui_lock);
}

/* ---- minimal HTTP server (rfm-style) ---- */
static char g_token[64];
static char g_web_dir[512];

static int write_all(int fd, const char *p, size_t n)
{
    while (n > 0) {
        ssize_t w = write(fd, p, n);
        if (w < 0) { if (errno == EINTR) continue; return -1; }
        if (w == 0) return -1;
        p += w; n -= (size_t)w;
    }
    return 0;
}
/* Drummed-style LAN trust: GET is read-only on the local network, POST is
 * gated by the same-origin header + Host/Origin check (no token or QR needed). */
static int g_port = 18099;
static int local_ipv4(const char *ip)
{
    struct ifaddrs *ifa = NULL, *p;
    int ok = 0;
    if (getifaddrs(&ifa) != 0) return 0;
    for (p = ifa; p; p = p->ifa_next) {
        char buf[INET_ADDRSTRLEN];
        struct sockaddr_in *sin;
        if (!p->ifa_addr || p->ifa_addr->sa_family != AF_INET) continue;
        sin = (struct sockaddr_in *)p->ifa_addr;
        if (inet_ntop(AF_INET, &sin->sin_addr, buf, sizeof buf) &&
            !strcmp(buf, ip)) { ok = 1; break; }
    }
    freeifaddrs(ifa);
    return ok;
}
/* Line-anchored header lookup: a value that merely contains "Name: x" inside
 * another header (Referer, User-Agent) must not satisfy the gate. */
static int header_val(const char *req, const char *name, char *out, size_t cap)
{
    size_t nl = strlen(name);
    const char *p = req;
    size_t n = 0;
    out[0] = 0;
    while (p && *p) {
        const char *eol = strpbrk(p, "\r\n");
        size_t len = eol ? (size_t)(eol - p) : strlen(p);
        if (len > nl && !strncasecmp(p, name, nl)) {
            p += nl;
            while (*p == ' ' || *p == '\t') p++;
            while (*p && *p != '\r' && *p != '\n' && n + 1 < cap) out[n++] = *p++;
            out[n] = 0;
            return (int)n;
        }
        if (!eol) break;
        p = eol + 1;
        if (*p == '\n' || *p == '\r') p++;
    }
    return 0;
}
static int lan_write_ok(const char *req)
{
    char xhdr[16] = "", host[160] = "", origin[256] = "", sfs[64] = "", want_port[16], expect[320];
    size_t hl, pl;
    if (!header_val(req, "X-E1-Request:", xhdr, sizeof xhdr) || strcmp(xhdr, "1")) return 0;
    if (header_val(req, "Sec-Fetch-Site:", sfs, sizeof sfs) && !strcmp(sfs, "cross-site")) return 0;
    snprintf(want_port, sizeof want_port, ":%d", g_port);
    if (!header_val(req, "Host:", host, sizeof host)) return 0;
    hl = strlen(host); pl = strlen(want_port);
    if (hl <= pl || strcmp(host + hl - pl, want_port)) return 0;
    host[hl - pl] = 0;
    if (strcmp(host, "127.0.0.1") && strcmp(host, "localhost") && !local_ipv4(host)) return 0;
    if (header_val(req, "Origin:", origin, sizeof origin)) {
        snprintf(expect, sizeof expect, "http://%s%s", host, want_port);
        if (strcmp(origin, expect)) return 0;
    }
    return 1;
}
static const char *ctype(const char *n)
{
    if (strstr(n, ".json")) return "application/json; charset=utf-8";
    if (strstr(n, ".css"))  return "text/css; charset=utf-8";
    if (strstr(n, ".js"))   return "text/javascript; charset=utf-8";
    if (strstr(n, ".svg"))  return "image/svg+xml";
    if (strstr(n, ".png"))  return "image/png";
    return "text/html; charset=utf-8";
}
static int serve_file(int fd, const char *name)
{
    char path[1024];
    FILE *f;
    struct stat st;
    char hdr[256];
    int hn;
    if (strstr(name, "..")) return -1;
    snprintf(path, sizeof path, "%s/%s", g_web_dir, name);
    f = fopen(path, "rb");
    if (!f) return -1;
    if (fstat(fileno(f), &st) != 0 || !S_ISREG(st.st_mode) || st.st_size > 4*1024*1024) { fclose(f); return -1; }
    hn = snprintf(hdr, sizeof hdr,
        "HTTP/1.1 200 OK\r\nContent-Type: %s\r\nContent-Length: %lld\r\n"
        "Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n",
        ctype(name), (long long)st.st_size);
    if (write_all(fd, hdr, (size_t)hn)) { fclose(f); return -1; }
    { char buf[8192]; size_t r;
      while ((r = fread(buf, 1, sizeof buf, f)) > 0)
          if (write_all(fd, buf, r)) { fclose(f); return -1; } }
    fclose(f);
    return 0;
}
static int write_resp(int fd, int code, const char *ct, const char *body)
{
    char hdr[256];
    const char *why = code == 200 ? "OK" : code == 400 ? "Bad Request" :
                      code == 403 ? "Forbidden" : code == 404 ? "Not Found" :
                      code == 408 ? "Request Timeout" : code == 409 ? "Conflict" :
                      code == 413 ? "Payload Too Large" : code == 415 ? "Unsupported Media Type" :
                      code == 431 ? "Request Header Fields Too Large" : code == 503 ? "Service Unavailable" : "Error";
    int n = snprintf(hdr, sizeof hdr,
        "HTTP/1.1 %d %s\r\nContent-Type: %s\r\nContent-Length: %zu\r\n"
        "Cache-Control: no-store\r\nConnection: close\r\n\r\n",
        code, why, ct, strlen(body));
    if (write_all(fd, hdr, (size_t)n)) return -1;
    return write_all(fd, body, strlen(body));
}
/* JSON error body; `msg` is plain ASCII from this file, never user data. */
static int write_json_error(int fd, int code, const char *msg)
{
    char body[160];
    snprintf(body, sizeof body, "{\"ok\":false,\"error\":\"%s\"}\n", msg);
    return write_resp(fd, code, "application/json", body);
}
static void note_activity(int fd)
{
    struct sockaddr_storage sa; socklen_t sl = sizeof sa;
    if (getpeername(fd, (struct sockaddr *)&sa, &sl) < 0) return;
    if (sa.ss_family == AF_INET) {
        uint32_t a = ntohl(((struct sockaddr_in *)&sa)->sin_addr.s_addr);
        if ((a >> 24) == 127u) return;
    }
    { FILE *f = fopen("/tmp/e1-activity", "w");
      if (f) { fprintf(f, "%ld\n", time(NULL)); fclose(f); } }
}
static void url_decode(char *s)
{
    char *o = s;
    while (*s) {
        if (*s == '%' && isxdigit((unsigned char)s[1]) && isxdigit((unsigned char)s[2])) {
            char h[3] = {s[1], s[2], 0};
            *o++ = (char)strtol(h, NULL, 16); s += 3;
        } else if (*s == '+') { *o++ = ' '; s++; }
        else *o++ = *s++;
    }
    *o = 0;
}
static long long now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}
static int upload_deadline_s(void)
{
    const char *e = getenv("E1_DRIFT_UPLOAD_DEADLINE");
    int s = e && *e ? atoi(e) : 30;
    return s > 0 ? s : 30;
}
/* POST /upload?name=<stem>: store an MP3 as a user sound.  The body is
 * size-capped, read under a total deadline (one trickling client must not
 * park the single accept loop), validated as 48/44.1 kHz MP3 before anything
 * is written, and renamed into place so a previous good file never ends up
 * truncated. */
static void handle_upload(int fd, char *buf, size_t len, size_t hdr_len, const char *path)
{
    const char *q = strchr(path, '?');
    char name[32] = "";
    char *cl, *cp;
    unsigned long v = 0;
    unsigned char *ubuf;
    size_t ulen = 0, uwant;
    long long deadline;
    ssize_t r;
    FILE *uf;
    char dest[640], tmp[680], cache[640];
    int existed, frames_ok, timed_out = 0;
    drmp3 mp;
    if (!lan_write_ok(buf)) { write_json_error(fd, 403, "bad_request_origin"); return; }
    if (q && !strncmp(q + 1, "name=", 5)) {
        snprintf(name, sizeof name, "%s", q + 6);
        url_decode(name);
    }
    if (!valid_stem(name) || !(cl = strcasestr(buf, "Content-Length:"))) {
        write_json_error(fd, 400, "bad_name_or_length"); return;
    }
    cp = cl + 15;
    while (*cp == ' ' || *cp == '\t') cp++;
    if (!isdigit((unsigned char)*cp)) { write_json_error(fd, 400, "bad_content_length"); return; }
    while (isdigit((unsigned char)*cp)) {
        v = v * 10 + (unsigned long)(*cp++ - '0');
        if (v > 4u * 1024u * 1024u) { write_json_error(fd, 413, "upload_too_large"); return; }
    }
    uwant = (size_t)v;
    if (uwant < 4) { write_json_error(fd, 400, "not_an_mp3"); return; }
    ubuf = (unsigned char *)malloc(uwant);
    if (!ubuf) { write_json_error(fd, 500, "oom"); return; }
    ulen = len - hdr_len - 4;
    if (ulen > uwant) ulen = uwant;
    if (ulen) memcpy(ubuf, buf + hdr_len + 4, ulen);
    deadline = now_ms() + (long long)upload_deadline_s() * 1000;
    if (upload_deadline_s() < 5) {           /* never wait past the deadline */
        struct timeval tv = {upload_deadline_s(), 0};
        (void)setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    }
    /* Total deadline: a client trickling bytes cannot park the accept loop. */
    while (ulen < uwant && now_ms() <= deadline) {
        r = read(fd, ubuf + ulen, uwant - ulen);
        if (r > 0) { ulen += (size_t)r; continue; }
        if (r < 0 && errno == EINTR) continue;
        timed_out = (r < 0);         /* EOF before Content-Length = truncation */
        break;
    }
    if (ulen != uwant) {
        free(ubuf);
        timed_out = timed_out || now_ms() > deadline;
        write_json_error(fd, timed_out ? 408 : 400,
                         timed_out ? "upload_timeout" : "truncated_upload");
        return;
    }
    if (!((ubuf[0] == 'I' && ubuf[1] == 'D' && ubuf[2] == '3') ||
          (ubuf[0] == 0xFF && (ubuf[1] & 0xE0) == 0xE0)) ||
        drmp3_init_memory(&mp, ubuf, ulen, NULL) != DRMP3_TRUE) {
        free(ubuf);
        write_json_error(fd, 415, "not_an_mp3"); return;
    }
    frames_ok = drmp3_get_pcm_frame_count(&mp) > 0;
    /* decode_segment() only knows 48 kHz passthrough and 44.1 kHz resampling;
     * anything else used to be accepted here and fail later, when the add
     * went through the RT thread. */
    if (!frames_ok || (mp.sampleRate != SR && mp.sampleRate != 44100) ||
        mp.channels < 1 || mp.channels > 2) {
        drmp3_uninit(&mp);
        free(ubuf);
        write_json_error(fd, 415, "unsupported_sample_rate"); return;
    }
    drmp3_uninit(&mp);
    snprintf(dest, sizeof dest, "%s/%s.mp3", user_dir(), name);
    existed = access(dest, F_OK) == 0;
    if (!existed) {
        user_registry_refresh();
        if (g_nuser >= MAX_USER) {       /* listing and add only know MAX_USER sounds */
            free(ubuf);
            write_json_error(fd, 409, "sound_limit_reached"); return;
        }
    }
    mkdir(user_dir(), 0755);
    snprintf(tmp, sizeof tmp, "%s.tmp", dest);
    uf = fopen(tmp, "wb");
    if (uf && fwrite(ubuf, 1, ulen, uf) == ulen && fflush(uf) == 0 && fclose(uf) == 0) {
        uf = NULL;
        if (rename(tmp, dest) != 0) uf = (FILE *)-1;
    }
    free(ubuf);
    if (uf) {
        if (uf != (FILE *)-1) fclose(uf);
        unlink(tmp);
        write_json_error(fd, 500, "write_failed"); return;
    }
    if (existed) {
        /* Replacement upload: drop the stale decode and restart a running
         * layer so the new file is what plays. */
        char id[40], idbuf[40];
        SoundDef sd;
        snprintf(id, sizeof id, "user:%s", name);
        sd = user_sound_def(id, idbuf, sizeof idbuf);
        cache_name(id, 0, cache, sizeof cache);
        unlink(cache);
        if (decode_segment(&sd, 0)) {
            /* the slot may still be mapped with the old file: the audio
             * thread re-maps it (it is the only one allowed to munmap) */
            seg_request_remap(seg_get(&sd, 0));
            queue_cmd("reload|%s", id);
        }
    }
    {
        char resp[128];
        snprintf(resp, sizeof resp, "{\"ok\":true,\"id\":\"user:%s\"}\n", name);
        write_resp(fd, 200, "application/json", resp);
    }
}
/* Close a connection without discarding the response we just wrote: a
 * socket closed while unread request bytes (a rejected upload body) sit in
 * the receive buffer sends RST, and the peer may lose the error reply
 * (seen in CI as Connection reset by peer on an early-rejected upload).
 * The drain is non-blocking, so an idle peer costs nothing. */
static void close_graceful(int fd)
{
    char tmp[1024];
    int k;
    (void)fcntl(fd, F_SETFL, O_NONBLOCK);
    for (k = 0; k < 64; k++) if (read(fd, tmp, sizeof tmp) <= 0) break;
    close(fd);
}
static void handle_client(int fd)
{
    char buf[4096], method[8] = "", path[128] = "", body[1024] = "";
    size_t len = 0, hdr_len, body_len = 0, want = 0;
    ssize_t r;
    int is_post;
    char *hend;
    struct timeval tv = {5, 0};
    /* P2-03: a stalled LAN client must not hold the single accept loop forever. */
    (void)setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    buf[0] = 0;
    note_activity(fd);
    while (len < sizeof buf - 1 && (r = read(fd, buf + len, sizeof buf - 1 - len)) > 0) {
        len += (size_t)r; buf[len] = 0;
        if (strstr(buf, "\r\n\r\n")) break;
    }
    if (!len) { close_graceful(fd); return; }
    hend = strstr(buf, "\r\n\r\n");
    if (!hend) { write_json_error(fd, 431, "headers_too_large"); close_graceful(fd); return; }
    /* P2-08: header ends here; body never participates in auth parsing. */
    *hend = 0;
    hdr_len = (size_t)(hend - buf);
    sscanf(buf, "%7s %127s", method, path);
    is_post = !strcmp(method, "POST");
    if (is_post && !strncmp(path, "/upload", 7)) {
        handle_upload(fd, buf, len, hdr_len, path);
        close_graceful(fd);
        return;
    }
    {
        char *cl = strcasestr(buf, "Content-Length:");
        if (cl) {
            char *cp = cl + 15;
            unsigned long v = 0;
            while (*cp == ' ' || *cp == '\t') cp++;
            if (!isdigit((unsigned char)*cp)) {
                write_json_error(fd, 400, "bad_content_length"); close_graceful(fd); return;
            }
            while (isdigit((unsigned char)*cp)) {
                v = v * 10 + (unsigned long)(*cp++ - '0');
                if (v > sizeof body - 1) {
                    write_json_error(fd, 413, "body_too_large"); close_graceful(fd); return;
                }
            }
            want = (size_t)v;
        }
    }
    body_len = len - hdr_len - 4;
    if (body_len > want) body_len = want;
    if (body_len) memcpy(body, hend + 4, body_len);
    while (body_len < want && (r = read(fd, body + body_len, want - body_len)) > 0)
        body_len += (size_t)r;
    body[body_len] = 0;
    if (is_post && !lan_write_ok(buf)) {
        /* same-origin write gate: cross-site form posts cannot set this header */
        write_json_error(fd, 403, "bad_request_origin"); close_graceful(fd); return;
    }
    if (is_post) {
        char body_copy[1024];
        /* zero-initialised: an empty body used to be parsed through kv[0],
         * an uninitialised stack buffer */
        char kv[8][80] = {{0}};
        int nkv = 0;
        char *save = NULL, *tok;
        snprintf(body_copy, sizeof body_copy, "%s", body);
        url_decode(body_copy);
        for (tok = strtok_r(body_copy, "&", &save); tok && nkv < 8; tok = strtok_r(NULL, "&", &save)) {
            snprintf(kv[nkv], sizeof kv[0], "%s", tok);
            nkv++;
        }
        if (!strncmp(kv[0], "add=", 4)) {
            char variant[32] = ""; float vol = 0.5f;
            int i;
            const SoundDef *psd = cat_find(kv[0] + 4);
            for (i = 1; i < nkv; i++) {
                if (!strncmp(kv[i], "variant=", 8)) snprintf(variant, sizeof variant, "%s", kv[i] + 8);
                if (!strncmp(kv[i], "vol=", 4)) vol = strtof(kv[i] + 4, NULL);
            }
            if (!psd) { write_json_error(fd, 404, "unknown_sound"); close_graceful(fd); return; }
            /* decode on this (non-RT) thread so the audio thread never
             * blocks: an add must not underrun the playing mix */
            /* Partial audio sets still play; only a sound with nothing decoded
             * is refused (and no command reaches the audio thread). */
            decode_sound_segments(psd);
            if (!seg_any_playable(psd)) {
                write_json_error(fd, 503, "audio_unavailable"); close_graceful(fd); return;
            }
            queue_cmd("add|%s|%s|%g", kv[0] + 4, variant, vol);
        }
        else if (!strncmp(kv[0], "vol=", 4)) {
            float v = nkv > 1 ? strtof(kv[1] + 2, NULL) : 0.5f;
            queue_cmd("vol|%s|%g", kv[0] + 4, v);
        }
        else if (!strncmp(kv[0], "remove=", 7)) queue_cmd("remove|%s", kv[0] + 7);
        else if (!strncmp(kv[0], "eq=", 3)) {
            float lo, mi, hi;
            if (sscanf(kv[0] + 3, "%f,%f,%f", &lo, &mi, &hi) == 3)
                queue_cmd("eq|%g|%g|%g", lo, mi, hi);
        }
        else if (!strncmp(kv[0], "output=", 7)) queue_cmd("output|%s", kv[0] + 7);
        else if (!strncmp(kv[0], "mute=", 5)) queue_cmd("mute|%s", kv[0] + 5);
        else if (!strncmp(kv[0], "stop=", 5)) queue_cmd("stop|1");
        else if (!strncmp(kv[0], "timer=", 6)) queue_cmd("timer|%s", kv[0] + 6);
        else if (!strncmp(kv[0], "preset_save=", 12)) {
            char evicted[64] = "";
            if (!valid_preset_name(kv[0] + 12)) { write_json_error(fd, 400, "bad_preset_name"); close_graceful(fd); return; }
            if (user_preset_save(kv[0] + 12, evicted, sizeof evicted) != 0) {
                write_json_error(fd, 500, "preset_write_failed"); close_graceful(fd); return;
            }
            {
                char resp[160];
                snprintf(resp, sizeof resp, "{\"ok\":true,\"evicted\":\"%s\"}\n", evicted);
                write_resp(fd, 200, "application/json", resp);
            }
            close_graceful(fd);
            return;
        }
        else if (!strncmp(kv[0], "preset_load=", 12)) {
            char name[64];
            snprintf(name, sizeof name, "%s", kv[0] + 12);
            if (valid_preset_name(name)) {
                FILE *f = fopen(user_preset_path(), "r");
                char line[1024];
                if (f) {
                    while (fgets(line, sizeof line, f)) {
                        char fn[64], eqs[64], lays[900] = "";
                        int got = sscanf(line, "%63[^|]|%63[^|]|%899[^\n]", fn, eqs, lays);
                        /* got == 2: a preset saved with nothing playing (eq only) */
                        if (got >= 2 && !strcmp(fn, name)) {
                            float lo = 0, mi = 0, hi = 0;
                            char *tok, *save = NULL;
                            if (sscanf(eqs, "%f,%f,%f", &lo, &mi, &hi) == 3)
                                queue_cmd("eq|%g|%g|%g", lo, mi, hi);
                            queue_cmd("stop|1");
                            for (tok = strtok_r(lays, ";", &save); tok; tok = strtok_r(NULL, ";", &save)) {
                                char id[32] = "", var[32] = "", *c1, *c2; float vol = 0.5f;
                                const SoundDef *psd;
                                /* Split from the right: user IDs contain ':' (user:<stem>). */
                                c2 = strrchr(tok, ':');
                                if (!c2) continue;
                                *c2 = 0; vol = strtof(c2 + 1, NULL);
                                c1 = strrchr(tok, ':');
                                if (!c1) continue;
                                snprintf(var, sizeof var, "%s", c1 + 1);
                                *c1 = 0;
                                snprintf(id, sizeof id, "%s", tok);
                                psd = cat_find(id);
                                if (!psd) continue;            /* sound no longer exists */
                                decode_sound_segments(psd);
                                queue_cmd("add|%s|%s|%g", id, var, vol);
                            }
                            break;
                        }
                    }
                    fclose(f);
                }
            }
        }
        else if (!strncmp(kv[0], "preset=", 7)) {
            int i;
            for (i = 0; i < NPRESET; i++)
                if (!strcmp(PRESETS[i].name, kv[0] + 7)) {
                    const SoundDef *p1 = cat_find(PRESETS[i].l1);
                    const SoundDef *p2 = cat_find(PRESETS[i].l2);
                    if (p1) decode_sound_segments(p1);
                    if (p2) decode_sound_segments(p2);
                    break;
                }
            queue_cmd("preset|%s", kv[0] + 7);
        }
        write_resp(fd, 200, "application/json", "{\"ok\":true}\n");
        close_graceful(fd);
        return;
    }
    if (!strncmp(path, "/user_sounds.json", 17)) {
        char out[4096], *p = out, *end = out + sizeof out;
        int i;
        user_registry_refresh();
        appendf(&p, end, "{\"sounds\":[");
        for (i = 0; i < g_nuser; i++)
            appendf(&p, end, "%s{\"id\":\"user:%s\",\"name\":\"%s\"}", i ? "," : "", g_user_stems[i], g_user_stems[i]);
        appendf(&p, end, "]}");
        write_resp(fd, 200, "application/json", out);
        close_graceful(fd);
        return;
    }
    if (!strncmp(path, "/user_presets.json", 18)) {
        char line[1024], out[4096], *p = out, *end = out + sizeof out;
        FILE *f = fopen(user_preset_path(), "r");
        appendf(&p, end, "{\"presets\":[");
        if (f) {
            int first = 1;
            while (fgets(line, sizeof line, f)) {
                char name[64];
                if (sscanf(line, "%63[^|]", name) != 1 || !valid_preset_name(name)) continue;
                appendf(&p, end, "%s{\"name\":\"%s\"}", first ? "" : ",", name);
                first = 0;
            }
            fclose(f);
        }
        appendf(&p, end, "]}");
        write_resp(fd, 200, "application/json", out);
        close_graceful(fd);
        return;
    }
    if (!strncmp(path, "/status", 7)) {
        status_json();
        pthread_mutex_lock(&g_ui_lock);
        write_resp(fd, 200, "application/json", g_status_json);
        pthread_mutex_unlock(&g_ui_lock);
        close_graceful(fd);
        return;
    }
    if (!strncmp(path, "/catalog.json", 13)) { if (serve_file(fd, "catalog.json") == 0) { close_graceful(fd); return; } }
    if (!strcmp(path, "/") || !strncmp(path, "/?", 2) || !strncmp(path, "/index.html", 11)) {
        if (serve_file(fd, "index.html") == 0) { close_graceful(fd); return; }
    }
    write_resp(fd, 404, "text/plain", "not found\n");
    close_graceful(fd);
}

static volatile sig_atomic_t g_running = 1;
static void on_sig(int s) { (void)s; g_running = 0; }

int main(void)
{
    int port = 18099, srv, opt = 1;
    struct sockaddr_in addr;
    FILE *tf;
    const char *pe = getenv("E1_DRIFT_PORT");
    const char *pcm_dev = getenv("E1_DRIFT_PCM");
    const char *cache_env = getenv("E1_DRIFT_CACHE");
    const char *audio_env = getenv("E1_DRIFT_AUDIO");
    const char *web_env = getenv("E1_DRIFT_WEB");
    const char *tok_env = getenv("E1_DRIFT_TOKEN");
    if (pe && *pe) port = atoi(pe);
    g_port = port;
    if (cache_env && *cache_env) snprintf(g_cache_dir_env, sizeof g_cache_dir_env, "%s", cache_env);
    if (audio_env && *audio_env) snprintf(g_audio_dir_env, sizeof g_audio_dir_env, "%s", audio_env);
    if (web_env && *web_env) snprintf(g_web_dir, sizeof g_web_dir, "%s", web_env);
    else snprintf(g_web_dir, sizeof g_web_dir, "%s", "/mnt/sdcard/e1-linux/drift/web");
    signal(SIGPIPE, SIG_IGN);
    if (tok_env && *tok_env) snprintf(g_token, sizeof g_token, "%s", tok_env);
    else {
        tf = fopen(TOKEN_FILE, "r");
        if (tf) {
            if (fgets(g_token, sizeof g_token, tf)) {
                size_t l = strlen(g_token);
                while (l && (g_token[l-1] == '\n' || g_token[l-1] == '\r')) g_token[--l] = 0;
            }
            fclose(tf);
        }
    }
    if (!g_token[0]) { fprintf(stderr, "driftd: no token\n"); return 1; }
    mkdir(cache_dir(), 0755);
    mkdir(user_dir(), 0755);
    g_eq[0] = 4; g_eq[2] = -3;   /* SPEAKER factory curve */
    /* Match e1_core's proven loopback profile: non-blocking, 4096 period,
     * 16384 frames (341 ms) buffer, SCHED_FIFO audio thread.  The old
     * snd_pcm_set_params(200 ms, blocking) gave period=2400/buffer=9600 and
     * caused audible stutter/distortion under CPU contention. */
    if (snd_pcm_open(&g_pcm, pcm_dev && *pcm_dev ? pcm_dev : "hw:7,0,0",
                     SND_PCM_STREAM_PLAYBACK, SND_PCM_NONBLOCK) < 0) {
        fprintf(stderr, "driftd: cannot open %s (is e1-remotefm1 running?)\n",
                pcm_dev && *pcm_dev ? pcm_dev : "hw:7,0,0");
        return 1;
    }
    {
        snd_pcm_hw_params_t *hw;
        snd_pcm_sw_params_t *sw;
        unsigned int rate = SR;
        snd_pcm_uframes_t period = 4096, buffer = 16384;
        snd_pcm_hw_params_alloca(&hw);
        snd_pcm_sw_params_alloca(&sw);
        if (snd_pcm_hw_params_any(g_pcm, hw) < 0 ||
            snd_pcm_hw_params_set_access(g_pcm, hw, SND_PCM_ACCESS_RW_INTERLEAVED) < 0 ||
            snd_pcm_hw_params_set_format(g_pcm, hw, SND_PCM_FORMAT_S16_LE) < 0 ||
            snd_pcm_hw_params_set_channels(g_pcm, hw, CH) < 0 ||
            snd_pcm_hw_params_set_rate_near(g_pcm, hw, &rate, 0) < 0 ||
            snd_pcm_hw_params_set_period_size_near(g_pcm, hw, &period, 0) < 0 ||
            snd_pcm_hw_params_set_buffer_size_near(g_pcm, hw, &buffer) < 0 ||
            snd_pcm_hw_params(g_pcm, hw) < 0) {
            fprintf(stderr, "driftd: hw_params failed\n");
            return 1;
        }
        if (snd_pcm_sw_params_current(g_pcm, sw) == 0) {
            snd_pcm_sw_params_set_avail_min(g_pcm, sw, PERIOD);
            snd_pcm_sw_params_set_start_threshold(g_pcm, sw, period);
            (void)snd_pcm_sw_params(g_pcm, sw);
        }
        fprintf(stderr, "driftd: alsa rate=%u period=%lu buffer=%lu\n",
                rate, (unsigned long)period, (unsigned long)buffer);
    }
    {
        /* prefill so the first rendered block never starts against an
         * empty ALSA buffer */
        int16_t sil[PERIOD * CH];
        int k;
        memset(sil, 0, sizeof sil);
        for (k = 0; k < NPERIODS; k++)
            if (snd_pcm_writei(g_pcm, sil, PERIOD) < -1000) break;
    }
    {
        pthread_t t;
        pthread_attr_t at;
        struct sched_param sp;
        sigset_t block;
        struct sigaction sa;
        /* SIGTERM/SIGINT are for the accept loop only: block them before the
         * audio thread is created so it inherits the mask (a handler running
         * on the RT thread would break the periodic write), and install the
         * handlers WITHOUT SA_RESTART so an idle accept() returns EINTR.
         * glibc signal() sets SA_RESTART, which made driftd ignore SIGTERM
         * while idle: driftctl.sh stop had to wait for its 6 s timeout and
         * then SIGKILL. */
        sigemptyset(&block);
        sigaddset(&block, SIGTERM);
        sigaddset(&block, SIGINT);
        pthread_sigmask(SIG_BLOCK, &block, NULL);
        memset(&sa, 0, sizeof sa);
        sa.sa_handler = on_sig;
        sigemptyset(&sa.sa_mask);
        sa.sa_flags = 0;
        if (sigaction(SIGTERM, &sa, NULL) != 0 || sigaction(SIGINT, &sa, NULL) != 0)
            fprintf(stderr, "driftd: cannot install signal handlers\n");
        pthread_attr_init(&at);
        memset(&sp, 0, sizeof sp);
        sp.sched_priority = 20;
        /* report D: without EXPLICIT_SCHED the policy/priority are ignored. */
        if (pthread_attr_setinheritsched(&at, PTHREAD_EXPLICIT_SCHED) == 0 &&
            pthread_attr_setschedpolicy(&at, SCHED_FIFO) == 0 &&
            pthread_attr_setschedparam(&at, &sp) == 0) {
            /* best effort: falls back to normal scheduling if unprivileged */
        } else {
            pthread_attr_destroy(&at);
            pthread_attr_init(&at);
        }
        /* Best effort: if RT scheduling is denied (RLIMIT_RTPRIO), retry
         * with default attributes instead of aborting startup. */
        if (pthread_create(&t, &at, audio_thread, NULL) != 0) {
            pthread_attr_destroy(&at);
            pthread_attr_init(&at);
            if (pthread_create(&t, &at, audio_thread, NULL) != 0) return 1;
            fprintf(stderr, "driftd: SCHED_FIFO denied, running normal priority\n");
        }
        pthread_attr_destroy(&at);
        pthread_detach(t);
        pthread_sigmask(SIG_UNBLOCK, &block, NULL);
    }
    srv = socket(AF_INET, SOCK_STREAM, 0);
    if (srv < 0 || setsockopt(srv, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof opt) < 0) return 1;
    memset(&addr, 0, sizeof addr);
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    addr.sin_port = htons((uint16_t)port);
    if (bind(srv, (struct sockaddr *)&addr, sizeof addr) < 0 || listen(srv, 8) < 0) {
        fprintf(stderr, "driftd: bind failed\n");
        return 1;
    }
    fprintf(stderr, "driftd: listening on 0.0.0.0:%d\n", port);
    while (g_running) {
        int fd = accept(srv, NULL, NULL);
        if (fd >= 0) handle_client(fd);
    }
    snd_pcm_close(g_pcm);
    return 0;
}
