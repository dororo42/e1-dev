# tools/Dockerfile -- pinned cross-build environment for the E1 (aarch64, glibc 2.26).
#
#   docker build -t e1-builder -f tools/Dockerfile .
#   docker run --rm -v "$PWD":/src -w /src \
#       -v /path/to/e1-devlibs:/opt/e1-devlibs:ro \
#       e1-builder tools/build-all.sh --keep-going
#
# Why a container at all: the working recipe lived in /tmp on one machine and in a
# handoff note, and both drifted away.  The base image digest, Xenial dev deb hash
# and Rust toolchain version are pinned; apt package versions are recorded in
# /opt/e1-build-manifest.txt (copied into the CI artifact) rather than pinned to
# exact versions, so a rebuild is reproducible-by-input-list but not guaranteed
# byte-identical if Ubuntu's apt packages change.
#
# Pinned inputs
#   * gcc-aarch64-linux-gnu / binutils from Ubuntu 24.04.  The *host* glibc behind
#     this gcc is irrelevant to drumd because the build uses -nostdinc with an
#     explicit include order (see tools/build-all.sh); the header version is what
#     decides whether __isoc23_* names appear, and that comes from the deb below.
#   * libc6-dev_2.24-9ubuntu2.2_arm64.deb, checked by sha256 after download.  It
#     supplies the glibc 2.24 headers, crt1.o/crti.o/crtn.o and the *_nonshared.a
#     archives.  Ubuntu dropped xenial from security.ubuntu.com, so the source is
#     old-releases; if the download is unavailable, unpack the deb by hand and
#     point E1_OLDCRT_DIR at it (build-all.sh also accepts --oldcrt DIR).
#   * rust 1.96.1 with the aarch64-unknown-linux-gnu std, installed through rustup.
#     Only that toolchain carries the target on the design host, and e1rs must be
#     built crt-static because a dynamic Rust build demands GLIBC_2.34.
#
# NOT in the image, on purpose
#   The device's own runtime libraries (libc-2.26.so, libpthread-2.26.so,
#   libm/librt/libdl, ld-2.26.so, libasound.so.2.0.0).  They belong to the hardware,
#   and any generic rootfs is a trap: one extract that looked right by path carried
#   glibc 2.38 and produced a drumd that linked cleanly and would not have started.
#   Pull them once from the E1 and mount the directory at /opt/e1-devlibs:
#
#     mkdir -p e1-devlibs && cd e1-devlibs
#     adb -s <serial> pull /lib/libc-2.26.so /lib/libpthread-2.26.so \
#         /lib/libm-2.26.so /lib/librt-2.26.so /lib/libdl-2.26.so \
#         /lib/ld-2.26.so /usr/lib/libasound.so.2.0.0 .
#
#   Reference hashes of the files the current device carries (Dec 2026 firmware):
#     4cc7c46c677e18ca61b5919b0b2826d8  libc-2.26.so
#     dd813e991e8e2d0fce0340089e34e254  libpthread-2.26.so
#     de36698c09c5da0c0d194b0e2a825865  libm-2.26.so
#     b421580e8bd7c5c8fd4c96f101077fd6  librt-2.26.so
#     11d54a6b388e97030ac47ca4649c5b34  libdl-2.26.so
#     5d297f293510b2d6a29665caade3ec33  ld-2.26.so
#     09936007fc4c2a4785a593312a848c2b  libasound.so.2.0.0
#
# Build-arg overrides: E1_OLDCRT_URL for a mirror, RUST_TC for the toolchain.
ARG UBUNTU_DIGEST=sha256:541f4bc68ba6724c7bbf055e3f8e9fd1be134f690a5521a22e7904249ed82f09
FROM ubuntu@${UBUNTU_DIGEST}

ARG UBUNTU_DIGEST
ARG OLDCRT_URL=http://old-releases.ubuntu.com/ubuntu/pool/main/g/glibc/libc6-dev_2.24-9ubuntu2.2_arm64.deb
ARG OLDCRT_SHA256=1c8034d3711ec1ab8af7028ca7e37be3fa415be8e7cc5f01804062e806cc7c82
ARG RUST_TC=1.96.1

ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates wget xz-utils file \
        binutils-aarch64-linux-gnu gcc-aarch64-linux-gnu \
        linux-libc-dev-arm64-cross \
        libc6-dev-arm64-cross \
        libasound2-dev \
    && rm -rf /var/lib/apt/lists/*

# The pinned Xenial glibc dev tree, verified by hash before it is unpacked.
RUN set -eux; \
    wget -q -O /tmp/oldcrt.deb "$OLDCRT_URL"; \
    echo "$OLDCRT_SHA256  /tmp/oldcrt.deb" | sha256sum -c -; \
    mkdir -p /opt/e1-oldcrt; \
    dpkg-deb -x /tmp/oldcrt.deb /opt/e1-oldcrt; \
    rm -f /tmp/oldcrt.deb; \
    grep -Eq "define[[:space:]]+__GLIBC_MINOR__[[:space:]]+24$" /opt/e1-oldcrt/usr/include/features.h

# Use the official rustup installer: Ubuntu's rustup package expects a login
# shell's cargo/rustup environment, which Docker RUN does not provide.
ENV RUSTUP_HOME=/opt/rustup \
    CARGO_HOME=/opt/cargo \
    PATH=/opt/cargo/bin:$PATH
RUN set -eux; \
    wget -qO- https://sh.rustup.rs | sh -s -- -y --no-modify-path \
        --default-toolchain "$RUST_TC" --profile minimal \
        --target aarch64-unknown-linux-gnu; \
    rustup default "$RUST_TC"; \
    rustc --version; \
    ls -d /opt/rustup/toolchains/${RUST_TC}-*/lib/rustlib/aarch64-unknown-linux-gnu

ENV E1_OLDCRT_DIR=/opt/e1-oldcrt
ENV E1_DEVLIB=/opt/e1-devlibs
ENV E1_RUST_TOOLCHAIN=$RUST_TC

# Record every toolchain input that is not pinned to an exact version.  The CI
# copies this file into the artifact so a deployed binary can be traced back to
# the exact apt package versions used to build it.
RUN set -eu; { \
    echo "base_image=ubuntu@${UBUNTU_DIGEST}"; \
    echo "oldcrt_url=${OLDCRT_URL}"; \
    echo "oldcrt_sha256=${OLDCRT_SHA256}"; \
    echo "rust_toolchain=${RUST_TC}"; \
    rustc --version; \
    aarch64-linux-gnu-gcc --version | head -1; \
    dpkg-query -W -f='deb ${Package} ${Version} ${Architecture}\n' | LC_ALL=C sort; \
} > /opt/e1-build-manifest.txt

WORKDIR /src
CMD ["tools/build-all.sh", "--keep-going"]
