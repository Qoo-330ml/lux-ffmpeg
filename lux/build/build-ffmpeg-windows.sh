#!/usr/bin/env bash
# 构建 Windows x64 (MSYS2 CLANG64 / UCRT) LGPL FFmpeg 8.1.3(static + shared)。
#
# 用法:
#   ./lux/build/build-ffmpeg-windows.sh windows-x64 [both|static|shared]
#
# 产物:
#   static -> lux/.build/windows-static/windows-x64/install/   (GPL 审计与 config.h 校验)
#   shared -> lux/.build/windows-shared/windows-x64/install/   (6 个 LGPL av*.dll + .dll.a + include)
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
LUX=$(cd "$HERE/.." && pwd)
REPO=$(cd "$LUX/.." && pwd)

TARGET="${1:-windows-x64}"
MODE="${2:-both}"
[ "$TARGET" = "windows-x64" ] || { echo "build-ffmpeg-windows.sh: 不支持的目标 $TARGET" >&2; exit 2; }
case "$MODE" in
    both|static|shared) ;;
    *) echo "build-ffmpeg-windows.sh: mode 必须为 both|static|shared" >&2; exit 2 ;;
esac

. "$LUX/config/ffmpeg-windows.conf"
export TMPDIR="$LUX/.build/tmp"
export TEMP="$TMPDIR"
export TMP="$TMPDIR"
mkdir -p "$TMPDIR" "$LUX/.build/logs"

die() { echo "build-ffmpeg-windows.sh: $*" >&2; exit 1; }

# 1. 确保 FFmpeg 源码补丁集已应用
"$HERE/apply-patches.sh" ensure || die "apply-patches.sh ensure 失败"

DEPS_PRE="${LUX_DEPS_PREFIX:-$REPO/lux/.build/deps/$TARGET/install}"
for pc in openssl dav1d zlib libxml-2.0 vpx uavs3d xevd libaribcaption; do
    [ -f "$DEPS_PRE/lib/pkgconfig/$pc.pc" ] || die "缺少 $DEPS_PRE/lib/pkgconfig/$pc.pc — 先跑 ./lux/build/build-deps-windows.sh $TARGET"
done

export PKG_CONFIG_LIBDIR="$DEPS_PRE/lib/pkgconfig"
export PKG_CONFIG_PATH=""
JOBS="${LUX_JOBS:-$(nproc 2>/dev/null || echo 4)}"

build_kind() {
    local kind="$1"
    local root="$LUX/.build/windows-$kind/$TARGET"
    local install="$root/install"
    local logdir="$LUX/.build/logs"
    rm -rf "$root"
    mkdir -p "$root" "$install"

    ff_windows_configure_opts "$TARGET" "$install" "$kind"

    # 配置前自检: 绝不允许任何禁用的 GPL/nonfree/schannel/Apple 选项进入 configure
    local arg
    for arg in "${FF_OPTS[@]}"; do
        if printf '%s\n' "$arg" | grep -Eq "$LUX_WINDOWS_FORBIDDEN_OPTS"; then
            die "configure 参数命中禁用项: $arg"
        fi
    done

    echo "[ffmpeg-win] configure $TARGET ($kind)"
    ( cd "$root" && "$REPO/configure" "${FF_OPTS[@]}" ) \
        > "$logdir/ffmpeg-$TARGET-$kind-configure.log" 2>&1 \
        || { tail -50 "$logdir/ffmpeg-$TARGET-$kind-configure.log" >&2; die "configure 失败 ($kind)"; }

    # 许可与关键特性硬断言
    local lic_line
    lic_line="$(grep -E '^License:' "$logdir/ffmpeg-$TARGET-$kind-configure.log" | tail -1 || true)"
    case "$lic_line" in
        "License: LGPL version 2.1 or later") ;;
        *) die "非预期 License 行: '${lic_line:-<empty>}'" ;;
    esac
    for sym in "CONFIG_GPL 0" "CONFIG_NONFREE 0" "CONFIG_VERSION3 0" "CONFIG_LGPLV3 0" \
               "CONFIG_NETWORK 1" "CONFIG_OPENSSL 1" "CONFIG_SCHANNEL 0" \
               "CONFIG_D3D11VA 1" "CONFIG_DXVA2 1" "CONFIG_AVFILTER 1" \
               "CONFIG_SWSCALE 1" "CONFIG_AVDEVICE 0"; do
        grep -qx "#define $sym" "$root/config.h" \
            || die "$root/config.h 未满足断言: #define $sym"
    done

    echo "[ffmpeg-win] make -j$JOBS $TARGET ($kind)"
    make -C "$root" -j"$JOBS" > "$logdir/ffmpeg-$TARGET-$kind-build.log" 2>&1 \
        || { tail -50 "$logdir/ffmpeg-$TARGET-$kind-build.log" >&2; die "make 失败 ($kind)"; }
    make -C "$root" install >> "$logdir/ffmpeg-$TARGET-$kind-build.log" 2>&1 \
        || { tail -40 "$logdir/ffmpeg-$TARGET-$kind-build.log" >&2; die "make install 失败 ($kind)"; }

    # 原生 MSYS2 下将 FFmpeg 生成的 .pc 文件内的 POSIX prefix 规范为 Windows 混合路径,供原生 pkgconf.exe/meson 解析
    local install_win
    install_win="$(deps_win_path "$install")"
    if [ "$install" != "$install_win" ]; then
        local pc
        for pc in "$install"/lib/pkgconfig/*.pc; do
            [ -f "$pc" ] || continue
            sed -i "s|$install|$install_win|g" "$pc"
        done
    fi

    # 校验产物齐全
    if [ "$kind" = shared ]; then
        local stem
        for stem in $LUX_WINDOWS_SHARED_STEMS; do
            ls "$install/bin/${stem}"-*.dll >/dev/null 2>&1 \
                || die "缺少共享库 $install/bin/${stem}-*.dll"
        done
    else
        local lib
        for lib in $LUX_STATIC_LIBS; do
            [ -f "$install/lib/$lib" ] || die "缺少静态库 $install/lib/$lib"
        done
    fi

    cat > "$root/BUILD-INFO.txt" <<INFO
target=$TARGET
kind=$kind
baseline=$LUX_BASELINE_LABEL
license=LGPL version 2.1 or later
patches_count=$("$HERE/apply-patches.sh" count)
patches_digest=$("$HERE/apply-patches.sh" digest)
INFO
    echo "[ffmpeg-win] built $TARGET ($kind) -> $install"
}

case "$MODE" in
    both)   build_kind static; build_kind shared ;;
    static) build_kind static ;;
    shared) build_kind shared ;;
esac
