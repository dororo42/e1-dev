/*
 * e1qr - print a QR code for a URL on the E1 terminal.
 *
 * Build: aarch64-linux-gnu-gcc (see build-e1qr.sh)
 * Depends on Nayuki's QR Code generator (MIT), qrcodegen.c/.h.
 *
 * usage: e1qr [-o out.pbm] [-b border] [-v ver] [-m mask] TEXT
 *
 * -o writes a plain PBM (P1) for machine verification.
 * -b sets the quiet-zone border in modules for the PBM (default 4; the
 *    launcher asks for 1 so the on-screen code gets the largest modules).
 * Terminal output uses half blocks with an explicit white background so the
 * symbol stays scannable on dark themes.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "qrcodegen.h"

static void put_pbm(const char *path, const uint8_t *qr, int border)
{
    int size = qrcodegen_getSize(qr);
    int dim = size + border * 2;
    int x, y;
    FILE *f = fopen(path, "w");
    if (!f) { perror(path); return; }
    fprintf(f, "P1\n%d %d\n", dim, dim);
    for (y = 0; y < dim; y++) {
        for (x = 0; x < dim; x++) {
            int mx = x - border, my = y - border;
            int dark = (mx >= 0 && my >= 0 && mx < size && my < size)
                       ? qrcodegen_getModule(qr, mx, my) : 0;
            fputc(dark ? '1' : '0', f);
            if (x + 1 < dim) fputc(' ', f);
        }
        fputc('\n', f);
    }
    fclose(f);
}

static void put_term(const uint8_t *qr, int border)
{
    int size = qrcodegen_getSize(qr);
    int dim = size + border * 2;
    int x, y;
    /* black foreground on bright white background */
    printf("\033[30;107m");
    for (y = 0; y < dim; y += 2) {
        for (x = 0; x < dim; x++) {
            int t = 0, b = 0;
            int mx = x - border, my = y - border;
            if (mx >= 0 && my >= 0 && mx < size && my < size)
                t = qrcodegen_getModule(qr, mx, my);
            if (mx >= 0 && my + 1 >= 0 && mx < size && my + 1 < size)
                b = qrcodegen_getModule(qr, mx, my + 1);
            if (t && b) fputs("\u2588", stdout);       /* full block */
            else if (t)  fputs("\u2580", stdout);      /* upper half */
            else if (b)  fputs("\u2584", stdout);      /* lower half */
            else         fputc(' ', stdout);
        }
        fputs("\033[0m\n\033[30;107m", stdout);
    }
    printf("\033[0m");
}

int main(int argc, char **argv)
{
    const char *text = NULL;
    const char *out = NULL;
    int i;
    int minv = 1, maxv = qrcodegen_VERSION_MAX, mask = qrcodegen_Mask_AUTO;
    int border = 4;
    uint8_t *temp, *qr;
    int ok;

    for (i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "-o") && i + 1 < argc) out = argv[++i];
        else if (!strcmp(argv[i], "-b") && i + 1 < argc) { border = atoi(argv[++i]); }
        else if (!strcmp(argv[i], "-v") && i + 1 < argc) { minv = maxv = atoi(argv[++i]); }
        else if (!strcmp(argv[i], "-m") && i + 1 < argc) { mask = atoi(argv[++i]); }
        else if (!text) text = argv[i];
        else { fprintf(stderr, "usage: %s [-o out.pbm] [-b border] [-v ver] [-m mask] TEXT\n", argv[0]); return 2; }
    }
    if (!text) { fprintf(stderr, "usage: %s [-o out.pbm] [-b border] [-v ver] [-m mask] TEXT\n", argv[0]); return 2; }
    if (minv < 1 || maxv > qrcodegen_VERSION_MAX || minv > maxv) return 2;
    if (mask < -1 || mask > 7) return 2;
    if (border < 0 || border > 16) return 2;

    temp = malloc(qrcodegen_BUFFER_LEN_MAX);
    qr = malloc(qrcodegen_BUFFER_LEN_MAX);
    if (!temp || !qr) { fprintf(stderr, "oom\n"); return 1; }

    ok = qrcodegen_encodeText(text, temp, qr, qrcodegen_Ecc_MEDIUM,
                              minv, maxv, (enum qrcodegen_Mask)mask, true);
    if (!ok) { fprintf(stderr, "text too long\n"); return 1; }

    if (out) put_pbm(out, qr, border);
    put_term(qr, 4);
    return 0;
}
