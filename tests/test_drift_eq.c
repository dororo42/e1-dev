/* DSP stability regression for driftd EQ: compile driftd.c with main renamed
 * and drive the exact 3-band biquad chain used by audio_thread().  Fails if
 * the shelf coefficients produce NaN/Inf or blow past full scale. */
#include <math.h>
#include <stdio.h>
#include "driftd.c"
#undef main

int main(void)
{
    /* Regression: upstream 48 kHz MONO MP3s must decode into stereo-strided
     * PCM with no alternating zero blocks (~23 Hz pulse train). */
    {
        static const VarDef v = { "mono", "MONO", 0, 0 };
        static const SoundDef sd = { "monotest", "Mono Test", "mono", 1, 1.0f, &v, 1, "mono" };
        char raw[640];
        int16_t *pcm;
        long frames;
        int k, alt = 0;
        snprintf(g_cache_dir_env, sizeof g_cache_dir_env, "%s", "/tmp/dc-mono");
        snprintf(g_audio_dir_env, sizeof g_audio_dir_env, "%s", "tests/fixtures/drift-audio");
        mkdir("/tmp/dc-mono", 0755);
        unlink("/tmp/dc-mono/monotest_0.s16");
        if (!decode_segment(&sd, 0)) { fprintf(stderr, "mono decode failed\n"); return 1; }
        snprintf(raw, sizeof raw, "/tmp/dc-mono/monotest_0.s16");
        frames = cache_frame_count(raw);
        pcm = malloc((size_t)frames * 4);
        { FILE *f = fopen(raw, "rb"); if (fread(pcm, 4, (size_t)frames, f) != (size_t)frames) return 1; fclose(f); }
        for (k = 0; k + 1024 < frames; k += 1024) {
            double e0 = 0, e1 = 0;
            int j;
            for (j = 0; j < 1024; j++) { e0 += pcm[(k + j) * 2] * 1.0; e1 += pcm[(k + 1024 + j) * 2] * 1.0; }
            if (e0 > 100000 && fabs(e1) < 1000) alt++;
        }
        free(pcm);
        if (alt > 0) { fprintf(stderr, "mono decode has %d silent blocks\n", alt); return 1; }
    }

    int i, b, bad = 0;
    float peak = 0;
    double in[3];
    g_eq[0] = 4; g_eq[1] = 0; g_eq[2] = -3;   /* SPEAKER factory curve */
    eq_recalc();
    in[0] = 4.0; in[1] = 0.0; in[2] = -3.0;
    for (i = 0; i < 3; i++) {
        float b0, b1, b2, a1, a2;
        eq_coeffs(&b0, &b1, &b2, &a1, &a2, i);
        if (!isfinite(b0) || !isfinite(b1) || !isfinite(b2) ||
            !isfinite(a1) || !isfinite(a2) || fabs(a2) >= 1.0f) {
            fprintf(stderr, "band %d unstable/unfinite coeffs a2=%g\n", i, a2);
            bad = 1;
        }
    }
    for (i = 0; i < SR * 2; i++) {
        float x = 8000.0f * sinf(2.0f * (float)M_PI * 440.0f * i / SR);
        for (b = 0; b < 3; b++)
            x = bq(x, g_bqc[b][0], g_bqc[b][1], g_bqc[b][2],
                   g_bqc[b][3], g_bqc[b][4], &g_bq[b][0]);
        if (!isfinite(x)) { bad = 1; break; }
        if (fabsf(x) > peak) peak = fabsf(x);
    }
    printf("eq_peak=%.1f bad=%d\n", peak, bad);
    return bad || peak > 32767.0f;
}
