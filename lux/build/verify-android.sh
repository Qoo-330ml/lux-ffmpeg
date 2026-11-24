#!/usr/bin/env bash
#
# lux/build/verify-android.sh — Android 产物一站式验收(FFmpeg + deps + 可选 libmpv)
#
#   ./lux/build/verify-android.sh                    # android-arm64 + android-armv7a
#   ./lux/build/verify-android.sh android-arm64      # 只查一个目标
#   ./lux/build/verify-android.sh --with-mpv         # 要求 libmpv.so 存在并一起校验
#   ./lux/build/verify-android.sh --require-mpv      # 同 --with-mpv(别名)
#   ./lux/build/verify-android.sh --no-mpv           # 即使探测到 libmpv.so 也跳过
#
# 环境变量:
#   LUX_BUILD_ROOT   构建产物根目录(默认 $LUX/.build)。可以指向另一份检出的 .build
#                    做纯校验,脚本只读它(唯一写入是 verify-license.sh 的 Apple 探针,
#                    Android 目标不写)。
#   LUX_MPV_LIB      libmpv.so 的路径,或包含它的目录;设置后优先于自动探测。
#   LUX_DEPS_PREFIX  依赖前缀(只允许单目标):构建时用另一份检出的 deps/ 时,校验也读它
#                    (find_mpv 也会先找 $LUX_DEPS_PREFIX/lib/libmpv.so)。
#                    多目标 + LUX_DEPS_PREFIX 会直接报错(一个前缀只对应一个 ABI)。
#   VERIFY_TMP       libmpv 去调试段副本的临时目录(默认依次用 TMPDIR、/tmp;不可写时回退)。
#
# 检查内容(任何一条失败 → 非零退出):
#   1. 调 verify-license.sh 对指定 Android 目标做 FFmpeg 许可/组件/源码/ELF 审计;
#   2. deps 共享库(libfribidi/libuchardet/libshaderc/libplacebo)与
#      runtime/libc++_shared.so + ANDROID-RUNTIME-DEPS.txt(清单里的路径都要存在);
#   3. 可选 libmpv.so:架构、SONAME=libmpv.so、无 RPATH/RUNPATH、无 TEXTREL、
#      无 REPO 绝对路径字符串、16KB 对齐;
#   4. 跨库依赖闭包:所有非系统 NDK 库的 DT_NEEDED 都能在本次发布的 Android 动态库
#      集合(FFmpeg 6 + deps 4 + libc++_shared + 可选 libmpv)里找到;不允许 .dylib
#      或带版本号的 .so(Android 上 DT_NEEDED 必须等于打包文件名)。
#
# 本脚本不做构建:先跑 build-ffmpeg-android.sh / build-deps.sh。
#
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
LUX=$(cd "$HERE/.." && pwd)
REPO=$(cd "$LUX/.." && pwd)
BUILD_ROOT=${LUX_BUILD_ROOT:-$LUX/.build}

# shellcheck source=../config/ffmpeg-android.conf
. "$LUX/config/ffmpeg-android.conf"

FAILS=0
WARNS=0
pass() { printf '  [ok]   %s\n' "$*"; }
fail() { printf '  [FAIL] %s\n' "$*"; FAILS=$((FAILS + 1)); }
warn() { printf '  [warn] %s\n' "$*"; WARNS=$((WARNS + 1)); }
hdr()  { printf '\n== %s\n' "$*"; }
die()  { printf 'error: %s\n' "$*" >&2; exit 2; }

# libmpv 的去调试段副本写在临时目录里(mktemp -d),退出时统一清理。
TMP_DIRS=""
cleanup_tmp() {
    local _d
    for _d in $TMP_DIRS; do rm -rf "$_d"; done
}
trap cleanup_tmp EXIT INT TERM

usage() {
    # 只打印文件头的注释块:遇到第一行非注释就停,不把源码打出来,也不硬编码行号。
    awk 'NR >= 3 { if (/^#/) { sub(/^# ?/, ""); print } else exit }' "$0"
}

# NDK 系统库(Android 平台自带,不需要进 APK);其余 DT_NEEDED 必须能在发布集合里闭环。
# 含 API 26 NDK sysroot 自带的 OpenSL ES / AAudio / GLES 1/2/3 等:libmpv 的
# DT_NEEDED 会直接引用它们,漏一个就会在 --with-mpv 闭包里被误判成缺失依赖。
SYSTEM_LIBS=" libc.so libm.so libdl.so liblog.so libandroid.so libmediandk.so libcamera2ndk.so libvulkan.so libGLESv1_CM.so libGLESv2.so libGLESv3.so libEGL.so libOpenSLES.so libaaudio.so libjnigraphics.so libnativewindow.so libsync.so libz.so libstdc++.so "
IS_SYSTEM_LIB() { case "$SYSTEM_LIBS" in *" $1 "*) return 0 ;; esac; return 1; }

# ---------------------------------------------------------------------------
# 参数
# ---------------------------------------------------------------------------
REQUIRE_MPV=0
SKIP_MPV=0
targets=()
for arg in "$@"; do
    case "$arg" in
        --with-mpv|--require-mpv) REQUIRE_MPV=1 ;;
        --no-mpv)                 SKIP_MPV=1 ;;
        -h|--help)                usage; exit 0 ;;
        -*)                       die "未知选项 '$arg'(见 --help)" ;;
        *)                        targets+=("$arg") ;;
    esac
done
# 纯 shell 词分割:bash 3.2 的 `read -a ... <<<` 会为 here-string 建临时文件(走
# TMPDIR),只读/不可写环境里可能静默得到空数组;随后循环不执行,summary 会以
# 0 failures 误报 PASS(或直接 unbound variable)。
if [ ${#targets[@]} -eq 0 ]; then
    for _t in $LUX_ANDROID_TARGETS; do targets+=("$_t"); done
fi
if [ ${#targets[@]} -eq 0 ]; then
    die "目标列表为空(检查 LUX_ANDROID_TARGETS,或显式传入目标名)"
fi
if [ "$REQUIRE_MPV" = 1 ] && [ "$SKIP_MPV" = 1 ]; then
    die "--with-mpv/--require-mpv 与 --no-mpv 互斥,不能同时使用"
fi

for t in "${targets[@]}"; do
    case " $LUX_ANDROID_TARGETS " in
        *" $t "*) ;;
        *) die "未知目标 '$t'(可用: $LUX_ANDROID_TARGETS)" ;;
    esac
done
if [ -n "${LUX_DEPS_PREFIX:-}" ] && [ ${#targets[@]} -gt 1 ]; then
    die "LUX_DEPS_PREFIX 只能配单目标用(一个前缀只对应一个 ABI):$LUX_DEPS_PREFIX"
fi

# ---------------------------------------------------------------------------
# 工具 / 小工具函数
# ---------------------------------------------------------------------------
want_machine() { # $1 = target
    case "$1" in
        android-arm64)  printf 'AArch64\n' ;;
        android-armv7a) printf 'ARM\n' ;;
    esac
}

# 解析 NDK 的 llvm-readelf/llvm-nm;没有 NDK 时退回 PATH(纯产物校验不需要编译器)。
# 只调用 deps-target.sh 的只读辅助函数,不调用 deps_target_setup:后者会往
# $REPO/lux/.build/deps/<target>/meson-cross.ini 写文件,违反只读校验。
android_tools() { # $1 = target(仅用于日志;readelf/nm 与 ABI 无关)
    local c ndk toolchain ndk_version
    ANDROID_READELF=""
    ANDROID_NM=""
    ANDROID_STRIP=""
    ANDROID_OBJCOPY=""
    ANDROID_NDK_ROOT=""
    ANDROID_TOOLS_SOURCE=""
    if ndk=$(deps_android_find_ndk 2>/dev/null); then
        if toolchain=$(deps_android_pick_host_prebuilt "$ndk/toolchains/llvm/prebuilt" 2>/dev/null); then
            ANDROID_READELF="$toolchain/bin/llvm-readelf"
            ANDROID_NM="$toolchain/bin/llvm-nm"
            ANDROID_STRIP="$toolchain/bin/llvm-strip"
            ANDROID_OBJCOPY="$toolchain/bin/llvm-objcopy"
            if [ -x "$ANDROID_READELF" ] && [ -x "$ANDROID_NM" ]; then
                ANDROID_NDK_ROOT="$ndk"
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

elf_machine()  { "$ANDROID_READELF" -h "$1" 2>/dev/null | sed -n 's/^ *Machine: *//p' | head -1; }
elf_soname()   { "$ANDROID_READELF" -d "$1" 2>/dev/null | sed -n 's/.*(SONAME).*\[\(.*\)\]/\1/p'; }
elf_needed()   { "$ANDROID_READELF" -d "$1" 2>/dev/null | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p'; }
elf_textrel()  { "$ANDROID_READELF" -d "$1" 2>/dev/null | grep -c '(TEXTREL)'; }
elf_has_rpath(){ [ "$("$ANDROID_READELF" -d "$1" 2>/dev/null | grep -cE '\((RPATH|RUNPATH)\)')" -gt 0 ]; }
elf_load_aligns() { "$ANDROID_READELF" -l "$1" 2>/dev/null | awk '$1 == "LOAD" { print $NF }' | sort -u; }

# 共享库的硬约束:架构 / SONAME / 无 RPATH/RUNPATH / 无 TEXTREL / 16KB 对齐。
# $1 = file, $2 = 期望 SONAME, $3 = 期望 Machine(AArch64|ARM), $4 = label,
# $5 = 16k 策略: require | warn | skip
check_shared_elf() {
    local f=$1 want_soname=$2 want_machine=$3 label=$4 align_policy=${5:-require}
    local machine soname aligns a badalign

    if [ ! -f "$f" ]; then
        fail "$label: 文件不存在: $f"
        return
    fi
    machine=$(elf_machine "$f")
    case "$machine" in
        *"$want_machine"*) pass "$label: 架构 $machine" ;;
        *) fail "$label: 架构 '${machine:-<读不到>}' (期望 $want_machine)" ;;
    esac
    soname=$(elf_soname "$f")
    [ "$soname" = "$want_soname" ] && pass "$label: SONAME=$soname" \
        || fail "$label: SONAME=${soname:-<无>}(期望无版本号 $want_soname)"
    if elf_has_rpath "$f"; then
        fail "$label: 不允许 RPATH/RUNPATH(构建机路径会进 APK)"
    else
        pass "$label: 无 RPATH/RUNPATH"
    fi
    if [ "$(elf_textrel "$f")" -eq 0 ]; then
        pass "$label: 无 TEXTREL"
    else
        fail "$label: 含 TEXTREL(Android 6.0+ 禁止 text relocation)"
    fi

    [ "$align_policy" = skip ] && return 0
    aligns=$(elf_load_aligns "$f")
    badalign=""
    for a in $aligns; do
        [ "$a" = "0x4000" ] || badalign="$badalign $a"
    done
    if [ -z "$aligns" ]; then
        fail "$label: 读不到 LOAD 段"
    elif [ -n "$badalign" ]; then
        if [ "$align_policy" = warn ]; then
            warn "$label: LOAD 段不是 16KB 对齐(实测:$badalign;NDK 预编译库,只记录)"
        else
            fail "$label: LOAD 段对齐必须是 0x4000(16KB),实测:$badalign"
        fi
    else
        pass "$label: LOAD 段对齐 0x4000(16KB)"
    fi
}

# 把 libmpv.so 脱去调试段输出到临时副本。未 strip 的 .so 的 DWARF 必然带静态依赖
# (libass/harfbuzz/freetype/lcms2)的构建机源码路径,直接对原文件 strings 会在不同
# 检出下既误报又漏报;所以只检查"非调试段"里的运行期字符串。
# 临时目录顺序:VERIFY_TMP -> TMPDIR(必须存在且可写) -> /tmp;用 mktemp -d,由 trap 清理。
mpv_debug_stripped_copy() { # $1 = libmpv.so;成功时 stdout 输出副本路径
    local mpv=$1 base tmpdir out
    for base in "${VERIFY_TMP:-}" "${TMPDIR:-}" /tmp; do
        [ -n "$base" ] || continue
        [ -d "$base" ] && [ -w "$base" ] || continue
        tmpdir=$(mktemp -d "$base/lux-verify-android.XXXXXX" 2>/dev/null) && break
        tmpdir=""
    done
    [ -n "$tmpdir" ] || return 1
    TMP_DIRS="$TMP_DIRS $tmpdir"
    out="$tmpdir/libmpv.nodebug.so"
    if [ -n "$ANDROID_STRIP" ] && [ -x "$ANDROID_STRIP" ] &&
       "$ANDROID_STRIP" --strip-debug -o "$out" "$mpv" >/dev/null 2>&1 && [ -s "$out" ]; then
        printf '%s\n' "$out"
        return 0
    fi
    if [ -n "$ANDROID_OBJCOPY" ] && [ -x "$ANDROID_OBJCOPY" ] &&
       "$ANDROID_OBJCOPY" --strip-debug "$mpv" "$out" >/dev/null 2>&1 && [ -s "$out" ]; then
        printf '%s\n' "$out"
        return 0
    fi
    return 1
}

# 输出 libmpv 的运行期字符串(已去调试段);没有 strip/objcopy 时退化为逐个
# 非 .debug_* section 的 readelf -p(readelf 对长字符串整行输出,不会被截断)。
mpv_runtime_strings() { # $1 = libmpv.so, $2 = 去调试段副本(可为空)
    local mpv=$1 stripped=$2 sec rc=0
    if [ -n "$stripped" ]; then
        strings -a "$stripped"
        return $?
    fi
    for sec in $("$ANDROID_READELF" -S "$mpv" 2>/dev/null | awk '$2 ~ /^\./ { print $2 }'); do
        case "$sec" in
            .debug*|.zdebug*) continue ;;
        esac
        "$ANDROID_READELF" -p "$sec" "$mpv" 2>/dev/null || rc=1
    done
    return "$rc"
}

# libmpv.so 的探测顺序:LUX_MPV_LIB -> 已知构建路径 -> $BUILD_ROOT 下带目标名的浅层搜索。
find_mpv() { # $1 = target
    local t=$1 cand
    if [ -n "${LUX_MPV_LIB:-}" ]; then
        if [ -d "$LUX_MPV_LIB" ]; then cand="$LUX_MPV_LIB/libmpv.so"; else cand="$LUX_MPV_LIB"; fi
        if [ -f "$cand" ]; then printf '%s\n' "$cand"; return 0; fi
        return 1
    fi
    for cand in "${LUX_DEPS_PREFIX:-$BUILD_ROOT/deps/$t/install}/lib/libmpv.so" \
                "$BUILD_ROOT/android-mpv/$t/install/lib/libmpv.so" \
                "$BUILD_ROOT/mpv-android/$t/install/lib/libmpv.so" \
                "$BUILD_ROOT/mpv-$t/install/lib/libmpv.so" \
                "$BUILD_ROOT/android/$t/libmpv.so" \
                "$BUILD_ROOT/$t/libmpv.so"; do
        if [ -f "$cand" ]; then printf '%s\n' "$cand"; return 0; fi
    done
    cand=$(find "$BUILD_ROOT" -maxdepth 6 -type f -name libmpv.so -path "*$t*" 2>/dev/null | head -1)
    if [ -n "$cand" ]; then printf '%s\n' "$cand"; return 0; fi
    return 1
}

# 拒绝 .dylib / 带版本号的 .so:Android 的 DT_NEEDED 必须等于 APK 里的文件名。
check_no_versioned_libs() { # $1 = dir, $2 = label
    local dir=$1 label=$2 bad
    [ -d "$dir" ] || return 0
    bad=$(find "$dir" -maxdepth 1 -type f \( -name '*.dylib' -o -name '*.so.*' \) 2>/dev/null)
    if [ -n "$bad" ]; then
        fail "$label: 不允许 .dylib / 带版本号的 .so: $(printf '%s ' $bad)"
    fi
}

# ---------------------------------------------------------------------------
# 1. FFmpeg 许可 / 组件 / 源码 / ELF(交给 verify-license.sh)
# ---------------------------------------------------------------------------
hdr "FFmpeg license / components (verify-license.sh ${targets[*]})"
if LUX_BUILD_ROOT="$BUILD_ROOT" "$LUX/build/verify-license.sh" "${targets[@]}"; then
    pass "verify-license.sh: PASS ($(printf '%s' "${targets[*]}" | wc -w | tr -d ' ') 个 Android 目标)"
else
    fail "verify-license.sh 失败(FFmpeg 许可/组件/ELF 检查未通过,见上面的输出)"
fi

# ---------------------------------------------------------------------------
# 2-4. 每个目标的 deps / libmpv / 依赖闭包
# ---------------------------------------------------------------------------
for target in "${targets[@]}"; do
    hdr "target: $target (deps / runtime / closure)"

    if ! android_tools "$target"; then
        fail "$target: 找不到 readelf/nm(NDK 不可用,也没有 llvm-readelf/llvm-nm)"
        continue
    fi
    pass "$target: ELF 工具 $ANDROID_TOOLS_SOURCE"
    machine_want=$(want_machine "$target")

    deps="${LUX_DEPS_PREFIX:-$BUILD_ROOT/deps/$target/install}"
    shared="$BUILD_ROOT/android-shared/$target/install/lib"

    # ------------------------------------------------------------ 2. deps 共享库
    deps_libs=("")
    for lib in libfribidi.so libuchardet.so libshaderc.so libplacebo.so; do
        f="$deps/lib/$lib"
        if [ -f "$f" ]; then
            deps_libs+=("$f")
            check_shared_elf "$f" "$lib" "$machine_want" "deps/$lib" require
        else
            fail "$target: 缺少依赖共享库 $f(先跑 lux/build/build-deps.sh $target)"
        fi
    done
    check_no_versioned_libs "$deps/lib" "$target deps/lib"
    check_no_versioned_libs "$shared" "$target android-shared/lib"

    # NDK 运行时:libc++_shared.so 由 NDK 预编译,armv7a 的 r27 产物只有 0x1000 对齐,
    # 所以这里只记录不失败(不是本仓库能改的);清单里的路径必须真实存在。
    runtime="$deps/runtime/libc++_shared.so"
    if [ -f "$runtime" ]; then
        check_shared_elf "$runtime" libc++_shared.so "$machine_want" "deps/runtime/libc++_shared.so" warn
        deps_libs+=("$runtime")
    else
        fail "$target: 缺少 NDK 运行时 $runtime"
    fi

    manifest="$deps/ANDROID-RUNTIME-DEPS.txt"
    if [ -f "$manifest" ]; then
        mlines=0; missing_manifest=""; has_cpp=0
        while read -r mname mpath; do
            case "$mname" in ''|'#'*) continue ;; esac
            mlines=$((mlines + 1))
            [ -n "$mpath" ] || { missing_manifest="$missing_manifest $mname(<无路径>)"; continue; }
            [ "$mname" = libc++_shared.so ] && has_cpp=1
            if [ ! -f "$deps/$mpath" ]; then
                missing_manifest="$missing_manifest $mname($mpath)"
            elif [ "$(elf_soname "$deps/$mpath")" != "$mname" ]; then
                fail "$target: 清单项 $mname 的 SONAME 是 '$(elf_soname "$deps/$mpath")',与清单不符"
            fi
        done < <(sed -e 's/#.*//' "$manifest" | awk 'NF { print $1, $2 }')
        if [ -n "$missing_manifest" ]; then
            fail "$target: ANDROID-RUNTIME-DEPS.txt 指向不存在的文件:$missing_manifest"
        fi
        [ "$has_cpp" -eq 1 ] && pass "$target: 运行时清单含 $mlines 项,libc++_shared.so 已登记" \
                             || fail "$target: ANDROID-RUNTIME-DEPS.txt 没有登记 libc++_shared.so"
    else
        fail "$target: 缺少 $manifest(先跑 lux/build/build-deps.sh $target)"
    fi

    # ------------------------------------------------------------ 3. libmpv(可选)
    mpv=""
    if [ "$SKIP_MPV" = 1 ]; then
        pass "$target: 按 --no-mpv 跳过 libmpv.so"
    else
        mpv=$(find_mpv "$target" || true)
        if [ -n "$mpv" ]; then
            pass "$target: 找到 libmpv.so: $mpv"
            check_shared_elf "$mpv" libmpv.so "$machine_want" "libmpv.so" require

            # 构建机路径检查:去调试段后再扫,避免 DWARF 里的静态依赖源码路径
            # 在不同检出下造成误报/漏报。DT_NEEDED/SONAME/RPATH 已由
            # check_shared_elf 检查,这里专查运行期字符串。
            stripped=$(mpv_debug_stripped_copy "$mpv" || true)
            if [ -n "$stripped" ]; then
                pass "$target: libmpv.so 已生成去调试段副本用于路径检查"
            else
                warn "$target: 没有可用的 llvm-strip/llvm-objcopy,改用 readelf -p 非调试 section 检查"
            fi
            if runtime_dump=$(mpv_runtime_strings "$mpv" "$stripped"); then
                # 仓库/构建根路径绝不允许出现(优先判,哪怕同一行还带了 NDK 路径)。
                repo_hits=$(printf '%s\n' "$runtime_dump" |
                            grep -F -e "$REPO" -e "$BUILD_ROOT" -e "worktrees" -e "/lux/.build/" |
                            sort -u | head -5)
                # 其它构建机绝对路径;NDK 自己的工具链路径会出现在 mpv 的
                # Configuration: 运行期字符串里(--sysroot=...),单独剔除并记录。
                path_hits=$(printf '%s\n' "$runtime_dump" |
                            grep -E '(/Users/|/Volumes/|/home/|/root/|/tmp/|/var/)' | sort -u)
                if [ -n "${ANDROID_NDK_ROOT:-}" ] && [ -n "$path_hits" ]; then
                    path_hits=$(printf '%s\n' "$path_hits" | grep -vF "$ANDROID_NDK_ROOT" || true)
                fi
                ndk_hits=0
                [ -n "${ANDROID_NDK_ROOT:-}" ] &&
                    ndk_hits=$(printf '%s\n' "$runtime_dump" | grep -cF "$ANDROID_NDK_ROOT" || true)
                if [ -n "$repo_hits" ]; then
                    fail "$target: libmpv.so 非调试段残留仓库/构建根路径: $(printf '%s ' $repo_hits)"
                elif [ -n "$path_hits" ]; then
                    fail "$target: libmpv.so 非调试段残留构建机绝对路径: $(printf '%s ' $path_hits)"
                else
                    pass "$target: libmpv.so 非调试段无 REPO/BUILD_ROOT/构建机绝对路径"
                fi
                [ "$ndk_hits" -gt 0 ] &&
                    warn "$target: libmpv.so 运行期字符串含 NDK 工具链路径 $ndk_hits 行(非仓库路径,发布前可用 -ffile-prefix-map 归一)"
            else
                fail "$target: libmpv.so 去调试段/读取字符串失败,无法确认没有构建机路径"
            fi
            # 对账 mpv 构建元信息(补丁集指纹与 API):防止改了 mpv 补丁却拿旧 libmpv.so 验证/打包。
            mpv_prefix=$(cd "$(dirname "$mpv")/.." && pwd)
            mpv_info="$mpv_prefix/MPV-BUILD-INFO.txt"
            if [ -f "$mpv_info" ]; then
                want_mpv_cnt=$(sed -e 's/#.*//' "$LUX/config/mpv-patches.txt" 2>/dev/null | awk 'NF' | wc -l | tr -d ' ')
                want_mpv_dig=$(while IFS= read -r _p; do
                    [ -n "$_p" ] || continue
                    shasum -a 256 "$LUX/patches/mpv/$_p" | awk '{ print $1 }'
                done < <(sed -e 's/#.*//' "$LUX/config/mpv-patches.txt" 2>/dev/null | awk 'NF { print $1 }') | shasum -a 256 | awk '{ print $1 }')
                got_mpv_cnt=$(sed -n 's/^mpv_patches_count=//p' "$mpv_info" | head -1)
                got_mpv_dig=$(sed -n 's/^mpv_patches_digest=//p' "$mpv_info" | head -1)
                got_mpv_api=$(sed -n 's/^android_api=//p' "$mpv_info" | head -1)
                [ "$got_mpv_cnt" = "$want_mpv_cnt" ] \
                    && pass "$target: MPV-BUILD-INFO mpv_patches_count=$got_mpv_cnt" \
                    || fail "$target: MPV-BUILD-INFO mpv_patches_count='${got_mpv_cnt:-<无>}' != 仓库 '$want_mpv_cnt'(需重跑 build-mpv.sh)"
                [ -n "$want_mpv_dig" ] && [ "$got_mpv_dig" = "$want_mpv_dig" ] \
                    && pass "$target: MPV-BUILD-INFO mpv_patches_digest 与当前一致" \
                    || fail "$target: MPV-BUILD-INFO mpv_patches_digest='${got_mpv_dig:-<无>}' != 仓库 '${want_mpv_dig:-<无>}'(需重跑 build-mpv.sh)"
                ff_bi="$BUILD_ROOT/android-shared/$target/BUILD-INFO.txt"
                ff_api=$(sed -n 's/^android_api=//p' "$ff_bi" 2>/dev/null | head -1)
                if [ -n "$ff_api" ] && [ -n "$got_mpv_api" ]; then
                    [ "$got_mpv_api" = "$ff_api" ] \
                        && pass "$target: MPV-BUILD-INFO android_api=$got_mpv_api 与 FFmpeg 一致" \
                        || fail "$target: MPV-BUILD-INFO android_api=$got_mpv_api != FFmpeg android_api=$ff_api"
                fi
            elif [ -z "${LUX_MPV_LIB:-}" ]; then
                fail "$target: 缺少 $mpv_info(需用当前 build-mpv.sh 重编 $target 以记录 mpv 补丁指纹)"
            else
                warn "$target: 自定义 LUX_MPV_LIB 旁无 MPV-BUILD-INFO.txt,跳过 mpv 补丁对账"
            fi
        elif [ "$REQUIRE_MPV" = 1 ]; then
            fail "$target: 要求 libmpv.so(--with-mpv/--require-mpv)但没有找到(可用 LUX_MPV_LIB 指定)"
        else
            pass "$target: 没有 libmpv.so,跳过(需要时用 --with-mpv 强制)"
        fi
    fi

    # ------------------------------------------------------------ 4. 依赖闭包
    release=("")
    for lib in $LUX_SHARED_LIBS; do
        f="$shared/$lib"
        [ -f "$f" ] && release+=("$f")
    done
    for f in "${deps_libs[@]}"; do
        [ -n "$f" ] || continue
        release+=("$f")
    done
    [ -n "$mpv" ] && release+=("$mpv")

    # 发布集合的文件名(按 DT_NEEDED 里的 SONAME 对账)
    release_names=""
    release_count=0
    for f in "${release[@]}"; do
        [ -n "$f" ] || continue
        release_names="$release_names $(basename "$f")"
        release_count=$((release_count + 1))
    done
    # 首尾都留空格,这样 case *" $needed "* 才能匹配到最后一个库名。
    release_names="$release_names "

    missing_closure=""; bad_names=""; versioned=""
    for f in "${release[@]}"; do
        [ -n "$f" ] || continue
        base=$(basename "$f")
        [ "$(elf_soname "$f")" = "$base" ] || bad_names="$bad_names $base(soname=$(elf_soname "$f"))"
        while IFS= read -r needed; do
            [ -n "$needed" ] || continue
            case "$release_names" in
                *" $needed "*) continue ;;
            esac
            IS_SYSTEM_LIB "$needed" && continue
            case "$needed" in
                *.dylib)     versioned="$versioned $base->$needed" ;;
                *.so.*)      versioned="$versioned $base->$needed" ;;
                *)           missing_closure="$missing_closure $base->$needed" ;;
            esac
        done < <(elf_needed "$f")
    done

    [ -z "${bad_names// /}" ] \
        && pass "$target: 发布集合 $release_count 个 .so 的 SONAME 都等于文件名" \
        || fail "$target: SONAME 与文件名不一致:$bad_names"
    [ -z "$versioned" ] \
        && pass "$target: 没有 .dylib / 带版本号的 .so 依赖" \
        || fail "$target: 出现了 .dylib / 带版本号的 .so 依赖:$versioned"
    if [ -n "$missing_closure" ]; then
        fail "$target: 依赖闭包不完整(不在发布集合、也不是系统库):$missing_closure"
    else
        pass "$target: 依赖闭包完整($release_count 个动态库,非系统依赖全部闭环)"
    fi

    total=0
    for f in "${release[@]}"; do
        [ -n "$f" ] || continue
        size=$(wc -c < "$f" | tr -d ' ')
        total=$((total + size))
    done
    printf '  [size] %-22s %12d bytes / %d 个 .so\n' "TOTAL($target)" "$total" "$release_count"
done

# ---------------------------------------------------------------------------
# 汇总
# ---------------------------------------------------------------------------
hdr "summary"
printf 'targets: %s\n' "${targets[*]}"
printf 'failures: %d, warnings: %d\n' "$FAILS" "$WARNS"
if [ "$FAILS" -gt 0 ]; then
    printf 'RESULT: FAIL\n'
    exit 1
fi
printf 'RESULT: PASS\n'
exit 0
