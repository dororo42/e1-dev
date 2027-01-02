/* Mixer state-machine regressions for driftd: compile driftd.c with main
 * renamed and drive layer_step()/cmd_add()/seg_get()/user_registry_refresh()
 * directly (no threads, no ALSA device).  Each case reproduces a defect from
 * the 2027-01-01 review; run under ASan/UBSan through tests/test_driftd.py.
 * Exit status 0 = all checks passed. */
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include "driftd.c"
#undef main

static int g_fail;
#define CHECK(c, msg) do { if (!(c)) { fprintf(stderr, "FAIL: %s\n", msg); g_fail = 1; } } while (0)

static char g_root[512], g_cache[600], g_audio[600], g_user[600];

/* Deterministic white noise: old and new loop copies are uncorrelated, so an
 * equal-power crossfade keeps a constant RMS instead of interference dips. */
static void write_noise(const char *id, int seg, double seconds, unsigned seed)
{
    char raw[640];
    FILE *f;
    size_t n = (size_t)(seconds * SR), i;
    s_xor = seed;
    cache_name(id, seg, raw, sizeof raw);
    f = fopen(raw, "wb");
    if (!f) { perror(raw); exit(2); }
    for (i = 0; i < n; i++) {
        int16_t l = (int16_t)((long)(rnd() % 24001) - 12000), r = l;
        fwrite(&l, 2, 1, f);
        fwrite(&r, 2, 1, f);
    }
    fclose(f);
}

static void touch_mp3(const char *stem, const char *bytes)
{
    char path[700];
    FILE *f;
    snprintf(path, sizeof path, "%s/%s.mp3", g_user, stem);
    f = fopen(path, "wb");
    if (!f) { perror(path); exit(2); }
    fputs(bytes, f);
    fclose(f);
}

static int registry_has(const char *id)
{
    int i;
    for (i = 0; i < g_nuser; i++) if (!strcmp(g_user_defs[i].id, id)) return 1;
    return 0;
}

static void reset_mixer(void)
{
    int i;
    for (i = 0; i < (int)(sizeof g_segs / sizeof g_segs[0]); i++)
        if (g_segs[i].pcm) munmap(g_segs[i].pcm, g_segs[i].frames * 4);
    memset(g_segs, 0, sizeof g_segs);
    g_nseg = 0;
    memset(g_layer, 0, sizeof g_layer);
}

/* Render whole seconds through layer_step(); returns the RMS of one second
 * relative to the noise amplitude, or -1 on error. */
static double render_second(Layer *L)
{
    double e = 0;
    int b, i;
    for (b = 0; b < SR / PERIOD; b++) {
        float acc[PERIOD * 2];
        memset(acc, 0, sizeof acc);
        layer_step(L, PERIOD, acc, 0);
        for (i = 0; i < PERIOD; i++) e += acc[2 * i] * acc[2 * i];
    }
    return sqrt(e / SR) / 6928.0;   /* uniform noise RMS = 12000/sqrt(3) */
}

/* B1: a one-segment sound (crickets, every user upload) crossfades into the
 * same segment object.  Unmapping the "old" side at the end of the crossfade
 * unmapped the only mapping, so the layer played silence until the next
 * crossfade: a 20 s clip was audible 4.5 s out of every 20. */
static void test_single_segment_stays_audible(void)
{
    static const SoundDef sd = { "tone1", "Tone1", "tone", 1, 1.0f, NOSOUND };
    Layer *L = &g_layer[0];
    int sec, bad = 0;
    double lowest = 1e9;
    reset_mixer();
    write_noise("tone1", 0, 20.0, 7u);
    layer_setup(L, &sd, NULL, 1.0f);
    CHECK(L->cur_s && L->cur_s->seg == 0, "single-segment layer has a segment");
    /* 20 s clip: crossfade runs 15.5..20 s, the next one starts at 31 s. */
    for (sec = 0; sec < 40; sec++) {
        double e = render_second(L);
        if (sec >= 2 && e < 0.5) {
            if (!bad) fprintf(stderr, "  silent second %d (rms %.3f)\n", sec, e);
            bad++;
        }
        if (sec >= 2 && e < lowest) lowest = e;
    }
    CHECK(L->used, "single-segment layer keeps playing across loop seams");
    CHECK(!bad, "single-segment sound must not go silent after a crossfade");
    printf("single_segment: lowest_rms=%.3f silent_seconds=%d\n", lowest, bad);
}

/* B2: g_segs[] holds NCAT*4 = 44 slots and catalog sounds use 31.  Once user
 * sounds churned through the rest, seg_get() returned NULL and both threads
 * dereferenced it (seg_map(NULL), L->cur_s->frames): SIGSEGV. */
static void test_segment_table_exhaustion_is_survivable(void)
{
    static const SoundDef sd_extra = { "user:extra", "Extra", "x", 1, 1.0f, NOSOUND };
    SoundDef fill = { "fill0", "Fill", "f", 1, 1.0f, NOSOUND };
    char id[32];
    int i, cap = (int)(sizeof g_segs / sizeof g_segs[0]);
    reset_mixer();
    for (i = 0; i < cap; i++) {
        snprintf(id, sizeof id, "fill%d", i);
        fill.id = id;
        CHECK(seg_get(&fill, 0) != NULL, "filler slot allocates");
    }
    CHECK(g_nseg == cap, "segment table is full");
    CHECK(seg_get(&sd_extra, 0) == NULL, "seg_get returns NULL when the table is full");
    /* extra.mp3 exists, so without the NULL guard the HTTP-thread path
     * reached seg_map(NULL) and the layer dereferenced a NULL segment. */
    CHECK(!decode_sound_segments(&sd_extra), "decode reports failure when no slot is free");
    cmd_add("user:extra", NULL, 0.5f);
    CHECK(layer_find("user:extra") < 0, "add is refused when no segment slot is free");
    for (i = 0; i < MAX_LAYERS; i++) {
        int b;
        float acc[PERIOD * 2];
        if (!g_layer[i].used) continue;
        for (b = 0; b < 5; b++) { memset(acc, 0, sizeof acc); layer_step(&g_layer[i], PERIOD, acc, 0); }
    }
    /* Recovery: the HTTP thread marks slots of vanished sounds, the audio
     * thread frees the unreferenced ones, and the sound becomes addable. */
    seg_mark_garbage();                        /* HTTP thread (registry is empty) */
    seg_gc();                                  /* audio thread */
    CHECK(g_nseg == 0 || g_segs[0].id[0] == 0, "gc frees unreferenced garbage slots");
    CHECK(seg_get(&sd_extra, 0) != NULL, "seg_get allocates again after gc");
    CHECK(decode_sound_segments(&sd_extra), "extra decodes after gc");
    cmd_add("user:extra", NULL, 0.5f);
    CHECK(layer_find("user:extra") >= 0, "add works again after gc");
    /* a referenced garbage slot survives gc until its layer is gone */
    seg_mark_garbage();                        /* registry is empty: extra.mp3 "vanished" */
    seg_gc();
    CHECK(layer_find("user:extra") >= 0 && g_layer[layer_find("user:extra")].cur_s &&
          g_layer[layer_find("user:extra")].cur_s->id[0], "referenced slot survives gc");
    cmd_remove("user:extra");
    for (i = 0; i < MAX_LAYERS; i++) {
        int b;
        float acc[PERIOD * 2];
        if (!g_layer[i].used) continue;
        for (b = 0; b < (REMOVE_FADE_MS / (PERIOD * 1000 / SR)) + 2; b++) {
            memset(acc, 0, sizeof acc); layer_step(&g_layer[i], PERIOD, acc, 0);
        }
    }
    seg_gc();
    CHECK(layer_find("user:extra") < 0, "layer gone after remove");
    CHECK(g_nseg == 0 || g_segs[0].id[0] == 0, "gc frees the slot once unreferenced");
}

/* B3: user_registry_refresh() copied readdir() names into char stem[32]
 * before validating them; any *.mp3 with a 36+ character name in the user
 * directory (adb, FTP) smashed the stack. */
static void test_user_registry_bounds(void)
{
    char path[700];
    FILE *f;
    snprintf(path, sizeof path, "%s/%s.mp3", g_user,
             "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");   /* 40 chars */
    f = fopen(path, "wb");
    if (!f) { perror(path); exit(2); }
    fputs("ID3", f);
    fclose(f);
    touch_mp3("clip", "ID3");
    user_registry_refresh();
    CHECK(registry_has("user:clip"), "valid stem is registered");
    CHECK(!registry_has("user:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"),
          "over-long file name is skipped without overflowing");
    CHECK(g_nuser == 2, "exactly the two valid stems (clip, extra) are registered");
}

/* I1: a layer kept `const SoundDef *sd` into g_user_defs[].  Every
 * cat_find("user:...") re-indexed that array from readdir() order, so a layer
 * could silently start describing (and playing) a different stem as soon as
 * another file appeared. */
static void test_user_layer_owns_its_sounddef(void)
{
    Layer *L;
    int li, k;
    reset_mixer();
    touch_mp3("clip", "ID3");
    write_noise("user:clip", 0, 4.0, 11u);
    user_registry_refresh();
    cmd_add("user:clip", NULL, 0.5f);
    li = layer_find("user:clip");
    CHECK(li >= 0, "user sound layer starts");
    if (li < 0) return;
    L = &g_layer[li];
    CHECK(!(L->sd >= g_user_defs && L->sd < g_user_defs + MAX_USER),
          "layer must not alias the user registry");
    /* registry churn: more files show up, readdir() order is re-indexed */
    touch_mp3("aaa", "ID3");
    touch_mp3("bbb", "ID3");
    user_registry_refresh();
    CHECK(L->sd && !strcmp(L->sd->id, "user:clip"),
          "layer still describes its own sound after a registry refresh");
    CHECK(L->sd && L->sd->segments == 1 && L->sd->gain_trim == 1.0f,
          "layer sound definition stays complete");
    /* the audio path must resolve the layer's own segment, never the registry */
    CHECK(L->cur_s == seg_get(L->sd, 0), "layer segment belongs to the layer's own sound");
    for (k = 0; k < 3; k++) render_second(L);
    CHECK(L->used, "user layer survives registry churn");
}

/* Replacement upload: the HTTP thread re-decodes the cache file and only
 * asks for a remap (it may not munmap a mapping the RT thread is reading).
 * The audio thread must pick up the new file both while the layer runs
 * (reload: fade out, map, fade in) and while it is idle (next add). */
static void test_replacement_remap(void)
{
    Layer *L;
    int li, b, i;
    Seg *sg;
    char idbuf[40];
    SoundDef sd = user_sound_def("user:clip", idbuf, sizeof idbuf);
    reset_mixer();
    touch_mp3("clip", "ID3");
    write_noise("user:clip", 0, 4.0, 21u);
    (void)seg_map(seg_get(&sd, 0));                 /* HTTP thread pre-map (OPT-01) */
    cmd_add("user:clip", NULL, 0.5f);
    li = layer_find("user:clip");
    CHECK(li >= 0, "remap: layer starts");
    if (li < 0) return;
    L = &g_layer[li];
    CHECK(L->cur_s && L->cur_s->frames == (size_t)(4.0 * SR), "remap: old cache mapped");
    write_noise("user:clip", 0, 8.0, 22u);          /* HTTP thread re-decoded */
    seg_request_remap(L->cur_s);
    cmd_reload("user:clip");
    for (b = 0; b < 2 * (SR / PERIOD); b++) {         /* 0.8 s fade-out + fade-in */
        float acc[PERIOD * 2];
        memset(acc, 0, sizeof acc);
        layer_step(L, PERIOD, acc, 0);
    }
    CHECK(L->used && L->state != L_FADEOUT, "remap: layer restarts after reload");
    CHECK(L->cur_s && L->cur_s->frames == (size_t)(8.0 * SR), "remap: new cache mapped while playing");
    {
        int sec;
        double lowest = 1e9;
        for (sec = 0; sec < 6; sec++) {
            double e = render_second(L);
            if (sec >= 1 && e < lowest) lowest = e;
        }
        CHECK(lowest > 0.4, "remap: audible again after reload (vol 0.5)");
        printf("replacement_remap: lowest_rms_after_reload=%.3f\n", lowest);
    }
    /* idle path: nobody reloads, the next add must map the new file */
    cmd_remove("user:clip");
    for (i = 0; i < MAX_LAYERS; i++)
        for (b = 0; b < 2 * (SR / PERIOD); b++) {
            float acc[PERIOD * 2];
            if (!g_layer[i].used) continue;
            memset(acc, 0, sizeof acc);
            layer_step(&g_layer[i], PERIOD, acc, 0);
        }
    CHECK(layer_find("user:clip") < 0, "remap: layer removed");
    write_noise("user:clip", 0, 6.0, 23u);
    sg = seg_get(&sd, 0);
    seg_request_remap(sg);
    cmd_add("user:clip", NULL, 0.5f);
    li = layer_find("user:clip");
    CHECK(li >= 0, "remap: idle layer restarts");
    if (li >= 0)
        CHECK(g_layer[li].cur_s && g_layer[li].cur_s->frames == (size_t)(6.0 * SR),
              "remap: new cache mapped on the next add");
    CHECK(seg_map(NULL) == 0, "seg_map(NULL) is harmless");
    CHECK(sg && !sg->remap, "remap request consumed");
    printf("replacement_remap: frames=%zu\n", li >= 0 ? g_layer[li].cur_s->frames : (size_t)0);
}

/* The HTTP API can reach at most (catalog segments + MAX_USER) slots, so the
 * fixed table must have room for all of them: seg_get() then never has to
 * refuse a legitimate sound (B2 is unreachable through the API by design). */
static void test_segment_table_covers_api_reachable_sounds(void)
{
    int i, total = 0, cap = (int)(sizeof g_segs / sizeof g_segs[0]);
    for (i = 0; i < NCAT; i++) total += CATALOG[i].segments;
    printf("segment_table: catalog=%d user=%d cap=%d\n", total, MAX_USER, cap);
    CHECK(total + MAX_USER <= cap, "segment table covers every API-reachable sound");
}

/* B4: a segment shorter than the crossfade (every user upload under 4.5 s)
 * underflowed `len - cf`, so the crossfade start became a huge number: the
 * 1.5 s fade-in ran past the clip end and the layer then played silence
 * forever. */
static void test_short_clip_keeps_looping(void)
{
    static const SoundDef sd = { "user:short", "Short", "s", 1, 1.0f, NOSOUND };
    Layer *L;
    int li, sec, bad = 0;
    double lowest = 1e9;
    reset_mixer();
    write_noise("user:short", 0, 0.6, 5u);
    (void)seg_map(seg_get(&sd, 0));
    cmd_add("user:short", NULL, 1.0f);
    li = layer_find("user:short");
    CHECK(li >= 0, "short clip layer starts");
    if (li < 0) return;
    L = &g_layer[li];
    for (sec = 0; sec < 10; sec++) {
        double e = render_second(L);
        if (sec >= 1 && e < 0.5) bad++;
        if (sec >= 1 && e < lowest) lowest = e;
    }
    CHECK(L->used, "short clip layer keeps playing");
    CHECK(!bad, "short clip must keep looping instead of going silent");
    printf("short_clip: lowest_rms=%.3f silent_seconds=%d\n", lowest, bad);
}

int main(void)
{
    char cmd[900];
    snprintf(g_root, sizeof g_root, "/tmp/dc-mixer.XXXXXX");
    if (!mkdtemp(g_root)) { perror("mkdtemp"); return 2; }
    snprintf(g_cache, sizeof g_cache, "%s/pcm", g_root);
    snprintf(g_audio, sizeof g_audio, "%s/audio", g_root);
    snprintf(g_user, sizeof g_user, "%s/user", g_root);
    mkdir(g_cache, 0755);
    mkdir(g_audio, 0755);
    mkdir(g_user, 0755);
    snprintf(g_cache_dir_env, sizeof g_cache_dir_env, "%s", g_cache);
    snprintf(g_audio_dir_env, sizeof g_audio_dir_env, "%s", g_audio);
    setenv("E1_DRIFT_USER_DIR", g_user, 1);
    /* decode_sound_segments("user:extra") must be able to decode a real MP3 */
    snprintf(cmd, sizeof cmd, "cp tests/fixtures/drift-audio/aud_monotest_0.mp3 %s/extra.mp3", g_user);
    if (system(cmd) != 0) { fprintf(stderr, "cannot stage extra.mp3\n"); return 2; }

    test_single_segment_stays_audible();
    test_segment_table_exhaustion_is_survivable();
    test_user_registry_bounds();
    test_user_layer_owns_its_sounddef();
    test_replacement_remap();
    test_segment_table_covers_api_reachable_sounds();
    test_short_clip_keeps_looping();

    snprintf(cmd, sizeof cmd, "rm -rf %s", g_root);
    if (system(cmd) != 0) fprintf(stderr, "cannot clean %s\n", g_root);
    if (g_fail) { fprintf(stderr, "mixer regressions: FAIL\n"); return 1; }
    printf("mixer regressions: ok\n");
    return 0;
}
