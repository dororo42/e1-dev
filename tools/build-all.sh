#!/bin/bash
# tools/build-all.sh -- cross-build every E1 binary from a clean checkout.
#
# Why this file exists (P2-2).  Until now the recipe for each binary lived in a
# handoff note plus whatever was in /tmp on one machine, and the consequence
# showed up twice while this repo was being reviewed:
#
#   * e1rs: the note in docs/handoff.md says to build with a pinned toolchain and
#     a Xenial sysroot under /tmp/e1rust.  That directory is gone, and today only
#     one of the four installed rustup toolchains (1.96.1) still carries the
#     aarch64-unknown-linux-gnu std.  A dynamic Rust build also needs
#     GLIBC_2.34, which the device (glibc 2.26) cannot satisfy, so the only
#     shippable artifact is the crt-static one.
#   * drumd: the recorded command no longer links.  The cross gcc is 15.2 with
#     glibc 2.4x headers, and features.h defines _ISOC23_SOURCE under
#     _GNU_SOURCE, so strtol/sscanf are redirected to __isoc23_* names that
#     glibc 2.26 does not have.  -std=gnu11 does not help: the redirect is
#     driven by the feature macros, not by __STDC_VERSION__.  Worse, gcc searches
#     /usr/aarch64-linux-gnu/include BEFORE --sysroot, so the host headers win and
#     the binary silently demands GLIBC_2.34/2.38 at run time.  The recipe below
#     therefore builds drumd with -nostdinc plus an explicit include order that
#     puts the pinned Xenial glibc 2.24 headers first; with the right headers in
#     place no shim is needed (tools/shim_isoc23.c remains only as a fallback for
#     building against host headers).
#
# So this script is a recipe *and* a gate: every artifact is checked for machine,
# linkage, glibc symbol ceiling, the C23 redirects and the stack protector before
# it is reported as built.  A target that cannot be built here fails loudly with
# the reason instead of quietly producing an artifact that will not run.  The
# sysroot is gated too: the earlier draft of this script used a rootfs extract
# whose libc was glibc 2.38, which produced a drumd that linked cleanly and would
# not have started on the device.
#
# Usage
#   tools/build-all.sh [options] [target ...]      targets: drumd e1ftpd e1webd
#                                                  e1qr e1rs  (default: all)
#   tools/build-all.sh --list
#
# Options
#   --out DIR        artifact directory (default: build/aarch64 under the repo)
#   --e1sysroot DIR  assembled E1 sysroot (default: $OUT/sysroot-e1)
#   --oldcrt DIR     unpacked libc6-dev 2.24 tree (default: detected)
#   --devlib DIR     directory holding the device's libc-2.26.so, libpthread,
#                    libm/rt/dl, ld-2.26.so and libasound.so.2.0.0
#   --sysroot DIR    prebuilt aarch64 root to use as-is instead of assembling one
#   --qrcodegen DIR  directory with qrcodegen.c/.h (default: third_party/qrcodegen)
#   --toolchain VER  rustup toolchain for e1rs (default: 1.96.1)
#   --keep-going     build the remaining targets after one fails
#                    (any failure still exits non-zero; the summary lists which
#                     target failed and whether an artifact survived the gates)
#
# Reproducible environment: tools/Dockerfile pins the same toolchain versions and
# the same glibc-2.24 dev package, so the result does not depend on what the
# design host happens to have installed.
#   docker build -t e1-builder -f tools/Dockerfile .
#   docker run --rm -v "$PWD":/src -w /src e1-builder tools/build-all.sh
#
# Deliberately not `set -e`: every build_* function returns the gate result, and
# the driver needs to see a failing gate without the shell exiting mid-summary.
# `set -u` and `set -o pipefail` are on so an unset variable or a swallowed pipe
# error cannot silently widen what a green run claims to prove.
set -u
set -o pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd)
OUT=${E1_BUILD_OUT:-$REPO/build/aarch64}
SYSROOT=${E1_SYSROOT:-}
E1SYS=${E1_E1SYSROOT:-$OUT/sysroot-e1}
OLDCRT=${E1_OLDCRT_DIR:-}
DEVLIB=${E1_DEVLIB:-}
QRDIR=${E1_QRCODEGEN_DIR:-$REPO/third_party/qrcodegen}
RUST_TC=${E1_RUST_TOOLCHAIN:-1.96.1}
RUST_TARGET=aarch64-unknown-linux-gnu
CC=${E1_CC:-aarch64-linux-gnu-gcc}
CEILING=${E1_GLIBC_CEILING:-2.26}
KEEP_GOING=0
TARGETS=

# The device is RK3308 / aarch64 / kernel 4.4 / glibc 2.26.  non-PIE and no stack
# protector match how the deployed binaries were built; changing either changes
# the artifact the field rollback notes describe.
CFLAGS_COMMON="-O2 -std=gnu11 -no-pie -fno-stack-protector -Wall -Wextra -D_GNU_SOURCE"

say() { printf '%s\n' "$*"; }
err() { printf 'FAIL %s\n' "$*" >&2; }

usage_targets() {
    cat <<'EOF'
drumd    drum/drumd.c              dynamic, links libasound (the sound card)
e1ftpd   e1web/e1ftpd.c            static FTP server
e1webd   e1web/e1webd.c            static WebDAV server
e1qr     e1web/e1qr.c              static QR printer, needs qrcodegen (vendored)
e1rs     experiments/e1rs          static Rust server (http/websocket/midi bridge)
EOF
}

# ---------------------------------------------------------------- gate helpers
gate_machine() { # gate_machine BIN
    readelf -h "$1" 2>/dev/null | grep -q 'Machine:.*AArch64' \
        || { err "$1 is not AArch64"; return 1; }
}

# Static artifacts must carry no dynamic section at all: on the device the only
# guarantee that a binary runs is that nothing has to be resolved at exec time.
gate_static() { # gate_static BIN
    if readelf -d "$1" 2>/dev/null | grep -q 'NEEDED'; then
        err "$1 is not static (NEEDED entries present)"
        readelf -d "$1" | grep NEEDED >&2
        return 1
    fi
}

# Dynamic artifacts are checked twice: only the libraries the device actually has
# may be named, and no symbol may demand a glibc newer than the device's.
gate_needed_subset() { # gate_needed_subset BIN "libasound.so.2 libpthread.so.0 libc.so.6"
    local n allowed
    for n in $(readelf -d "$1" 2>/dev/null | grep '(NEEDED)' \
               | sed 's/.*\[\(.*\)\]/\1/'); do
        allowed=0
        for a in $2; do
            [ "$n" = "$a" ] && allowed=1
        done
        [ "$allowed" = 1 ] || { err "$1 needs $n, which is not in the allowed set"; return 1; }
    done
    say "  NEEDED: $(readelf -d "$1" 2>/dev/null | grep '(NEEDED)' | sed 's/.*\[\(.*\)\]/\1/' | tr '\n' ' ')"
}

# Only undefined (*UND*) rows matter: they are the symbols the runtime has to
# provide.  Counting defined ones would report a version the artifact carries
# internally (a static build embeds glibc's own objects) as a demand, which is
# how the first draft of this gate rejected a binary that ran fine.
und_glibc_versions() { # und_glibc_versions BIN
    objdump -T "$1" 2>/dev/null | grep UND | grep -o 'GLIBC_[0-9.]*' | sed 's/GLIBC_//'
}

und_matching() { # und_matching BIN pattern
    objdump -T "$1" 2>/dev/null | grep UND | grep -c "$2"
}

gate_glibc_ceiling() { # gate_glibc_ceiling BIN
    local maxv
    maxv=$(und_glibc_versions "$1" | sort -V | tail -1)
    [ -n "$maxv" ] || { say "  glibc symbols: none demanded (static)"; return 0; }
    if [ "$(printf '%s\n%s\n' "$maxv" "$CEILING" | sort -V | head -1)" != "$maxv" ]; then
        err "$1 demands GLIBC_$maxv but the device has $CEILING"
        objdump -T "$1" | grep UND | grep "GLIBC_$maxv" | sed 's/^/    /' >&2
        return 1
    fi
    say "  glibc ceiling: GLIBC_$maxv <= $CEILING"
    say "  glibc demanded: $(und_glibc_versions "$1" | sort -V | uniq -c | tr '\n' ' ')"
}

# __isoc23_* references mean the binary was linked against glibc 2.34+ names and
# will not resolve on 2.26; __stack_chk_fail means it was built with the protector
# on, which the deployed binaries are not.
gate_no_c23_redirects() { # gate_no_c23_redirects BIN
    local c
    c=$(und_matching "$1" '__isoc23')
    [ "$c" = 0 ] || { err "$1 still has $c __isoc23_* symbol reference(s)"; return 1; }
}

gate_no_stack_chk() { # gate_no_stack_chk BIN
    local c
    c=$(und_matching "$1" '__stack_chk')
    [ "$c" = 0 ] || { err "$1 references __stack_chk_* ($c)"; return 1; }
}

# The deployed binaries are non-PIE; PIE changes the relocation model and, with it,
# whether the artifact matches what the field rollback notes describe.
gate_non_pie() { # gate_non_pie BIN
    local t
    t=$(readelf -h "$1" 2>/dev/null | awk '/Type:/ {print $2}')
    [ "$t" = EXEC ] || { err "$1 is $t, expected EXEC (non-PIE)"; return 1; }
}

# Compile-time assertion that the headers really are the pinned ones.  A negative
# array size is an error, so this fails the build rather than trusting a path.
gate_headers_pinned() { # gate_headers_pinned INCFLAGS...
    local probe="$OUT/.hdr-probe.c" rc ci
    ci=$(printf '%s' "$CEILING" | awk -F. '{printf "%d%02d", $1, $2}')
    printf '#include <features.h>\n#include <stddef.h>\nint e1_hdr_at_most_ceiling[%s - (__GLIBC__ * 100 + __GLIBC_MINOR__) + 1];\nint e1_hdr_at_least_220[(__GLIBC__ * 100 + __GLIBC_MINOR__) - 220 + 1];\n' "$ci" >"$probe"
    "$CC" -std=gnu11 -D_GNU_SOURCE -c "$@" -o "$OUT/.hdr-probe.o" "$probe" 2>"$OUT/.hdr-probe.err"
    rc=$?
    if [ "$rc" != 0 ]; then
        err "the include order does not resolve to glibc 2.20..$CEILING headers:"
        sed -n '1,4p' "$OUT/.hdr-probe.err" | sed 's/^/    /' >&2
        rm -f "$probe" "$OUT/.hdr-probe.o"
        return 1
    fi
    rm -f "$probe" "$OUT/.hdr-probe.o" "$OUT/.hdr-probe.err"
    say "  headers: glibc 2.20..$CEILING confirmed by compile"
}

gates() { # gates BIN static|dynamic [allowed-libs]
    local bin=$1 mode=$2 libs=${3:-}
    gate_machine "$bin" || return 1
    gate_non_pie "$bin" || return 1
    if [ "$mode" = static ]; then
        gate_static "$bin" || return 1
    else
        gate_needed_subset "$bin" "$libs" || return 1
    fi
    gate_no_c23_redirects "$bin" || return 1
    gate_no_stack_chk "$bin" || return 1
    gate_glibc_ceiling "$bin" || return 1
}

# ------------------------------------------------------------------ the sysroot
# The E1 sysroot is not a downloadable image.  The device keeps glibc in a flat
# /lib (there is no /lib/aarch64-linux-gnu on it) and libasound in /usr/lib, so the
# Debian-style layout of any generic rootfs extract is wrong for it, and a rootfs
# that merely *looks* right can carry a glibc far newer than the device's.  Two
# pinned inputs make the real thing:
#
#   oldcrt   the unpacked Ubuntu Xenial libc6-dev 2.24-9ubuntu2.2 (headers, the
#            crt objects and the *_nonshared.a archives).  The .deb is the anchor;
#            unpack it with: dpkg-deb -x libc6-dev_2.24-9ubuntu2.2_arm64.deb root
#   devlib   the runtime libraries pulled off the E1 itself:
#            /lib/libc-2.26.so /lib/libpthread-2.26.so /lib/libm-2.26.so
#            /lib/librt-2.26.so /lib/libdl-2.26.so /lib/ld-2.26.so
#            /usr/lib/libasound.so.2.0.0
#
# Everything is copied, never symlinked: `cp -f src dst` follows an existing
# symlink in dst and writes through to the tree it points at, which once replaced
# the linker scripts inside the reference oldcrt extract.  Use rm -f first.
detect_oldcrt() {
    [ -n "$OLDCRT" ] && { printf '%s' "$OLDCRT"; return 0; }
    for c in "$HOME/e1-oldcrt/root" /home/doro/vmpc-spike/oldcrt/root \
             "$REPO/build/oldcrt/root" /usr/local/e1-oldcrt/root; do
        if [ -f "$c/usr/include/features.h" ] \
           && [ -f "$c/usr/lib/aarch64-linux-gnu/crt1.o" ]; then
            printf '%s' "$c"
            return 0
        fi
    done
    return 1
}

detect_devlib() {
    [ -n "$DEVLIB" ] && { printf '%s' "$DEVLIB"; return 0; }
    for c in "$OUT/devlibs" "$HOME/e1-devlibs" /home/doro/tmp/e1devlibs \
             "$REPO/build/devlibs"; do
        if [ -f "$c/libc-2.26.so" ] || [ -f "$c/libc.so.6" ]; then
            printf '%s' "$c"
            return 0
        fi
    done
    return 1
}

# dev_pick DIR STEM -- the device files keep their versioned names (libc-2.26.so),
# a rebuilt tree may already use the SONAME (libc.so.6), so try both.
dev_pick() {
    [ -f "$1/$2" ] && { printf '%s' "$1/$2"; return 0; }
    for c in "$1/$2"*; do
        [ -f "$c" ] && { printf '%s' "$c"; return 0; }
    done
    return 1
}

# gate_sysroot_libc: here the *defined* rows are what matters -- they say which
# glibc this root can satisfy.  This is the gate that catches a rootfs extract that
# looks right by path but carries a glibc newer than the device's.
gate_sysroot_libc() { # gate_sysroot_libc SYSROOT
    local libc maxv c
    libc=
    for c in "$1/lib/libc.so.6" "$1/lib/libc-*.so" "$1/usr/lib/aarch64-linux-gnu/libc.so.6"; do
        [ -f "$c" ] && { libc=$c; break; }
    done
    [ -n "$libc" ] || { err "sysroot $1 has no libc.so.6"; return 1; }
    maxv=$(objdump -T "$libc" 2>/dev/null | grep -o 'GLIBC_[0-9.]*' | sed 's/GLIBC_//' \
        | sort -V | tail -1)
    [ -n "$maxv" ] || { err "cannot read glibc versions from $libc"; return 1; }
    if [ "$(printf '%s\n%s\n' "$maxv" "$CEILING" | sort -V | head -1)" != "$maxv" ]; then
        err "sysroot libc $libc is glibc $maxv, newer than the device's $CEILING"
        return 1
    fi
    say "  sysroot libc: $libc offers up to GLIBC_$maxv"
}

# Hash every real input that feeds the assembled sysroot, including selected
# candidate paths and copied header trees, so no input change can reuse a stale
# stamp.  A recipe bump also invalidates old caches.
sysroot_input_digest() { # sysroot_input_digest CRT DEV -> stamp
    local crt=$1 dev=$2 pair f src d c manifest
    manifest=${TMPDIR:-/tmp}/e1-sysroot-inputs.$$
    {
        printf 'recipe=v2\ncrt=%s\ndev=%s\n' "$crt" "$dev"
        for pair in "libc.so.6:libc" "libpthread.so.0:libpthread" "libm.so.6:libm" \
                    "librt.so.1:librt" "libdl.so.2:libdl" \
                    "ld-linux-aarch64.so.1:ld-"; do
            f=$(dev_pick "$dev" "${pair#*:}") || return 1
            printf 'devlib %s -> ' "${pair#*:}"
            sha256sum "$f"
        done
        f=$(dev_pick "$dev" libasound) || return 1
        printf 'devlib libasound -> '
        sha256sum "$f"
        for f in crt1.o crti.o crtn.o libc_nonshared.a libpthread_nonshared.a; do
            src="$crt/usr/lib/aarch64-linux-gnu/$f"
            [ -f "$src" ] || src="$crt/usr/lib/$f"
            [ -f "$src" ] || return 1
            printf 'crtobj %s -> ' "$f"
            sha256sum "$src"
        done
        find "$crt/usr/include" -type f 2>/dev/null | sort | while IFS= read -r f; do
            printf 'crthdr %s ' "${f#"$crt/"}"
            sha256sum "$f"
        done
        for d in alsa linux asm asm-generic; do
            src=""
            for c in "$crt/usr/include/$d" /usr/include/$d \
                     /usr/aarch64-linux-gnu/include/$d; do
                [ -e "$c" ] && { src=$c; break; }
            done
            [ -n "$src" ] || return 1
            printf 'hdrdir %s -> %s\n' "$d" "$src"
            find "$src" -type f 2>/dev/null | sort | while IFS= read -r f; do
                printf 'hdrfile %s ' "$f"
                sha256sum "$f"
            done
        done
    } >"$manifest" || { rm -f "$manifest"; return 1; }
    sha256sum "$manifest" | cut -d' ' -f1
    rm -f "$manifest"
}

prepare_sysroot() {
    if [ -n "$SYSROOT" ]; then
        say "drumd: using the supplied root as-is: $SYSROOT"
        gate_sysroot_libc "$SYSROOT" || return 1
        E1SYS="$SYSROOT"
        return 0
    fi
    local crt dev stamp src f d c pair tmp
    crt=$(detect_oldcrt) || {
        err "drumd: no unpacked libc6-dev 2.24 tree found.  Pass --oldcrt DIR, or
     unpack the pinned deb:
       mkdir -p build/oldcrt
       dpkg-deb -x libc6-dev_2.24-9ubuntu2.2_arm64.deb build/oldcrt
     tools/Dockerfile downloads and unpacks it automatically."
        return 1
    }
    dev=$(detect_devlib) || {
        err "drumd: the device's own runtime libraries are needed (any rootfs
     extract with a newer glibc will produce a binary that will not start).
     Pull them once from the E1:
       adb -s <serial> pull /lib/libc-2.26.so /lib/libpthread-2.26.so \\
           /lib/libm-2.26.so /lib/librt-2.26.so /lib/libdl-2.26.so \\
           /lib/ld-2.26.so /usr/lib/libasound.so.2.0.0 <devlib>/
     then pass --devlib <devlib> or set E1_DEVLIB."
        return 1
    }
    stamp=$(sysroot_input_digest "$crt" "$dev") || return 1
    [ -n "$stamp" ] || { err "drumd: empty sysroot input digest"; return 1; }
    if [ -f "$E1SYS/.stamp" ] && [ "$(cat "$E1SYS/.stamp" 2>/dev/null)" = "$stamp" ]; then
        say "drumd: reusing $E1SYS (inputs unchanged)"
        gate_sysroot_libc "$E1SYS" || return 1
        return 0
    fi
    say "drumd: assembling sysroot $E1SYS from oldcrt=$crt devlib=$dev"
    local tmp="$E1SYS.build.$$"
    rm -rf "$tmp"
    mkdir -p "$tmp/lib" "$tmp/usr/lib" "$tmp/usr/include" || return 1
    local pair f
    for pair in "libc.so.6:libc" "libpthread.so.0:libpthread" "libm.so.6:libm" \
                "librt.so.1:librt" "libdl.so.2:libdl" \
                "ld-linux-aarch64.so.1:ld-"; do
        f=$(dev_pick "$dev" "${pair#*:}") || {
            err "drumd: ${pair#*:} not found in $dev"; rm -rf "$tmp"; return 1; }
        cp -f "$f" "$tmp/lib/${pair%%:*}" || { rm -rf "$tmp"; return 1; }
    done
    f=$(dev_pick "$dev" libasound) || {
        err "drumd: libasound not found in $dev"; rm -rf "$tmp"; return 1; }
    cp -f "$f" "$tmp/usr/lib/libasound.so.2"
    ln -sf libasound.so.2 "$tmp/usr/lib/libasound.so"
    for f in crt1.o crti.o crtn.o libc_nonshared.a libpthread_nonshared.a; do
        src="$crt/usr/lib/aarch64-linux-gnu/$f"
        [ -f "$src" ] || src="$crt/usr/lib/$f"
        [ -f "$src" ] || { err "drumd: $f missing from $crt"; rm -rf "$tmp"; return 1; }
        cp -f "$src" "$tmp/usr/lib/$f"
    done
    # The deb's own libc.so/libpthread.so name /lib/aarch64-linux-gnu/..., which
    # the E1 layout does not have.  ld prepends --sysroot to absolute names inside
    # these scripts, so the flat device paths are all that has to change.
    printf 'GROUP ( /lib/libc.so.6 /usr/lib/libc_nonshared.a )\n' \
        > "$tmp/usr/lib/libc.so"
    printf 'GROUP ( /lib/libpthread.so.0 /usr/lib/libpthread_nonshared.a )\n' \
        > "$tmp/usr/lib/libpthread.so"
    cp -a "$crt/usr/include/." "$tmp/usr/include/" || { rm -rf "$tmp"; return 1; }
    for d in alsa linux asm asm-generic; do
        src=""
        for c in "$crt/usr/include/$d" /usr/include/$d \
                 /usr/aarch64-linux-gnu/include/$d; do
            [ -e "$c" ] && { src=$c; break; }
        done
        [ -n "$src" ] || { err "drumd: no $d headers found for the sysroot"; rm -rf "$tmp"; return 1; }
        rm -rf "$tmp/usr/include/$d"
        cp -a "$src" "$tmp/usr/include/$d" || { rm -rf "$tmp"; return 1; }
    done
    printf '%s\n' "$stamp" >"$tmp/.stamp"
    rm -rf "$E1SYS"
    mv "$tmp" "$E1SYS" || return 1
    gate_sysroot_libc "$E1SYS" || return 1
}

build_drumd() {
    prepare_sysroot || return 1
    local s="$E1SYS" inc
    inc="-nostdinc -I$s/usr/include -I$s/usr/include/aarch64-linux-gnu -I$("$CC" -print-file-name=include)"
    say "drumd: include order keeps the pinned headers ahead of the host's"
    gate_headers_pinned $inc || return 1
    say "drumd: cc $CC sysroot=$s"
    # One invocation for compile and link.  -B points gcc at the old crt objects
    # (gcc's own crt1.o is the host glibc's and drags __libc_start_main@GLIBC_2.34
    # in), and the -Wl flags reproduce what the deployed binary was built with:
    # the device's dynamic linker, non-executable stack, no PIE, no protector.
    "$CC" $CFLAGS_COMMON $inc \
        -B"$s/usr/lib" --sysroot="$s" \
        -o "$OUT/drumd" "$REPO/drum/drumd.c" \
        -Wl,-rpath-link,"$s/usr/lib" \
        -Wl,--dynamic-linker=/lib/ld-linux-aarch64.so.1 -Wl,-z,noexecstack \
        -Wl,--allow-shlib-undefined -L"$s/usr/lib" -lasound -lpthread \
        || { err "drumd: compile/link failed"; return 1; }
    gates "$OUT/drumd" dynamic "libasound.so.2 libpthread.so.0 libc.so.6"
}
# ------------------------------------------------------------------ the targets
build_c_static() { # build_c_static name relpath [extra srcs...]
    local name=$1 src=$2
    shift 2
    say "$name: $CC -static -O2 $src $*"
    "$CC" $CFLAGS_COMMON -static -o "$OUT/$name" "$REPO/$src" "$@" \
        && gates "$OUT/$name" static
}

build_e1qr() {
    if [ ! -f "$QRDIR/qrcodegen.c" ] || [ ! -f "$QRDIR/qrcodegen.h" ]; then
        err "e1qr: qrcodegen.c/.h not found under $QRDIR.  They are vendored in
     third_party/qrcodegen (Nayuki, MIT, tag v1.8.0).  If that directory was
     removed, restore it from there or pass --qrcodegen DIR."
        return 1
    fi
    say "e1qr: qrcodegen from $QRDIR"
    "$CC" $CFLAGS_COMMON -static -I"$QRDIR" -o "$OUT/e1qr" \
        "$REPO/e1web/e1qr.c" "$QRDIR/qrcodegen.c" \
        && gates "$OUT/e1qr" static
}

build_e1rs() {
    local rustup cargo
    rustup=$(command -v rustup || printf '%s' "$HOME/.cargo/bin/rustup")
    if [ ! -x "$rustup" ]; then
        err "e1rs: rustup not found.  Install it, or build in the pinned container
     (tools/Dockerfile) which pins rust 1.96.1 with the aarch64 target."
        return 1
    fi
    if ! "$rustup" run "$RUST_TC" rustc --version >/dev/null 2>&1; then
        err "e1rs: rustup toolchain $RUST_TC is not installed (rustup toolchain list)"
        return 1
    fi
    if ! ls "$HOME/.rustup/toolchains/$RUST_TC-"*/lib/rustlib/"$RUST_TARGET" >/dev/null 2>&1; then
        err "e1rs: toolchain $RUST_TC has no $RUST_TARGET std.  Install it with
     rustup target add --toolchain $RUST_TC $RUST_TARGET
     Of the toolchains present on the design host only 1.96.1 carries it today,
     which is why the version is pinned here rather than using 'stable'."
        return 1
    fi
    say "e1rs: rustup run $RUST_TC cargo build --release (crt-static)"
    # crt-static is not an optimisation here: the device is on glibc 2.26 and a
    # dynamic build against the host sysroot demands GLIBC_2.34.
    local cargo_target=${E1_CARGO_TARGET_DIR:-$OUT/cargo-target}
    ( cd "$REPO/experiments/e1rs" \
      && RUSTFLAGS="-C linker=$CC -C target-feature=+crt-static" \
         CARGO_TARGET_DIR="$cargo_target" \
         "$rustup" run "$RUST_TC" cargo build --release --offline --target "$RUST_TARGET" ) \
        || { err "e1rs: cargo build failed"; return 1; }
    local bin="$cargo_target/$RUST_TARGET/release/e1rs"
    [ -f "$bin" ] || { err "e1rs: expected artifact $bin is missing"; return 1; }
    cp -f "$bin" "$OUT/e1rs"
    gates "$OUT/e1rs" static
}

# ----------------------------------------------------------------------- driver
while [ $# -gt 0 ]; do
    case "$1" in
        --out) OUT=$2; shift 2 ;;
        --sysroot) SYSROOT=$2; shift 2 ;;
        --e1sysroot) E1SYS=$2; shift 2 ;;
        --oldcrt) OLDCRT=$2; shift 2 ;;
        --devlib) DEVLIB=$2; shift 2 ;;
        --qrcodegen) QRDIR=$2; shift 2 ;;
        --toolchain) RUST_TC=$2; shift 2 ;;
        --keep-going) KEEP_GOING=1; shift ;;
        --list) usage_targets; exit 0 ;;
        -h|--help) awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$0"
                   exit 0 ;;
        drumd|e1ftpd|e1webd|e1qr|e1rs) TARGETS="$TARGETS $1"; shift ;;
        *) err "unknown argument: $1"; exit 2 ;;
    esac
done
[ -n "$TARGETS" ] || TARGETS="drumd e1ftpd e1webd e1qr e1rs"

command -v readelf >/dev/null 2>&1 || { err "readelf (binutils) is required"; exit 2; }
command -v "$CC" >/dev/null 2>&1 || { err "$CC not found; install gcc-aarch64-linux-gnu"; exit 2; }
mkdir -p "$OUT" || exit 2

say "E1 aarch64 build -- repo=$REPO out=$OUT"
say "cc:  $("$CC" --version | head -1)"
say "ceiling: GLIBC_$CEILING (device glibc); rust toolchain: $RUST_TC"
say ""

results=""
built=""
fails=0
missing=0
for t in $TARGETS; do
    rm -f "$OUT/$t"
    case "$t" in
        drumd)  build_drumd ;;
        e1ftpd) build_c_static e1ftpd e1web/e1ftpd.c ;;
        e1webd) build_c_static e1webd e1web/e1webd.c ;;
        e1qr)   build_e1qr ;;
        e1rs)   build_e1rs ;;
    esac
    rc=$?
    # An artifact that exists but failed a gate is a different problem from one
    # that was never produced, and the summary has to say which.
    if [ "$rc" = 0 ]; then
        built="$built $t"
        results="$results
$t  ok"
    else
        fails=$((fails + 1))
        if [ -f "$OUT/$t" ]; then
            results="$results
$t  GATE_FAILED(rc=$rc) artifact kept for inspection"
        else
            missing=$((missing + 1))
            results="$results
$t  FAILED(rc=$rc) no artifact"
        fi
        [ "$KEEP_GOING" = 1 ] || break
    fi
done

say ""
say "== results $results"
if [ "$fails" = 0 ]; then
    files=""
    for t in $built; do files="$files $t"; done
    ( cd "$OUT" && sha256sum $files >SHA256SUMS && md5sum $files >MD5SUMS ) \
        || { err "hash generation failed"; exit 1; }
    say "== hashes"
    ( cd "$OUT" && sha256sum -c SHA256SUMS | sed 's/^/  /' ) \
        || { err "hash verification failed"; exit 1; }
    ls -l "$OUT" | sed -n '2,$p;s/^/  /'
    say "BUILD_ALL_OK targets=$(printf '%s' "$TARGETS" | wc -w) out=$OUT"
    say ""
    say "Deploy with the existing installers, e.g."
    say "  launcher/install/host-deploy.sh            (E1_SHUFFLE_BIN=$OUT/e1rs E1_WEBDAV_BIN=$OUT/e1webd)"
    say "  adb -s <serial> push $OUT/drumd /mnt/sdcard/e1-linux/drum/drumd.new  # then verify md5 and mv -f"
else
    say "BUILD_ALL_FAIL fails=$fails no_artifact=$missing"
    exit 1
fi
