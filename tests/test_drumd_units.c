/* Host-side unit tests for drum/drumd.c (no ALSA device, no FIFO, no network).
 *
 * The harness includes drumd.c with main() renamed so the static helpers can
 * be exercised directly: load_wav chunk bounds, key_ok range, the cmd_line
 * learn/map/ctrl branches (armed-learn cancel, over-long list rejection), and
 * the P1-5 soft knee (identity below the threshold, no output at or past the
 * ceiling above it, linked-stereo pan ratio preserved, knob bounds).
 *
 * Build + run:  sh tests/run-drumd-units.sh
 * Requires gcc and the ALSA headers/lib (libasound2-dev).  AddressSanitizer is
 * enabled automatically when the compiler supports it, so the out-of-bounds
 * WAV chunk variant is caught as a hard error instead of a silent read.
 */
#define main drumd_entry_unused
#include "../drum/drumd.c"
#undef main

static int failures;
static int checks;

#define CHECK(cond) do { \
    checks++; \
    if (!(cond)) { \
        printf("FAIL %s:%d  %s\n", __FILE__, __LINE__, #cond); \
        failures++; \
    } \
} while (0)

static void put16(unsigned char *p, unsigned v)
{
    p[0] = (unsigned char)(v & 255);
    p[1] = (unsigned char)((v >> 8) & 255);
}

static void put32(unsigned char *p, uint32_t v)
{
    p[0] = (unsigned char)(v & 255);
    p[1] = (unsigned char)((v >> 8) & 255);
    p[2] = (unsigned char)((v >> 16) & 255);
    p[3] = (unsigned char)((v >> 24) & 255);
}

static void write_bin(const char *path, const unsigned char *buf, size_t n)
{
    FILE *f = fopen(path, "wb");
    if (!f) { printf("FAIL cannot write %s\n", path); failures++; return; }
    fwrite(buf, 1, n, f);
    fclose(f);
}

static void riff_header(unsigned char *b, uint32_t total)
{
    memcpy(b, "RIFF", 4);
    put32(b + 4, total - 8);
    memcpy(b + 8, "WAVE", 4);
}

/* A well formed 16-bit mono 44100 WAV with two frames. */
static void test_wav_valid(const char *dir)
{
    unsigned char b[48];
    char path[512];
    struct sample out;
    memset(b, 0, sizeof(b));
    riff_header(b, sizeof(b));
    memcpy(b + 12, "fmt ", 4);
    put32(b + 16, 16);
    put16(b + 20, 1);            /* PCM */
    put16(b + 22, 1);            /* mono */
    put32(b + 24, 44100);
    put32(b + 28, 88200);
    put16(b + 32, 2);
    put16(b + 34, 16);
    memcpy(b + 36, "data", 4);
    put32(b + 40, 4);
    put16(b + 44, 1000);
    put16(b + 46, -1000);
    snprintf(path, sizeof(path), "%s/valid.wav", dir);
    write_bin(path, b, sizeof(b));
    memset(&out, 0, sizeof(out));
    CHECK(load_wav(path, &out) == 0);
    CHECK(out.frames == 2);
    CHECK(out.loaded == 1);
    if (out.st) {
        CHECK(out.st[0] == 1000);
        CHECK(out.st[1] == 1000);   /* mono duplicated to both channels */
        CHECK(out.st[2] == -1000);
        free(out.st);
    }
}

/* Chunk size 0xFFFFFFF8 makes pos + 8 + csz wrap to pos: the walk never
 * advances.  Before the fix this loop spins forever (only SIGKILL stops it);
 * the runner's timeout turns that into a visible failure. */
static void test_wav_chunk_wrap(const char *dir)
{
    unsigned char b[64];
    char path[512];
    struct sample out;
    memset(b, 0, sizeof(b));
    riff_header(b, sizeof(b));
    memcpy(b + 12, "JUNK", 4);
    put32(b + 16, 0xFFFFFFF8u);
    snprintf(path, sizeof(path), "%s/wrap.wav", dir);
    write_bin(path, b, sizeof(b));
    memset(&out, 0, sizeof(out));
    CHECK(load_wav(path, &out) == -1);
    CHECK(out.st == NULL);
}

/* pos == len - 8 with csz 0xFFFFFFFF also wraps past the bound, and the
 * "fmt " branch then reads 16 bytes beyond the malloc'd buffer. */
static void test_wav_chunk_oob(const char *dir)
{
    unsigned char b[44];
    char path[512];
    struct sample out;
    memset(b, 0, sizeof(b));
    riff_header(b, sizeof(b));
    memcpy(b + 36, "fmt ", 4);
    put32(b + 40, 0xFFFFFFFFu);
    snprintf(path, sizeof(path), "%s/oob.wav", dir);
    write_bin(path, b, sizeof(b));
    memset(&out, 0, sizeof(out));
    CHECK(load_wav(path, &out) == -1);
    CHECK(out.st == NULL);
}

static void test_key_bounds(void)
{
    CHECK(key_ok("note:52", 7) == 1);
    CHECK(key_ok("cc:0", 4) == 1);
    CHECK(key_ok("cc:127", 6) == 1);
    CHECK(key_ok("note:127", 8) == 1);
    CHECK(key_ok("cc:128", 6) == 0);
    CHECK(key_ok("note:999", 8) == 0);
    CHECK(key_ok("cc:", 3) == 0);
    CHECK(key_ok("cc:25x", 6) == 0);
    CHECK(key_ok("xx:25", 5) == 0);
    /* Over-long numbers used to pass and were then truncated by snprintf. */
    CHECK(key_ok("cc:11111111111111111", 20) == 0);
    CHECK(key_ok("note:00000000000000052", 22) == 0);
    CHECK(map_valid("note:52,cc:25") == 1);
    CHECK(map_valid("note:52,cc:128") == 0);
    CHECK(map_valid("") == 0);
    CHECK(map_valid("note:52,") == 0);
}

static void cmd(char *line)
{
    cmd_line(line);
}

static void test_cmd_learn_and_map(const char *dir)
{
    char b[128];
    snprintf(base_dir, sizeof(base_dir), "%s", dir);

    /* Garbage must not arm pad 0 (atoi("garbage") == 0). */
    learning = -1; learnctl = -1;
    strcpy(b, "learn garbage"); cmd(b);
    CHECK(learning == -1);
    CHECK(learnctl == -1);

    /* Valid pad learn still arms. */
    strcpy(b, "learn 5"); cmd(b);
    CHECK(learning == 5);
    CHECK(learnctl == -1);
    strcpy(b, "learn off"); cmd(b);
    CHECK(learning == -1);

    /* A transport learn stays armed until a key arrives... */
    strcpy(b, "learn prev"); cmd(b);
    CHECK(learnctl == 0);
    CHECK(learning == -1);
    /* ...and editing a pad must cancel it, or the next hit binds the control. */
    strcpy(b, "map 0 note:5"); cmd(b);
    CHECK(learnctl == -1);
    CHECK(learning == -1);
    CHECK(strcmp(mapping[0], "note:5") == 0);

    /* Normal ctrl binding still works after the key_ok range bound. */
    strcpy(b, "ctrl next cc:26"); cmd(b);
    CHECK(strcmp(ctrl_key[1], "cc:26") == 0);
    strcpy(b, "ctrl prev cc:25"); cmd(b);
    CHECK(strcmp(ctrl_key[0], "cc:25") == 0);

    /* An over-long number is rejected instead of truncated into ctrl_key. */
    strcpy(b, "ctrl next cc:11111111111111111"); cmd(b);
    CHECK(strcmp(ctrl_key[1], "cc:26") == 0);
    CHECK(strcmp(ctrl_key[0], "cc:25") == 0);

    /* A comma list longer than mapping[40] must be rejected whole: claiming
     * a truncated fragment would strip an unrelated pad's key. */
    strcpy(mapping[0], "note:60");
    strcpy(mapping[1], "note:5");
    strcpy(b, "map 0 note:50,note:51,note:52,note:53,note:54,note:55"); cmd(b);
    CHECK(strcmp(mapping[0], "note:60") == 0);
    CHECK(strcmp(mapping[1], "note:5") == 0);

    /* A list that fits is still applied and still preempts the old owner. */
    strcpy(b, "map 0 note:5,note:61"); cmd(b);
    CHECK(strcmp(mapping[0], "note:5,note:61") == 0);
    CHECK(strcmp(mapping[1], "") == 0);

    /* Persistence round trip keeps pads and both transport keys. */
    strcpy(ctrl_key[0], "cc:25");
    strcpy(ctrl_key[1], "cc:26");
    save_map();
    memset(mapping, 0, sizeof(mapping));
    ctrl_key[0][0] = ctrl_key[1][0] = 0;
    load_map();
    CHECK(strcmp(mapping[0], "note:5,note:61") == 0);
    CHECK(strcmp(ctrl_key[0], "cc:25") == 0);
    CHECK(strcmp(ctrl_key[1], "cc:26") == 0);
}

/* P1-5: the soft knee must be invisible below the threshold and must never
 * output a clipped sample above it.  These are the properties the pad page's
 * volume semantics depend on: the fix may not change how loud a normal hit is. */
static void test_limiter(void)
{
    int32_t mix[FRAMES * 2];
    int32_t keep[FRAMES * 2];
    int i, m, prev;

    /* --- the shipped default must be transparent for one voice ------------ */
    /* DRUM_KNEE_PCT has to sit above the loudest a single voice can reach at
     * the default vol (110): full-scale sample, velocity 127.  If it does not,
     * the limiter quietly re-voices every hit instead of only catching
     * pile-ups, which is the volume-semantics change P1-5 must not make. */
    set_knee_pct(DRUM_KNEE_PCT);
    CHECK(DRUM_KNEE_PCT > 0 && DRUM_KNEE_PCT <= 100);
    CHECK(knee > (int)((long)DRUM_CEIL * 110 / 127));
    CHECK(trim_pct == 100);
    /* One voice at default volume must pass through untouched. */
    memset(mix, 0, sizeof(mix));
    mix[0] = (int32_t)((long)DRUM_CEIL * 110 / 127);
    shape_frame(mix, NULL, NULL);
    CHECK(mix[0] == (int32_t)((long)DRUM_CEIL * 110 / 127));
    /* Two of them must not be clipped, and must still be louder than one. */
    memset(mix, 0, sizeof(mix));
    mix[0] = 2 * (int32_t)((long)DRUM_CEIL * 110 / 127);
    shape_frame(mix, NULL, NULL);
    CHECK(mix[0] <= DRUM_CEIL && mix[0] > (int32_t)((long)DRUM_CEIL * 110 / 127));

    /* --- knee percent -> samples, and the knobs' bounds ------------------ */
    set_knee_pct(80);
    CHECK(knee_pct == 80);
    CHECK(knee == (int)((long)DRUM_CEIL * 80 / 100));
    set_knee_pct(100);
    CHECK(knee == DRUM_CEIL);          /* the "limiter off" corner */
    set_knee_pct(-5);
    CHECK(knee_pct == 0 && knee == 0); /* out of range clamps, never wraps */
    set_knee_pct(80);

    /* --- env_pct: a garbage value keeps the default, it is not atoi()'s 0 - */
    putenv("E1_DRUM_KNEE=");
    CHECK(env_pct("E1_DRUM_KNEE", 80, 0, 100) == 80);
    putenv("E1_DRUM_KNEE=x7");
    CHECK(env_pct("E1_DRUM_KNEE", 80, 0, 100) == 80);
    putenv("E1_DRUM_KNEE=33");
    CHECK(env_pct("E1_DRUM_KNEE", 80, 0, 100) == 33);
    putenv("E1_DRUM_TRIM=999");
    CHECK(env_pct("E1_DRUM_TRIM", 100, TRIM_MIN, TRIM_MAX) == TRIM_MAX);
    putenv("E1_DRUM_TRIM=10");
    CHECK(env_pct("E1_DRUM_TRIM", 100, TRIM_MIN, TRIM_MAX) == TRIM_MIN);
    unsetenv("E1_DRUM_TRIM");           /* unset -> default, i.e. unity gain */
    CHECK(env_pct("E1_DRUM_TRIM", 100, TRIM_MIN, TRIM_MAX) == 100);

    /* --- the curve: monotonic, never above the ceiling, never louder ------ */
    prev = 0;
    for (m = knee; m < 300000; m += 997) {
        int s = shape_above(m);
        CHECK(s >= knee && s < DRUM_CEIL);
        CHECK(s <= m);                  /* shaping only ever pulls down */
        CHECK(s >= prev);               /* monotonic: no folding, no pumping */
        prev = s;
    }
    CHECK(shape_above(knee) == knee);   /* continuous at the knee */
    CHECK(shape_above(knee + 1) >= knee && shape_above(knee + 1) <= knee + 1);
    CHECK(shape_above(1000000) < DRUM_CEIL);
    CHECK(shape_above(2000000000L) < DRUM_CEIL);
    /* Limiter off must reproduce the hard clamp, not a soft curve. */
    set_knee_pct(100);
    CHECK(shape_above(DRUM_CEIL + 500) == DRUM_CEIL);
    set_knee_pct(80);

    /* --- below the knee: bit-identical, including the knee itself --------- */
    for (i = 0; i < FRAMES * 2; i++)
        mix[i] = (int32_t)(((i * 7919) % (2 * knee + 1)) - knee);
    memcpy(keep, mix, sizeof(mix));
    shape_frame(mix, NULL, NULL);
    CHECK(memcmp(keep, mix, sizeof(mix)) == 0);

    /* --- above the knee: every sample lands inside int16 ------------------ */
    {
        int peak_in = 0;
        unsigned long shaped = 0;
        for (i = 0; i < FRAMES * 2; i++)
            mix[i] = (i % 3 == 0) ? 60000 : -50000;
        shape_frame(mix, &peak_in, &shaped);
        CHECK(peak_in == 60000);        /* the page can see the demand */
        CHECK(shaped == FRAMES);        /* one count per pair, not per channel */
        for (i = 0; i < FRAMES * 2; i++) {
            CHECK(mix[i] <= DRUM_CEIL && mix[i] >= -DRUM_CEIL);
            if (i % 3 == 0) CHECK(mix[i] > 0); else CHECK(mix[i] < 0);
        }
    }

    /* --- linked stereo: a hard-panned hit must not drift to the centre ---- */
    memset(mix, 0, sizeof(mix));
    mix[0] = 30000;   /* left loud   */
    mix[1] = 15000;   /* right half  -> ratio 2:1 is the pan */
    shape_frame(mix, NULL, NULL);
    CHECK(mix[0] == shape_above(30000));
    CHECK(mix[0] > knee && mix[0] < 30000);
    /* 2*right must still equal left to within one LSB. */
    CHECK(2 * mix[1] <= mix[0] && 2 * mix[1] + 1 >= mix[0]);

    /* --- extremes do not overflow or divide by zero ----------------------- */
    memset(mix, 0, sizeof(mix));
    mix[0] = INT32_MIN;
    mix[1] = INT32_MAX;
    shape_frame(mix, NULL, NULL);
    CHECK(mix[0] <= 0 && mix[0] >= -DRUM_CEIL);
    CHECK(mix[1] >= 0 && mix[1] <= DRUM_CEIL);
    set_knee_pct(0);                    /* knee == 0: the hardest curve */
    memset(mix, 0, sizeof(mix));
    mix[0] = 1;
    shape_frame(mix, NULL, NULL);
    CHECK(mix[0] >= 0 && mix[0] < DRUM_CEIL);
    set_knee_pct(80);
}

int main(int argc, char **argv)
{
    char tmpl[256];
    char *dir;
    const char *tmp = getenv("TMPDIR");
    /* Optional selector: run one group only (wav_valid, wav_wrap, wav_oob,
     * key, cmd).  Useful to show which specific defect a build still has. */
    const char *only = argc > 1 ? argv[1] : "";
    snprintf(tmpl, sizeof(tmpl), "%s/drumd-units-XXXXXX",
             (tmp && *tmp) ? tmp : "/tmp");
    dir = mkdtemp(tmpl);
    if (!dir) { printf("FAIL mkdtemp\n"); return 1; }

    if (!*only || !strcmp(only, "wav_valid")) test_wav_valid(dir);
    if (!*only || !strcmp(only, "wav_wrap")) test_wav_chunk_wrap(dir);
    if (!*only || !strcmp(only, "wav_oob")) test_wav_chunk_oob(dir);
    if (!*only || !strcmp(only, "key")) test_key_bounds();
    if (!*only || !strcmp(only, "cmd")) test_cmd_learn_and_map(dir);
    if (!*only || !strcmp(only, "limiter")) test_limiter();

    printf("%d checks, %d failures\n", checks, failures);
    return failures ? 1 : 0;
}