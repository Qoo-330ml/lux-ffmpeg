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
#   LUX_DEPS_PREFIX  依赖前缀(只允许单目标):构建时用另一份检出的 deps/ 时,校验也读它。
#                    多目标 + LUX_DEPS_PREFIX 会直接报错(一个前缀只对应一个 ABI)。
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

usage() {
    # 只打印文件头的注释块:遇到第一行非注释就停,不把源码打出来,也不硬编码行号。
    awk 'NR >= 3 { if (/^#/) { sub(/^# ?/, ""); print } else exit }' "$0"
}

# NDK 系统库(Android 平台自带,不需要进 APK);其余 DT_NEEDED 必须能在发布集合里闭环。
SYSTEM_LIBS=" libc.so libm.so libdl.so liblog.so libandroid.so libmediandk.so libcamera2ndk.so libvulkan.so libGLESv2.so libEGL.so libz.so libstdc++.so "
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

# libmpv.so 的探测顺序:LUX_MPV_LIB -> 已知构建路径 -> $BUILD_ROOT 下带目标名的浅层搜索。
find_mpv() { # $1 = target
    local t=$1 cand
    if [ -n "${LUX_MPV_LIB:-}" ]; then
        if [ -d "$LUX_MPV_LIB" ]; then cand="$LUX_MPV_LIB/libmpv.so"; else cand="$LUX_MPV_LIB"; fi
        if [ -f "$cand" ]; then printf '%s\n' "$cand"; return 0; fi
        return 1
    fi
    for cand in "$BUILD_ROOT/deps/$t/install/lib/libmpv.so" \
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
            # 构建机绝对路径(REPO / BUILD_ROOT)不能留在产物里。
            pathhits=$(strings -a "$mpv" | grep -F -e "$REPO" -e "$BUILD_ROOT" | sort -u | head -5)
            if [ -n "$pathhits" ]; then
                fail "$target: libmpv.so 里残留构建机绝对路径: $(printf '%s ' $pathhits)"
            else
                pass "$target: libmpv.so 无 REPO/BUILD_ROOT 绝对路径字符串"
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
