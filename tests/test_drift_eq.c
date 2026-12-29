/* DSP stability regression for driftd EQ: compile driftd.c with main renamed
 * and drive the exact 3-band biquad chain used by audio_thread().  Fails if
 * the shelf coefficients produce NaN/Inf or blow past full scale. */
#include <math.h>
#include <stdio.h>
#include "driftd.c"
#undef main

int main(void)
{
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
