#!/usr/bin/env bash
# 构建 Windows x64 (MSYS2 CLANG64 / UCRT) 动态 libmpv-2.dll (LGPL-2.1+, -Dgpl=false)。
#
# 核心能力(按桌面端定稿契约):
#   * 视频:原生 D3D11 (-Dd3d11=enabled -Dd3d-hwaccel=enabled -Dd3d9-hwaccel=enabled
#          -Dshaderc=enabled -Dspirv-cross=enabled),零 ANGLE,Free(vo=gpu)与
#          Pro(vo=gpu-next + libplacebo + libdovi)共用原生 D3D11 + d3d11va 管线,
#          同时保留 OpenGL (-Dgl=enabled -Dgl-win32=enabled)作极老显卡兜底;
#   * 音频:WASAPI (-Dwasapi=enabled),覆盖共享 PCM 与独占 Bitstreaming;
#   * 字幕:DirectWrite libass + fribidi + uchardet + win-iconv。
#
# 用法: ./lux/build/build-mpv-windows.sh windows-x64
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
TARGET="${1:-windows-x64}"
[ "$TARGET" = "windows-x64" ] || { echo "build-mpv-windows.sh: 不支持的目标 $TARGET" >&2; exit 2; }

if [ -n "${GIT_CONFIG_COUNT:-}" ] && { [ -z "${GIT_CONFIG_KEY_0:-}" ] || [ -z "${GIT_CONFIG_VALUE_0:-}" ]; }; then
    unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0
fi

. "$REPO/lux/config/deps-target.sh"
deps_target_setup "$TARGET"
. "$REPO/lux/build/deps-lock-common.sh"

LOCK="$REPO/lux/config/deps.lock"
SRC="${LUX_DEPS_SRC:-$REPO/lux/.build/deps/src}"
PREFIX="$DEPS_PREFIX"
FF_INSTALL="${LUX_FFMPEG_WINDOWS_DIR:-$REPO/lux/.build/windows-shared/$TARGET/install}"
WORK="$REPO/lux/.build/deps/$TARGET/mpv"
INSTALL_PREFIX="/lux-install"
STAGE="$WORK/install-stage"
export TMPDIR="$REPO/lux/.build/tmp"
export TEMP="$TMPDIR"
export TMP="$TMPDIR"
mkdir -p "$TMPDIR"

die() { echo "build-mpv-windows.sh: $*" >&2; exit 1; }

for pc in libplacebo fribidi libass lcms2 uchardet shaderc spirv-cross-c-shared; do
    [ -f "$PREFIX/lib/pkgconfig/$pc.pc" ] \
        || die "缺少 $PREFIX/lib/pkgconfig/$pc.pc — 先跑 ./lux/build/build-deps-windows.sh $TARGET"
done
for pc in libavutil libswresample libavcodec libavformat libavfilter libswscale; do
    [ -f "$FF_INSTALL/lib/pkgconfig/$pc.pc" ] \
        || die "缺少 $FF_INSTALL/lib/pkgconfig/$pc.pc — 先跑 ./lux/build/build-ffmpeg-windows.sh $TARGET"
done

deps_lock_sha_for_archive() {
    local name version sha url rest
    while read -r name version sha url rest || [ -n "${name:-}" ]; do
        case "${name:-}" in ''|\#*) continue ;; esac
        [ -n "${url:-}" ] || continue
        [ "${url##*/}" = "$1" ] || continue
        printf '%s\n' "$sha"
        return 0
    done < "$LOCK"
    return 1
}

MPV_ARCHIVE_NAME="v0.41.0.tar.gz"
MPV_ARCHIVE="$SRC/$MPV_ARCHIVE_NAME"
[ -f "$MPV_ARCHIVE" ] || die "缺少 $MPV_ARCHIVE — 先跑 ./lux/build/fetch-deps.sh"
MPV_LOCK_SHA="$(deps_lock_sha_for_archive "$MPV_ARCHIVE_NAME")" || die "deps.lock 缺少 $MPV_ARCHIVE_NAME"
MPV_GOT_SHA="$(deps_lock_sha256 "$MPV_ARCHIVE")"
[ "$MPV_GOT_SHA" = "$MPV_LOCK_SHA" ] || die "$MPV_ARCHIVE sha256 不符(期望 $MPV_LOCK_SHA, 实际 $MPV_GOT_SHA)"

rm -rf "$WORK"
mkdir -p "$WORK"
tar -C "$WORK" -xzf "$MPV_ARCHIVE" --strip-components=1

# 应用 lux/config/mpv-patches.txt (补丁按平台门控,Windows 同样安全)
MPV_PATCH_DIR="$REPO/lux/patches/mpv"
MPV_PATCH_LIST="$REPO/lux/config/mpv-patches.txt"
if [ -f "$MPV_PATCH_LIST" ]; then
    while IFS= read -r patch_name; do
        [ -n "$patch_name" ] || continue
        patch_file="$MPV_PATCH_DIR/$patch_name"
        [ -f "$patch_file" ] || die "缺少 mpv 补丁: $patch_file"
        patch -d "$WORK" -p1 -N -s -i "$patch_file" || die "mpv 补丁应用失败: $patch_name"
        echo "[patch] $patch_name"
    done < <(sed -e 's/#.*//' "$MPV_PATCH_LIST" | awk 'NF { print $1 }')
fi

cp "$REPO/lux/.build/deps/$TARGET/meson-cross.ini" "$WORK/meson-cross.ini"
if [ "$DEPS_IS_CROSS" = yes ]; then
    MESON_FILE_ARG="--cross-file=meson-cross.ini"
else
    MESON_FILE_ARG="--native-file=meson-cross.ini"
fi

export PKG_CONFIG_LIBDIR="$PREFIX/lib/pkgconfig:$FF_INSTALL/lib/pkgconfig"
export PKG_CONFIG_PATH=""

MPV_CFLAGS="$DEPS_CFLAGS -g -I$PREFIX/include -I$FF_INSTALL/include"
MPV_LDFLAGS="$DEPS_LDFLAGS -L$PREFIX/lib -L$FF_INSTALL/lib"
JOBS="${LUX_JOBS:-$(nproc 2>/dev/null || echo 4)}"

MESON_OPTS=(
    -Dlibmpv=true -Dcplayer=false -Dgpl=false
    -Dd3d11=enabled -Dd3d-hwaccel=enabled -Dd3d9-hwaccel=enabled
    -Dshaderc=enabled -Dspirv-cross=enabled
    -Dwasapi=enabled
    -Dgl=enabled -Dgl-win32=enabled -Dplain-gl=enabled
    -Dlcms2=enabled -Duchardet=enabled
    -Dvulkan=disabled
    -Degl-angle=disabled -Degl-angle-win32=disabled -Ddirect3d=disabled
    -Dlua=disabled -Djavascript=disabled -Dlibbluray=disabled -Dlibarchive=disabled
    -Dvapoursynth=disabled -Dzimg=disabled -Drubberband=disabled -Dlibavdevice=disabled
    -Dzlib=disabled -Dtests=false -Dmanpage-build=disabled -Dhtml-build=disabled
    -Dpdf-build=disabled
)

echo "[mpv-win] meson setup ($TARGET)"
( cd "$WORK" && meson setup "$WORK/build" "$WORK" --prefix="$INSTALL_PREFIX" --libdir=lib \
    --buildtype=release --default-library=shared "$MESON_FILE_ARG" \
    -Dc_args="$MPV_CFLAGS" -Dc_link_args="$MPV_LDFLAGS" \
    "${MESON_OPTS[@]}" ) > "$WORK/configure.log" 2>&1 \
    || { tail -50 "$WORK/configure.log" >&2; die "meson setup 失败"; }

# 硬断言关键特性
for sym in "HAVE_GPL 0" "HAVE_D3D11 1" "HAVE_D3D_HWACCEL 1" "HAVE_WASAPI 1" \
           "HAVE_SHADERC 1" "HAVE_SPIRV_CROSS 1" "HAVE_UCHARDET 1" "HAVE_ICONV 1" \
           "HAVE_LIBPLACEBO 1" "HAVE_LCMS2 1" "HAVE_DIRECT3D 0"; do
    grep -qx "#define $sym" "$WORK/build/config.h" \
        || die "$WORK/build/config.h 未满足断言: #define $sym"
done

echo "[mpv-win] ninja -j$JOBS ($TARGET)"
ninja -C "$WORK/build" -j"$JOBS" > "$WORK/build.log" 2>&1 \
    || { tail -50 "$WORK/build.log" >&2; die "ninja 构建失败"; }

rm -rf "$STAGE"
DESTDIR="$STAGE" ninja -C "$WORK/build" install >> "$WORK/build.log" 2>&1 \
    || { tail -40 "$WORK/build.log" >&2; die "ninja install 失败"; }
( cd "$STAGE$INSTALL_PREFIX" && tar -cf - . ) | ( cd "$PREFIX" && tar -xf - )
rm -rf "$STAGE"

[ -f "$PREFIX/bin/libmpv-2.dll" ] || die "未生成 $PREFIX/bin/libmpv-2.dll"

cat > "$PREFIX/MPV-BUILD-INFO.txt" <<INFO
target=$TARGET
mpv_version=0.41.0
license=LGPL-2.1-or-later
gpl=false
d3d11=enabled
d3d_hwaccel=enabled
wasapi=enabled
uchardet=enabled
libass_provider=directwrite
tls_backend=openssl-3.5.9
mpv_patches_txt_sha256=$(deps_lock_sha256 "$MPV_PATCH_LIST")
INFO
echo "[built] libmpv 0.41.0 ($TARGET) -> $PREFIX/bin/libmpv-2.dll"
