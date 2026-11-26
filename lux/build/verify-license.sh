#!/usr/bin/env bash
#
# lux/build/verify-license.sh — LGPL 合规 / 组件对账 / 平台元数据检查
#
#   ./lux/build/verify-license.sh                    # 三个 Apple 目标全查(行为不变)
#   ./lux/build/verify-license.sh macos-arm64        # 只查一个 Apple 目标
#   ./lux/build/verify-license.sh android            # android-arm64 + android-armv7a
#   ./lux/build/verify-license.sh android-arm64      # 只查一个 Android 目标
#   ./lux/build/verify-license.sh all                # Apple 三个 + Android 两个
#
# Apple 目标检查:产物 / 许可开关 / avutil_license() / GPL 源文件 / 符号表 / lipo / vtool /
# 组件对账。Android 目标检查:静态 + 共享产物 / 补丁指纹 / config.h 与 configure 日志 /
# 内嵌许可标识 / 全深度 GPL 源文件与头文件审计 / ELF 架构与 16KB 对齐 / SONAME /
# DT_NEEDED / TEXTREL / 符号表 / 组件对账。
#
# 环境变量:
#   LUX_BUILD_ROOT   构建产物根目录(默认 $LUX/.build)。指向另一份检出/CI 缓存做纯校验
#                    时不会写那个目录(Android 检查完全只读;Apple 的 license_probe 会写
#                    到 $LUX_BUILD_ROOT/verify,可用 LUX_VERIFY_ROOT 再指开)。
#
# 任何一条检查失败 → 退出码 1。无参调用只看 Apple 的 $LUX_TARGETS,与加入 Android 前一致。
#
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
LUX=$(cd "$HERE/.." && pwd)
REPO=$(cd "$LUX/.." && pwd)
BUILD_ROOT=${LUX_BUILD_ROOT:-$LUX/.build}
VERIFY_ROOT=${LUX_VERIFY_ROOT:-$BUILD_ROOT/verify}

# shellcheck source=../config/ffmpeg-ios.conf
. "$LUX/config/ffmpeg-ios.conf"
# Android 白名单/目标列表(与 Apple 同源 ffmpeg-common.conf)。source 本身不探测 NDK,
# NDK 工具只在真正校验 Android 目标时才解析(见 android_tools)。
# shellcheck source=../config/ffmpeg-android.conf
. "$LUX/config/ffmpeg-android.conf"

# 每个目标用自己平台的 conf 重新填 LUX_* 白名单变量:两份 conf 共用 ffmpeg-common.conf,
# 平台差异(Apple 的 *_at / videotoolbox 与 Android 的 mediacodec)在各自的 conf 里。
load_platform_conf() { # $1 = target
    case "$1" in
        android-*) . "$LUX/config/ffmpeg-android.conf" ;;
        *)         . "$LUX/config/ffmpeg-ios.conf" ;;
    esac
}

usage() {
    # 只打印文件头的注释块:遇到第一行非注释就停,不把源码打出来,也不硬编码行号。
    awk 'NR >= 3 { if (/^#/) { sub(/^# ?/, ""); print } else exit }' "$0"
}

# 纯 shell 词分割填数组:bash 3.2 的 `read -a ... <<<` 会为 here-string 建临时文件
# (走 TMPDIR),只读/不可写环境里可能静默得到空数组 —— 那会让后面的循环一个目标
# 都不查,最后以 "failures: 0 / RESULT: PASS" 误报通过。
append_targets() { # $1 = 空格分隔的目标列表
    local _w
    for _w in $1; do targets+=("$_w"); done
}

targets=()
for arg in "$@"; do
    case "$arg" in
        android) append_targets "$LUX_ANDROID_TARGETS" ;;
        all)
            append_targets "$LUX_TARGETS"
            append_targets "$LUX_ANDROID_TARGETS"
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            targets+=("$arg")
            ;;
    esac
done
# 无参:与历史行为一致,只查 Apple 的 $LUX_TARGETS(Android 目标必须显式点名)。
[ ${#targets[@]} -gt 0 ] || append_targets "$LUX_TARGETS"
# 解析后立刻断言:空目标列表必须显式报错,绝不能落到 summary 的 0 failures。
if [ ${#targets[@]} -eq 0 ]; then
    printf 'error: 目标列表为空(检查 LUX_TARGETS / LUX_ANDROID_TARGETS,或显式传入目标名)\n' >&2
    exit 2
fi

FAILS=0
WARNS=0
pass() { printf '  [ok]   %s\n' "$*"; }
fail() { printf '  [FAIL] %s\n' "$*"; FAILS=$((FAILS + 1)); }
warn() { printf '  [warn] %s\n' "$*"; WARNS=$((WARNS + 1)); }
hdr()  { printf '\n== %s\n' "$*"; }

# 符号表里绝对不允许出现的东西(外部库 / GPL 组件 / 我们没构建的库)。
# theora/xvid 也只匹配外部库的 API。FFmpeg 自带的 ogg_codec 描述符
# `_ff_theora_codec` 与内建 IDCT `_ff_xvid_idct` 不是外部库(ogg/idctdsp 会参与构建)。
# 豁免:dav1d(BSD-2-Clause)、zlib(Zlib)、OpenSSL(Apache-2.0)、libxml2(MIT)、
# libvpx(BSD-3-Clause)、uavs3d(BSD-3-Clause)、xevd(BSD-3-Clause)及 Apple 侧
# libaribcaption(MIT,CoreText 后端)均与 LGPL-2.1+ 兼容,以静态库在链接期并入;
# 许可依据见 lux/config/allowlist.md。theora 只匹配外部库 libtheora 的导出函数前缀
# (^_?th_decode_* / ^_?theora_decode_*),不误伤 FFmpeg 原生 LGPL 的 _ff_theora_decoder。
FORBIDDEN_SYMBOL_RE='x264|x265|fdk|fdkaac|(^|_)xvid_(global|encore|decore|image|plugin|version)|vidstab|xavs|^_?(pp_postprocess|pp_get_context|postproc_(version|configuration|license))|mp3lame|libmp3lame|^_?(th_(decode|encode|comment|info|packet|version|granule|setup|clear|merge)|theora_(decode_|encode_|version|comment|info|packet))|svt_|svtav1|faac|vo_aacenc|opencore|libass|fribidi|fontconfig|^_?FT_(Init_FreeType|Done_FreeType|Load_Glyph|New_Face)|gnutls|libvorbis|libopus|zimg|placebo|shaderc|chromaprint|vid\.stab'
# FFmpeg 共享库的 DT_NEEDED 白名单(与 build-ffmpeg-android.sh 的 check_shared_elf 同口径):
# 只允许自家无版本号 libav*.so、libshaderc.so、libc++_shared.so 与 NDK 系统库。
# Android 上 DT_NEEDED 必须等于打包后的文件名,所以带版本号的 .so 会在这里被拦下。
ANDROID_SYSTEM_LIBS="libc.so libm.so libdl.so liblog.so libandroid.so libmediandk.so libcamera2ndk.so libvulkan.so libGLESv1_CM.so libGLESv2.so libGLESv3.so libEGL.so libOpenSLES.so libaaudio.so libjnigraphics.so libnativewindow.so libsync.so libz.so libstdc++.so"
ANDROID_ALLOWED_NEEDED="libavutil.so libswresample.so libavcodec.so libswscale.so libavfilter.so libavformat.so libshaderc.so libc++_shared.so $ANDROID_SYSTEM_LIBS"
# 符号先落到文件再 grep:直接 `nm ... | grep -q` 会让 grep 提前关闭管道,
# 在 pipefail 下把 nm 的 SIGPIPE 当失败。
dump_symbols() { # $1 = archive, $2 = 输出文件
    nm -gj "$1" 2>/dev/null | sed '/^$/d; /:$/d' > "$2"
    return 0
}

# 源码头的 GPL 标记(必须排除 LGPL 的 "Lesser ... General Public License")
src_is_gpl() {
    head -60 "$1" 2>/dev/null |
        grep -Ei 'general public license|license: *gpl|gplv[23]|gpl-[23]' |
        grep -vi 'lesser' |
        grep -qi .
}

# 补丁集:BUILD-INFO 里记录的指纹必须等于仓库当前 lux/patches 的指纹,
# 否则说明产物和源码不对应(改了补丁没重建,或者构建时没打补丁)。
check_patches() { # $1 = build dir, $2 = 构建脚本名(默认 build-ffmpeg.sh)
    local build=$1 script=${2:-build-ffmpeg.sh}
    local info="$build/BUILD-INFO.txt"
    local digest count rec

    digest=$("$LUX/build/apply-patches.sh" digest 2>/dev/null) || { fail "读取补丁集指纹失败"; return; }
    count=$("$LUX/build/apply-patches.sh" count 2>/dev/null)

    if [ ! -f "$info" ]; then
        fail "缺少 $info(不是用 lux/build/$script 构建的?)"
        return
    fi
    rec=$(sed -n 's/^patches_digest=//p' "$info")
    case "$rec" in
        "")
            fail "BUILD-INFO.txt 没有 patches_digest(产物早于补丁集)"
            ;;
        "$digest")
            pass "补丁集一致:$count 条,$digest"
            ;;
        *)
            fail "补丁集指纹不一致:产物 $rec ≠ 仓库 $digest(需要重新构建)"
            ;;
    esac
}

# ---------------------------------------------------------------------------
# 单个 Apple 目标的检查
# ---------------------------------------------------------------------------
verify_apple_target() {
    local target=$1
    local build="$BUILD_ROOT/$target"
    local install="$build/install"
    local logdir="$BUILD_ROOT/logs"
    local tag

    hdr "target: $target"
    load_platform_conf "$target"
    ff_target_setup "$target" || { fail "unknown target $target"; return; }

    if [ ! -f "$build/config.h" ]; then
        fail "$build/config.h 不存在 — 先运行 lux/build/build-ffmpeg.sh $target"
        return
    fi

    # license_probe 要编译/运行,探针与 clang 的 TMPDIR 都落在构建根下(默认 lux/.build)。
    mkdir -p "$VERIFY_ROOT" "$BUILD_ROOT/tmp"
    export TMPDIR="$BUILD_ROOT/tmp"

    # ---------------------------------------------------------------- 1. 产物
    local lib missing=""
    for lib in $LUX_STATIC_LIBS; do
        [ -f "$install/lib/$lib" ] || missing="$missing $lib"
    done
    if [ -n "$missing" ]; then
        fail "缺少静态库:$missing"
        return
    fi
    pass "静态库齐全: $(printf '%s ' $LUX_STATIC_LIBS)"

    # 产物必须由当前补丁集生成
    check_patches "$build"

    # 不该出现的库文件(avfilter/swscale 自 F2 起是白名单内的产物)
    for lib in libavdevice.a libpostproc.a; do
        [ -f "$install/lib/$lib" ] && fail "不该存在的产物 $lib"
    done

    # ---------------------------------------------------------------- 2. 许可开关
    local check
    for check in "CONFIG_GPL 0" "CONFIG_NONFREE 0" "CONFIG_VERSION3 0" \
                 "CONFIG_LGPLV3 0" "CONFIG_AVFILTER 1" "CONFIG_SWSCALE 1" \
                 "CONFIG_AVDEVICE 0" "CONFIG_NETWORK 1" "CONFIG_OPENSSL 1" \
                 "CONFIG_ZLIB 1" "CONFIG_LIBDAV1D 1" "CONFIG_LIBXML2 1" \
                 "CONFIG_LIBVPX 1" "CONFIG_LIBUAVS3D 1" "CONFIG_LIBXEVD 1" \
                 "CONFIG_LIBARIBCAPTION 1" "CONFIG_SECURETRANSPORT 0"; do
        local name=${check% *} want=${check#* }
        if grep -qE "^#define $name ${want}$" "$build/config.h"; then
            pass "config.h: $name = $want"
        else
            fail "config.h: $name 不是 $want (实际: $(grep -E "^#define $name " "$build/config.h" || echo '<缺失>'))"
        fi
    done

    # configure 的 License: 行
    local cfg_log="$logdir/$target-configure.log"
    local license_line=""
    [ -f "$cfg_log" ] && license_line=$(grep -m1 '^License:' "$cfg_log")
    case "$license_line" in
        "License: LGPL version 2.1 or later") pass "configure: $license_line" ;;
        "") fail "找不到 $cfg_log 里的 License: 行" ;;
        *)  fail "configure: 意外的许可行 '$license_line'" ;;
    esac

    # configure 参数里不得有 GPL/nonfree/外部编码库
    if [ -f "$build/configure.opts.txt" ]; then
        if grep -Eq -e "$LUX_FORBIDDEN_OPTS" "$build/configure.opts.txt"; then
            fail "configure 参数含禁用项: $(grep -E -e "$LUX_FORBIDDEN_OPTS" "$build/configure.opts.txt" | tr '\n' ' ')"
        else
            pass "configure 参数无 --enable-gpl/--enable-nonfree/外部 GPL 库"
        fi
        grep -q -- '--disable-gpl' "$build/configure.opts.txt" \
            && pass "configure 参数含 --disable-gpl" || fail "configure 参数缺 --disable-gpl"
        grep -q -- '--disable-nonfree' "$build/configure.opts.txt" \
            && pass "configure 参数含 --disable-nonfree" || fail "configure 参数缺 --disable-nonfree"
    else
        fail "$build/configure.opts.txt 不存在(不是用 lux/build/build-ffmpeg.sh 构建的?)"
    fi

    # D3 / P0-P3 增强的硬断言:核心新增组件必须生效,被排除的淘汰协议必须没被 select 回来。
    local want_comp comp_re
    for want_comp in CONFIG_TSCC_DECODER CONFIG_DTLS_PROTOCOL CONFIG_FFRTMPCRYPT_PROTOCOL \
                     CONFIG_DASH_DEMUXER CONFIG_VVC_DECODER CONFIG_APV_DECODER \
                     CONFIG_THEORA_DECODER CONFIG_LIBVPX_VP9_DECODER \
                     CONFIG_LIBUAVS3D_DECODER CONFIG_LIBXEVD_DECODER \
                     CONFIG_LIBARIBCAPTION_DECODER; do
        grep -qE "^#define $want_comp 1$" "$build/config_components.h" \
            && pass "config_components.h: $want_comp = 1" \
            || fail "config_components.h: $want_comp 不是 1"
    done
    for comp_re in CONFIG_RTMPE_PROTOCOL CONFIG_RTMPTE_PROTOCOL; do
        if grep -qE "^#define $comp_re 1$" "$build/config_components.h"; then
            fail "config_components.h: $comp_re 被意外启用(应保持 0)"
        else
            pass "config_components.h: $comp_re = 0"
        fi
    done

    # ---------------------------------------------------------------- 3. avutil_license()
    local probe_dir="$VERIFY_ROOT/$target"
    mkdir -p "$probe_dir"
    if [ "$target" = macos-arm64 ]; then
        cat > "$probe_dir/license_probe.c" <<'EOF'
#include <stdio.h>
#include <libavutil/avutil.h>
int main(void) { printf("%s\n", avutil_license()); return 0; }
EOF
        local deps_prefix="$BUILD_ROOT/deps/$target/install"
        if xcrun --sdk macosx clang $FF_MIN_FLAG -isysroot "$FF_SDK_PATH" \
                -I"$install/include" -o "$probe_dir/license_probe" \
                "$probe_dir/license_probe.c" "$install/lib/libavutil.a" \
                -L"$deps_prefix/lib" -lssl -lcrypto -lz \
                -framework CoreFoundation -framework Security > "$probe_dir/probe-build.log" 2>&1; then
            local lic_out
            lic_out=$("$probe_dir/license_probe" 2>&1)
            case "$lic_out" in
                LGPL*) pass "avutil_license() = $lic_out" ;;
                *)     fail "avutil_license() = '$lic_out'(应以 LGPL 开头)" ;;
            esac
        else
            fail "license_probe 编译失败,见 $probe_dir/probe-build.log"
        fi
    else
        # 交叉编译的产物不能在本机运行:改为检查归档里嵌入的许可标识
        # (avutil_license() 返回的 "LGPL version 2.1 or later" 会以
        #  "libavutil license: LGPL version 2.1 or later" 的形式留在 .o 里)
        local lic_strings lic_lower
        lic_strings=$(strings -a "$install/lib/libavutil.a" |
                      grep -iE 'license:.*(lgpl|gpl|nonfree)' | sort -u)
        lic_lower=$(printf '%s\n' "$lic_strings" | tr 'A-Z' 'a-z')
        case "$lic_lower" in
            *"license: lgpl version 2.1 or later"*)
                pass "libavutil.a 内嵌许可标识: $(printf '%s' "$lic_strings" | tr '\n' '|')" ;;
            *)
                fail "libavutil.a 内找不到 LGPL 2.1 许可标识(实际: $(printf '%s' "$lic_strings" | tr '\n' '|'))" ;;
        esac
        if printf '%s\n' "$lic_lower" | grep -qE 'license: *(gpl|nonfree)'; then
            fail "libavutil.a 内嵌了非 LGPL 的许可标识: $(printf '%s' "$lic_strings" | tr '\n' '|')"
        else
            pass "libavutil.a 内没有 GPL/nonfree 许可标识"
        fi
    fi

    # ---------------------------------------------------------------- 4. GPL 源文件审计
    # 用 .d 依赖文件反查每个 .o 的源文件,再扫源码头的许可标记。
    local d src gpl_hits="" scanned=0
    while IFS= read -r d; do
        src=$(sed -e 's/\\$//' -e 's/[ 	][ 	]*/\n/g' "$d" | grep -E '\.(c|S|asm)$' | head -1)
        [ -n "$src" ] || continue
        scanned=$((scanned + 1))
        case "$src" in
            src/*) src="$build/$src" ;;
        esac
        if [ -f "$src" ] && src_is_gpl "$src"; then
            gpl_hits="$gpl_hits ${src#"$build"/}"
        fi
    done < <(find "$build" -name '*.d' -type f)
    if [ -n "$gpl_hits" ]; then
        fail "被编译的源文件里有 GPL 代码:$gpl_hits"
    else
        pass "GPL 源文件审计: 扫描 $scanned 个源文件,0 个 GPL 标记"
    fi

    # 已知的上游 GPL 文件(修过的),确认没有进归档
    local archive member bad_members=""
    for archive in "$install/lib"/*.a; do
        for member in $(ar t "$archive" | grep -E '^(ac3dsp_init_aarch64|ac3dsp_neon)\.o$'); do
            bad_members="$bad_members $(basename "$archive"):$member"
        done
    done
    [ -z "$bad_members" ] \
        && pass "归档内无已知 GPL 目标文件 (ac3dsp_init_aarch64.o / ac3dsp_neon.o)" \
        || fail "归档含已知 GPL 目标文件:$bad_members"

    # ---------------------------------------------------------------- 5. 符号表
    local hits symbols_ok=1 symdir="$probe_dir/symbols"
    mkdir -p "$symdir"
    for archive in "$install/lib"/*.a; do
        lib=$(basename "$archive")
        dump_symbols "$archive" "$symdir/$lib.txt"
        local symfile="$symdir/$lib.txt"
        # B+:libavfilter / libswscale 的 Vulkan 后端动态引用 shaderc(Apache-2.0)。
        # 这里只检查该库本身,不把 shaderc_* 当成静态吞入;正向确认引用确实存在。
        case "$lib" in
            libavfilter.a|libswscale.a)
                if grep -q '^_shaderc_compile_into_spv$' "$symfile"; then
                    pass "$lib: 动态引用 shaderc(Apache-2.0,非静态并入)"
                else
                    fail "$lib: 找不到 shaderc_compile_into_spv 引用(CONFIG_LIBSHADERC 异常)"
                    symbols_ok=0
                fi
                grep -v 'shaderc' "$symfile" > "$symfile.check" || true
                symfile="$symfile.check" ;;
        esac
        hits=$(grep -Ei -e "$FORBIDDEN_SYMBOL_RE" "$symfile" | sort -u)
        if [ -n "$hits" ]; then
            fail "$lib 符号表含禁用符号: $(printf '%s ' $hits)"
            symbols_ok=0
        fi
    done
    [ "$symbols_ok" = 1 ] && pass "符号表干净: 无 x264/x265/fdk/xvid/vidstab/postproc/未纳入的外部库符号(dav1d/zlib/OpenSSL 例外,许可见 allowlist)"

    # 正向确认:确实是我们构建的库(不是空归档/占位文件)
    for lib in libavformat.a libavcodec.a libavutil.a libswresample.a; do
        if grep -qE '^_(av|swr)' "$symdir/$lib.txt"; then
            pass "$lib 含 $(grep -cE '^_(av|swr)' "$symdir/$lib.txt") 个 av*/swr* 符号"
        else
            fail "$lib 里没有 av*/swr* 符号"
        fi
    done

    # ---------------------------------------------------------------- 6. 平台 / 架构 / 最低系统
    local lipo_out
    lipo_out=$(lipo -info "$install/lib/libavcodec.a" 2>&1)
    case "$lipo_out" in
        *"architecture: arm64"*) pass "lipo: $(printf '%s' "$lipo_out" | sed 's/.*architecture/architecture/')" ;;
        *) fail "lipo 不是 arm64: $lipo_out" ;;
    esac

    # vtool 不接受 .a,先抽一个成员出来看 LC_BUILD_VERSION
    ( cd "$probe_dir" && rm -f version.o && ar x "$install/lib/libavcodec.a" version.o ) >/dev/null 2>&1
    if [ -f "$probe_dir/version.o" ]; then
        local vt platform minos
        vt=$(vtool -show-build "$probe_dir/version.o" 2>&1)
        platform=$(printf '%s\n' "$vt" | awk '/platform /{print $2; exit}')
        minos=$(printf '%s\n' "$vt" | awk '/minos /{print $2; exit}')
        local want_platform want_minos
        case "$target" in
            ios-arm64)     want_platform=IOS;          want_minos=17.0 ;;
            ios-sim-arm64) want_platform=IOSSIMULATOR; want_minos=17.0 ;;
            macos-arm64)   want_platform=MACOS;        want_minos=14.0 ;;
        esac
        [ "$platform" = "$want_platform" ] \
            && pass "vtool: platform $platform" \
            || fail "vtool: platform '$platform' != $want_platform"
        [ "$minos" = "$want_minos" ] \
            && pass "vtool: minos $minos" \
            || fail "vtool: minos '$minos' != $want_minos"
    else
        fail "无法从 libavcodec.a 抽出 version.o 做 vtool 检查"
    fi

    # ---------------------------------------------------------------- 6b. B+ Vulkan 运行时开关
    local cfg_h="$build/config.h"
    if grep -q '^#define CONFIG_VULKAN 1$' "$cfg_h"; then
        pass "CONFIG_VULKAN=1"
    else
        fail "CONFIG_VULKAN 不是 1(B+ 的 Vulkan 运行时未编入)"
    fi
    if grep -q '^#define CONFIG_LIBSHADERC 1$' "$cfg_h"; then
        pass "CONFIG_LIBSHADERC=1"
    else
        fail "CONFIG_LIBSHADERC 不是 1(--enable-libshaderc 未生效)"
    fi

    # ---------------------------------------------------------------- 7. 组件对账
    local cc="$build/config_components.h"
    local kind suffix want enabled_list extra
    for kind in demuxer:DEMUXER muxer:MUXER parser:PARSER decoder:DECODER \
                encoder:ENCODER bsf:BSF protocol:PROTOCOL hwaccel:HWACCEL \
                filter:FILTER; do
        suffix=${kind#*:}
        case "$kind" in
            demuxer*) want=$LUX_DEMUXERS ;;
            muxer*)   want=$LUX_MUXERS ;;
            parser*)  want=$LUX_PARSERS ;;
            decoder*) want=$LUX_DECODERS ;;
            encoder*) want=$LUX_ENCODERS ;;
            bsf*)     want=$LUX_BSFS ;;
            protocol*) want=$LUX_PROTOCOLS ;;
            hwaccel*) want=$LUX_HWACCELS ;;
            filter*)  want=$LUX_FILTERS ;;
        esac
        enabled_list=$(grep -E "^#define CONFIG_[A-Z0-9_]+_${suffix} 1\$" "$cc" |
                       sed -E "s/^#define CONFIG_//; s/_${suffix} 1\$//" | tr 'A-Z' 'a-z' | sort)
        local v missing_comp=""
        for v in $want; do
            printf '%s\n' "$enabled_list" | grep -qx "$v" || missing_comp="$missing_comp $v"
        done
        if [ -n "$missing_comp" ]; then
            fail "$kind 白名单项未生效:$missing_comp"
        else
            pass "$kind 白名单 $(printf '%s' "$want" | wc -w | tr -d ' ') 项全部生效"
        fi
        extra=$(comm -13 <(printf '%s\n' $want | tr 'A-Z' 'a-z' | sort -u) \
                        <(printf '%s\n' "$enabled_list") 2>/dev/null | tr '\n' ' ')
        [ -n "${extra// /}" ] && warn "$kind 额外启用了(configure 自动 select): $extra"
    done

    # Metal 滤镜:只有 CONFIG_METAL=1 时才是构建承诺(否则是环境里没装 Metal Toolchain)
    if grep -qE '^#define CONFIG_METAL 1$' "$cc"; then
        local mf missing_m=""
        for mf in $LUX_FILTERS_METAL; do
            grep -qE "^#define CONFIG_$(printf '%s' "$mf" | tr 'a-z' 'A-Z')_FILTER 1$" "$cc" \
                || missing_m="$missing_m $mf"
        done
        [ -z "$missing_m" ] && pass "Metal 滤镜齐全: $LUX_FILTERS_METAL" \
                            || fail "Metal 滤镜未生效:$missing_m"
    else
        warn "CONFIG_METAL=0(没装 Metal Toolchain),Metal 滤镜未启用: $LUX_FILTERS_METAL"
    fi

    # 启用的解码器/编码器里不能出现 GPL/未纳入的外部组件名
    local gpl_comp
    gpl_comp=$(grep -E "^#define CONFIG_[A-Z0-9_]+_(DECODER|ENCODER) 1\$" "$cc" |
               grep -Ei 'X264|X265|FDK|XVID|VIDSTAB|XAVS|MP3LAME|LIBTHEORA') || true
    [ -z "$gpl_comp" ] && pass "启用的 codec 里没有 GPL/external 组件" \
                       || fail "启用了 GPL/external codec: $(printf '%s ' $gpl_comp)"

    # ---------------------------------------------------------------- 8. 体积
    local total=0 size
    for lib in $LUX_STATIC_LIBS; do
        size=$(stat -f %z "$install/lib/$lib")
        total=$((total + size))
        printf '  [size] %-16s %9d bytes\n' "$lib" "$size"
    done
    printf '  [size] %-16s %9d bytes\n' TOTAL "$total"
}

# ---------------------------------------------------------------------------
# Android 目标:静态/共享产物、补丁指纹、许可开关、ELF 硬约束、组件对账
# ---------------------------------------------------------------------------
# 从构建目录的 config.h / config_components.h 读一个宏的值;宏不存在时输出空。
# FFmpeg 8.1 把库级开关放 config.h、组件开关放 config_components.h,两处都看。
macro_val() { # $1 = build dir, $2 = macro name
    grep -h -m1 -E "^#define $2 [01]$" "$1/config.h" "$1/config_components.h" 2>/dev/null |
        awk '{ print $3 }' | head -1
}

# NDK 的 llvm-readelf / llvm-nm(ELF 符号没有 Mach-O 的前导下划线)。没有 NDK 时退回
# PATH 上的 llvm-readelf/llvm-nm:纯产物校验不需要编译器,只读 ELF。
#
# 这里只调用 deps-target.sh 里的只读辅助函数,不调用 deps_target_setup:后者会往
# $REPO/lux/.build/deps/<target>/meson-cross.ini 写交叉文件,校验脚本必须保持只读。
android_tools() { # $1 = target(仅用于日志;readelf/nm 与 ABI 无关)
    local c ndk toolchain ndk_version
    ANDROID_READELF=""
    ANDROID_NM=""
    ANDROID_TOOLS_SOURCE=""
    if ndk=$(deps_android_find_ndk 2>/dev/null); then
        if toolchain=$(deps_android_pick_host_prebuilt "$ndk/toolchains/llvm/prebuilt" 2>/dev/null); then
            ANDROID_READELF="$toolchain/bin/llvm-readelf"
            ANDROID_NM="$toolchain/bin/llvm-nm"
            if [ -x "$ANDROID_READELF" ] && [ -x "$ANDROID_NM" ]; then
                ndk_version=$(sed -n 's/^Pkg\.Revision *= *//p' "$ndk/source.properties" 2>/dev/null | head -1)
                ANDROID_TOOLS_SOURCE="NDK r${ndk_version:-?}"
                return 0
            fi
        fi
    fi
    for c in llvm-readelf readelf; do
        command -v "$c" >/dev/null 2>&1 && { ANDROID_READELF=$(command -v "$c"); break; }
    done
    for c in llvm-nm nm; do
        command -v "$c" >/dev/null 2>&1 && { ANDROID_NM=$(command -v "$c"); break; }
    done
    [ -n "$ANDROID_READELF" ] && [ -n "$ANDROID_NM" ] || return 1
    ANDROID_TOOLS_SOURCE="PATH ($(basename "$ANDROID_READELF") / $(basename "$ANDROID_NM"))"
}

# 用 *.d 依赖文件反查全部编译/包含的源文件(全深度:libavcodec/arm/、libavcodec/aarch64/
# 也在里面),再按前 60 行的许可标记分类。结果放在 AUDIT_* 全局变量里:
#   AUDIT_DCOUNT      .d 文件数
#   AUDIT_SCANNED     实际存在且可读的仓库内源文件数(去重)
#   AUDIT_MISSING     .d 里声称属于本仓库、但不存在/不可读的源码(必须 FAIL)
#   AUDIT_AWK_RC      awk 扫描的退出码(非 0 必须 FAIL,不能当 0 命中放行)
#   AUDIT_GPL_CODE    有 GPL 标记的 .c/.S/.s/.asm(相对 REPO)
#   AUDIT_GPL_HEADERS 有 GPL 标记的头文件(相对 REPO)
#
# 这里不用 `while read; do grep; done` 逐文件起进程:986 个 .d × 每行几十个依赖会
# 起上万个 grep/head,在外置盘上要十几秒;合成一份去重清单后交给单个 awk 只要 1 秒。
# 判定顺序必须先认 LGPL 再认 GPL("Lesser General Public License" 换行后会剩
# 只含 "General Public License" 的行,顺序反了会把 LGPL 文件误判成 GPL)。
android_gpl_audit() { # $1 = build dir
    local build=$1 list hits f existing="" missing="" awk_rc=0
    AUDIT_SCANNED=0
    AUDIT_DCOUNT=$(find "$build" -name '*.d' -type f | wc -l | tr -d ' ')
    list=$(find "$build" -name '*.d' -type f -exec cat {} + 2>/dev/null |
           sed -e 's/^[^:]*://' -e 's/\\$//' | tr ' \\' '\n\n' |
           grep -E '\.(c|S|s|asm|h|hpp)$' |
           sed "s|^src/|$REPO/|" | grep "^$REPO/" | sort -u)

    # 先验证清单里每一项真实存在且可读:构建目录可能来自别的检出/半拷贝,或者
    # src/ 的路径映射失效。只要"声称属于本仓库"的源码缺失,就是硬错误 ——
    # 它会让实际扫描悄悄少文件,再用 "0 个 GPL 命中" 放行。
    for f in $list; do
        if [ ! -f "$f" ]; then
            missing="$missing ${f#"$REPO"/}"
        elif [ ! -r "$f" ]; then
            missing="$missing ${f#"$REPO"/}(不可读)"
        else
            existing="$existing $f"
            AUDIT_SCANNED=$((AUDIT_SCANNED + 1))
        fi
    done

    hits=""
    if [ -n "$existing" ]; then
        hits=$(awk '
            FNR == 1 { n = 0 }
            FNR <= 60 {
                line = tolower($0)
                if (line ~ /lesser general public license|gnu lgpl|lgpl[- ]?v?[23]|lgpl version|license: *lgpl/)
                    lgpl[FILENAME] = 1
                else if (line ~ /gnu general public license|license: *gpl|gplv[23]|gpl-[23]/)
                    gpl[FILENAME] = 1
            }
            END { for (f in gpl) if (!(f in lgpl)) print f }
        ' $existing)
        # 关键:awk 失败(打不开文件、语法/内存错误等)时 END 可能没跑,输出为空;
        # 不检查退出码就会把"扫描失败"当成"0 个 GPL 命中"。
        awk_rc=$?
    fi
    AUDIT_MISSING="$missing"
    AUDIT_AWK_RC="$awk_rc"
    hits=$(printf '%s\n' "$hits" | sed "s|^$REPO/||" | grep . | sort -u)
    AUDIT_GPL_CODE=$(printf '%s\n' "$hits" | grep -E '\.(c|S|s|asm)$' || true)
    AUDIT_GPL_HEADERS=$(printf '%s\n' "$hits" | grep -vE '\.(c|S|s|asm)$' | grep . || true)
}

# 共享 .so 的 ELF 硬约束:架构、无版本号 SONAME、无 RPATH/RUNPATH、无 TEXTREL、
# LOAD 段 16KB(0x4000)对齐(64 位必查;32 位当前产物也是 0x4000,一起守住)。
android_check_shared_elf() { # $1 = target, $2 = lib dir
    local target=$1 libdir=$2 lib f machine want_machine soname textrel aligns a badalign
    local needed bad_needed
    case "$target" in
        android-arm64)  want_machine='AArch64' ;;
        android-armv7a) want_machine='ARM' ;;
    esac
    for lib in $LUX_SHARED_LIBS; do
        f="$libdir/$lib"
        if [ ! -f "$f" ]; then
            fail "缺少共享库 $lib($libdir)"
            continue
        fi

        machine=$("$ANDROID_READELF" -h "$f" 2>/dev/null | sed -n 's/^ *Machine: *//p' | head -1)
        case "$machine" in
            *"$want_machine"*) pass "$lib: 架构 $machine" ;;
            *) fail "$lib: 架构 '${machine:-<读不到>}' (期望 $want_machine)" ;;
        esac

        soname=$("$ANDROID_READELF" -d "$f" 2>/dev/null | sed -n 's/.*(SONAME).*\[\(.*\)\]/\1/p')
        [ "$soname" = "$lib" ] && pass "$lib: SONAME=$soname" \
            || fail "$lib: SONAME=${soname:-<无>}(必须是无版本号的 $lib)"

        # DT_NEEDED 只允许无版本号 libav*.so / libshaderc.so / libc++_shared.so 与
        # NDK 系统库;意外外部库、.dylib、带版本号的 .so 都在这里拦截。
        bad_needed=""
        while IFS= read -r needed; do
            [ -n "$needed" ] || continue
            case " $ANDROID_ALLOWED_NEEDED " in
                *" $needed "*) ;;
                *) bad_needed="$bad_needed $needed" ;;
            esac
        done < <("$ANDROID_READELF" -d "$f" 2>/dev/null | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p')
        [ -z "$bad_needed" ] && pass "$lib: DT_NEEDED 全部在白名单内" \
                             || fail "$lib: 非法 DT_NEEDED:$bad_needed"

        # 用 grep -c 而不是 grep -q:grep -q 提前关管道会让 readelf 收到 SIGPIPE,
        # pipefail 下把"有 RPATH"误判成通过。GNU grep 没命中时退出 1,所以 || true。
        local rpath_count
        rpath_count=$("$ANDROID_READELF" -d "$f" 2>/dev/null | grep -cE '\((RPATH|RUNPATH)\)' || true)
        if [ "$rpath_count" -gt 0 ]; then
            fail "$lib: 产物里不允许 RPATH/RUNPATH(构建机路径会进 APK)"
        else
            pass "$lib: 无 RPATH/RUNPATH"
        fi

        # grep -c 不用 -q:提前关管道会让 readelf 吃 SIGPIPE,pipefail 下误判。
        textrel=$("$ANDROID_READELF" -d "$f" 2>/dev/null | grep -c '(TEXTREL)')
        [ "$textrel" -eq 0 ] && pass "$lib: 无 TEXTREL" \
            || fail "$lib: 含 TEXTREL(Android 6.0+ 禁止 text relocation)"

        aligns=$("$ANDROID_READELF" -l "$f" 2>/dev/null | awk '$1 == "LOAD" { print $NF }' | sort -u)
        badalign=""
        for a in $aligns; do
            [ "$a" = "0x4000" ] || badalign="$badalign $a"
        done
        if [ -z "$aligns" ]; then
            fail "$lib: 读不到 LOAD 段"
        elif [ -n "$badalign" ]; then
            fail "$lib: LOAD 段对齐必须是 0x4000(16KB),实测:$badalign"
        else
            pass "$lib: LOAD 段对齐 0x4000(16KB)"
        fi
    done
}

# 静态归档符号表:GPL/未纳入的外部库符号一个都不能有;libavfilter/libswscale 允许
# 动态引用 shaderc(Apache-2.0),但必须确认这个引用真的存在。ELF 符号**没有**前导
# 下划线,所以正向匹配写成 ^_?(av|swr) / ^_?shaderc_... 以兼容两种命名。
android_check_archive_symbols() { # $1 = static lib dir
    local libdir=$1 archive lib syms check_syms hits n bad=0
    for archive in "$libdir"/*.a; do
        [ -f "$archive" ] || continue
        lib=$(basename "$archive")
        syms=$("$ANDROID_NM" -gj "$archive" 2>/dev/null | sed '/^$/d; /:$/d')
        check_syms=$syms
        case "$lib" in
            libavfilter.a|libswscale.a)
                n=$(printf '%s\n' "$syms" | grep -cE '^_?shaderc_compile_into_spv$' || true)
                if [ "$n" -gt 0 ]; then
                    pass "$lib: 动态引用 shaderc(Apache-2.0,非静态并入)"
                else
                    fail "$lib: 找不到 shaderc_compile_into_spv 引用(CONFIG_LIBSHADERC 异常)"
                    bad=1
                fi
                check_syms=$(printf '%s\n' "$syms" | grep -v 'shaderc' || true)
                ;;
        esac
        hits=$(printf '%s\n' "$check_syms" | grep -Ei -e "$FORBIDDEN_SYMBOL_RE" | sort -u || true)
        if [ -n "$hits" ]; then
            fail "$lib 符号表含禁用符号: $(printf '%s ' $hits)"
            bad=1
        fi
    done
    [ "$bad" -eq 0 ] \
        && pass "符号表干净: 无 x264/x265/fdk/xvid/vidstab/postproc/未纳入的外部库符号(dav1d/zlib/OpenSSL 例外,许可见 allowlist)"
}

# 共享 .so:静态并入的 dav1d/zlib/OpenSSL 不能在动态符号表里留 UND;同时正向确认
# 它们确实被并进来了(静态链接后是局部符号 t,所以要看完整符号表而不是 -D)。
android_check_shared_symbols() { # $1 = shared lib dir
    local libdir=$1 lib f und bad allsyms n
    allsyms=""
    for lib in $LUX_SHARED_LIBS; do
        f="$libdir/$lib"
        [ -f "$f" ] || continue
        und=$("$ANDROID_READELF" --dyn-syms "$f" 2>/dev/null | awk '$7 == "UND" { print $8 }')
        bad=$(printf '%s\n' "$und" |
              grep -E '^(dav1d_|inflate|deflate|zlibVersion|uncompress|crc32|SSL_|OPENSSL_|EVP_|CRYPTO_|SHA256_|X509_|vpx_codec_|xmlCheckVersion|xmlReadMemory|uavs3d_|xevd_)' |
              head -10 | tr '\n' ' ' || true)
        [ -z "${bad// /}" ] && pass "$lib: 动态符号表无静态依赖遗留的 UND" \
                            || fail "$lib: 有未定义的静态依赖符号:$bad"
        allsyms="$allsyms
$("$ANDROID_NM" "$f" 2>/dev/null | awk '{ print $NF }')"
    done

    # 正向:七组静态并入的外部库至少要在一个 .so 里是"已定义"。
    n=$(printf '%s\n' "$allsyms" | grep -cE '^dav1d_' || true)
    [ "$n" -gt 0 ] && pass "静态并入 dav1d: $n 个已定义符号" \
                   || fail "所有 .so 里都找不到 dav1d_* 已定义符号(CONFIG_LIBDAV1D 未真正并入)"
    n=$(printf '%s\n' "$allsyms" | grep -cE '^(SSL_|OPENSSL_|EVP_)' || true)
    [ "$n" -gt 0 ] && pass "静态并入 OpenSSL: $n 个已定义符号" \
                   || fail "所有 .so 里都找不到 SSL_/OPENSSL_/EVP_ 已定义符号(CONFIG_OPENSSL 未真正并入)"
    n=$(printf '%s\n' "$allsyms" | grep -cE '^(zlibVersion|inflate|uncompress)$' || true)
    [ "$n" -gt 0 ] && pass "静态并入 zlib: $n 个已定义符号" \
                   || fail "所有 .so 里都找不到 zlibVersion/inflate/uncompress 已定义符号(CONFIG_ZLIB 未真正并入)"
    n=$(printf '%s\n' "$allsyms" | grep -cE '^vpx_codec_' || true)
    [ "$n" -gt 0 ] && pass "静态并入 libvpx: $n 个已定义符号" \
                   || fail "所有 .so 里都找不到 vpx_codec_* 已定义符号(CONFIG_LIBVPX 未真正并入)"
    n=$(printf '%s\n' "$allsyms" | grep -cE '^xml(CheckVersion|ReadMemory|FreeDoc)$' || true)
    [ "$n" -gt 0 ] && pass "静态并入 libxml2: $n 个已定义符号" \
                   || fail "所有 .so 里都找不到 xml* 已定义符号(CONFIG_LIBXML2 未真正并入)"
    n=$(printf '%s\n' "$allsyms" | grep -cE '^uavs3d_' || true)
    [ "$n" -gt 0 ] && pass "静态并入 uavs3d: $n 个已定义符号" \
                   || fail "所有 .so 里都找不到 uavs3d_* 已定义符号(CONFIG_LIBUAVS3D 未真正并入)"
    n=$(printf '%s\n' "$allsyms" | grep -cE '^xevd_' || true)
    [ "$n" -gt 0 ] && pass "静态并入 xevd: $n 个已定义符号" \
                   || fail "所有 .so 里都找不到 xevd_* 已定义符号(CONFIG_LIBXEVD 未真正并入)"

    # MediaCodec / JNI:libavutil 必须带 hwcontext_mediacodec 的类型,libavcodec 暴露
    # av_mediacodec_* 公共 API(Android 硬解的落点)。
    if [ -f "$libdir/libavutil.so" ] &&
       [ "$("$ANDROID_NM" "$libdir/libavutil.so" 2>/dev/null | grep -c 'ff_hwcontext_type_mediacodec')" -gt 0 ]; then
        pass "libavutil.so: ff_hwcontext_type_mediacodec 已编入"
    else
        fail "libavutil.so: 缺 ff_hwcontext_type_mediacodec(CONFIG_MEDIACODEC 异常)"
    fi
    n=0
    [ -f "$libdir/libavcodec.so" ] && n=$("$ANDROID_READELF" --dyn-syms "$libdir/libavcodec.so" 2>/dev/null |
                                          awk '{ print $8 }' | grep -cE '^av_mediacodec_' || true)
    [ "$n" -gt 0 ] && pass "libavcodec.so: $n 个 av_mediacodec_* 导出符号" \
                   || fail "libavcodec.so: 没有 av_mediacodec_* 导出符号(CONFIG_JNI/MEDIACODEC 异常)"
}

# 组件对账:白名单每一项都要在 config_components.h 里是 1;Android 另点 7 个
# MediaCodec 解码器与 17 个 Vulkan 滤镜。
android_check_components() { # $1 = build dir, $2 = kind label
    local build=$1 label=$2 cc="$1/config_components.h"
    local kind suffix want enabled_list v missing extra enabled_count=0 components_bad=0
    [ -f "$cc" ] || { fail "$label: 缺少 $cc"; return; }
    for kind in demuxer:DEMUXER muxer:MUXER parser:PARSER decoder:DECODER \
                encoder:ENCODER bsf:BSF protocol:PROTOCOL hwaccel:HWACCEL \
                filter:FILTER; do
        suffix=${kind#*:}
        case "$kind" in
            demuxer*)  want=$LUX_DEMUXERS ;;
            muxer*)    want=$LUX_MUXERS ;;
            parser*)   want=$LUX_PARSERS ;;
            decoder*)  want=$LUX_DECODERS ;;
            encoder*)  want=$LUX_ENCODERS ;;
            bsf*)      want=$LUX_BSFS ;;
            protocol*) want=$LUX_PROTOCOLS ;;
            hwaccel*)  want=$LUX_HWACCELS ;;
            filter*)   want=$LUX_FILTERS ;;
        esac
        enabled_list=$(grep -E "^#define CONFIG_[A-Z0-9_]+_${suffix} 1\$" "$cc" |
                       sed -E "s/^#define CONFIG_//; s/_${suffix} 1\$//" | tr 'A-Z' 'a-z' | sort || true)
        missing=""
        for v in $want; do
            printf '%s\n' "$enabled_list" | grep -qx "$v" || missing="$missing $v"
        done
        [ -n "$want" ] && enabled_count=$((enabled_count + $(printf '%s' "$want" | wc -w | tr -d ' ')))
        if [ -n "$missing" ]; then
            fail "$label $kind 白名单项未生效:$missing"
            components_bad=1
        fi
        [ -z "$want" ] && continue
        extra=$(comm -13 <(printf '%s\n' $want | tr 'A-Z' 'a-z' | sort -u) \
                        <(printf '%s\n' "$enabled_list") 2>/dev/null | tr '\n' ' ' || true)
        [ -n "${extra// /}" ] && warn "$label $kind 额外启用(configure 自动 select): $extra"
    done
    [ "$components_bad" -eq 0 ] && pass "$label: 白名单 $enabled_count 项全部生效"

    local m missing_m=""
    for m in $LUX_MEDIACODEC_DECODERS; do
        grep -qE "^#define CONFIG_$(printf '%s' "$m" | tr 'a-z' 'A-Z')_DECODER 1$" "$cc" \
            || missing_m="$missing_m $m"
    done
    [ -z "$missing_m" ] \
        && pass "$label: $(printf '%s' "$LUX_MEDIACODEC_DECODERS" | wc -w | tr -d ' ') 个 *_mediacodec_decoder 全部启用" \
        || fail "$label: MediaCodec 解码器未启用:$missing_m"

    local f missing_f=""
    for f in $LUX_FILTERS_VULKAN; do
        grep -qE "^#define CONFIG_$(printf '%s' "$f" | tr 'a-z' 'A-Z')_FILTER 1$" "$cc" \
            || missing_f="$missing_f $f"
    done
    [ -z "$missing_f" ] && pass "$label: $(printf '%s' "$LUX_FILTERS_VULKAN" | wc -w | tr -d ' ') 个 Vulkan 滤镜全部启用" \
                        || fail "$label: Vulkan 滤镜未生效:$missing_f"

    local gpl_comp
    gpl_comp=$(grep -E "^#define CONFIG_[A-Z0-9_]+_(DECODER|ENCODER) 1\$" "$cc" |
               grep -Ei 'X264|X265|FDK|XVID|VIDSTAB|XAVS|MP3LAME|LIBTHEORA|OPENCORE' || true)
    [ -z "$gpl_comp" ] && pass "$label: 启用的 codec 里没有 GPL/external 组件" \
                       || fail "$label: 启用了 GPL/external codec: $(printf '%s ' $gpl_comp)"
}

verify_android_target() {
    local target=$1
    local sbuild="$BUILD_ROOT/android-static/$target"
    local hbuild="$BUILD_ROOT/android-shared/$target"
    local slibdir="$sbuild/install/lib"
    local hlibdir="$hbuild/install/lib"
    local logdir="$BUILD_ROOT/logs"
    local hint="先运行 lux/build/build-ffmpeg-android.sh $target"
    local lib kind build log bad check name want val f p ext missing_count missing_preview

    hdr "target: $target (Android)"
    load_platform_conf "$target"
    if ! android_tools "$target"; then
        fail "找不到 readelf/nm:NDK 不可用,也没有 llvm-readelf/llvm-nm"
        return
    fi

    if [ ! -f "$sbuild/config.h" ] || [ ! -f "$hbuild/config.h" ]; then
        fail "Android 构建目录不完整:$sbuild/config.h 或 $hbuild/config.h 缺失 — $hint"
        return
    fi
    pass "ELF 工具: $ANDROID_TOOLS_SOURCE"

    # ---------------------------------------------------------------- 1. 产物
    local missing=""
    for lib in $LUX_STATIC_LIBS; do
        [ -f "$slibdir/$lib" ] || missing="$missing $lib"
    done
    [ -z "$missing" ] && pass "静态库齐全($(printf '%s' "$LUX_STATIC_LIBS" | wc -w | tr -d ' ')): $(printf '%s ' $LUX_STATIC_LIBS)" \
                      || fail "缺少静态库:$missing"
    missing=""
    for lib in $LUX_SHARED_LIBS; do
        [ -f "$hlibdir/$lib" ] || missing="$missing $lib"
    done
    [ -z "$missing" ] && pass "共享库齐全($(printf '%s' "$LUX_SHARED_LIBS" | wc -w | tr -d ' ')): $(printf '%s ' $LUX_SHARED_LIBS)" \
                      || fail "缺少共享库:$missing"

    local junk=""
    for lib in libavdevice.a libpostproc.a; do
        [ -e "$slibdir/$lib" ] && junk="$junk static:$lib"
    done
    for lib in libavdevice.so libpostproc.so; do
        [ -e "$hlibdir/$lib" ] && junk="$junk shared:$lib"
    done
    [ -z "$junk" ] && pass "无 libavdevice / libpostproc 产物" \
                   || fail "不该存在的产物:$junk"

    # ---------------------------------------------------------------- 2. 补丁指纹
    check_patches "$sbuild" build-ffmpeg-android.sh
    check_patches "$hbuild" build-ffmpeg-android.sh

    # ---------------------------------------------------------------- 3. config.h & configure
    for kind in static shared; do
        build="$BUILD_ROOT/android-$kind/$target"
        log="$logdir/android-$target-$kind-configure.log"
        bad=""
        for check in "CONFIG_GPL 0" "CONFIG_NONFREE 0" "CONFIG_VERSION3 0" \
                     "CONFIG_LGPLV3 0" "CONFIG_AVFILTER 1" "CONFIG_SWSCALE 1" \
                     "CONFIG_AVDEVICE 0" "CONFIG_NETWORK 1" "CONFIG_OPENSSL 1" \
                     "CONFIG_ZLIB 1" "CONFIG_LIBDAV1D 1" "CONFIG_LIBXML2 1" \
                     "CONFIG_LIBVPX 1" "CONFIG_LIBUAVS3D 1" "CONFIG_LIBXEVD 1" \
                     "CONFIG_VULKAN 1" \
                     "CONFIG_LIBSHADERC 1" "CONFIG_MEDIACODEC 1" "CONFIG_JNI 1" \
                     "CONFIG_SECURETRANSPORT 0" "CONFIG_VIDEOTOOLBOX 0" \
                     "CONFIG_AUDIOTOOLBOX 0" "CONFIG_COREIMAGE 0" "HAVE_ARM_CRC 0"; do
            name=${check% *} want=${check#* }
            val=$(macro_val "$build" "$name")
            [ "$val" = "$want" ] || bad="$bad $name=$want(实测 ${val:-<缺失>})"
        done
        [ -z "$bad" ] && pass "$kind config.h: 24 项许可/平台/硬解开关全部符合" \
                      || fail "$kind config.h 不符合:$bad"

        local license_line="" license_src="" cfg_log
        # 日志名在 build-ffmpeg-android.sh 里是 android-<target>-<kind>-configure.log;
        # 兼容早先少写一个 android- 前缀的命名,以及构建目录里自带的 configure 日志。
        for cfg_log in "$logdir/android-$target-$kind-configure.log" \
                       "$logdir/${target#android-}-$kind-configure.log" \
                       "$build/configure.log"; do
            [ -f "$cfg_log" ] || continue
            license_line=$(grep -m1 '^License:' "$cfg_log")
            license_src="$cfg_log"
            [ -n "$license_line" ] && break
        done
        # LUX_BUILD_ROOT 可能指向从别的 worktree 拷来的产物(只有构建目录,没有 logs/):
        # BUILD-INFO.txt 记录了同一行 configure 输出,用它兜底并明确标成 warn。
        if [ -z "$license_line" ]; then
            license_line=$(sed -n 's/^license=//p' "$build/BUILD-INFO.txt" 2>/dev/null)
            if [ -n "$license_line" ]; then
                license_line="License: $license_line"
                license_src="$build/BUILD-INFO.txt"
                warn "$kind: 找不到 configure 日志,用 $license_src 的 license= 代替"
            fi
        fi
        case "$license_line" in
            "License: LGPL version 2.1 or later") pass "$kind configure: $license_line ($license_src)" ;;
            "") fail "$kind: 没有 configure 日志也没有 BUILD-INFO license=(期望 'License: LGPL version 2.1 or later')" ;;
            *)  fail "$kind configure: 意外的许可行 '$license_line'($license_src)" ;;
        esac

        if [ -f "$build/configure.opts.txt" ]; then
            if grep -Eq -e "$LUX_ANDROID_FORBIDDEN_OPTS" "$build/configure.opts.txt"; then
                fail "$kind configure 参数含禁用项: $(grep -E -e "$LUX_ANDROID_FORBIDDEN_OPTS" "$build/configure.opts.txt" | tr '\n' ' ')"
            else
                pass "$kind configure 参数无 GPL/nonfree/version3/Apple 专属开关"
            fi
            grep -q -- '--disable-gpl' "$build/configure.opts.txt" \
                && pass "$kind configure 含 --disable-gpl" || fail "$kind configure 缺 --disable-gpl"
            grep -q -- '--disable-nonfree' "$build/configure.opts.txt" \
                && pass "$kind configure 含 --disable-nonfree" || fail "$kind configure 缺 --disable-nonfree"
        else
            fail "$build/configure.opts.txt 不存在 — $hint"
        fi
    done

    # ---------------------------------------------------------------- 4. 内嵌许可标识
    # 交叉编译的产物不能在本机运行:avutil_license() 的返回值会以
    # "libavutil license: LGPL version 2.1 or later" 留在字符串表里,static/shared 都查。
    for p in static:.a shared:.so; do
        kind=${p%%:*} ext=${p##*:}
        f="$BUILD_ROOT/android-$kind/$target/install/lib/libavutil$ext"
        if [ ! -f "$f" ]; then
            fail "缺少 $f,无法检查内嵌许可标识"
            continue
        fi
        local lic_strings lic_lower
        lic_strings=$(strings -a "$f" | grep -iE 'license:.*(lgpl|gpl|nonfree)' | sort -u)
        lic_lower=$(printf '%s\n' "$lic_strings" | tr 'A-Z' 'a-z')
        case "$lic_lower" in
            *"license: lgpl version 2.1 or later"*)
                pass "libavutil$ext 内嵌许可标识: $(printf '%s' "$lic_strings" | tr '\n' '|')" ;;
            *)
                fail "libavutil$ext 内找不到 LGPL 2.1 许可标识(实际: $(printf '%s' "$lic_strings" | tr '\n' '|'))" ;;
        esac
        val=$(printf '%s\n' "$lic_lower" | grep -cE 'license: *(gpl|nonfree)')
        [ "$val" -eq 0 ] && pass "libavutil$ext 内没有 GPL/nonfree 许可标识" \
                         || fail "libavutil$ext 内嵌了非 LGPL 的许可标识: $(printf '%s' "$lic_strings" | tr '\n' '|')"
    done

    # ---------------------------------------------------------------- 5. GPL 源文件审计
    local known="" unexpected="" audit_code="" audit_note=""
    for kind in static shared; do
        build="$BUILD_ROOT/android-$kind/$target"
        android_gpl_audit "$build"
        if [ "$AUDIT_DCOUNT" -le 0 ]; then
            fail "$kind GPL 审计没有输入: $build 下找不到任何 .d 文件"
        elif [ -n "${AUDIT_MISSING// /}" ]; then
            missing_count=$(printf '%s' "$AUDIT_MISSING" | tr ' ' '\n' | grep -c . || true)
            missing_preview=$(printf '%s' "$AUDIT_MISSING" | tr ' ' '\n' | grep . | head -10 | tr '\n' ' ')
            fail "$kind GPL 审计: .d 引用了 $missing_count 个不存在/不可读的仓库源文件:$missing_preview"
        elif [ "$AUDIT_AWK_RC" -ne 0 ]; then
            fail "$kind GPL 审计: awk 退出码 $AUDIT_AWK_RC(扫描未完成,不能当成 0 命中放行)"
        elif [ "$AUDIT_SCANNED" -lt 100 ]; then
            fail "$kind GPL 审计覆盖面不足: 只反查到 $AUDIT_SCANNED 个存在的源文件(下限 100)"
        else
            audit_code="$audit_code $AUDIT_GPL_CODE"
            audit_note="$audit_note, $kind $AUDIT_DCOUNT/.d $AUDIT_SCANNED/源"
            pass "$kind GPL 源文件审计: $AUDIT_DCOUNT 个 .d → $AUDIT_SCANNED 个源文件(下限 100),$(printf '%s' "$AUDIT_GPL_CODE" | grep -c . || true) 个 GPL 代码文件"
        fi
        local h
        for h in $AUDIT_GPL_HEADERS; do
            case " $LUX_KNOWN_GPL_HEADERS " in
                *" $h "*) known="$known $h" ;;
                *)        unexpected="$unexpected $h" ;;
            esac
        done
    done
    audit_code=$(printf '%s' "$audit_code" | tr ' ' '\n' | grep . | sort -u | tr '\n' ' ')
    if [ -n "${audit_code// /}" ]; then
        fail "被编译的源文件里有 GPL 代码:$audit_code"
    else
        pass "GPL 代码文件 0 个(${audit_note#, })"
    fi
    known=$(printf '%s' "$known" | tr ' ' '\n' | grep . | sort -u | tr '\n' ' ')
    unexpected=$(printf '%s' "$unexpected" | tr ' ' '\n' | grep . | sort -u | tr '\n' ' ')
    if [ -n "${unexpected// /}" ]; then
        fail "出现了未登记的 GPL 头文件:$unexpected(要么换掉组件,要么先评审再登记到 LUX_KNOWN_GPL_HEADERS)"
    elif [ -n "${known// /}" ]; then
        warn "已知 GPL 头文件(上游问题,已登记):$known"
    else
        pass "GPL 头文件审计: 0 个"
    fi

    # aarch64 的 GPL 目标文件:libavcodec/aarch64/{ac3dsp_init_aarch64,ac3dsp_neon}.c/.S
    # 与 libavutil/aarch64/crc.S。宏对了不代表文件没编,所以直接看目标文件。
    # 注意归档里的 `crc.o` 不能一刀切:libavutil.a 里的 crc.o 来自 LGPL 的
    # libavutil/crc.c(正常产物),GPL 的是 aarch64 目录下的 crc.S,所以只查路径
    # libavutil/aarch64/crc.o;ac3dsp 的两个成员名是 aarch64 专属,可以查归档成员。
    if [ "$target" = android-arm64 ]; then
        local objs o found=""
        objs="libavutil/aarch64/crc.o libavcodec/aarch64/ac3dsp_init_aarch64.o libavcodec/aarch64/ac3dsp_neon.o"
        for kind in static shared; do
            for o in $objs; do
                [ -e "$BUILD_ROOT/android-$kind/$target/$o" ] && found="$found $kind:$o"
            done
        done
        local archive member
        for archive in "$slibdir"/*.a; do
            [ -f "$archive" ] || continue
            for member in $(ar t "$archive" | grep -E '^(ac3dsp_init_aarch64|ac3dsp_neon)\.o$'); do
                found="$found $(basename "$archive"):$member"
            done
        done
        [ -z "$found" ] && pass "aarch64 GPL 目标文件未编入: ac3dsp_init_aarch64.o / ac3dsp_neon.o / crc.o" \
                        || fail "编入了 aarch64 GPL 目标文件:$found"
    fi

    # ---------------------------------------------------------------- 6. 符号表
    android_check_archive_symbols "$slibdir"
    android_check_shared_symbols "$hlibdir"

    local n missing_pos=""
    for lib in libavformat.a libavcodec.a libavutil.a libswresample.a; do
        [ -f "$slibdir/$lib" ] || { missing_pos="$missing_pos $lib"; continue; }
        n=$("$ANDROID_NM" -gj "$slibdir/$lib" 2>/dev/null | grep -cE '^_?(av|swr)' || true)
        [ "$n" -gt 0 ] || missing_pos="$missing_pos $lib(0)"
    done
    [ -z "$missing_pos" ] && pass "静态库里都有 av*/swr* 符号(不是空归档)" \
                          || fail "这些库没有 av*/swr* 符号:$missing_pos"

    # ---------------------------------------------------------------- 7. ELF 架构与硬约束
    android_check_shared_elf "$target" "$hlibdir"

    # ---------------------------------------------------------------- 8. 组件对账
    android_check_components "$sbuild" "static"
    android_check_components "$hbuild" "shared"

    # ---------------------------------------------------------------- 9. 体积
    local total=0 size
    for lib in $LUX_STATIC_LIBS; do
        [ -f "$slibdir/$lib" ] || continue
        size=$(wc -c < "$slibdir/$lib" | tr -d ' ')
        total=$((total + size))
        printf '  [size] %-16s %9d bytes\n' "$lib" "$size"
    done
    printf '  [size] %-16s %9d bytes\n' "TOTAL(static)" "$total"
    total=0
    for lib in $LUX_SHARED_LIBS; do
        [ -f "$hlibdir/$lib" ] || continue
        size=$(wc -c < "$hlibdir/$lib" | tr -d ' ')
        total=$((total + size))
        printf '  [size] %-16s %9d bytes\n' "$lib" "$size"
    done
    printf '  [size] %-16s %9d bytes\n' "TOTAL(shared)" "$total"
}

# ---------------------------------------------------------------------------
# 分发:Apple 目标走原路径(行为不变),Android 目标走上面的一组检查
# ---------------------------------------------------------------------------
verify_target() {
    case "$1" in
        android-arm64|android-armv7a) verify_android_target "$1" ;;
        android-*) hdr "target: $1"; fail "unknown Android target '$1'(可用: $LUX_ANDROID_TARGETS)" ;;
        macos-arm64|ios-arm64|ios-sim-arm64) verify_apple_target "$1" ;;
        *) hdr "target: $1"; fail "unknown target '$1'(Apple: $LUX_TARGETS / Android: $LUX_ANDROID_TARGETS)" ;;
    esac
}

for t in "${targets[@]}"; do
    verify_target "$t"
done

hdr "summary"
printf 'failures: %d, warnings: %d\n' "$FAILS" "$WARNS"
if [ "$FAILS" -gt 0 ]; then
    printf 'RESULT: FAIL\n'
    exit 1
fi
printf 'RESULT: PASS (LGPL-only)\n'
exit 0
