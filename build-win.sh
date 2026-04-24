#!/usr/bin/env bash
#
# build-win.sh — Cross-compile keyfinder-cli.exe for Windows (x86-64) from
# Linux/WSL using mingw-w64. Produces a fully static binary with no runtime
# DLL dependencies beyond core Windows system DLLs.
#
# Prerequisites: nothing beyond a working apt-based distro (Ubuntu/Debian/WSL).
# All build tools and source dependencies are installed/downloaded automatically.
#
# Usage:
#   ./build-win.sh            — build (or resume) the .exe
#   ./build-win.sh --clean    — delete the build tree and rebuild from scratch

set -euo pipefail

# ── Dependency versions & checksums ──────────────────────────────────────────

FFTW3_VERSION="3.3.10"
FFTW3_URL="https://fftw.org/pub/fftw/fftw-${FFTW3_VERSION}.tar.gz"
FFTW3_SHA256="56c932549852cddcfafdab3820b0200c7742675be92179e59e6215b340e26467"

FFMPEG_VERSION="7.1"
FFMPEG_URL="https://ffmpeg.org/releases/ffmpeg-${FFMPEG_VERSION}.tar.bz2"
FFMPEG_SHA256="fd59e6160476095082e94150ada5a6032d7dcc282fe38ce682a00c18e7820528"

# ── Paths ─────────────────────────────────────────────────────────────────────

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIBKEYFINDER_DIR="$(cd "$SCRIPT_DIR/../libkeyfinder" && pwd)"
BUILD_DIR="$SCRIPT_DIR/build-win"
SYSROOT="$BUILD_DIR/sysroot"
CROSS="x86_64-w64-mingw32"

# ── Helpers ───────────────────────────────────────────────────────────────────

info()  { echo "▶  $*"; }
step()  { echo; echo "━━  $*  ━━"; }
stamp() { echo "$1" > "$2.stamp"; }   # write a version stamp file
stamped() {                           # true if stamp matches expected value
    [[ -f "$1.stamp" ]] && [[ "$(cat "$1.stamp")" == "$2" ]]
}

# ── Clean ─────────────────────────────────────────────────────────────────────

if [[ "${1:-}" == "--clean" ]]; then
    info "Removing $BUILD_DIR"
    rm -rf "$BUILD_DIR"
fi

mkdir -p "$BUILD_DIR" "$SYSROOT"

# ── System build dependencies ─────────────────────────────────────────────────

step "Checking / installing build dependencies"

NEEDED_PKGS=(
    # mingw-w64 POSIX variant: required for C++ headers that use POSIX threads
    # (<mutex>, <thread>, etc.). The win32 variant lacks these.
    "g++-mingw-w64-x86-64-posix"
    "gcc-mingw-w64-x86-64-posix"
    "binutils-mingw-w64-x86-64"
    # Build tooling
    "cmake"
    "make"
    "curl"
    "pkg-config"
    "nasm"          # optional but enables FFmpeg x86 asm (better decode speed)
    "autoconf"
    "automake"
    "libtool"
)

MISSING=()
for pkg in "${NEEDED_PKGS[@]}"; do
    dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q "install ok installed" || MISSING+=("$pkg")
done

if [[ ${#MISSING[@]} -gt 0 ]]; then
    info "Installing: ${MISSING[*]}"
    sudo apt-get update -qq
    sudo apt-get install -y "${MISSING[@]}"
fi

# Ensure the POSIX-threaded binaries are the active alternatives
sudo update-alternatives --set "${CROSS}-gcc" "/usr/bin/${CROSS}-gcc-posix"     2>/dev/null || true
sudo update-alternatives --set "${CROSS}-g++" "/usr/bin/${CROSS}-g++-posix"     2>/dev/null || true

# ── CMake toolchain file ──────────────────────────────────────────────────────

TOOLCHAIN="$BUILD_DIR/mingw-toolchain.cmake"

cat > "$TOOLCHAIN" << EOF
set(CMAKE_SYSTEM_NAME Windows)
set(CMAKE_SYSTEM_PROCESSOR x86_64)

set(CMAKE_C_COMPILER   ${CROSS}-gcc)
set(CMAKE_CXX_COMPILER ${CROSS}-g++)
set(CMAKE_RC_COMPILER  ${CROSS}-windres)
set(CMAKE_AR           ${CROSS}-ar CACHE FILEPATH "")
set(CMAKE_RANLIB       ${CROSS}-ranlib CACHE FILEPATH "")

# Avoid running cross-compiled test executables during CMake configuration.
set(CMAKE_TRY_COMPILE_TARGET_TYPE STATIC_LIBRARY)

# Only look for headers/libs in the cross sysroot; never use host paths.
set(CMAKE_FIND_ROOT_PATH "${SYSROOT}" "/usr/${CROSS}")
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE ONLY)

# Prefer static libs.
set(CMAKE_FIND_LIBRARY_SUFFIXES .a .lib)

# Pass --static to pkg-config so Libs.private entries are included in the
# link closure (needed for correct static FFmpeg linking).
set(PKG_CONFIG_ARGN "--static")
EOF

# ── Cross-build environment for pkg-config ────────────────────────────────────
#
# PKG_CONFIG_LIBDIR replaces (not augments) the default search path so that
# host .pc files are never consulted during a cross build.

export PKG_CONFIG_LIBDIR="$SYSROOT/lib/pkgconfig:$SYSROOT/share/pkgconfig"
export PKG_CONFIG_SYSROOT_DIR="$SYSROOT"
unset  PKG_CONFIG_PATH

# ── Helper: download + verify a tarball ──────────────────────────────────────

fetch() {   # fetch <url> <sha256> <dest-file>
    local url="$1" expected="$2" dest="$3"
    if [[ ! -f "$dest" ]]; then
        info "Downloading $(basename "$dest") …"
        curl -L --fail --progress-bar "$url" -o "$dest"
    fi
    info "Verifying checksum of $(basename "$dest") …"
    echo "$expected  $dest" | sha256sum --check --status \
        || { echo "ERROR: checksum mismatch for $dest"; rm -f "$dest"; exit 1; }
}

# ── 1. FFTW3 ─────────────────────────────────────────────────────────────────

FFTW3_STAMP="$SYSROOT/lib/libfftw3"
if stamped "$FFTW3_STAMP" "$FFTW3_VERSION"; then
    info "FFTW3 $FFTW3_VERSION already built — skipping"
else
    step "Building FFTW3 $FFTW3_VERSION"

    FFTW3_SRC="$BUILD_DIR/fftw-$FFTW3_VERSION"
    FFTW3_BUILD="$BUILD_DIR/fftw3-build"
    FFTW3_TARBALL="$BUILD_DIR/fftw-$FFTW3_VERSION.tar.gz"

    fetch "$FFTW3_URL" "$FFTW3_SHA256" "$FFTW3_TARBALL"

    [[ -d "$FFTW3_SRC" ]] || tar xzf "$FFTW3_TARBALL" -C "$BUILD_DIR"
    rm -rf "$FFTW3_BUILD"
    mkdir -p "$FFTW3_BUILD"

    (
        cd "$FFTW3_BUILD"
        "$FFTW3_SRC/configure" \
            --host="$CROSS" \
            --prefix="$SYSROOT" \
            --enable-static \
            --disable-shared \
            --disable-doc \
            --with-our-malloc \
            CFLAGS="-O2"
        make -j"$(nproc)"
        make install
    )

    stamp "$FFTW3_VERSION" "$FFTW3_STAMP"
fi

# ── 2. FFmpeg ─────────────────────────────────────────────────────────────────

FFMPEG_STAMP="$SYSROOT/lib/libavcodec"
if stamped "$FFMPEG_STAMP" "$FFMPEG_VERSION"; then
    info "FFmpeg $FFMPEG_VERSION already built — skipping"
else
    step "Building FFmpeg $FFMPEG_VERSION"

    FFMPEG_SRC="$BUILD_DIR/ffmpeg-$FFMPEG_VERSION"
    FFMPEG_BUILD="$BUILD_DIR/ffmpeg-build"
    FFMPEG_TARBALL="$BUILD_DIR/ffmpeg-$FFMPEG_VERSION.tar.bz2"

    fetch "$FFMPEG_URL" "$FFMPEG_SHA256" "$FFMPEG_TARBALL"

    [[ -d "$FFMPEG_SRC" ]] || tar xjf "$FFMPEG_TARBALL" -C "$BUILD_DIR"
    rm -rf "$FFMPEG_BUILD"
    mkdir -p "$FFMPEG_BUILD"

    (
        cd "$FFMPEG_BUILD"
        "$FFMPEG_SRC/configure" \
            --cross-prefix="${CROSS}-" \
            --target-os=mingw32 \
            --arch=x86_64 \
            --prefix="$SYSROOT" \
            --enable-static \
            --disable-shared \
            --disable-programs \
            --disable-doc \
            --disable-avdevice \
            --disable-avfilter \
            --disable-postproc \
            --disable-network \
            --disable-debug \
            --enable-cross-compile \
            --pkg-config=pkg-config \
            --pkg-config-flags=--static
        make -j"$(nproc)"
        make install
    )

    stamp "$FFMPEG_VERSION" "$FFMPEG_STAMP"
fi

# zlib: mingw sysroot ships libz.a but cmake's find_library resolves -lz to
# the DLL import stub (libz.dll.a) unless a plain libz.a is found earlier in
# CMAKE_FIND_ROOT_PATH. Copy it into our sysroot so static linking works.
[[ -f "$SYSROOT/lib/libz.a" ]] || cp "/usr/${CROSS}/lib/libz.a" "$SYSROOT/lib/"

# ── 3. libkeyfinder ───────────────────────────────────────────────────────────

KEYFINDER_LIB_STAMP="$SYSROOT/lib/libkeyfinder"
KEYFINDER_LIB_VERSION="$(git -C "$LIBKEYFINDER_DIR" rev-parse HEAD 2>/dev/null || echo "unknown")"

if stamped "$KEYFINDER_LIB_STAMP" "$KEYFINDER_LIB_VERSION"; then
    info "libkeyfinder ($KEYFINDER_LIB_VERSION) already built — skipping"
else
    step "Building libkeyfinder"

    KEYFINDER_BUILD="$BUILD_DIR/libkeyfinder-build"
    rm -rf "$KEYFINDER_BUILD"
    mkdir -p "$KEYFINDER_BUILD"

    cmake -S "$LIBKEYFINDER_DIR" -B "$KEYFINDER_BUILD" \
        -DCMAKE_TOOLCHAIN_FILE="$TOOLCHAIN" \
        -DCMAKE_BUILD_TYPE=Release \
        -DBUILD_SHARED_LIBS=OFF \
        -DBUILD_TESTING=OFF \
        -DCMAKE_INSTALL_PREFIX="$SYSROOT" \
        -DCMAKE_PREFIX_PATH="$SYSROOT"

    cmake --build "$KEYFINDER_BUILD" --target keyfinder -j"$(nproc)"
    cmake --install "$KEYFINDER_BUILD" --component Unspecified

    stamp "$KEYFINDER_LIB_VERSION" "$KEYFINDER_LIB_STAMP"
fi

# ── 4. keyfinder-cli ──────────────────────────────────────────────────────────

step "Building keyfinder-cli"

CLI_BUILD="$BUILD_DIR/keyfinder-cli-build"
rm -rf "$CLI_BUILD"
mkdir -p "$CLI_BUILD"

cmake -S "$SCRIPT_DIR" -B "$CLI_BUILD" \
    -DCMAKE_TOOLCHAIN_FILE="$TOOLCHAIN" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_PREFIX_PATH="$SYSROOT" \
    -DCMAKE_EXE_LINKER_FLAGS="-static -static-libgcc -static-libstdc++"

cmake --build "$CLI_BUILD" -j"$(nproc)"

# ── 5. Strip and output ───────────────────────────────────────────────────────

step "Finalising keyfinder-cli.exe"

EXE="$CLI_BUILD/keyfinder-cli.exe"
${CROSS}-strip "$EXE"

# Report remaining DLL dependencies (should be Windows system DLLs only)
DLLS=$(${CROSS}-objdump -p "$EXE" | awk '/DLL Name:/{print $3}')
info "Runtime DLL dependencies:"
echo "$DLLS" | sed 's/^/     /'

cp "$EXE" "$SCRIPT_DIR/keyfinder-cli.exe"

echo
info "Done → $SCRIPT_DIR/keyfinder-cli.exe  ($(du -sh "$SCRIPT_DIR/keyfinder-cli.exe" | cut -f1))"
