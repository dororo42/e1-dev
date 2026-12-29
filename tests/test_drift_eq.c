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
    lp_recalc();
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
    /* Verify the 5 kHz post-LPF actually rolls off 10 kHz harshness. */
    {
        double e1k = 0, e10k = 0;
        for (i = 0; i < SR / 2; i++) {
            float f = (i < SR / 4) ? 1000.0f : 10000.0f;
            float x = 8000.0f * sinf(2.0f * (float)M_PI * f * i / SR);
            float y = bq(x, g_lpc[0], g_lpc[1], g_lpc[2], g_lpc[3], g_lpc[4], &g_lp[0]);
            if (i < SR / 4) e1k += y * y; else e10k += y * y;
        }
        if (!(e10k < e1k * 0.1)) { fprintf(stderr, "LPF did not attenuate 10k: %.0f vs %.0f\n", e10k, e1k); bad = 1; }
    }
    printf("eq_peak=%.1f bad=%d\n", peak, bad);
    return bad || peak > 32767.0f;
}
