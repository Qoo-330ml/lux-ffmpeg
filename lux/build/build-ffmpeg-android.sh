#!/usr/bin/env bash
#
# lux/build/build-ffmpeg-android.sh — 为 Android 出 LGPL 静态库(.a)+ 共享库(libav*.so)
#
#   ./lux/build/build-ffmpeg-android.sh android-arm64    # arm64-v8a,API 26+
#   ./lux/build/build-ffmpeg-android.sh android-armv7a   # armeabi-v7a,API 26+
#   ./lux/build/build-ffmpeg-android.sh all              # 两个目标
#   ./lux/build/build-ffmpeg-android.sh clean            # 只删 FFmpeg 产物(保留 deps)
#
# 每个目标出两份安装(源码树外构建,configure 在各自构建目录里跑):
#   lux/.build/android-static/<target>/install/lib/*.a     6 个静态库
#   lux/.build/android-shared/<target>/install/lib/*.so    6 个共享库(带 -g,不 strip)
# 两份构建目录里都有 BUILD-INFO.txt / configure.opts.txt / config.h /
# config_components.h / *.d(后四者留在构建目录,不进 install)。
#
# 约定:
#   * configure 参数全部来自 lux/config/ffmpeg-android.conf,本脚本只负责编排 + 断言;
#   * 所有产物、日志、临时文件只在 lux/.build/ 内(TMPDIR 被指到 lux/.build/tmp);
#   * 静态安装用于 GPL 源文件审计 / 符号 / config.h 核对;共享安装用于 Android 客户端
#     与 libmpv 链接(16KB 页对齐、无版本号 SONAME、不 strip)。
#
# 依赖(每个目标 12 个库,由 build-deps.sh 装进同一个前缀):
#   * 默认 lux/.build/deps/<target>/install;本 worktree 没有时用 LUX_DEPS_PREFIX 指向
#     另一份已装好的前缀(只读引用:链接用的 -I/-L 不会写进产物的 DT_NEEDED/RUNPATH);
#   * host glslc:默认 lux/.build/host-tools/install/bin/glslc,或 LUX_HOST_GLSLC。
#
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
LUX=$(cd "$HERE/.." && pwd)
REPO=$(cd "$LUX/.." && pwd)
BUILD_ROOT="$LUX/.build"
LOGDIR="$BUILD_ROOT/logs"

# shellcheck source=../config/ffmpeg-android.conf
. "$LUX/config/ffmpeg-android.conf"

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
log() { printf '[android] %s\n' "$*"; }

CHECKS_FAILED=0
check_ok()   { printf '  [ok]   %s\n' "$*"; }
check_fail() { printf '  [FAIL] %s\n' "$*"; CHECKS_FAILED=$((CHECKS_FAILED + 1)); }

file_size() { wc -c < "$1" | tr -d ' '; }

# ---------------------------------------------------------------- 参数 / 环境
usage="usage: $0 <all|$(printf '%s|' $LUX_ANDROID_TARGETS)clean>"
target=${1:-}
[ -n "$target" ] || die "$usage"

if [ "$target" = clean ]; then
    rm -rf "$BUILD_ROOT/android-static" "$BUILD_ROOT/android-shared"
    rm -f "$LOGDIR"/android-*.log
    log "removed $BUILD_ROOT/android-{static,shared} 与 android 日志(依赖前缀保持不变)"
    exit 0
fi

case "$target" in
    all) targets=($LUX_ANDROID_TARGETS) ;;
    *)
        case " $LUX_ANDROID_TARGETS " in
            *" $target "*) targets=("$target") ;;
            *) die "unknown target '$target' (expected: all $LUX_ANDROID_TARGETS clean)" ;;
        esac
        ;;
esac

# 所有临时目录都在外置盘的 lux/.build 里,绝不落系统 $TMPDIR。
mkdir -p "$BUILD_ROOT/tmp" "$LOGDIR"
export TMPDIR="$BUILD_ROOT/tmp"
export TMP="$TMPDIR"
export TEMP="$TMPDIR"
export CLANG_MODULE_CACHE_PATH="$BUILD_ROOT/clang-module-cache"

# 用户在命令行上显式给的前缀/glslc 只在这里取一次(见 prepare_target_env)。
DEPS_PREFIX_REQUEST=${LUX_DEPS_PREFIX:-}
GLSLC_REQUEST=${LUX_HOST_GLSLC:-}

# 一个依赖前缀只对应一个 ABI(deps 的 install 里是 arm64-v8a 或 armeabi-v7a 的 .a/.so)。
# 多目标 + 显式 LUX_DEPS_PREFIX 一定会把另一个 ABI 的库链接进来,所以直接拒绝。
if [ "${#targets[@]}" -gt 1 ] && [ -n "$DEPS_PREFIX_REQUEST" ]; then
    die "LUX_DEPS_PREFIX 只能配单目标用(all/多目标会用它编两个不同 ABI):$DEPS_PREFIX_REQUEST
       请分别跑 ./lux/build/build-ffmpeg-android.sh android-arm64 / android-armv7a,
       或去掉 LUX_DEPS_PREFIX 走各自的 lux/.build/deps/<target>/install"
fi

# ---------------------------------------------------------------- 依赖前缀 / glslc
# 每个目标的依赖前缀与 glslc 在构建前解析并 export 出来;ffmpeg-android.conf 读
# LUX_DEPS_PREFIX / LUX_GLSLC 生成 -I/-L/--glslc。
prepare_target_env() {
    local t=$1 prefix="" pc
    # 用户显式给的前缀/glslc 在脚本开头就存进 DEPS_PREFIX_REQUEST / GLSLC_REQUEST:
    # 循环里会把 LUX_DEPS_PREFIX / LUX_GLSLC export 出去给 conf 用,不能在下个目标
    # 再读它们(否则 android-armv7a 会复用 android-arm64 的前缀)。
    if [ -n "$DEPS_PREFIX_REQUEST" ]; then
        prefix="$DEPS_PREFIX_REQUEST"
    else
        prefix="$BUILD_ROOT/deps/$t/install"
    fi
    [ -d "$prefix" ] || die "缺少依赖前缀 $prefix — 先跑 ./lux/build/build-deps.sh $t,或用 LUX_DEPS_PREFIX 指向已装好的前缀"
    for pc in dav1d zlib openssl shaderc vulkan libxml-2.0 vpx uavs3d xevd; do
        [ -f "$prefix/lib/pkgconfig/$pc.pc" ] \
            || die "缺少 $prefix/lib/pkgconfig/$pc.pc — 先跑 ./lux/build/build-deps.sh $t(或用 LUX_DEPS_PREFIX 指向已装好的前缀)"
    done
    [ -f "$prefix/lib/libshaderc.so" ] \
        || die "缺少 $prefix/lib/libshaderc.so — 先跑 ./lux/build/build-deps.sh $t shaderc"
    export LUX_DEPS_PREFIX="$prefix"
    # pkg-config 只搜这一个前缀,并清空 PKG_CONFIG_PATH:避免 Homebrew / 系统库混进来
    # 把产物链接成"构建机才发现得了"的东西。
    export PKG_CONFIG_LIBDIR="$prefix/lib/pkgconfig:$prefix/share/pkgconfig"
    export PKG_CONFIG_PATH=""

    local glslc="${GLSLC_REQUEST:-$BUILD_ROOT/host-tools/install/bin/glslc}"
    [ -x "$glslc" ] || die "缺少 host glslc: $glslc — 先跑 ./lux/build/build-host-tools.sh,或用 LUX_HOST_GLSLC 指向已有的 glslc"
    export LUX_GLSLC="$glslc"

    log "deps prefix : $LUX_DEPS_PREFIX"
    log "host glslc  : $LUX_GLSLC"
}

# ---------------------------------------------------------------- 构建后断言
# config.h 里的许可/硬解/外部库开关(每一项都是验收标准的一部分)。
# 从构建目录的 config.h / config_components.h 读一个 CONFIG_* 宏的值(0/1),
# 宏不存在时输出空。FFmpeg 8.1 把组件开关放 config_components.h,库级开关放 config.h,
# 所以两处都要看。
macro_val() { # $1 = build dir, $2 = CONFIG_XXX
    # 宏不存在时 grep 返回 1;这里固定返回 0,免得调用方的 set -e 把"没有这个宏"
    # 当成脚本错误(它和 "0" 同样处理)。
    grep -h -m1 -E "^#define $2 [01]\$" "$1/config.h" "$1/config_components.h" 2>/dev/null |
        awk '{ print $3 }' | head -1 || true
}

check_config_h() {
    local build=$1 want name val
    [ -f "$build/config.h" ] || { check_fail "缺少 $build/config.h"; return; }
    for want in CONFIG_GPL=0 CONFIG_NONFREE=0 CONFIG_VERSION3=0 CONFIG_LGPLV3=0 \
                CONFIG_MEDIACODEC=1 CONFIG_JNI=1 CONFIG_VULKAN=1 CONFIG_LIBSHADERC=1 \
                CONFIG_OPENSSL=1 CONFIG_ZLIB=1 CONFIG_LIBDAV1D=1 \
                CONFIG_LIBXML2=1 CONFIG_LIBVPX=1 CONFIG_LIBUAVS3D=1 CONFIG_LIBXEVD=1 CONFIG_PIC=1; do
        name=${want%%=*} val=${want##*=}
        if [ "$(macro_val "$build" "$name")" = "$val" ]; then
            check_ok "config: $name=$val"
        else
            check_fail "config: $name 不是 $val(实测 '$(macro_val "$build" "$name")')"
        fi
    done
    # 不该出现的开关:Android 上没有 Apple 专有框架,也不用桌面 GPU/解码 API。
    for want in CONFIG_VDPAU CONFIG_XVMC CONFIG_CUDA CONFIG_D3D11VA CONFIG_METAL \
                CONFIG_VIDEOTOOLBOX CONFIG_AUDIOTOOLBOX CONFIG_COREIMAGE CONFIG_APPKIT \
                CONFIG_AVFOUNDATION CONFIG_H264_MEDIACODEC_ENCODER CONFIG_HEVC_MEDIACODEC_ENCODER; do
        val=$(macro_val "$build" "$want")
        case "$val" in
            ""|0) check_ok "config: ${want}=0" ;;
            *)    check_fail "config: ${want}=$val(Android 上不该启用)" ;;
        esac
    done
    # hwcontext_mediacodec / jni / mediacodec 没有 CONFIG_HWCONTEXT_* 宏:
    # libavutil/Makefile 是 OBJS-$(CONFIG_MEDIACODEC) += hwcontext_mediacodec.o,
    # 所以直接查编译出来的目标文件(static/shared 共用同一套 .o)。
    local obj
    # jni 的实现文件在 libavcodec/jni.c(不在 libavutil),mediandk 的封装都在
    # libavcodec/mediacodec*.c;逐个查目标文件,任何一项缺失都是硬解没编进去。
    for obj in libavutil/hwcontext_mediacodec.o libavutil/hwcontext_vulkan.o \
               libavcodec/jni.o libavcodec/mediacodec.o libavcodec/mediacodec_surface.o \
               libavcodec/mediacodec_sw_buffer.o libavcodec/mediacodec_wrapper.o \
               libavcodec/mediacodecdec.o libavcodec/mediacodecdec_common.o; do
        [ -f "$build/$obj" ] && check_ok "object: $obj 已编译" \
                             || check_fail "object: $obj 缺失(硬解/JNI 没编进去)"
    done
    # 静态库里要有 hwcontext_mediacodec 的实现符号。
    # 符号先落文件再 grep:直接 `nm ... | grep -q` 会让 grep 提前关闭管道,pipefail
    # 把 nm 的 SIGPIPE 当成失败(与 verify-license.sh 里同一个坑)。
    local ar="$build/libavutil/libavutil.a" syms="$build/libavutil.syms"
    if [ -f "$ar" ]; then
        "$DEPS_NM" --defined-only "$ar" > "$syms" 2>/dev/null || true
        if grep -q 'ff_hwcontext_type_mediacodec' "$syms"; then
            check_ok "libavutil.a: ff_hwcontext_type_mediacodec 已编入"
        else
            check_fail "libavutil.a: 缺 ff_hwcontext_type_mediacodec"
        fi
    fi

    # ---- aarch64 的 GPL 目标文件 ----
    # libavcodec/aarch64/{ac3dsp_init_aarch64.c,ac3dsp_neon.S} 与 libavutil/aarch64/crc.S
    # 上游是 GPL。仓库里 libavcodec/aarch64/Makefile 已用 CONFIG_GPL 守卫前两个
    # (commit 662b2fe),crc.S 靠 --disable-arm-crc 关掉。这里不看宏、直接看目标文件是否
    # 真的没被编进去 —— 宏对了但文件还在,一样是 GPL 代码进产物。
    local gpl_obj want_crc
    case "$FF_TARGET" in
        android-arm64)
            gpl_obj="libavutil/aarch64/crc.o libavcodec/aarch64/ac3dsp_init_aarch64.o libavcodec/aarch64/ac3dsp_neon.o"
            want_crc=0
            ;;
        android-armv7a)
            # arm32 上 ac3dsp_init_arm.c / ac3dsp_neon.S 是 LGPL(可以编),但同样不该
            # 出现任何 aarch64 目标文件。
            gpl_obj="libavutil/aarch64/crc.o libavcodec/aarch64/ac3dsp_init_aarch64.o"
            want_crc=""
            ;;
        *) gpl_obj="" want_crc="" ;;
    esac
    for obj in $gpl_obj; do
        [ -e "$build/$obj" ] && check_fail "GPL 目标文件被编入: $obj" \
                             || check_ok "GPL 目标文件未编入: $obj"
    done
    # HAVE_ARM_CRC 是 --disable-arm-crc 的落点;arm32 上没有这个宏(检查跳过)。
    val=$(macro_val "$build" HAVE_ARM_CRC)
    if [ -n "$want_crc" ]; then
        [ "$val" = "$want_crc" ] && check_ok "config: HAVE_ARM_CRC=$want_crc(GPL 的 aarch64/crc.S 不会被编入)" \
                                 || check_fail "config: HAVE_ARM_CRC=${val:-<无>}(必须是 0,aarch64/crc.S 是 GPL)"
    else
        case "$val" in
            ""|0) check_ok "config: HAVE_ARM_CRC=${val:-<不适用>}" ;;
            *)    check_fail "config: HAVE_ARM_CRC=$val(arm32 上不该启用)" ;;
        esac
    fi
    # 静态归档里也不能有 GPL 的 aarch64 AC3 NEON 符号(arm64 才有意义)
    if [ "$FF_TARGET" = android-arm64 ] && [ -f "$build/libavcodec/libavcodec.a" ]; then
        ar="$build/libavcodec/libavcodec.a" syms="$build/libavcodec.syms"
        "$DEPS_NM" --defined-only "$ar" > "$syms" 2>/dev/null || true
        if grep -q 'ff_ac3dsp_init_aarch64' "$syms"; then
            check_fail "libavcodec.a: 出现了 GPL 的 ff_ac3dsp_init_aarch64"
        else
            check_ok "libavcodec.a: 无 GPL 的 ff_ac3dsp_init_aarch64"
        fi
    fi
}

# 组件对账:白名单每一项都要在 config_components.h 里是 1(缺项 = 失败),
# 同时打一份"configure 自动 select 出来的额外项"清单便于审计。
check_components() {
    local build=$1 cc="$1/config_components.h"
    [ -f "$cc" ] || { check_fail "缺少 $cc"; return; }
    local kind suffix want want_list enabled_list v missing extra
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
        # grep 在"这一类一个都没启用"时返回 1(例如 hwaccel),用 || true 兜住。
        enabled_list=$(grep -E "^#define CONFIG_[A-Z0-9_]+_${suffix} 1\$" "$cc" |
                       sed -E "s/^#define CONFIG_//; s/_${suffix} 1\$//" | tr 'A-Z' 'a-z' | sort || true)
        missing=""
        for v in $want; do
            printf '%s\n' "$enabled_list" | grep -qx "$v" || missing="$missing $v"
        done
        if [ -n "$missing" ]; then
            check_fail "$kind 白名单项未生效:$missing"
        else
            check_ok "$kind 白名单 $(printf '%s' "$want" | wc -w | tr -d ' ') 项全部生效"
        fi
        if [ -z "$want" ]; then continue; fi
        extra=$(comm -13 <(printf '%s\n' $want | tr 'A-Z' 'a-z' | sort -u) \
                        <(printf '%s\n' "$enabled_list") 2>/dev/null | tr '\n' ' ' || true)
        [ -n "${extra// /}" ] && log "  (info) $kind 额外启用(configure 自动 select): $extra"
    done

    # MediaCodec 解码器:验收标准点名要求的 7 项
    for v in h264_mediacodec_decoder hevc_mediacodec_decoder av1_mediacodec_decoder \
             vp8_mediacodec_decoder vp9_mediacodec_decoder mpeg2_mediacodec_decoder \
             mpeg4_mediacodec_decoder; do
        grep -qx "#define CONFIG_$(printf '%s' "$v" | tr 'a-z' 'A-Z') 1" "$cc" \
            && check_ok "config_components.h: $v=1" \
            || check_fail "config_components.h: $v 未启用"
    done
    # 启用的 codec 里不能出现 GPL/未纳入的外部库组件
    local gpl_comp
    gpl_comp=$(grep -E "^#define CONFIG_[A-Z0-9_]+_(DECODER|ENCODER) 1\$" "$cc" |
               grep -Ei 'X264|X265|FDK|XVID|VIDSTAB|XAVS|MP3LAME|LIBTHEORA|OPENCORE') || true
    [ -z "$gpl_comp" ] && check_ok "启用的 codec 里没有 GPL/external 组件" \
                       || check_fail "启用了 GPL/external codec: $(printf '%s ' $gpl_comp)"
}

# 编译进来的源文件里不许有 GPL:对每个 *.d 反查依赖的源文件,按许可头分类。
#   * .c/.S/.s/.asm 里有 GPL 头 → 失败(与 verify-license.sh 的口径一致);
#   * 头文件里有 GPL 头 → 只报警告(上游已知问题,见 LUX_KNOWN_GPL_HEADERS);
#   * 先认 LGPL 再认 GPL:"GNU Lesser ... General Public License" 换行后会出现
#     只含 "General Public License" 的行,顺序反了会把 LGPL 文件误判成 GPL。
# 32 位 ARM 目录(libavcodec/arm、libavutil/arm ...)是重点,所以这里是全量反查。
check_gpl_sources() {
    local build=$1 d f hdr scanned=0 code=0 hdrs=0
    local list_file="$build/gpl-source-list.txt"
    local code_hits="$build/gpl-code-hits.txt"
    local header_hits="$build/gpl-header-hits.txt"
    : > "$code_hits"
    : > "$header_hits"
    # 先把所有 *.d 的依赖合并去重:同一个源文件会被多个 .d 反复引用。
    # .d 的格式是 "目标: 依赖 依赖 \\\n 依赖",依赖路径是相对构建目录的:
    # 源码是 src/<path>(构建目录里的 src -> 仓库根的符号链接),构建期生成的头文件
    # (config.h / libavutil/avconfig.h 等)是裸相对路径。这里把 src/ 前缀换成仓库
    # 根,其余相对路径按"不是源码"跳过。
    # 深度覆盖:libavcodec/arm/x.d、libavcodec/aarch64/x.d 是第三层,glob 的
    # "$build"/*/*.d 会漏掉它们,所以这里用 find(与 verify-license.sh 同口径)。
    # find 默认不跟随符号链接,所以 src/ -> 仓库根 的那条链接不会被走进去。
    while IFS= read -r d; do
        sed -e 's/^[^:]*://' "$d"
    done < <(find "$build" -name '*.d' -type f) | tr ' \\' '\n\n' |
        grep -v '^$' | grep -v ':$' | sed -e "s|^src/|$REPO/|" | sort -u > "$list_file"
    local dcount
    dcount=$(find "$build" -name '*.d' -type f | wc -l | tr -d ' ')

    while IFS= read -r f; do
        case "$f" in
            "$REPO"/*) ;;
            *) continue ;;
        esac
        [ -f "$f" ] || continue
        scanned=$((scanned + 1))
        hdr=$(head -60 "$f" 2>/dev/null || true)
        printf '%s\n' "$hdr" |
            grep -Eqi 'lesser general public license|gnu lgpl|lgpl[- ]?v?[23]|lgpl version|license: *lgpl' && continue
        printf '%s\n' "$hdr" |
            grep -Eqi 'gnu general public license|license: *gpl|gplv[23]|gpl-[23]' || continue
        case "$f" in
            *.c|*.S|*.s|*.asm)
                printf '%s\n' "${f#"$REPO"/}" >> "$code_hits"
                code=$((code + 1))
                ;;
            *)
                printf '%s\n' "${f#"$REPO"/}" >> "$header_hits"
                hdrs=$((hdrs + 1))
                ;;
        esac
    done < "$list_file"

    printf '%s\n' "$code" > "$build/gpl-code-hits.count"
    printf '%s\n' "$dcount" > "$build/gpl-d-files.count"
    printf '%s\n' "$hdrs" > "$build/gpl-header-hits.count"

    # 审计下限:.d 缺失、find 找不到、或者 src/ 路径映射失效时,上面的循环会以
    # "0 个 .d / 0 个源文件、0 个 GPL 标记" 静默通过 —— 那是最危险的假阳性。
    # 两个 Android 目标实测 986/1020 个 .d、1000+ 个编译源文件,所以这里给死下限。
    if [ "$dcount" -le 0 ]; then
        check_fail "GPL 源文件审计没有输入:$build 下找不到任何 .d 文件(审计未真正执行)"
    elif [ "$scanned" -lt 100 ]; then
        check_fail "GPL 源文件审计覆盖面不足:只从 $dcount 个 .d 反查到 $scanned 个源文件(下限 100),src/ 路径映射或 find 可能失效"
    else
        check_ok "GPL 审计覆盖: $dcount 个 .d / $scanned 个依赖源文件(下限 100)"
    fi

    if [ "$code" -eq 0 ]; then
        check_ok "GPL 源文件审计: $dcount 个 .d / $scanned 个依赖源文件里 0 个 GPL 代码文件(.c/.S)"
    else
        check_fail "GPL 代码文件被编入:$scanned 个依赖源文件里有 $code 个:$(tr '\n' ' ' < "$code_hits")"
    fi

    # 头文件里的 GPL 标记:白名单内的已知项只警告;新出现的、不在白名单里的算失败。
    local unexpected="" known="" h
    while IFS= read -r h; do
        [ -n "$h" ] || continue
        case " $LUX_KNOWN_GPL_HEADERS " in
            *" $h "*) known="$known $h" ;;
            *)        unexpected="$unexpected $h" ;;
        esac
    done < "$header_hits"
    if [ -n "$unexpected" ]; then
        check_fail "出现了未登记的 GPL 头文件:$unexpected(要么换掉组件,要么先评审再登记到 LUX_KNOWN_GPL_HEADERS)"
    elif [ -n "$known" ]; then
        printf '  [warn] 已知 GPL 头文件(上游问题,已登记):%s\n' "$known"
    else
        check_ok "GPL 头文件审计: 0 个"
    fi
}

# 共享库 ELF 断言:架构、无版本号 SONAME、DT_NEEDED 白名单、无 RPATH/RUNPATH、
# LOAD 段 16KB(0x4000)对齐、静态并入的依赖(zlib/dav1d/OpenSSL)不留未定义符号。
check_shared_elf() {
    local target=$1 install=$2
    local readelf="$DEPS_READELF" lib machine needed soname bad
    local want_machine
    case "$target" in
        android-arm64)  want_machine='AArch64' ;;
        android-armv7a) want_machine='ARM' ;;
    esac
    for lib in $LUX_SHARED_LIBS; do
        local f="$install/lib/$lib"
        if [ ! -f "$f" ]; then check_fail "缺少共享库 $lib"; continue; fi

        # 架构
        machine=$("$readelf" -h "$f" | sed -n 's/^ *Machine: *//p' | head -1)
        case "$machine" in
            *"$want_machine"*) check_ok "$lib: 架构 $machine" ;;
            *) check_fail "$lib: 架构 $machine(期望 $want_machine)" ;;
        esac

        # SONAME 必须是无版本号的 lib<name>.so;根本不接受 RUNPATH/RPATH
        soname=$("$readelf" -d "$f" | sed -n 's/.*(SONAME).*\[\(.*\)\]/\1/p')
        [ "$soname" = "$lib" ] && check_ok "$lib: SONAME=$soname" \
            || check_fail "$lib: SONAME=${soname:-<无>}(期望无版本号 $lib)"
        if "$readelf" -d "$f" | grep -qE '\((RPATH|RUNPATH)\)'; then
            check_fail "$lib: 产物里不允许 RUNPATH/RPATH(会把构建机路径带进 APK)"
        else
            check_ok "$lib: 无 RPATH/RUNPATH"
        fi

        # TEXTREL:Android 6.0+(API 23)起禁止 text relocation,armeabi-v7a 的手写
        # 汇编最容易踩。动态段里出现 TEXTREL 标签就说明有段需要运行时改权限。
        # 用 grep -c 而不是 grep -q:后者提前关管道会让 readelf 吃 SIGPIPE,
        # 在 pipefail 下把"找到了"误判成失败。grep -c 没命中时退出码是 1,本脚本是
        # set -e,所以要显式 || true(否则"没有 TEXTREL"这个正常结果会让脚本中断)。
        local textrel
        textrel=$("$readelf" -d "$f" | grep -c '(TEXTREL)' || true)
        [ "$textrel" -eq 0 ] && check_ok "$lib: 无 TEXTREL" \
                              || check_fail "$lib: 动态段含 TEXTREL(Android 6.0+ 禁止 text relocation)"

        # DT_NEEDED:只允许无版本号的 libav*.so、libshaderc.so 与 NDK 系统库
        bad=""
        while IFS= read -r needed; do
            [ -n "$needed" ] || continue
            case "$needed" in
                libavutil.so|libavcodec.so|libavformat.so|libavfilter.so|\
                libswscale.so|libswresample.so|libshaderc.so|libc++_shared.so|\
                libandroid.so|libmediandk.so|libcamera2ndk.so|libvulkan.so|libGLESv2.so|\
                libEGL.so|libc.so|libm.so|libdl.so|liblog.so|libz.so|libstdc++.so)
                    ;;
                *) bad="$bad $needed" ;;
            esac
        done < <("$readelf" -d "$f" | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p')
        [ -z "$bad" ] && check_ok "$lib: DT_NEEDED 全部在白名单内" \
                      || check_fail "$lib: 非法 DT_NEEDED:$bad"

        # LOAD 段 16KB 对齐(Android 15 起要求;--build-id=sha1 由 deps-target.sh 给)
        local aligns a badalign=""
        aligns=$("$readelf" -l "$f" | awk '$1 == "LOAD" { print $NF }' | sort -u)
        for a in $aligns; do
            [ "$a" = "0x4000" ] || badalign="$badalign $a"
        done
        if [ -z "$aligns" ]; then
            check_fail "$lib: 读不到 LOAD 段"
        elif [ -n "$badalign" ]; then
            check_fail "$lib: LOAD 段对齐必须是 0x4000(16KB),实测:$badalign"
        else
            check_ok "$lib: LOAD 段对齐 0x4000(16KB)"
        fi

        # 静态并入的外部依赖不能在动态符号表里留未定义符号
        bad=$("$readelf" --dyn-syms "$f" |
              awk '$7 == "UND" { print $8 }' |
              grep -E '^(dav1d_|inflate|deflate|zlibVersion|uncompress|crc32|SSL_|OPENSSL_|EVP_|CRYPTO_|SHA256_|X509_|vpx_codec_|xmlCheckVersion|xmlReadMemory|uavs3d_|xevd_)' |
              head -10 | tr '\n' ' ' || true)
        [ -z "${bad// /}" ] && check_ok "$lib: 无静态依赖遗留的未定义符号" \
                            || check_fail "$lib: 有未定义的静态依赖符号:$bad"
    done
}

# ---------------------------------------------------------------- 单个目标/形态
build_one() {
    local target=$1 kind=$2
    local BUILD="$BUILD_ROOT/android-$kind/$target"
    local INSTALL="$BUILD/install"
    local cfg_log="$LOGDIR/android-$target-$kind-configure.log"
    local make_log="$LOGDIR/android-$target-$kind-make.log"

    ff_android_configure_opts "$target" "$INSTALL" "$kind" \
        || die "cannot resolve configure opts for '$target' ($kind)"
    log "target      : $target ($FF_HOST_OS_LABEL) NDK r${FF_ANDROID_NDK_VERSION:-?}"
    log "kind        : $kind"
    log "build dir   : $BUILD"

    # ---- 许可自检:先在参数层面证明没夹带 GPL/nonfree/version3/Apple 开关 ----
    local opt
    for opt in "${FF_OPTS[@]}"; do
        if printf '%s\n' "$opt" | grep -Eq -e "$LUX_ANDROID_FORBIDDEN_OPTS"; then
            die "forbidden configure option: $opt"
        fi
    done
    local all_opts=" ${FF_OPTS[*]} "
    case "$all_opts" in
        *" --disable-gpl "*) ;;
        *) die "--disable-gpl missing from FF_OPTS" ;;
    esac
    case "$all_opts" in
        *" --disable-nonfree "*) ;;
        *) die "--disable-nonfree missing from FF_OPTS" ;;
    esac

    # ---- configure(每次从零开始,避免上一轮的 config.h/.o 影响结果)----
    if [ -d "$BUILD" ]; then
        log "wiping previous $BUILD"
        rm -rf "$BUILD"
    fi
    mkdir -p "$BUILD"
    printf '%s\n' "${FF_OPTS[@]}" > "$BUILD/configure.opts.txt"

    local start cfg_elapsed elapsed license_line
    start=$(date +%s)
    log "configure ..."
    if ! ( cd "$BUILD" && "$REPO/configure" "${FF_OPTS[@]}" ) > "$cfg_log" 2>&1; then
        tail -40 "$cfg_log" >&2
        die "configure failed, see $cfg_log"
    fi
    cfg_elapsed=$(( $(date +%s) - start ))
    license_line=$(grep -m1 '^License:' "$cfg_log" || true)
    log "configure done in ${cfg_elapsed}s: ${license_line:-<no License: line>}"
    case "$license_line" in
        "License: LGPL version 2.1 or later") ;;
        *) die "unexpected license line: ${license_line:-<none>}(必须是 LGPL version 2.1 or later)" ;;
    esac

    # ---- make / make install ----
    local jobs
    if sysctl -n hw.ncpu >/dev/null 2>&1; then jobs=$(sysctl -n hw.ncpu)
    elif command -v nproc >/dev/null 2>&1; then jobs=$(nproc)
    else jobs=4; fi
    log "make -j$jobs ..."
    if ! ( cd "$BUILD" && make -j"$jobs" ) > "$make_log" 2>&1; then
        tail -60 "$make_log" >&2
        die "make failed, see $make_log"
    fi
    log "make install ..."
    if ! ( cd "$BUILD" && make install ) >> "$make_log" 2>&1; then
        tail -40 "$make_log" >&2
        die "make install failed, see $make_log"
    fi
    elapsed=$(( $(date +%s) - start ))
    log "$kind done, total ${elapsed}s"

    # ---- 产物与断言 ----
    local lib missing=""
    if [ "$kind" = static ]; then
        for lib in $LUX_STATIC_LIBS; do
            [ -f "$INSTALL/lib/$lib" ] || missing="$missing $lib"
        done
    else
        for lib in $LUX_SHARED_LIBS; do
            [ -f "$INSTALL/lib/$lib" ] || missing="$missing $lib"
        done
    fi
    [ -z "$missing" ] || die "missing $kind libraries:$missing"
    # 不该出现的库(libavdevice / libpostproc 在两条链路上都不属于产物)
    local junk=""
    for lib in libavdevice.a libpostproc.a libavdevice.so libpostproc.so; do
        [ -e "$INSTALL/lib/$lib" ] && junk="$junk $lib"
    done
    [ -z "$junk" ] || die "不该出现的库:$junk"

    check_config_h "$BUILD"
    check_components "$BUILD"
    check_gpl_sources "$BUILD"
    [ "$kind" = shared ] && check_shared_elf "$target" "$INSTALL"

    # mediacodec 需要的 -landroid -lmediandk 必须由 configure 的依赖展开自动加上
    local ex_avcodec
    ex_avcodec=$(sed -n 's/^EXTRALIBS-avcodec *= *//p' "$BUILD/ffbuild/config.mak" 2>/dev/null || true)
    case "$ex_avcodec" in
        *-lmediandk*) check_ok "avcodec EXTRALIBS 自动含 -lmediandk:$ex_avcodec" ;;
        *) check_fail "avcodec EXTRALIBS 缺 -lmediandk(MediaCodec 会缺符号):${ex_avcodec:-<空>}" ;;
    esac

    # ---- BUILD-INFO ----
    local total=0 size gpl_code_hits gpl_header_hits
    gpl_code_hits=$(cat "$BUILD/gpl-code-hits.count" 2>/dev/null || echo "?")
    gpl_header_hits=$(cat "$BUILD/gpl-header-hits.count" 2>/dev/null || echo "?")
    {
        printf 'target=%s\n' "$target"
        printf 'kind=%s\n' "$kind"
        printf 'baseline=%s\n' "$LUX_BASELINE_LABEL"
        printf 'android_abi=%s\n' "$FF_ANDROID_ABI"
        printf 'android_api=%s\n' "$FF_ANDROID_API"
        printf 'android_ndk=%s\n' "$FF_ANDROID_NDK"
        printf 'android_ndk_version=%s\n' "$FF_ANDROID_NDK_VERSION"
        printf 'deps_prefix=%s\n' "$LUX_DEPS_PREFIX"
        printf 'glslc=%s\n' "$LUX_GLSLC"
        printf 'configure_seconds=%s\n' "$cfg_elapsed"
        printf 'build_seconds=%s\n' "$elapsed"
        printf 'license=%s\n' "${license_line#License: }"
        printf 'patches_count=%s\n' "$patches_count"
        printf 'patches_digest=%s\n' "$patches_digest"
        printf 'gpl_code_hits=%s\n' "$gpl_code_hits"
        printf 'gpl_header_hits=%s\n' "$gpl_header_hits"
    } > "$BUILD/BUILD-INFO.txt"
    if [ "$kind" = static ]; then
        for lib in $LUX_STATIC_LIBS; do
            size=$(file_size "$INSTALL/lib/$lib")
            total=$((total + size))
            printf '  %-18s %10d bytes\n' "$lib" "$size"
            printf 'size.%s=%s\n' "$lib" "$size" >> "$BUILD/BUILD-INFO.txt"
        done
    else
        for lib in $LUX_SHARED_LIBS; do
            size=$(file_size "$INSTALL/lib/$lib")
            total=$((total + size))
            printf '  %-18s %10d bytes\n' "$lib" "$size"
            printf 'size.%s=%s\n' "$lib" "$size" >> "$BUILD/BUILD-INFO.txt"
        done
    fi
    printf '  %-18s %10d bytes\n' "TOTAL($kind)" "$total"
    printf 'size.total=%s\n' "$total" >> "$BUILD/BUILD-INFO.txt"
}

# ---------------------------------------------------------------- 主流程
log "targets     : ${targets[*]}"
log "TMPDIR      : $TMPDIR"

# 补丁集:与 build-ffmpeg.sh 一样在构建前 ensure;指纹写进每个目标的 BUILD-INFO.txt
# (patches_count / patches_digest)。Android 的验证与发布脚本
# (verify-license.sh / make-license-bundle.sh / make-release-package.sh)接入 Android
# 是后续步骤,当前只有本脚本读它自己的 BUILD-INFO。
"$LUX/build/apply-patches.sh" ensure || die "lux 补丁集未就绪,先看 lux/build/apply-patches.sh status"
patches_count=$("$LUX/build/apply-patches.sh" count) || die "cannot count lux patches"
patches_digest=$("$LUX/build/apply-patches.sh" digest) || die "cannot digest lux patches"
log "patches     : $patches_count ($patches_digest)"

for t in "${targets[@]}"; do
    log "=== $t ==="
    prepare_target_env "$t"
    build_one "$t" static
    build_one "$t" shared
done

if [ "$CHECKS_FAILED" -ne 0 ]; then
    die "$CHECKS_FAILED 项断言失败(产物已生成,细节见上面 [FAIL] 行)"
fi

log "ok — 静态:@ $BUILD_ROOT/android-static/<target>/install/lib,共享:@ $BUILD_ROOT/android-shared/<target>/install/lib"
