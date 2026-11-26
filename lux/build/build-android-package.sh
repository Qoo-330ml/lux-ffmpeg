#!/usr/bin/env bash
#
# lux/build/build-android-package.sh — 把 Android 构建产物打成可发布的 jniLibs/AAR/CMake SDK
#
#   ./lux/build/build-android-package.sh
#   LUX_ANDROID_TAG=android-20261125 ./lux/build/build-android-package.sh
#   LUX_ARTIFACT_BUILD=/path/to/lux/.build ./lux/build/build-android-package.sh
#   LUX_ANDROID_OUT=/path/to/lux-ffmpeg-android-<tag> ./lux/build/build-android-package.sh
#   ./lux/build/build-android-package.sh android-arm64     # 只打一个目标(调试用)
#   ./lux/build/build-android-package.sh clean
#
# 输入(只读,不写回):
#   $LUX_ARTIFACT_BUILD/android-shared/<target>/install/lib/libav{codec,format,filter,util}.so,
#                                            libsw{scale,resample}.so(带 -g,不 strip)
#   $LUX_ARTIFACT_BUILD/android-shared/<target>/install/include/libav*/      FFmpeg 公共头文件
#   $LUX_ARTIFACT_BUILD/deps/<target>/install/lib/*.so                       deps 共享库 + libmpv.so
#   $LUX_ARTIFACT_BUILD/deps/<target>/install/runtime/libc++_shared.so       NDK 运行时
#   $LUX_ARTIFACT_BUILD/deps/<target>/install/ANDROID-RUNTIME-DEPS.txt       运行时清单(build-deps.sh 生成)
#   $LUX_ARTIFACT_BUILD/deps/<target>/install/include/mpv/*.h                libmpv 头文件
#   lux/config/{ffmpeg-common.conf,ffmpeg-android.conf}, patches.txt, mpv-patches.txt,
#   deps.lock, lux/release/licenses/, 仓库根目录 COPYING.* / LICENSE.md
#
# 输出:
#   $LUX_ANDROID_OUT(默认 <本检出>/lux/.build/release/lux-ffmpeg-android-<tag>/,整体重建):
#     jniLibs/{arm64-v8a,armeabi-v7a}/*.so    strip 过的运行时库(DT_NEEDED 闭包,不含冗余库)
#     symbols/{abi}/*.so                      未 strip 的原始副本 + symbols/SYMBOL-INFO.txt
#     include/                                FFmpeg 六个公共头目录 + mpv/
#     lux-ffmpeg-android-<tag>.aar            AndroidManifest + classes.jar + jni/ + prefab/
#     lux-ffmpeg-android-sdk-<tag>.tar.gz     jniLibs/ + include/ + 元数据 + 许可文本(纯 CMake/ndk-build 用)
#     COPYING.*, LICENSE.md, licenses/        lux/release/licenses/ 的副本
#     NOTICE-ANDROID.md, BUILD-INFO.txt, SHA256SUMS
#   工作区产物 $LUX_ANDROID_DIST(默认 <本检出>/lux/.build/android-dist/):
#     jniLibs/ + include/ + AAR + 元数据,给同一台机器上的客户端工程直接指 jniLibs.srcDirs
#
# 设计:
#   * 只读输入:所有写入都在本检出的 lux/.build 下;$LUX_ARTIFACT_BUILD 可以指向主检出的
#     .build(只读缓存)。构建产物缺失时不会去 build,只报错并提示要跑哪个脚本。
#   * 打包前先按目标跑 verify-android.sh --with-mpv(FFmpeg + deps + libmpv 全链路);
#     校验不过就不产生发布包,避免把半成品发出去。
#   * 运行时库按 DT_NEEDED 做 BFS 闭包挑选:入口是 libmpv.so + FFmpeg 六个 libav*.so,
#     沿 DT_NEEDED 逐层解析,只把真正被引用的非系统 .so 放进 jniLibs/。所以 API 26 的
#     构建(uchardet 因 iconv 只在 API 28+ 可用而关闭)不会把 libuchardet.so 塞进 APK;
#     目标 API 提到 28+ 后 uchardet 自动进入闭包,无需改本脚本。
#   * 己方构建的 .so 一律 llvm-strip --strip-unneeded(保留 SONAME、动态符号表与
#     .note.gnu.build-id),strip 前后 BuildID 必须一致;arm64-v8a 的 LOAD 段必须 0x4000
#     (16KB 页)对齐。NDK 预编译的 libc++_shared.so 原样拷入 jniLibs/(armv7a 的 r27 产物
#     只有 0x1000 对齐,不是本仓库能改的)。
#   * AAR 只用 python3 zipfile + 标准 ZIP 组装,不依赖 gradle / JDK;Prefab v2 结构
#     (prefab.json + modules/<name>/{module.json,include/,libs/android.<abi>/abi.json})。
#   * 幂等:每次先删旧输出目录;tar/zip 内的 mtime 归一化,重复打包字节尽量一致。
#   * 不 push、不打 tag、不发布 release。
set -euo pipefail

# 某些 CI/沙箱会设置不完整的 GIT_CONFIG_COUNT(git 在解析参数前就失败)。
if [ -n "${GIT_CONFIG_COUNT:-}" ] && [ -z "${GIT_CONFIG_KEY_0:-}" ]; then
    unset GIT_CONFIG_COUNT GIT_CONFIG_VALUE_0
fi

HERE=$(cd "$(dirname "$0")" && pwd)
LUX=$(cd "$HERE/.." && pwd)
REPO=$(cd "$LUX/.." && pwd)

die() { printf '\n[android-package] ERROR: %s\n' "$*" >&2; exit 1; }
log() { printf '[android-package] %s\n' "$*"; }
gitx() { git -C "$REPO" "$@"; }

usage() {
    # 只打印文件头的注释块:遇到第一行非注释就停。
    awk 'NR >= 3 { if (/^#/) { sub(/^# ?/, ""); print } else exit }' "$0"
}

# ---------------------------------------------------------------------------
# 参数
# ---------------------------------------------------------------------------
MODE=package
TARGET_ARGS=()
for arg in "$@"; do
    case "$arg" in
        clean)      MODE=clean ;;
        -h|--help)  usage; exit 0 ;;
        -*)         die "未知选项 '$arg'(见 --help)" ;;
        *)          TARGET_ARGS[${#TARGET_ARGS[@]}]=$arg ;;
    esac
done

# tag 用在所有产物名里:lux-ffmpeg-android-<tag>.aar / -sdk-<tag>.tar.gz。允许
# LUX_ANDROID_TAG=android-20261125 这种写法(去掉 android- 前缀),避免出现
# lux-ffmpeg-android-android-20261125 这种重复名。
TAG_INPUT=${LUX_ANDROID_TAG:-android-$(date '+%Y%m%d')}
TAG=${TAG_INPUT#android-}
[ -n "$TAG" ] || TAG=$(date '+%Y%m%d')
PRODUCT=lux-ffmpeg-android-$TAG
SDK_NAME=lux-ffmpeg-android-sdk-$TAG
case "$TAG" in
    */*|*' '*) die "LUX_ANDROID_TAG 不能含 '/' 或空格:$TAG_INPUT" ;;
esac

# 相对路径先绝对化,并剥掉结尾的 /:后面所有比较、删除都以剥完的路径为准。
absolute_path() { case "$1" in /*) printf '%s\n' "$1" ;; *) printf '%s\n' "$PWD/$1" ;; esac; }
strip_trailing_slashes() { # $1 -> 去掉结尾的 /("/" 本身保持 "/")
    local p=$1
    while [ "${p%/}" != "$p" ]; do p=${p%/}; done
    printf '%s\n' "$p"
}
OUT=$(strip_trailing_slashes "$(absolute_path "${LUX_ANDROID_OUT:-$REPO/lux/.build/release/$PRODUCT}")")
DIST=$(strip_trailing_slashes "$(absolute_path "${LUX_ANDROID_DIST:-$REPO/lux/.build/android-dist}")")
WORK=$REPO/lux/.build/release-work/android
LOG_DIR=$REPO/lux/.build/logs

# 只允许操作 lux/.build 下的具体子目录:剥掉结尾 / 之后,显式拒绝空路径、/、仓库根、
# 源码根、.build 根与只读构建产物根 —— 否则 `LUX_ANDROID_OUT=$REPO/lux/.build/` 这种
# 写法会把整个 .build(以及里面的只读产物)一起删掉。
REPO_REAL=$(cd "$REPO" && pwd -P)
assert_under_build() { # $1=path $2=what
    local p=$1 what=$2 parent real
    p=$(strip_trailing_slashes "$1")
    [ -n "$p" ] && [ "$p" != "/" ] || die "$what 路径为空或 /(原始值:'$1'),拒绝操作"
    case "$p" in
        *..*) die "$what 不允许包含 '..':$p" ;;
    esac
    case "$p" in
        "$REPO"|"$REPO_REAL"|"$LUX"|"$REPO"/lux|"$REPO_REAL"/lux)
            die "$what 不能是仓库/源码根(当前:$p)" ;;
        "$REPO"/lux/.build|"$REPO_REAL"/lux/.build)
            die "$what 不能是 .build 根目录本身(要具体的非空子目录,当前:$p)" ;;
    esac
    if [ -n "${BUILD:-}" ] && [ "$p" = "$BUILD" ]; then
        die "$what 不能指向只读构建产物根目录 $BUILD"
    fi
    case "$p" in
        "$REPO"/lux/.build/*|"$REPO_REAL"/lux/.build/*) ;;
        *) die "$what 必须位于 $REPO/lux/.build 下(当前:$p)" ;;
    esac
    # 父目录存在时再用 pwd -P 归一化一次(父目录不存在是正常的:输出目录还没建)。
    parent=$(dirname "$p")
    if [ -d "$parent" ]; then
        real=$(cd "$parent" && pwd -P)/$(basename "$p")
        case "$real" in
            "$REPO"|"$REPO_REAL"|"$LUX"|"$REPO"/lux|"$REPO_REAL"/lux|\
            "$REPO"/lux/.build|"$REPO_REAL"/lux/.build)
                die "$what 归一化后是仓库/源码/.build 根:$real" ;;
        esac
        case "$real" in
            "$REPO"/lux/.build/*|"$REPO_REAL"/lux/.build/*) ;;
            *) die "$what 归一化后不在 $REPO/lux/.build 下:$real" ;;
        esac
    fi
}

remove_tree() { # $1=path
    local p
    p=$(strip_trailing_slashes "$1")
    case "$p" in
        ''|'/'|"$REPO"|"$REPO_REAL"|"$LUX"|"$REPO"/lux|"$REPO_REAL"/lux)
            die "拒绝删除 '$1'(空路径、/ 或仓库/源码根)" ;;
        "$REPO"/lux/.build|"$REPO_REAL"/lux/.build)
            die "拒绝删除 '$1'(.build 根目录本身;只允许它的具体子目录)" ;;
    esac
    if [ -e "$p" ]; then
        assert_under_build "$p" "待删除目录"
        rm -rf "$p"
        log "已删除 $p"
    fi
}

if [ "$MODE" = clean ]; then
    # 先校验所有待删目标再动手:LUX_ANDROID_OUT 指到 .build 根时必须在删任何东西之前失败。
    assert_under_build "$DIST" "LUX_ANDROID_DIST"
    if [ -n "${LUX_ANDROID_OUT:-}" ]; then
        assert_under_build "$OUT" "LUX_ANDROID_OUT"
    fi
    log "clean:全部 lux/.build/android-dist 与 lux/.build/release/lux-ffmpeg-android-*"
    remove_tree "$DIST"
    remove_tree "$WORK"
    if [ -n "${LUX_ANDROID_OUT:-}" ]; then
        remove_tree "$OUT"
    fi
    if [ -d "$REPO/lux/.build/release" ]; then
        for d in "$REPO/lux/.build/release"/lux-ffmpeg-android-*; do
            [ -d "$d" ] || continue
            remove_tree "$d"
        done
    fi
    log "clean 完成"
    exit 0
fi

# ---------------------------------------------------------------------------
# 0. 解析构建产物根目录(只读)
# ---------------------------------------------------------------------------
gitx worktree list >/dev/null 2>&1 || die "$REPO 不是可用的 git 工作区"
MAIN_WORKTREE=$(gitx worktree list --porcelain 2>/dev/null |
    awk '/^worktree / { print substr($0, 10); exit }')
[ -n "$MAIN_WORKTREE" ] || MAIN_WORKTREE=$REPO

if [ -n "${LUX_ARTIFACT_BUILD:-}" ]; then
    BUILD=$LUX_ARTIFACT_BUILD
    BUILD_SOURCE="LUX_ARTIFACT_BUILD"
elif [ -d "$REPO/lux/.build/android-shared/android-arm64/install/lib" ]; then
    BUILD=$REPO/lux/.build
    BUILD_SOURCE="本检出"
elif [ "$REPO" != "$MAIN_WORKTREE" ] &&
     [ -d "$MAIN_WORKTREE/lux/.build/android-shared/android-arm64/install/lib" ]; then
    BUILD=$MAIN_WORKTREE/lux/.build
    BUILD_SOURCE="主检出(只读引用)"
    log "本地 .build 没有 Android 产物,改用主检出只读引用:$BUILD(不向它写任何文件)"
else
    die "找不到 Android 构建产物;用 LUX_ARTIFACT_BUILD=<检出>/lux/.build 指定,或先跑 build-deps.sh / build-ffmpeg-android.sh / build-mpv.sh"
fi
[ -d "$BUILD" ] || die "构建产物目录不存在:$BUILD"
BUILD=$(cd "$BUILD" && pwd)
[ -d "$BUILD/android-shared" ] \
    || die "缺少 $BUILD/android-shared(先跑 ./lux/build/build-ffmpeg-android.sh android-arm64 android-armv7a)"
[ -d "$BUILD/deps" ] || die "缺少 $BUILD/deps(先跑 ./lux/build/build-deps.sh android-arm64 android-armv7a)"

# shellcheck source=../config/ffmpeg-android.conf
. "$LUX/config/ffmpeg-android.conf"

TARGETS=()
if [ ${#TARGET_ARGS[@]} -gt 0 ]; then
    for t in "${TARGET_ARGS[@]}"; do
        case " $LUX_ANDROID_TARGETS " in
            *" $t "*) TARGETS[${#TARGETS[@]}]=$t ;;
            *) die "未知目标 '$t'(可用:$LUX_ANDROID_TARGETS)" ;;
        esac
    done
else
    for t in $LUX_ANDROID_TARGETS; do TARGETS[${#TARGETS[@]}]=$t; done
fi
[ ${#TARGETS[@]} -gt 0 ] || die "目标列表为空(检查 LUX_ANDROID_TARGETS)"
if [ -n "${LUX_MPV_LIB:-}" ] && [ ${#TARGETS[@]} -gt 1 ]; then
    die "LUX_MPV_LIB 只能配单目标用(一个路径只对应一个 ABI):$LUX_MPV_LIB"
fi
TARGETS_STR=$(printf '%s ' "${TARGETS[@]}" | sed 's/ $//')
CANON_TARGET=${TARGETS[0]}

# 输出目录:永远写本检出的 .build,不碰只读来源。
assert_under_build "$OUT" "LUX_ANDROID_OUT"
assert_under_build "$DIST" "LUX_ANDROID_DIST"
case "$OUT" in
    "$DIST"|"$DIST"/*) die "LUX_ANDROID_OUT 不能落在 LUX_ANDROID_DIST 里:$OUT" ;;
esac
mkdir -p "$LOG_DIR" "$REPO/lux/.build/release"
LOG=$LOG_DIR/android-package-$(date '+%Y%m%d-%H%M%S').log
exec > >(tee "$LOG") 2>&1

log "release: $PRODUCT"
log "repo: $REPO"
log "artifacts: $BUILD ($BUILD_SOURCE)"
log "output: $OUT"
log "dist: $DIST"
log "log: $LOG"
log "targets: $TARGETS_STR"

# 只读来源:verify-android.sh → verify-license.sh 会在 BUILD_ROOT 下 mkdir logs/verify/tmp。
# 把需要的子目录软链到本检出可写的 shim,保证「不向只读来源写任何文件」。
VERIFY_BUILD=$BUILD
if [ ! -w "$BUILD" ]; then
    SHIM=$REPO/lux/.build/artifact-shim
    remove_tree "$SHIM"
    mkdir -p "$SHIM/logs" "$SHIM/verify" "$SHIM/tmp"
    for entry in "$BUILD"/*; do
        [ -e "$entry" ] || continue
        case "$(basename "$entry")" in
            logs|verify|tmp|release|release-work) continue ;;
        esac
        ln -s "$entry" "$SHIM/$(basename "$entry")"
    done
    VERIFY_BUILD=$SHIM
    log "来源只读,校验走本地 shim:$SHIM"
fi

# ---------------------------------------------------------------------------
# 1. NDK 工具 / ELF 小工具
# ---------------------------------------------------------------------------
ANDROID_NDK_ROOT=""
ANDROID_TOOLCHAIN=""
ANDROID_STRIP=""
ANDROID_READELF=""
ANDROID_NDK_VERSION=""
ANDROID_NDK_MAJOR=""

android_tools() {
    local ndk tc
    ndk=$(deps_android_find_ndk) || die "找不到 Android NDK(查找顺序见 lux/config/deps-target.sh)"
    tc=$(deps_android_pick_host_prebuilt "$ndk/toolchains/llvm/prebuilt") \
        || die "$ndk/toolchains/llvm/prebuilt 下没有可用的 host 目录"
    ANDROID_NDK_ROOT=$ndk
    ANDROID_TOOLCHAIN=$tc
    ANDROID_STRIP=$tc/bin/llvm-strip
    ANDROID_READELF=$tc/bin/llvm-readelf
    [ -x "$ANDROID_STRIP" ] || die "找不到 $ANDROID_STRIP"
    [ -x "$ANDROID_READELF" ] || die "找不到 $ANDROID_READELF"
    ANDROID_NDK_VERSION=$(sed -n 's/^Pkg\.Revision *= *//p' "$ndk/source.properties" 2>/dev/null | head -1)
    ANDROID_NDK_MAJOR=${ANDROID_NDK_VERSION%%.*}
    case "$ANDROID_NDK_MAJOR" in
        ''|*[!0-9]*) ANDROID_NDK_MAJOR=27 ;;
    esac
    log "NDK: $ANDROID_NDK_ROOT (r${ANDROID_NDK_VERSION:-?}),工具链 $ANDROID_TOOLCHAIN"
}
android_tools

elf_machine()  { "$ANDROID_READELF" -h "$1" 2>/dev/null | sed -n 's/^ *Machine: *//p' | head -1; }
elf_soname()   { "$ANDROID_READELF" -d "$1" 2>/dev/null | sed -n 's/.*(SONAME).*\[\(.*\)\]/\1/p' | head -1; }
elf_needed()   { "$ANDROID_READELF" -d "$1" 2>/dev/null | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p'; }
elf_textrel()  { "$ANDROID_READELF" -d "$1" 2>/dev/null | grep -c '(TEXTREL)' || true; }
elf_has_rpath(){ [ "$("$ANDROID_READELF" -d "$1" 2>/dev/null | grep -cE '\((RPATH|RUNPATH)\)' || true)" -gt 0 ]; }
elf_load_aligns() { "$ANDROID_READELF" -l "$1" 2>/dev/null | awk '$1 == "LOAD" { print $NF }' | sort -u; }
elf_buildid()  {
    "$ANDROID_READELF" -n "$1" 2>/dev/null |
        sed -n 's/.*Build ID: *\([0-9a-fA-F][0-9a-fA-F]*\).*/\1/p' | head -1
}

# NDK 系统库:由 Android 平台提供,不进 APK(与 verify-android.sh 保持同一份清单)。
SYSTEM_LIBS=" libc.so libm.so libdl.so liblog.so libandroid.so libmediandk.so libcamera2ndk.so libvulkan.so libGLESv1_CM.so libGLESv2.so libGLESv3.so libEGL.so libOpenSLES.so libaaudio.so libjnigraphics.so libnativewindow.so libsync.so libz.so libstdc++.so "
is_system_lib() { case "$SYSTEM_LIBS" in *" $1 "*) return 0 ;; esac; return 1; }

abi_for_target() {
    case "$1" in
        android-arm64)  printf 'arm64-v8a\n' ;;
        android-armv7a) printf 'armeabi-v7a\n' ;;
        *) return 1 ;;
    esac
}
machine_for_abi() {
    case "$1" in
        arm64-v8a)   printf 'AArch64\n' ;;
        armeabi-v7a) printf 'ARM\n' ;;
    esac
}
# 每个目标的搜索路径:<ffmpeg-shared>/install/lib、<deps>/install/lib、<deps>/install/runtime
lib_search_dirs() { # $1=target
    local deps=$BUILD/deps/$1/install
    printf '%s\n%s\n%s\n' "$BUILD/android-shared/$1/install/lib" "$deps/lib" "$deps/runtime"
}
mpv_for_target() { # $1=target -> stdout libmpv.so
    local t=$1 cand
    if [ -n "${LUX_MPV_LIB:-}" ]; then
        if [ -d "$LUX_MPV_LIB" ]; then cand="$LUX_MPV_LIB/libmpv.so"; else cand="$LUX_MPV_LIB"; fi
        [ -f "$cand" ] || return 1
        printf '%s\n' "$cand"
        return 0
    fi
    for cand in "$BUILD/deps/$t/install/lib/libmpv.so" \
                "$BUILD/android-mpv/$t/install/lib/libmpv.so" \
                "$BUILD/mpv-android/$t/install/lib/libmpv.so" \
                "$BUILD/mpv-$t/install/lib/libmpv.so"; do
        if [ -f "$cand" ]; then printf '%s\n' "$cand"; return 0; fi
    done
    return 1
}
resolve_lib() { # $1=target $2=soname -> stdout path
    local t=$1 name=$2 dir cand
    if [ "$name" = libmpv.so ]; then
        cand=$(mpv_for_target "$t") && { printf '%s\n' "$cand"; return 0; }
    fi
    for dir in $(lib_search_dirs "$t"); do
        if [ -f "$dir/$name" ]; then printf '%s\n' "$dir/$name"; return 0; fi
    done
    return 1
}

# ---------------------------------------------------------------------------
# 2. 输入检查 + 打包前的全链路校验
# ---------------------------------------------------------------------------
log "== 输入检查"
for t in "${TARGETS[@]}"; do
    abi=$(abi_for_target "$t") || die "未知目标 $t"
    shared=$BUILD/android-shared/$t/install
    deps=$BUILD/deps/$t/install
    [ -d "$shared/lib" ] || die "$t: 缺少 $shared/lib(先跑 ./lux/build/build-ffmpeg-android.sh $t)"
    for lib in $LUX_SHARED_LIBS; do
        [ -f "$shared/lib/$lib" ] || die "$t: 缺少 FFmpeg 共享库 $shared/lib/$lib"
    done
    [ -d "$shared/include" ] || die "$t: 缺少 FFmpeg 头文件目录 $shared/include"
    [ -d "$deps/lib" ] || die "$t: 缺少 deps 前缀 $deps/lib(先跑 ./lux/build/build-deps.sh $t)"
    [ -f "$deps/ANDROID-RUNTIME-DEPS.txt" ] || die "$t: 缺少 $deps/ANDROID-RUNTIME-DEPS.txt"
    [ -f "$deps/runtime/libc++_shared.so" ] || die "$t: 缺少 $deps/runtime/libc++_shared.so"
    [ -d "$deps/include/mpv" ] || die "$t: 缺少 $deps/include/mpv(先跑 ./lux/build/build-mpv.sh $t)"
    for h in client.h render.h render_gl.h stream_cb.h; do
        [ -f "$deps/include/mpv/$h" ] || die "$t: 缺少 mpv 头文件 $deps/include/mpv/$h"
    done
    mpv=$(mpv_for_target "$t") \
        || die "$t: 找不到 libmpv.so(先跑 ./lux/build/build-mpv.sh $t,或用 LUX_MPV_LIB 指定)"
    [ "$(elf_soname "$mpv")" = libmpv.so ] || die "$t: $mpv 的 SONAME 不是 libmpv.so"
    log "$t: FFmpeg/deps/libmpv 输入齐全(ABI $abi)"
done

log "== 打包前校验:verify-android.sh --with-mpv(逐目标)"
for t in "${TARGETS[@]}"; do
    mpv=$(mpv_for_target "$t") || die "$t: 找不到 libmpv.so"
    log "-- verify-android.sh --with-mpv $t"
    if ! LUX_BUILD_ROOT="$VERIFY_BUILD" LUX_MPV_LIB="$mpv" \
            "$LUX/build/verify-android.sh" --with-mpv "$t"; then
        die "$t: verify-android.sh 未通过(FFmpeg + deps + libmpv 全链路校验失败),拒绝打包"
    fi
done
log "verify-android.sh: PASS(全部目标)"

# ---------------------------------------------------------------------------
# 3. 重建输出目录 + 安装头文件
# ---------------------------------------------------------------------------
remove_tree "$OUT"
remove_tree "$DIST"
remove_tree "$WORK"
mkdir -p "$OUT/jniLibs" "$OUT/symbols" "$OUT/licenses" "$WORK"

log "== 安装头文件 include/"
FF_INCLUDE=$BUILD/android-shared/$CANON_TARGET/install/include
# 必须先把 include/ 建出来:目标目录不存在时 `cp -R src dest/` 会把 dest 本身当成
# 拷贝目标(于是 include/ 变成 libavutil/ 的内容,而不是 include/libavutil/)。
mkdir -p "$OUT/include"
for d in libavutil libswresample libavcodec libavfilter libswscale libavformat; do
    [ -d "$FF_INCLUDE/$d" ] || die "$CANON_TARGET: 缺少 FFmpeg 头目录 $FF_INCLUDE/$d"
    cp -R "$FF_INCLUDE/$d" "$OUT/include/"
    [ -d "$OUT/include/$d" ] || die "头文件安装失败:缺少 $OUT/include/$d"
done
mkdir -p "$OUT/include/mpv"
cp -p "$BUILD/deps/$CANON_TARGET/install/include/mpv"/*.h "$OUT/include/mpv/"
# 每个 ABI 的 FFmpeg 头文件必须一模一样(同一份 configure,只是架构不同)。
for t in "${TARGETS[@]}"; do
    [ "$t" = "$CANON_TARGET" ] && continue
    other=$BUILD/android-shared/$t/install/include
    for d in libavutil libswresample libavcodec libavfilter libswscale libavformat; do
        [ -d "$other/$d" ] || die "$t: 缺少 FFmpeg 头目录 $other/$d"
        if ! diff -r -q "$FF_INCLUDE/$d" "$other/$d" >/dev/null 2>&1; then
            die "$t 的 $d 头文件与 $CANON_TARGET 不一致(同一版本 FFmpeg 不应出现)"
        fi
    done
done
HDR_COUNT=$(find "$OUT/include" -type f | wc -l | tr -d ' ')
log "include/: $HDR_COUNT 个头文件(6 个 FFmpeg 目录 + mpv/)"

# ---------------------------------------------------------------------------
# 4. 每个 ABI:DT_NEEDED 闭包 → strip → jniLibs/ + symbols/
# ---------------------------------------------------------------------------
JNI_ABIS=(); JNI_NAMES=()                 # jniLibs 里的库(<abi>, <name>)
DEP_ABIS=(); DEP_NAMES=(); DEP_NEEDED=()  # 非系统 DT_NEEDED
CL_TARGET=(); CL_ABI=(); CL_NAMES=()      # 每个目标的闭包(空格分隔的库名)
SYMBOL_TMP=$WORK/SYMBOL-INFO.txt
{
    printf '# Android 调试符号清单(由 lux/build/build-android-package.sh 生成)\n'
    printf '# symbols/<abi>/ 是未 strip 的原始 .so,配 NDK 的 ndk-stack / llvm-symbolizer 做符号化:\n'
    printf '#   ndk-stack -sym symbols/arm64-v8a -dump crash.txt\n'
    printf '#   llvm-symbolizer --obj=symbols/arm64-v8a/libmpv.so 0x1234\n'
    printf '# build_id 在 stripped(jniLibs/)与 unstripped(symbols/)两份里必须一致;\n'
    printf '# stripped_sha256 是 jniLibs/ 里那份文件的 sha256。\n'
} > "$SYMBOL_TMP"

for t in "${TARGETS[@]}"; do
    abi=$(abi_for_target "$t")
    want_machine=$(machine_for_abi "$abi")
    log "== $t → $abi:DT_NEEDED 闭包"

    # ---- BFS:入口 libmpv.so + FFmpeg 六个 libav*.so,沿 DT_NEEDED 展开
    queue=("libmpv.so")
    for lib in $LUX_SHARED_LIBS; do queue[${#queue[@]}]=$lib; done
    seen=" "
    names=(); paths=()
    i=0
    while [ $i -lt ${#queue[@]} ]; do
        name=${queue[$i]}
        i=$((i + 1))
        case "$seen" in *" $name "*) continue ;; esac
        seen="$seen$name "
        path=$(resolve_lib "$t" "$name") \
            || die "$t: DT_NEEDED 里的 $name 在构建前缀里找不到($(lib_search_dirs "$t" | tr '\n' ' '))"
        names[${#names[@]}]=$name
        paths[${#paths[@]}]=$path
        for needed in $(elf_needed "$path"); do
            is_system_lib "$needed" && continue
            case "$seen" in *" $needed "*) continue ;; esac
            queue[${#queue[@]}]=$needed
        done
    done
    # 入口库一个都不能少
    for need in libmpv.so $LUX_SHARED_LIBS; do
        case "$seen" in *" $need "*) ;; *) die "$t: 闭包里缺少入口库 $need" ;; esac
    done
    closure=""
    for name in "${names[@]}"; do closure="$closure $name"; done
    CL_TARGET[${#CL_TARGET[@]}]=$t
    CL_ABI[${#CL_ABI[@]}]=$abi
    CL_NAMES[${#CL_NAMES[@]}]=$closure
    log "$t: 闭包 =$closure($(printf '%s ' $closure | wc -w | tr -d ' ') 个 .so)"

    mkdir -p "$OUT/jniLibs/$abi" "$OUT/symbols/$abi"
    j=0
    while [ $j -lt ${#names[@]} ]; do
        name=${names[$j]}
        src=${paths[$j]}
        j=$((j + 1))
        soname=$(elf_soname "$src")
        if [ "$soname" != "$name" ]; then
            die "$t: $name 的 SONAME 是 '${soname:-<无>}',Android 上必须等于文件名"
        fi
        case "$(elf_machine "$src")" in
            *"$want_machine"*) ;;
            *) die "$t: $name 的架构是 '$(elf_machine "$src")',期望 $want_machine" ;;
        esac
        elf_has_rpath "$src" && die "$t: $name 含 RPATH/RUNPATH(构建机路径会进 APK)"
        [ "$(elf_textrel "$src")" -eq 0 ] || die "$t: $name 含 TEXTREL"

        unstripped_bytes=$(wc -c < "$src" | tr -d ' ')
        if [ "$name" = libc++_shared.so ]; then
            # NDK 预编译:没有己方构建的调试信息,原样拷(不 strip、不进 symbols/)。
            cp -p "$src" "$OUT/jniLibs/$abi/$name"
            chmod 644 "$OUT/jniLibs/$abi/$name"
            stripped_bytes=$(wc -c < "$OUT/jniLibs/$abi/$name" | tr -d ' ')
            build_id=$(elf_buildid "$OUT/jniLibs/$abi/$name")
            [ -n "$build_id" ] || die "$t: $name 读不到 BuildID"
            symbol_kind=ndk-prebuilt
            for a in $(elf_load_aligns "$OUT/jniLibs/$abi/$name"); do
                [ "$a" = 0x4000 ] || log "  [warn] $abi/$name: LOAD 对齐 $a(NDK 预编译库,只记录)"
            done
        else
            cp -p "$src" "$OUT/symbols/$abi/$name"
            "$ANDROID_STRIP" --strip-unneeded -o "$OUT/jniLibs/$abi/$name" "$src" \
                || die "$t: llvm-strip 失败: $src"
            chmod 644 "$OUT/jniLibs/$abi/$name"
            stripped_bytes=$(wc -c < "$OUT/jniLibs/$abi/$name" | tr -d ' ')
            build_id=$(elf_buildid "$OUT/jniLibs/$abi/$name")
            orig_build_id=$(elf_buildid "$src")
            [ -n "$build_id" ] || die "$t: strip 后 $name 读不到 BuildID"
            [ "$build_id" = "$orig_build_id" ] \
                || die "$t: $name strip 前后 BuildID 不一致($orig_build_id != $build_id)"
            [ "$(elf_soname "$OUT/jniLibs/$abi/$name")" = "$name" ] \
                || die "$t: strip 后 $name 的 SONAME 变了"
            symbol_kind=stripped
            # 16KB 页对齐:arm64-v8a 必须 0x4000;armv7a 只记录(与 NDK 预编译库一致)
            aligns=$(elf_load_aligns "$OUT/jniLibs/$abi/$name")
            [ -n "$aligns" ] || die "$t: $name 读不到 LOAD 段"
            for a in $aligns; do
                [ "$a" = 0x4000 ] && continue
                [ "$abi" = arm64-v8a ] \
                    && die "$t: $name 的 LOAD 对齐是 $a(arm64-v8a 必须 0x4000/16KB)"
                log "  [warn] $abi/$name: LOAD 对齐 $a(32 位只记录)"
            done
        fi
        stripped_sha=$(shasum -a 256 "$OUT/jniLibs/$abi/$name" | awk '{ print $1 }')
        needed_nonsys=""
        for needed in $(elf_needed "$OUT/jniLibs/$abi/$name"); do
            is_system_lib "$needed" && continue
            # 闭包成员在 BFS 阶段就已经解析过;这里对账"依赖都挑进闭包了"。
            case "$seen" in
                *" $needed "*) ;;
                *) die "$t: $name 的非系统依赖 $needed 不在闭包里(闭包挑选有误)" ;;
            esac
            needed_nonsys="$needed_nonsys $needed"
        done
        JNI_ABIS[${#JNI_ABIS[@]}]=$abi
        JNI_NAMES[${#JNI_NAMES[@]}]=$name
        DEP_ABIS[${#DEP_ABIS[@]}]=$abi
        DEP_NAMES[${#DEP_NAMES[@]}]=$name
        DEP_NEEDED[${#DEP_NEEDED[@]}]=${needed_nonsys# }
        {
            printf 'lib.%s.%s.build_id=%s\n' "$abi" "$name" "$build_id"
            printf 'lib.%s.%s.soname=%s\n' "$abi" "$name" "$soname"
            printf 'lib.%s.%s.kind=%s\n' "$abi" "$name" "$symbol_kind"
            printf 'lib.%s.%s.stripped_bytes=%s\n' "$abi" "$name" "$stripped_bytes"
            printf 'lib.%s.%s.unstripped_bytes=%s\n' "$abi" "$name" "$unstripped_bytes"
            printf 'lib.%s.%s.stripped_sha256=%s\n' "$abi" "$name" "$stripped_sha"
            printf 'lib.%s.%s.machine=%s\n' "$abi" "$name" "$want_machine"
        } >> "$SYMBOL_TMP"
        printf '  %-28s %12s -> %12s bytes  build-id %s\n' \
            "$abi/$name" "$unstripped_bytes" "$stripped_bytes" "$build_id"
    done

    # 全部拷完之后再按目录对账一次:每个非系统 DT_NEEDED 都必须真的在 jniLibs/<abi>/ 里。
    for f in "$OUT/jniLibs/$abi"/*.so; do
        [ -f "$f" ] || continue
        for needed in $(elf_needed "$f"); do
            is_system_lib "$needed" && continue
            [ -f "$OUT/jniLibs/$abi/$needed" ] \
                || die "$t: $(basename "$f") 的非系统依赖 $needed 不在 jniLibs/$abi/(闭包挑选有误)"
        done
    done
done
cp -p "$SYMBOL_TMP" "$OUT/symbols/SYMBOL-INFO.txt"
log "symbols/SYMBOL-INFO.txt: $(grep -c '\.build_id=' "$OUT/symbols/SYMBOL-INFO.txt") 条库记录"

# ---------------------------------------------------------------------------
# 5. 元数据:配置指纹 / 补丁集 / deps.lock
# ---------------------------------------------------------------------------
# 配置指纹同时覆盖白名单公共部分(ffmpeg-common.conf)与 Android 平台部分
# (ffmpeg-android.conf):拆分后只算平台 conf 会漏掉白名单/禁用参数的变化。
# Apple 侧 make-release-package.sh 用同一套定义(按 configure_files 顺序拼接后取 sha256)。
CONFIGURE_FILES="lux/config/ffmpeg-common.conf lux/config/ffmpeg-android.conf"
CONFIGURE_CONCAT=$WORK/.configure-concat
: > "$CONFIGURE_CONCAT"
for f in $CONFIGURE_FILES; do
    [ -f "$REPO/$f" ] || die "缺少配置文件 $REPO/$f"
    cat "$REPO/$f" >> "$CONFIGURE_CONCAT"
done
CONFIG_SHA=$(shasum -a 256 "$CONFIGURE_CONCAT" | awk '{ print $1 }')
CONFIG_FILES_CSV=$(printf '%s' "$CONFIGURE_FILES" | tr ' ' ',')
PATCH_DIGEST=$("$LUX/build/apply-patches.sh" digest 2>/dev/null || true)
PATCH_COUNT=$("$LUX/build/apply-patches.sh" count 2>/dev/null || true)
case "$PATCH_COUNT" in ''|*[!0-9]*) die "apply-patches.sh count 读不到补丁条数" ;; esac
[ -n "$PATCH_DIGEST" ] || die "apply-patches.sh digest 失败"
PATCH_LIST_SHA=$(shasum -a 256 "$LUX/config/patches.txt" | awk '{ print $1 }')
MPV_PATCH_COUNT=$(sed -e 's/#.*//' "$LUX/config/mpv-patches.txt" 2>/dev/null | awk 'NF' | wc -l | tr -d ' ')
MPV_PATCH_LIST_SHA=$(shasum -a 256 "$LUX/config/mpv-patches.txt" | awk '{ print $1 }')
MPV_PATCH_DIGEST=$(while IFS= read -r p; do
    [ -n "$p" ] || continue
    shasum -a 256 "$LUX/patches/mpv/$p" | awk '{ print $1 }'
done < <(sed -e 's/#.*//' "$LUX/config/mpv-patches.txt" | awk 'NF { print $1 }') | shasum -a 256 | awk '{ print $1 }')
DEPS_LOCK_SHA=$(shasum -a 256 "$LUX/config/deps.lock" | awk '{ print $1 }')
FFMPEG_VERSION=$(cat "$REPO/VERSION" 2>/dev/null || echo unknown)
FFMPEG_BASELINE=$(sed -n 's/^baseline=//p' "$BUILD/android-shared/$CANON_TARGET/BUILD-INFO.txt" 2>/dev/null | head -1)
MPV_VERSION=0.41.0
# API 以构建产物记录的为准(BUILD-INFO 由 build-ffmpeg-android.sh 写),没有才退回环境变量/26。
ANDROID_API=$(sed -n 's/^android_api=//p' "$BUILD/android-shared/$CANON_TARGET/BUILD-INFO.txt" 2>/dev/null | head -1)
[ -n "$ANDROID_API" ] || ANDROID_API=${LUX_ANDROID_API:-26}
for t in "${TARGETS[@]}"; do
    api_t=$(sed -n 's/^android_api=//p' "$BUILD/android-shared/$t/BUILD-INFO.txt" 2>/dev/null | head -1)
    [ -z "$api_t" ] || [ "$api_t" = "$ANDROID_API" ] \
        || die "$t 的构建 API 是 $api_t,与 $CANON_TARGET 的 $ANDROID_API 不一致"
done
case "$ANDROID_API" in
    ''|*[!0-9]*) die "android_api 必须是数字(当前:'$ANDROID_API')" ;;
esac
[ "$ANDROID_API" -ge 26 ] \
    || die "android_api=$ANDROID_API 低于 26(Android 8.0);本发布包的最低 API 是 26"

# libmpv.so 的 provenance:build-mpv.sh 会把构建时的 mpv 补丁集 / API / uchardet 决策写进
# <deps>/install/MPV-BUILD-INFO.txt。"改了 mpv 补丁但没重建 libmpv.so" 是这里最容易漏的
# 一类问题,所以打包前逐个目标核对,而不是等 verify-android-package.sh 发现不一致。
MPV_BI_TARGETS=(); MPV_BI_PATHS=(); MPV_BI_UCHARDET=()
for t in "${TARGETS[@]}"; do
    mpv=$(mpv_for_target "$t") || die "$t: 找不到 libmpv.so"
    mpv_bi=$(dirname "$(dirname "$mpv")")/MPV-BUILD-INFO.txt
    [ -f "$mpv_bi" ] \
        || die "$t: 缺少 $mpv_bi —— 重跑 ./lux/build/build-mpv.sh $t(它会记录 mpv 补丁集 / API / uchardet)"
    bi_count=$(sed -n 's/^mpv_patches_count=//p' "$mpv_bi" | head -1)
    bi_digest=$(sed -n 's/^mpv_patches_digest=//p' "$mpv_bi" | head -1)
    bi_txt=$(sed -n 's/^mpv_patches_txt_sha256=//p' "$mpv_bi" | head -1)
    bi_api=$(sed -n 's/^android_api=//p' "$mpv_bi" | head -1)
    bi_uch=$(sed -n 's/^uchardet=//p' "$mpv_bi" | head -1)
    [ "$bi_digest" = "$MPV_PATCH_DIGEST" ] \
        || die "$t: libmpv.so 的 mpv_patches_digest 是 '${bi_digest:-<无>}',仓库当前是 $MPV_PATCH_DIGEST —— 改了 mpv 补丁但没重建 libmpv.so,先跑 ./lux/build/build-mpv.sh $t"
    [ "$bi_count" = "$MPV_PATCH_COUNT" ] \
        || die "$t: MPV-BUILD-INFO 的 mpv_patches_count='${bi_count:-<无>}' 与仓库当前 $MPV_PATCH_COUNT 不一致,重跑 ./lux/build/build-mpv.sh $t"
    if [ -n "$bi_txt" ]; then
        [ "$bi_txt" = "$MPV_PATCH_LIST_SHA" ] \
            || die "$t: MPV-BUILD-INFO 的 mpv_patches_txt_sha256 与 lux/config/mpv-patches.txt 不一致,重跑 ./lux/build/build-mpv.sh $t"
    else
        log "  [warn] $t: $mpv_bi 没有 mpv_patches_txt_sha256(旧版 build-mpv.sh),只核对 digest/count"
    fi
    [ "$bi_api" = "$ANDROID_API" ] \
        || die "$t: libmpv.so 是按 API ${bi_api:-<无>} 构建的,与 FFmpeg 的 API $ANDROID_API 不一致 —— 重跑 ./lux/build/build-mpv.sh $t"
    MPV_BI_TARGETS[${#MPV_BI_TARGETS[@]}]=$t
    MPV_BI_PATHS[${#MPV_BI_PATHS[@]}]=$mpv_bi
    MPV_BI_UCHARDET[${#MPV_BI_UCHARDET[@]}]=$bi_uch
    log "$t: mpv provenance 核对通过(mpv_patches_digest $bi_digest,API $bi_api,uchardet ${bi_uch:-?})"
done
PACKAGING_BRANCH=$(gitx rev-parse --abbrev-ref HEAD 2>/dev/null || echo unknown)
PACKAGING_COMMIT=$(gitx rev-parse HEAD 2>/dev/null || echo unknown)
NOW=$(date '+%Y-%m-%dT%H:%M:%S%z')

# uchardet 状态:不看配置猜,直接看 DT_NEEDED 闭包里有没有它;note 必须跟着状态走,
# 否则 API>=28(uchardet 已链接)时还会写出 "关闭/不进 APK" 这种自相矛盾的描述。
# API 26/27 的 bionic 没有 iconv,mpv 的 uchardet 分支需要 iconv_open(),build-mpv.sh
# 在那个 API 下直接 -Duchardet=disabled(见 build-mpv.sh 的 iconv 探测)。
UCHARDET_STATUS=not-linked
for k in ${CL_NAMES[@]+"${!CL_NAMES[@]}"}; do
    case " ${CL_NAMES[$k]} " in
        *" libuchardet.so "*) UCHARDET_STATUS=linked ;;
    esac
done
if [ "$UCHARDET_STATUS" = linked ]; then
    UCHARDET_NOTE="libmpv.so 在 API $ANDROID_API 下动态链接了 libuchardet.so(bionic 的 iconv 从 API 28 起可用,构建时探测通过),它已通过 DT_NEEDED 闭包纳入 jniLibs/ 与 AAR 的 prefab/modules/uchardet;许可为 MPL-1.1 / LGPL-2.1-or-later(选择待法务确认,见 licenses/uchardet/COPYING)。"
else
    UCHARDET_NOTE="API $ANDROID_API 的 bionic 没有 iconv(API 28 起才有),mpv 的 uchardet 分支需要 iconv_open(),build-mpv.sh 因此用 -Duchardet=disabled;libuchardet.so 不在 libmpv.so 的 DT_NEEDED 里,不进 jniLibs/ 与 AAR(用 LUX_ANDROID_API>=28 重建后会自动进入闭包)。"
fi
# 闭包结论必须与 libmpv.so 构建时的决策一致(两边各自算,不一致说明产物被换过或没重建)。
for k in ${MPV_BI_TARGETS[@]+"${!MPV_BI_TARGETS[@]}"}; do
    t=${MPV_BI_TARGETS[$k]}
    bi_uch=${MPV_BI_UCHARDET[$k]}
    case "$bi_uch" in
        enabled|true|1|yes)
            [ "$UCHARDET_STATUS" = linked ] \
                || die "$t: MPV-BUILD-INFO 记录 uchardet=enabled,但 libmpv.so 的 DT_NEEDED 闭包里没有 libuchardet.so(产物与记录不一致,重跑 ./lux/build/build-mpv.sh $t)" ;;
        disabled|false|0|no)
            [ "$UCHARDET_STATUS" = not-linked ] \
                || die "$t: MPV-BUILD-INFO 记录 uchardet=disabled,但闭包里出现了 libuchardet.so(产物与记录不一致)" ;;
        *)  log "  [warn] $t: MPV-BUILD-INFO 的 uchardet='${bi_uch:-<无>}' 不是 enabled/disabled,跳过交叉核对" ;;
    esac
done

ABIS_STR=$(for t in "${TARGETS[@]}"; do printf '%s ' "$(abi_for_target "$t")"; done | sed 's/ $//')
log "== BUILD-INFO.txt"
{
    printf 'generated_at=%s\n' "$NOW"
    printf 'release_tag=%s\n' "$TAG"
    printf 'release_tag_input=%s\n' "$TAG_INPUT"
    printf 'product=%s\n' "$PRODUCT"
    printf 'platform=android\n'
    printf 'android_targets=%s\n' "$TARGETS_STR"
    printf 'android_abis=%s\n' "$ABIS_STR"
    printf 'android_api=%s\n' "$ANDROID_API"
    printf 'android_min_sdk=%s\n' "$ANDROID_API"
    printf 'android_ndk=%s\n' "$ANDROID_NDK_ROOT"
    printf 'android_ndk_version=%s\n' "${ANDROID_NDK_VERSION:-unknown}"
    printf 'android_ndk_major=%s\n' "$ANDROID_NDK_MAJOR"
    printf 'ffmpeg_version=%s\n' "$FFMPEG_VERSION"
    printf 'ffmpeg_baseline=%s\n' "${FFMPEG_BASELINE:-unknown}"
    printf 'mpv_version=%s\n' "$MPV_VERSION"
    printf 'license=LGPL-2.1-or-later\n'
    printf 'config_gpl=0\n'
    printf 'config_nonfree=0\n'
    printf 'config_version3=0\n'
    printf 'patches_count=%s\n' "$PATCH_COUNT"
    printf 'patches_digest=%s\n' "$PATCH_DIGEST"
    printf 'patches_txt_sha256=%s\n' "$PATCH_LIST_SHA"
    printf 'mpv_patches_count=%s\n' "$MPV_PATCH_COUNT"
    printf 'mpv_patches_digest=%s\n' "$MPV_PATCH_DIGEST"
    printf 'mpv_patches_txt_sha256=%s\n' "$MPV_PATCH_LIST_SHA"
    printf 'configure_files=%s\n' "$CONFIG_FILES_CSV"
    printf 'configure_sha256=%s\n' "$CONFIG_SHA"
    for f in $CONFIGURE_FILES; do
        printf 'configure.%s.sha256=%s\n' "$(basename "$f")" "$(shasum -a 256 "$REPO/$f" | awk '{ print $1 }')"
    done
    printf 'deps_lock=lux/config/deps.lock\n'
    printf 'deps_lock_sha256=%s\n' "$DEPS_LOCK_SHA"
    printf 'uchardet=%s\n' "$UCHARDET_STATUS"
    printf 'uchardet_note=%s\n' "$UCHARDET_NOTE"
    printf 'mpv_provenance=%s\n' 'libmpv.so 的 mpv 补丁集/API/uchardet 由 build-android-package.sh 在打包前强制核对 <deps>/install/MPV-BUILD-INFO.txt;verify-android-package.sh 只校验发布包内容本身(签名与指纹),provenance 由 verify-android.sh --with-mpv + 本脚本把关'
    for k in ${MPV_BI_TARGETS[@]+"${!MPV_BI_TARGETS[@]}"}; do
        printf 'mpv.provenance.%s.build_info=%s\n' "${MPV_BI_TARGETS[$k]}" "${MPV_BI_PATHS[$k]}"
        printf 'mpv.provenance.%s.uchardet=%s\n' "${MPV_BI_TARGETS[$k]}" "${MPV_BI_UCHARDET[$k]}"
    done
    printf 'symbol_info=symbols/SYMBOL-INFO.txt\n'
    printf 'aar=%s.aar\n' "$PRODUCT"
    printf 'sdk_archive=%s.tar.gz\n' "$SDK_NAME"
    printf 'artifact_build=%s\n' "$BUILD"
    printf 'artifact_build_source=%s\n' "$BUILD_SOURCE"
    printf 'packaging_branch=%s\n' "$PACKAGING_BRANCH"
    printf 'packaging_commit=%s\n' "$PACKAGING_COMMIT"
    printf 'build_paths_policy=%s\n' 'stripped .so 里只放行 FFmpeg Configuration 记录 / 源文件引用(__FILE__ 与 Rust panic Location) / OpenSSL 与 libxml2 内建目录常量;其余构建机绝对路径一律失败(verify-android-package.sh --strict-build-paths 可要求零残留)'
} > "$OUT/BUILD-INFO.txt"

# 每个 ABI 的库清单与依赖对账也写进 BUILD-INFO(verifier 用它核对闭包)
for k in ${CL_TARGET[@]+"${!CL_TARGET[@]}"}; do
    abi=${CL_ABI[$k]}
    names=${CL_NAMES[$k]}
    printf 'libs.%s=%s\n' "$abi" "$(printf '%s' "$names" | sed 's/^ //')" >> "$OUT/BUILD-INFO.txt"
    printf 'libs.%s.count=%s\n' "$abi" "$(printf '%s ' $names | wc -w | tr -d ' ')" >> "$OUT/BUILD-INFO.txt"
    printf 'target.%s.abi=%s\n' "${CL_TARGET[$k]}" "$abi" >> "$OUT/BUILD-INFO.txt"
done
for k in ${DEP_ABIS[@]+"${!DEP_ABIS[@]}"}; do
    printf 'needed.%s.%s=%s\n' "${DEP_ABIS[$k]}" "${DEP_NAMES[$k]}" "${DEP_NEEDED[$k]}" >> "$OUT/BUILD-INFO.txt"
done
log "BUILD-INFO.txt: $(wc -l < "$OUT/BUILD-INFO.txt" | tr -d ' ') 行"

# ---------------------------------------------------------------------------
# 6. NOTICE-ANDROID.md(每个 .so 的许可 / 依赖 / 指纹)
# ---------------------------------------------------------------------------
license_for_lib() { # $1=soname
    case "$1" in
        libavcodec.so|libavformat.so|libavfilter.so|libavutil.so|libswscale.so|libswresample.so)
            printf '%s' 'LGPL-2.1-or-later(FFmpeg,--disable-gpl --disable-nonfree,未开 version3)' ;;
        libmpv.so)
            printf '%s' 'LGPL-2.1-or-later(mpv 0.41.0,-Dgpl=false;licenses/mpv/)' ;;
        libplacebo.so)
            printf '%s' 'LGPL-2.1-or-later(libplacebo 7.360.1;licenses/libplacebo/LICENSE)' ;;
        libfribidi.so)
            printf '%s' 'LGPL-2.1-or-later(fribidi 1.0.17;licenses/fribidi/COPYING)' ;;
        libshaderc.so)
            printf '%s' 'Apache-2.0(shaderc 2025.5;licenses/shaderc/LICENSE)' ;;
        libuchardet.so)
            printf '%s' 'MPL-1.1 或 LGPL-2.1-or-later(uchardet 0.0.8,选择待法务确认;licenses/uchardet/COPYING)' ;;
        libc++_shared.so)
            printf 'Apache-2.0 WITH LLVM-exception(NDK r%s 预编译运行时,许可文本随 NDK 分发)' "${ANDROID_NDK_VERSION:-?}" ;;
        *)
            printf '%s' '待法务确认' ;;
    esac
}

{
    printf '# lux-ffmpeg Android 产物声明(草稿 — 待法务确认)\n\n'
    printf '> 本文件由 `lux/build/build-android-package.sh` 生成,只记录 Android 发布包里每个 `.so` 的\n'
    printf '> 事实(来源、许可、`DT_NEEDED`、构建配置指纹),不是法律意见,也不对许可适用作结论。\n\n'
    printf '## 1. 发布身份\n\n'
    printf -- '- release tag:`%s`\n' "$TAG"
    printf -- '- 生成时间:`%s`\n' "$NOW"
    printf -- '- 目标 / ABI:%s\n' "$(for t in "${TARGETS[@]}"; do printf '`%s` → `%s`;' "$t" "$(abi_for_target "$t")"; done | sed 's/;$//')"
    printf -- '- 最低系统:Android 8.0(API %s);NDK r%s(`%s`)\n' "$ANDROID_API" "${ANDROID_NDK_VERSION:-?}" "$ANDROID_NDK_ROOT"
    printf -- '- FFmpeg:%s(%s)\n' "$FFMPEG_VERSION" "${FFMPEG_BASELINE:-基线未知}"
    printf -- '- libmpv:%s(LGPL 构建,`-Dgpl=false`)\n' "$MPV_VERSION"
    printf -- '- 补丁集:`lux/config/patches.txt` %s 条,digest `%s`\n' "$PATCH_COUNT" "$PATCH_DIGEST"
    printf -- '- mpv 补丁集:`lux/config/mpv-patches.txt` %s 条,digest `%s`\n' "$MPV_PATCH_COUNT" "$MPV_PATCH_DIGEST"
    printf -- '- 构建配置:`%s`;联合 `configure_sha256` = `%s`\n' "$CONFIG_FILES_CSV" "$CONFIG_SHA"
    for f in $CONFIGURE_FILES; do
        printf -- '  - `%s`:sha256 `%s`\n' "$f" "$(shasum -a 256 "$REPO/$f" | awk '{ print $1 }')"
    done
    printf -- '- 依赖源码锁:`lux/config/deps.lock`,sha256 `%s`\n' "$DEPS_LOCK_SHA"
    printf -- '- uchardet:`%s` —— %s\n\n' "$UCHARDET_STATUS" "$UCHARDET_NOTE"

    printf '## 2. 动态库清单与链接关系\n\n'
    for k in ${CL_TARGET[@]+"${!CL_TARGET[@]}"}; do
        t=${CL_TARGET[$k]}; abi=${CL_ABI[$k]}; names=${CL_NAMES[$k]}
        printf '### %s(目标 `%s`)\n\n' "$abi" "$t"
        printf '| 库 | 大小(bytes) | 许可 | SONAME | 非系统 DT_NEEDED |\n'
        printf '| --- | --- | --- | --- | --- |\n'
        for name in $names; do
            f=$OUT/jniLibs/$abi/$name
            size=$(wc -c < "$f" | tr -d ' ')
            needed=""
            for m in ${DEP_ABIS[@]+"${!DEP_ABIS[@]}"}; do
                [ "${DEP_ABIS[$m]}" = "$abi" ] && [ "${DEP_NAMES[$m]}" = "$name" ] \
                    && needed=${DEP_NEEDED[$m]}
            done
            [ -n "$needed" ] || needed='—'
            printf '| `%s` | %s | %s | `%s` | %s |\n' \
                "$name" "$size" "$(license_for_lib "$name")" "$(elf_soname "$f")" "$needed"
        done
        printf '\n'
    done

    printf '## 3. 许可文本位置\n\n'
    printf -- '- 仓库根目录文本随包:`COPYING.LGPLv2.1`、`COPYING.LGPLv3`、`COPYING.GPLv2`、`COPYING.GPLv3`、`LICENSE.md`(GPL 文本仅为完整性随附,本次产物未启用 GPL 代码)\n'
    printf -- '- 组件文本:`licenses/<component>/`(ffmpeg、mpv、libplacebo、fribidi、shaderc、uchardet、openssl、dav1d、zlib 等)\n'
    printf -- '- `libc++_shared.so` 来自 Android NDK(Apache-2.0 WITH LLVM-exception),许可文本随 NDK 分发,不在本包的 `licenses/` 内\n'
    printf -- '- 静态链接进 FFmpeg/libplacebo 的库(libass/harfbuzz/freetype/lcms2/dav1d/zlib/openssl/libxml2/libvpx/uavs3d/xevd/libdovi)文本同样在 `licenses/` 下;源码与补丁出处见 `lux/release/source-manifest.json` 与 `lux/config/deps.lock`\n\n'

    printf '## 4. 已知残留构建路径\n\n'
    printf 'strip 后的 `.so` 里,FFmpeg 内建的 `Configuration:` 记录、源文件引用(如 `__FILE__` 的\n'
    printf '`libavcodec/bytestream.h` 与 `libdovi` Rust `.rs` 源码位置)、OpenSSL 内建目录常量\n'
    printf '(`ENGINESDIR`/`OPENSSLDIR`/`MODULESDIR`)以及 `libxml2` 默认 catalog 常量(`etc/xml/catalog`)\n'
    printf '仍可能含构建机的绝对路径。这些是编译期注入的只读字符串,打包阶段无法在不重建的前提下清除;\n'
    printf '`verify-android-package.sh` 只放行这几类,其余构建机绝对路径一律判失败。彻底清除需要在\n'
    printf '`build-ffmpeg-android.sh` 的编译参数里加 `-ffile-prefix-map=<绝对路径>=<占位>`,并在 OpenSSL\n'
    printf '配置里改用不含构建路径的 `--openssldir`,属于后续构建任务。\n\n'
    printf '## 5. 校验方式\n\n'
    printf -- '- `shasum -a 256 -c SHA256SUMS`(覆盖本目录除 `SHA256SUMS` 外的全部文件)\n'
    printf -- '- `./lux/build/verify-android-package.sh`(目录 / AAR / tar.gz / ELF / Prefab / 元数据全项)\n'
    printf -- '- 符号化:`symbols/SYMBOL-INFO.txt` 记录每个 `.so` 的 BuildID 与 stripped/unstripped 尺寸\n'
} > "$OUT/NOTICE-ANDROID.md"
log "NOTICE-ANDROID.md: $(wc -l < "$OUT/NOTICE-ANDROID.md" | tr -d ' ') 行"

# ---------------------------------------------------------------------------
# 7. 许可文本 + licenses/
# ---------------------------------------------------------------------------
log "== 复制许可文本"
for f in COPYING.GPLv2 COPYING.GPLv3 COPYING.LGPLv2.1 COPYING.LGPLv3 LICENSE.md; do
    [ -f "$REPO/$f" ] || die "缺少仓库根目录 $f"
    cp -p "$REPO/$f" "$OUT/$f"
done
[ -d "$LUX/release/licenses" ] || die "缺少 $LUX/release/licenses(先跑 ./lux/build/make-license-bundle.sh)"
( cd "$LUX/release" && tar --no-mac-metadata --no-xattrs -cf - licenses ) |
    tar --no-mac-metadata --no-xattrs -xf - -C "$OUT"
[ -f "$OUT/COPYING.LGPLv2.1" ] || die "许可文本复制失败(缺 COPYING.LGPLv2.1)"
log "licenses/: $(find "$OUT/licenses" -type f | wc -l | tr -d ' ') 个文件"

# ---------------------------------------------------------------------------
# 8. AAR(AndroidManifest + classes.jar + jni/ + prefab/)
# ---------------------------------------------------------------------------
log "== 组装 AAR"
AAR_DIR=$WORK/aar
mkdir -p "$AAR_DIR/jni" "$AAR_DIR/prefab/modules"
# minSdkVersion 跟着构建产物的 android_api 走(默认 26,可以用 LUX_ANDROID_API 抬到 28+
# 打开 uchardet);这里不写死数字,避免 AAR 与 BUILD-INFO/闭包描述互相矛盾。
cat > "$AAR_DIR/AndroidManifest.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<manifest xmlns:android="http://schemas.android.com/apk/res/android"
    package="dev.lux.ffmpeg">
    <uses-sdk android:minSdkVersion="$ANDROID_API" />
</manifest>
XML
cat > "$AAR_DIR/proguard.txt" <<'TXT'
# lux-ffmpeg AAR 没有 Java/Kotlin 代码(classes.jar 为空),不需要额外的 keep 规则。
# 客户端自己通过 JNI 调用 libmpv / FFmpeg 时,保留自己的 JNI 入口即可。
TXT

for k in ${JNI_ABIS[@]+"${!JNI_ABIS[@]}"}; do
    abi=${JNI_ABIS[$k]}; name=${JNI_NAMES[$k]}
    mkdir -p "$AAR_DIR/jni/$abi"
    cp -p "$OUT/jniLibs/$abi/$name" "$AAR_DIR/jni/$abi/$name"
done

# Prefab 模块:库名去掉 lib 前缀与 .so 后缀;有头文件的模块带 include/<原始目录名>/。
MODULES_TSV=$WORK/prefab-modules.tsv
: > "$MODULES_TSV"
module_include_src() { # $1=module -> stdout 头文件目录(可能不存在)
    local deps=$BUILD/deps/$CANON_TARGET/install/include
    case "$1" in
        avcodec|avformat|avutil|avfilter|swscale|swresample)
            printf '%s\n' "$FF_INCLUDE/lib$1" ;;
        mpv)      printf '%s\n' "$deps/mpv" ;;
        placebo)  printf '%s\n' "$deps/libplacebo" ;;
        fribidi)  printf '%s\n' "$deps/fribidi" ;;
        shaderc)  printf '%s\n' "$deps/shaderc" ;;
        uchardet) printf '%s\n' "$deps/uchardet" ;;
        *)        printf '\n' ;;
    esac
}
module_seen=" "
for k in ${JNI_NAMES[@]+"${!JNI_NAMES[@]}"}; do
    name=${JNI_NAMES[$k]}
    [ "$name" = libc++_shared.so ] && continue   # 由 abi.json 的 stl=c++_shared 覆盖
    module=${name#lib}; module=${module%.so}
    case "$module_seen" in *" $module "*) continue ;; esac
    module_seen="$module_seen$module "
    inc=$(module_include_src "$module")
    if [ -n "$inc" ] && [ -d "$inc" ]; then
        mkdir -p "$AAR_DIR/prefab/modules/$module/include/$(basename "$inc")"
        cp -R "$inc/." "$AAR_DIR/prefab/modules/$module/include/$(basename "$inc")/"
    else
        inc=""
    fi
    printf '%s\t%s\t%s\n' "$module" "$name" "$inc" >> "$MODULES_TSV"
done
log "prefab 模块: $(wc -l < "$MODULES_TSV" | tr -d ' ') 个"

python3 - "$AAR_DIR" "$OUT/$PRODUCT.aar" "$ANDROID_API" "$ANDROID_NDK_MAJOR" \
         "$TAG" "$MODULES_TSV" <<'PY' || die "AAR 组装失败"
import json
import os
import re
import sys
import zipfile

aar_dir, out_aar, api, ndk, tag, modules_tsv = sys.argv[1:7]
api = int(api)
ndk = int(ndk)

# Prefab 的包名是「依赖坐标」,必须稳定、不能跟着发布 tag 变,否则客户端每次升级都要
# 改 find_package/依赖声明。tag 只在符合数字/semver 时当 version 用,否则回退 1.0.0。
PREFAB_NAME = "lux-ffmpeg"
PREFAB_VERSION = tag if re.fullmatch(r"[0-9]+(\.[0-9]+){0,2}", tag) else "1.0.0"

FIXED_DATE = (2026, 1, 1, 0, 0, 0)


def zi(name, mode=0o100644):
    info = zipfile.ZipInfo(name, FIXED_DATE)
    info.external_attr = mode << 16
    info.create_system = 3
    # .so 不压缩:APK/AAR 里的 native 库本来就会被再次对齐与解压,压了只会拖慢构建。
    info.compress_type = zipfile.ZIP_STORED if name.endswith(".so") else zipfile.ZIP_DEFLATED
    return info


modules = []
for raw in open(modules_tsv, encoding="utf-8"):
    raw = raw.rstrip("\n")
    if not raw:
        continue
    parts = raw.split("\t")
    while len(parts) < 3:
        parts.append("")
    modules.append(parts[:3])

abis = sorted(d for d in os.listdir(os.path.join(aar_dir, "jni"))
              if os.path.isdir(os.path.join(aar_dir, "jni", d)))
if not abis:
    sys.exit("AAR 里没有 jni/<abi>/ 库")


def dump_json(path, obj):
    with open(path, "w", encoding="utf-8") as fh:
        json.dump(obj, fh, ensure_ascii=False, indent=2, sort_keys=True)
        fh.write("\n")


# ---- Prefab v2 元数据
prefab_dir = os.path.join(aar_dir, "prefab")
os.makedirs(os.path.join(prefab_dir, "modules"), exist_ok=True)
dump_json(os.path.join(prefab_dir, "prefab.json"), {
    "schema_version": 2,
    "name": PREFAB_NAME,
    "version": PREFAB_VERSION,
    "dependencies": [],
})

for module, lib, _inc in modules:
    mdir = os.path.join(prefab_dir, "modules", module)
    os.makedirs(mdir, exist_ok=True)
    # export_libraries 只列「额外的传递依赖」;模块自己的 .so 由 library_name 指定,
    # 再放一条 "-l<module>" 会变成自引用(重复链接)。
    dump_json(os.path.join(mdir, "module.json"), {
        "export_libraries": [],
        "library_name": "lib" + module,
    })
    for abi in abis:
        src = os.path.join(aar_dir, "jni", abi, lib)
        if not os.path.isfile(src):
            continue
        ldir = os.path.join(mdir, "libs", "android." + abi)
        os.makedirs(ldir, exist_ok=True)
        with open(src, "rb") as fh:
            data = fh.read()
        with open(os.path.join(ldir, lib), "wb") as fh:
            fh.write(data)
        dump_json(os.path.join(ldir, "abi.json"), {
            "abi": abi,
            "api": api,
            "ndk": ndk,
            "stl": "c++_shared",
        })

# ---- classes.jar:最小合法空 JAR(带 MANIFEST.MF),不依赖 JDK
jar_path = os.path.join(aar_dir, "classes.jar")
manifest = "Manifest-Version: 1.0\r\nCreated-By: lux-ffmpeg build-android-package.sh\r\n\r\n"
with zipfile.ZipFile(jar_path, "w", zipfile.ZIP_DEFLATED) as jar:
    jar.writestr(zi("META-INF/MANIFEST.MF"), manifest)

# ---- 打包 AAR:按路径排序,mtime 归一化(重复打包字节一致)
entries = []
for root, dirs, files in os.walk(aar_dir):
    dirs.sort()
    for name in sorted(files):
        entries.append(os.path.relpath(os.path.join(root, name), aar_dir).replace(os.sep, "/"))
entries.sort()

with zipfile.ZipFile(out_aar, "w") as zf:
    for rel in entries:
        with open(os.path.join(aar_dir, rel), "rb") as fh:
            zf.writestr(zi(rel), fh.read())

print("AAR: %d 个条目,%d 个模块,ABI: %s" % (len(entries), len(modules), ",".join(abis)))
PY
AAR_BYTES=$(wc -c < "$OUT/$PRODUCT.aar" | tr -d ' ')
log "AAR: $PRODUCT.aar($AAR_BYTES bytes)"

# ---------------------------------------------------------------------------
# 9. SDK tar.gz(纯 CMake / ndk-build 工程解压即用)
# ---------------------------------------------------------------------------
log "== 打包 SDK tar.gz"
SDK_ROOT=$WORK/sdk/$SDK_NAME
mkdir -p "$SDK_ROOT"
( cd "$OUT" && tar --no-mac-metadata --no-xattrs -cf - jniLibs include ) |
    tar --no-mac-metadata --no-xattrs -xf - -C "$SDK_ROOT"
cp -p "$OUT/BUILD-INFO.txt" "$OUT/NOTICE-ANDROID.md" "$SDK_ROOT/"
cp -p "$OUT/COPYING.GPLv2" "$OUT/COPYING.GPLv3" "$OUT/COPYING.LGPLv2.1" \
      "$OUT/COPYING.LGPLv3" "$OUT/LICENSE.md" "$SDK_ROOT/"
( cd "$OUT" && tar --no-mac-metadata --no-xattrs -cf - licenses ) |
    tar --no-mac-metadata --no-xattrs -xf - -C "$SDK_ROOT"
cat > "$SDK_ROOT/README.txt" <<TXT
lux-ffmpeg — Android SDK 包(jniLibs + 头文件)
=============================================

内容
----
  jniLibs/arm64-v8a/*.so      android-arm64 的运行时库(strip 过,DT_NEEDED 闭包)
  jniLibs/armeabi-v7a/*.so    android-armv7a 的运行时库
  include/                    FFmpeg 公共头文件(libav*/)+ mpv/
  BUILD-INFO.txt              构建元数据(NDK / API / 补丁集 / 配置指纹 / uchardet 状态)
  NOTICE-ANDROID.md           每个 .so 的许可与链接关系
  COPYING.*, LICENSE.md, licenses/   许可文本

纯 CMake / ndk-build 工程(不用 AAR)
-----------------------------------
1) 把 jniLibs/<abi>/*.so 放进工程的 jniLibs/(Gradle 默认 sourceSet),或做成 IMPORTED 目标:

   add_library(mpv SHARED IMPORTED)
   set_target_properties(mpv PROPERTIES IMPORTED_LOCATION
       \${CMAKE_SOURCE_DIR}/jniLibs/\${ANDROID_ABI}/libmpv.so)
   target_include_directories(mpv INTERFACE \${CMAKE_SOURCE_DIR}/include)

2) 六个 libav*.so 与 libmpv.so 之间是 DT_NEEDED 关系,APK 里必须全部存在;
   缺一个会在 dlopen 时报 "library ... not found"。

3) libc++_shared.so 已在 jniLibs/ 里;Gradle 保持 -DANDROID_STL=c++_shared(AGP 默认)。

4) minSdkVersion 必须与本包 BUILD-INFO.txt 的 android_api(此处是 ${ANDROID_API},最低 26)
   一致或更高:所有 .so 的 LOAD 段按 16KB 页对齐(Android 15 起的 16KB 页设备要求),
   libc++_shared.so 也来自 NDK r${ANDROID_NDK_MAJOR}。

Gradle AAR
----------
  用发布目录里的 lux-ffmpeg-android-<tag>.aar:
    implementation files('libs/lux-ffmpeg-android-<tag>.aar')
  或放进本地 Maven 仓库。AAR 里带 Prefab v2 元数据(schema_version=2,包名固定为
  lux-ffmpeg),AGP 7+ 打开 prefab 后,CMake 里可直接:
    find_package(lux-ffmpeg REQUIRED CONFIG)
    target_link_libraries(app lux-ffmpeg::mpv lux-ffmpeg::avcodec lux-ffmpeg::avformat)
  模块名就是「库名去掉 lib 前缀与 .so 后缀」:libmpv.so → lux-ffmpeg::mpv,
  libavcodec.so → lux-ffmpeg::avcodec,依此类推。
  (没有打开 prefab 时,jni/ 里的 .so 仍然照常参与打包。)

许可
----
  LGPL-2.1-or-later(--disable-gpl --disable-nonfree,未开 version3)。
  动态链接 + 随包许可文本;修改 FFmpeg/libmpv 源码时必须按 LGPL 提供对应源码,
  见 BUILD-INFO.txt 的 patches_digest / configure_sha256 与 lux/release/source-manifest.json。
TXT
find "$SDK_ROOT" -exec touch -t 202611100000.00 {} + 2>/dev/null || true
( cd "$WORK/sdk" && COPYFILE_DISABLE=1 tar --no-mac-metadata --no-xattrs \
    --uid 0 --gid 0 --uname root --gname root \
    -czf "$OUT/$SDK_NAME.tar.gz" "$SDK_NAME" )
[ -f "$OUT/$SDK_NAME.tar.gz" ] || die "SDK tar.gz 生成失败"
log "SDK: $SDK_NAME.tar.gz($(wc -c < "$OUT/$SDK_NAME.tar.gz" | tr -d ' ') bytes)"

# ---------------------------------------------------------------------------
# 10. SHA256SUMS(覆盖发布目录里除自身外的全部文件)
# ---------------------------------------------------------------------------
log "== 生成 SHA256SUMS"
(
    cd "$OUT"
    find . -type f ! -name SHA256SUMS -print |
        sed 's|^\./||' |
        LC_ALL=C sort |
        while IFS= read -r f; do
            shasum -a 256 "$f"
        done > SHA256SUMS
)
SUM_COUNT=$(wc -l < "$OUT/SHA256SUMS" | tr -d ' ')
log "SHA256SUMS: $SUM_COUNT 个文件"

# ---------------------------------------------------------------------------
# 11. 工作区产物 lux/.build/android-dist/
# ---------------------------------------------------------------------------
log "== 生成工作区产物 $DIST"
mkdir -p "$DIST/jniLibs" "$DIST/include"
link_or_copy() { # $1=src $2=dst(同一卷用硬链接,省一份几百 MB 的副本)
    ln "$1" "$2" 2>/dev/null || cp -p "$1" "$2"
}
for k in ${JNI_ABIS[@]+"${!JNI_ABIS[@]}"}; do
    abi=${JNI_ABIS[$k]}; name=${JNI_NAMES[$k]}
    mkdir -p "$DIST/jniLibs/$abi"
    link_or_copy "$OUT/jniLibs/$abi/$name" "$DIST/jniLibs/$abi/$name"
done
( cd "$OUT" && tar --no-mac-metadata --no-xattrs -cf - include ) |
    tar --no-mac-metadata --no-xattrs -xf - -C "$DIST"
for f in "$PRODUCT.aar" BUILD-INFO.txt NOTICE-ANDROID.md SHA256SUMS; do
    link_or_copy "$OUT/$f" "$DIST/$f"
done
cat > "$DIST/README.txt" <<TXT
lux-ffmpeg Android 工作区产物(由 lux/build/build-android-package.sh 生成)
======================================================================
发布目录(完整包:AAR / tar.gz / symbols/ / 许可文本):
  $OUT
本目录是给同一台机器上的客户端工程直接引用的精简副本(jniLibs/ + include/ + AAR)。
干净重建:./lux/build/build-android-package.sh
清理:    ./lux/build/build-android-package.sh clean
TXT
log "android-dist: $(find "$DIST" -type f | wc -l | tr -d ' ') 个文件"

# ---------------------------------------------------------------------------
# 汇总
# ---------------------------------------------------------------------------
log "== summary"
for k in ${CL_TARGET[@]+"${!CL_TARGET[@]}"}; do
    t=${CL_TARGET[$k]}; abi=${CL_ABI[$k]}
    total=0; count=0
    for name in ${CL_NAMES[$k]}; do
        size=$(wc -c < "$OUT/jniLibs/$abi/$name" | tr -d ' ')
        total=$((total + size)); count=$((count + 1))
    done
    printf '[android-package] %-16s %-12s %2d 个 .so / %10d bytes(含 libc++_shared.so)\n' \
        "$t" "$abi" "$count" "$total"
done
printf '[android-package] output: %s\n' "$OUT"
printf '[android-package] dist:   %s\n' "$DIST"
printf 'RESULT: PASS\n'
