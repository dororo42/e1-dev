/* shim_isoc23.c -- link shim for the E1 cross build.  Not compiled on the
 * device; see tools/build-all.sh.
 *
 * The E1 runs glibc 2.26.  The build host's cross headers are glibc >= 2.38,
 * where defining _GNU_SOURCE also turns on the ISO C23 feature set
 * (features.h: `#ifdef _GNU_SOURCE` -> `#define _ISOC23_SOURCE 1`), and
 * stdlib.h/stdio.h then redirect the classic entry points to C23 variants:
 *
 *     strtol   -> __isoc23_strtol      sscanf  -> __isoc23_sscanf
 *     strtoul  -> __isoc23_strtoul     fscanf  -> __isoc23_fscanf
 *     strtoll  -> __isoc23_strtoll     scanf   -> __isoc23_scanf
 *     strtoull -> __isoc23_strtoull    v*scanf -> __isoc23_v*scanf
 *
 * -std=gnu11 does not help: the redirect is keyed on the feature-test macro,
 * not on __STDC_VERSION__, and every program in this tree defines _GNU_SOURCE,
 * so a plain cross link dies with "undefined reference to `__isoc23_strtol'"
 * against the device libc.  (Observed on 2026-12-10 after the host's
 * aarch64-linux-gnu-gcc moved to 15.2 / glibc 2.41 headers; the same sources
 * built clean in December 2026 with the older package.)
 *
 * This shim is deliberately NOT built with _GNU_SOURCE -- without it the
 * headers keep the old names, so the file can bind them -- and every plain name
 * below is pinned with __asm__ anyway, because writing `strtol` in a source file
 * that does define _GNU_SOURCE would bind to the redirected symbol and the shim
 * would recurse into itself.  The variadic entry points have to be rebuilt on
 * the v* variants: a C function cannot forward an unnamed `...`.
 *
 * What changes semantically: the C23 variants accept a "0b"/"0B" binary prefix
 * in base 0 (and, for the scanf family, the %b conversion).  Every number this
 * project parses arrives from its own grammar -- pad indices, velocities,
 * vol 0-127, note:N / cc:N, TTLs, ports, the /proc/net/tcp hex fields -- and
 * none of it uses a binary literal, so forwarding to the 2.26 functions is
 * exact for every input the engines can actually see.  If a parser ever starts
 * accepting user-typed "0b...", fix the shim instead of relying on this note.
 */
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>

extern long int real_strtol(const char *, char **, int) __asm__("strtol");
extern unsigned long int real_strtoul(const char *, char **, int)
    __asm__("strtoul");
extern long long int real_strtoll(const char *, char **, int)
    __asm__("strtoll");
extern unsigned long long int real_strtoull(const char *, char **, int)
    __asm__("strtoull");
extern int real_vsscanf(const char *, const char *, va_list) __asm__("vsscanf");
extern int real_vfscanf(FILE *, const char *, va_list) __asm__("vfscanf");
extern int real_vscanf(const char *, va_list) __asm__("vscanf");

long int __isoc23_strtol(const char *n, char **e, int b)
{
    return real_strtol(n, e, b);
}

unsigned long int __isoc23_strtoul(const char *n, char **e, int b)
{
    return real_strtoul(n, e, b);
}

long long int __isoc23_strtoll(const char *n, char **e, int b)
{
    return real_strtoll(n, e, b);
}

unsigned long long int __isoc23_strtoull(const char *n, char **e, int b)
{
    return real_strtoull(n, e, b);
}

int __isoc23_vsscanf(const char *s, const char *f, va_list ap)
{
    return real_vsscanf(s, f, ap);
}

int __isoc23_vfscanf(FILE *fp, const char *f, va_list ap)
{
    return real_vfscanf(fp, f, ap);
}

int __isoc23_vscanf(const char *f, va_list ap)
{
    return real_vscanf(f, ap);
}

int __isoc23_sscanf(const char *s, const char *fmt, ...)
{
    va_list ap;
    int r;
    va_start(ap, fmt);
    r = real_vsscanf(s, fmt, ap);
    va_end(ap);
    return r;
}

int __isoc23_fscanf(FILE *fp, const char *fmt, ...)
{
    va_list ap;
    int r;
    va_start(ap, fmt);
    r = real_vfscanf(fp, fmt, ap);
    va_end(ap);
    return r;
}

int __isoc23_scanf(const char *fmt, ...)
{
    va_list ap;
    int r;
    va_start(ap, fmt);
    r = real_vscanf(fmt, ap);
    va_end(ap);
    return r;
}
