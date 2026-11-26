#!/usr/bin/env bash
#
# lux/build/verify-android-package.sh — 独立校验 Android 发布包(build-android-package.sh 的输出)
#
#   ./lux/build/verify-android-package.sh
#   ./lux/build/verify-android-package.sh --out lux/.build/release/lux-ffmpeg-android-<tag>
#   LUX_ANDROID_OUT=... ./lux/build/verify-android-package.sh
#   ./lux/build/verify-android-package.sh --strict-build-paths
#
# 不传 --out 时的选择顺序:LUX_ANDROID_OUT → LUX_ANDROID_TAG → lux/.build/release 下最新的
# lux-ffmpeg-android-* 目录。只读发布目录,不修改任何文件(解包检查在 lux/.build 下临时目录做完即删)。
#
# 检查内容(任何一条失败 → 非零退出,最后一行 RESULT: PASS / FAIL):
#   1. 目录结构、SHA256SUMS 全量校验,以及 SHA256SUMS 是否覆盖目录内全部文件(双向);
#   2. jniLibs/ 与 symbols/ 的 ELF:BuildID 一致、架构、无版本号 SONAME、无 RPATH/RUNPATH、
#      无 TEXTREL、DT_NEEDED 在本 ABI 目录或 NDK 系统库内闭环、arm64-v8a 全 0x4000 对齐、
#      构建机绝对路径策略(默认放行 FFmpeg Configuration 记录 / 源文件引用 / OpenSSL 与 libxml2 目录常量);
#   3. AAR:AndroidManifest(minSdk 26)、classes.jar 可解析、jni/ 与 jniLibs/ 逐字节一致、
#      prefab/ 的 prefab.json / module.json / abi.json 合法且引用的库与头文件存在、模块覆盖;
#   4. SDK tar.gz:关键头文件与 .so 存在、.so 与 jniLibs/ 逐字节一致、元数据与许可文本齐全;
#   5. 元数据:BUILD-INFO 的补丁集 digest、mpv 补丁集 digest、configure_sha256(覆盖
#      ffmpeg-common.conf + ffmpeg-android.conf)、deps.lock sha256 与仓库当前内容一致;
#      NOTICE-ANDROID.md 列出每个 .so、配置指纹与许可文本。
#
# 环境变量:
#   LUX_ANDROID_OUT          发布目录(等价于 --out)
#   LUX_ANDROID_TAG          只给 tag 时按默认布局找 lux/.build/release/lux-ffmpeg-android-<tag>
#   LUX_VERIFY_STRICT_PATHS  =1 时等同 --strict-build-paths
set -uo pipefail

if [ -n "${GIT_CONFIG_COUNT:-}" ] && [ -z "${GIT_CONFIG_KEY_0:-}" ]; then
    unset GIT_CONFIG_COUNT GIT_CONFIG_VALUE_0
fi

HERE=$(cd "$(dirname "$0")" && pwd)
LUX=$(cd "$HERE/.." && pwd)
REPO=$(cd "$LUX/.." && pwd)

FAILS=0
WARNS=0
pass() { printf '  [ok]   %s\n' "$*"; }
fail() { printf '  [FAIL] %s\n' "$*"; FAILS=$((FAILS + 1)); }
warn() { printf '  [warn] %s\n' "$*"; WARNS=$((WARNS + 1)); }
hdr()  { printf '\n== %s\n' "$*"; }
die()  { printf 'error: %s\n' "$*" >&2; exit 2; }

usage() {
    awk 'NR >= 3 { if (/^#/) { sub(/^# ?/, ""); print } else exit }' "$0"
}

STRICT_PATHS=${LUX_VERIFY_STRICT_PATHS:-0}
OUT_ARG=""
while [ $# -gt 0 ]; do
    case "$1" in
        --out)               [ $# -ge 2 ] || die "--out 需要目录参数"; OUT_ARG=$2; shift 2; continue ;;
        --out=*)             OUT_ARG=${1#--out=}; shift ;;
        --strict-build-paths) STRICT_PATHS=1; shift ;;
        -h|--help)           usage; exit 0 ;;
        *) die "未知参数 '$1'(见 --help)" ;;
    esac
done

# ---------------------------------------------------------------------------
# 0. 定位发布目录
# ---------------------------------------------------------------------------
RELEASE_DIR=$REPO/lux/.build/release
if [ -n "$OUT_ARG" ]; then
    OUT=$OUT_ARG
elif [ -n "${LUX_ANDROID_OUT:-}" ]; then
    OUT=$LUX_ANDROID_OUT
elif [ -n "${LUX_ANDROID_TAG:-}" ]; then
    # 与 build-android-package.sh 对齐:`android-20261125` 这种写法先剥掉 android- 前缀,
    # 否则会去找 lux-ffmpeg-android-android-20261125。
    OUT=$RELEASE_DIR/lux-ffmpeg-android-${LUX_ANDROID_TAG#android-}
elif [ -d "$RELEASE_DIR" ]; then
    OUT=""
    for d in "$RELEASE_DIR"/lux-ffmpeg-android-*; do
        [ -d "$d" ] || continue
        if [ -z "$OUT" ] || [ "$d" -nt "$OUT" ]; then OUT=$d; fi
    done
    [ -n "$OUT" ] || die "找不到发布目录;先跑 ./lux/build/build-android-package.sh,或用 --out 指定"
else
    die "找不到 $RELEASE_DIR;先跑 ./lux/build/build-android-package.sh"
fi
case "$OUT" in /*) ;; *) OUT=$PWD/$OUT ;; esac
[ -d "$OUT" ] || die "发布目录不存在:$OUT"
OUT=$(cd "$OUT" && pwd)
BASE=$(basename "$OUT")
case "$BASE" in
    lux-ffmpeg-android-*)
        TAG=${BASE#lux-ffmpeg-android-} ;;
    *)
        # --out 指向改过名的目录时,从包内文件名/BUILD-INFO 反推 tag。
        TAG=""
        for f in "$OUT"/lux-ffmpeg-android-sdk-*.tar.gz; do
            [ -f "$f" ] || continue
            TAG=$(basename "$f" .tar.gz)
            TAG=${TAG#lux-ffmpeg-android-sdk-}
        done
        if [ -z "$TAG" ] && [ -f "$OUT/BUILD-INFO.txt" ]; then
            TAG=$(sed -n 's/^release_tag=//p' "$OUT/BUILD-INFO.txt" | head -1)
        fi
        [ -n "$TAG" ] || die "无法从目录名或包内容推断 tag:$BASE(用 --out 指到标准发布目录,或保留 lux-ffmpeg-android-<tag> 命名)"
        ;;
esac
AAR=$OUT/lux-ffmpeg-android-$TAG.aar
SDK_TAR=$OUT/lux-ffmpeg-android-sdk-$TAG.tar.gz
BI=$OUT/BUILD-INFO.txt
NOTICE=$OUT/NOTICE-ANDROID.md
SYMBOL_INFO=$OUT/symbols/SYMBOL-INFO.txt

printf 'verify-android-package: %s\n' "$OUT"
printf 'repo: %s\n' "$REPO"
[ "$STRICT_PATHS" = 1 ] && printf 'build-path 策略:严格(任何构建机绝对路径都判失败)\n'
[ "$STRICT_PATHS" != 1 ] && printf 'build-path 策略:默认(放行 FFmpeg Configuration 记录 / 源文件引用 / OpenSSL 与 libxml2 目录常量)\n'

# libmpv 的 ABI 与目标映射(与 build-android-package.sh / verify-android.sh 一致)
. "$LUX/config/ffmpeg-android.conf"
SYSTEM_LIBS=" libc.so libm.so libdl.so liblog.so libandroid.so libmediandk.so libcamera2ndk.so libvulkan.so libGLESv1_CM.so libGLESv2.so libGLESv3.so libEGL.so libOpenSLES.so libaaudio.so libjnigraphics.so libnativewindow.so libsync.so libz.so libstdc++.so "
is_system_lib() { case "$SYSTEM_LIBS" in *" $1 "*) return 0 ;; esac; return 1; }

# NDK 的 readelf;没有 NDK 时退回 PATH。校验纯产物不需要编译器。
ANDROID_READELF=""
android_readelf() {
    local ndk tc c
    if ndk=$(deps_android_find_ndk 2>/dev/null) &&
       tc=$(deps_android_pick_host_prebuilt "$ndk/toolchains/llvm/prebuilt" 2>/dev/null) &&
       [ -x "$tc/bin/llvm-readelf" ]; then
        ANDROID_READELF=$tc/bin/llvm-readelf
        return 0
    fi
    for c in llvm-readelf readelf; do
        command -v "$c" >/dev/null 2>&1 && { ANDROID_READELF=$(command -v "$c"); return 0; }
    done
    return 1
}
android_readelf || die "找不到 llvm-readelf/readelf(ELF 检查必需)"

elf_machine()  { "$ANDROID_READELF" -h "$1" 2>/dev/null | sed -n 's/^ *Machine: *//p' | head -1; }
elf_soname()   { "$ANDROID_READELF" -d "$1" 2>/dev/null | sed -n 's/.*(SONAME).*\[\(.*\)\]/\1/p' | head -1; }
elf_needed()   { "$ANDROID_READELF" -d "$1" 2>/dev/null | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p'; }
elf_textrel()  { "$ANDROID_READELF" -d "$1" 2>/dev/null | grep -c '(TEXTREL)' || true; }
elf_has_rpath(){ [ "$("$ANDROID_READELF" -d "$1" 2>/dev/null | grep -cE '\((RPATH|RUNPATH)\)' || true)" -gt 0 ]; }
elf_load_aligns() { "$ANDROID_READELF" -l "$1" 2>/dev/null | awk '$1 == "LOAD" { print $NF }' | sort -u; }
elf_buildid() {
    "$ANDROID_READELF" -n "$1" 2>/dev/null |
        sed -n 's/.*Build ID: *\([0-9a-fA-F][0-9a-fA-F]*\).*/\1/p' | head -1
}
abi_machine() {
    case "$1" in
        arm64-v8a)   printf 'AArch64\n' ;;
        armeabi-v7a) printf 'ARM\n' ;;
        *) return 1 ;;
    esac
}

# BUILD-INFO 取值(重复 key 取第一条)
info() { grep -F "$1=" "$BI" 2>/dev/null | head -1 | cut -d= -f2-; }
symbol_field() { # $1=abi $2=name $3=field
    sed -n "s/^lib\.$1\.$2\.$3=//p" "$SYMBOL_INFO" 2>/dev/null | head -1
}

# 临时工作目录:优先本检出的 lux/.build(可写且已被 gitignore),不行再退回 mktemp。
WORK=""
make_work() {
    local cand=$REPO/lux/.build/verify-android-package
    rm -rf "$cand" 2>/dev/null
    if mkdir -p "$cand" 2>/dev/null; then WORK=$cand; return 0; fi
    WORK=$(mktemp -d "${TMPDIR:-/tmp}/lux-verify-android-package.XXXXXX") || die "没有可写的临时目录"
}
cleanup() { [ -n "$WORK" ] && [ -d "$WORK" ] && rm -rf "$WORK"; }
make_work
trap cleanup EXIT INT TERM

# ---------------------------------------------------------------------------
# 1. 目录结构与 SHA256SUMS
# ---------------------------------------------------------------------------
hdr "1. 目录结构 / SHA256SUMS($TAG)"
for f in BUILD-INFO.txt NOTICE-ANDROID.md SHA256SUMS COPYING.LGPLv2.1 LICENSE.md \
         "$(basename "$AAR")" "$(basename "$SDK_TAR")" \
         jniLibs symbols/SYMBOL-INFO.txt include/libavcodec/avcodec.h include/mpv/client.h \
         symbols/arm64-v8a symbols/armeabi-v7a; do
    if [ -e "$OUT/$f" ]; then pass "存在 $f"; else fail "缺少 $f"; fi
done
for d in jniLibs/arm64-v8a jniLibs/armeabi-v7a; do
    if [ -d "$OUT/$d" ] && [ -n "$(find "$OUT/$d" -maxdepth 1 -name '*.so' -print -quit)" ]; then
        pass "$d/ 有 .so"
    else
        fail "$d/ 缺失或没有 .so"
    fi
done

if [ -f "$OUT/SHA256SUMS" ]; then
    SUM_LOG=$WORK/shasum.log
    if ( cd "$OUT" && shasum -a 256 -c SHA256SUMS ) > "$SUM_LOG" 2>&1; then
        pass "shasum -a 256 -c SHA256SUMS 全部通过($(wc -l < "$OUT/SHA256SUMS" | tr -d ' ') 个文件)"
    else
        fail "SHA256SUMS 校验失败:$(grep -v ': OK$' "$SUM_LOG" | head -5 | tr '\n' ' ')"
    fi
    # 双向覆盖:清单里的文件都存在,目录里的文件都在清单里
    awk '{ print substr($0, 67) }' "$OUT/SHA256SUMS" | LC_ALL=C sort > "$WORK/sums-listed.txt"
    ( cd "$OUT" && find . -type f ! -name SHA256SUMS -print | sed 's|^\./||' ) |
        LC_ALL=C sort > "$WORK/sums-actual.txt"
    if diff -q "$WORK/sums-listed.txt" "$WORK/sums-actual.txt" > /dev/null 2>&1; then
        pass "SHA256SUMS 覆盖目录内全部文件(且没有多余/缺失条目)"
    else
        fail "SHA256SUMS 覆盖不完整:$(diff "$WORK/sums-listed.txt" "$WORK/sums-actual.txt" | head -5 | tr '\n' ' ')"
    fi
else
    fail "缺少 SHA256SUMS,无法校验完整性"
fi

# ---------------------------------------------------------------------------
# 2. ELF:jniLibs/ 与 symbols/
# ---------------------------------------------------------------------------
# 构建机路径分类:只有下面几类「编译期注入、打包阶段无法清除」的已知记录放行,其余一律失败。
#   ffmpeg-configure  FFmpeg 内建的 configure 命令行记录(avutil_configuration())
#   openssl-buildinfo OpenSSL 的内建目录常量(ENGINESDIR/OPENSSLDIR/MODULESDIR)、默认证书
#                     路径、以及它编译期的 compiler/platform/options 记录
#   libxml2-buildinfo libxml2 的编译期默认 XML catalog 常量(etc/xml/catalog)
#   source-ref        __FILE__ 与 Rust panic Location 形式的源文件引用(.h/.c/.cpp/.rs 等)
classify_path_line() { # $1=line -> ffmpeg-configure|openssl-buildinfo|libxml2-buildinfo|source-ref|leak
    local line=$1
    case "$line" in
        *--prefix=*--enable-*)  printf 'ffmpeg-configure\n'; return 0 ;;
        ENGINESDIR:*|OPENSSLDIR:*|MODULESDIR:*|compiler:*|platform:*|options:*)
                                printf 'openssl-buildinfo\n'; return 0 ;;
    esac
    case "$line" in
        */install/lib/engines-3*|*/install/lib/ossl-modules*|*/install/ssl|*/install/ssl/*)
                                printf 'openssl-buildinfo\n'; return 0 ;;
        */install/etc/xml/catalog)
                                printf 'libxml2-buildinfo\n'; return 0 ;;
    esac
    case "$line" in
        *.h|*.hpp|*.hh|*.hxx|*.inc|*.c|*.cc|*.cpp|*.cxx|*.S|*.s|*.m|*.mm|*.rs)
                                printf 'source-ref\n'; return 0 ;;
    esac
    printf 'leak\n'
}

check_build_paths() { # $1=file $2=label
    local f=$1 label=$2 line kind total=0 leaks=0 examples=""
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        total=$((total + 1))
        kind=$(classify_path_line "$line")
        if [ "$kind" = leak ]; then
            leaks=$((leaks + 1))
            # 只留前 3 条示例:漏一条构建路径就足以判失败,不必把上千行 DWARF 路径刷进日志。
            [ "$leaks" -le 3 ] && examples="$examples '$(printf '%s' "$line" | cut -c1-60)'"
        fi
    done <<EOF
$(strings -a "$f" 2>/dev/null | grep -E '(/Users/|/Volumes/|/home/|/root/)' || true)
EOF
    if [ "$leaks" -gt 0 ]; then
        fail "$label: 残留构建机绝对路径 $leaks 条(不属于任何已知编译期记录):$examples"
        return 1
    fi
    if [ "$STRICT_PATHS" = 1 ] && [ "$total" -gt 0 ]; then
        fail "$label: 严格模式下不允许任何构建机绝对路径(实测 $total 条,均为已知编译期记录)"
        return 1
    fi
    if [ "$total" -gt 0 ]; then
        warn "$label: 有 $total 条构建机绝对路径,均为已知编译期记录(FFmpeg Configuration / 源文件引用 / OpenSSL 与 libxml2 目录)"
    fi
    return 0
}

hdr "2. ELF(jniLibs/ ↔ symbols/ / 对齐 / 依赖闭环)"
for abi in arm64-v8a armeabi-v7a; do
    jni=$OUT/jniLibs/$abi
    sym=$OUT/symbols/$abi
    [ -d "$jni" ] || { fail "$abi: 缺少 jniLibs/$abi"; continue; }
    want_machine=$(abi_machine "$abi")
    count=0
    for f in "$jni"/*.so; do
        [ -f "$f" ] || continue
        count=$((count + 1))
        name=$(basename "$f")
        label="$abi/$name"

        # ---- 架构 / SONAME / RPATH / TEXTREL
        machine=$(elf_machine "$f")
        case "$machine" in
            *"$want_machine"*) pass "$label: 架构 $machine" ;;
            *) fail "$label: 架构 '${machine:-<读不到>}' 期望 $want_machine" ;;
        esac
        soname=$(elf_soname "$f")
        if [ "$soname" = "$name" ]; then
            pass "$label: SONAME=$soname(无版本号)"
        else
            fail "$label: SONAME='${soname:-<无>}' 必须是 $name"
        fi
        if elf_has_rpath "$f"; then fail "$label: 不允许 RPATH/RUNPATH"; else pass "$label: 无 RPATH/RUNPATH"; fi
        if [ "$(elf_textrel "$f")" -eq 0 ]; then pass "$label: 无 TEXTREL"; else fail "$label: 含 TEXTREL"; fi

        # ---- 16KB 对齐(arm64 必须;armv7a 只记录,NDK r27 的 libc++_shared 是 0x1000)
        aligns=$(elf_load_aligns "$f")
        if [ -z "$aligns" ]; then
            fail "$label: 读不到 LOAD 段"
        else
            bad=""
            for a in $aligns; do [ "$a" = 0x4000 ] || bad="$bad $a"; done
            if [ -z "$bad" ]; then
                pass "$label: LOAD 段对齐 0x4000(16KB)"
            elif [ "$abi" = arm64-v8a ]; then
                fail "$label: LOAD 段必须 0x4000 对齐,实测:$bad"
            else
                warn "$label: LOAD 段对齐$bad(32 位只记录)"
            fi
        fi

        # ---- DT_NEEDED 闭环(本 ABI 目录 / 系统库)
        missing=""; versioned=""
        for needed in $(elf_needed "$f"); do
            is_system_lib "$needed" && continue
            case "$needed" in
                *.so.*|*.dylib) versioned="$versioned $needed"; continue ;;
            esac
            [ -f "$jni/$needed" ] || missing="$missing $needed"
        done
        [ -z "$versioned" ] && pass "$label: 依赖无 .dylib / 带版本号的 .so" \
                            || fail "$label: 依赖里有带版本号的 .so:$versioned"
        [ -z "$missing" ] && pass "$label: DT_NEEDED 在本 ABI 目录内闭环" \
                          || fail "$label: DT_NEEDED 未闭环(不在 jniLibs/$abi):$missing"

        # ---- BuildID:与 symbols/ 副本一致(NDK 预编译库没有 symbols 副本)
        kind=$(symbol_field "$abi" "$name" kind)
        if [ -f "$sym/$name" ]; then
            jni_id=$(elf_buildid "$f")
            sym_id=$(elf_buildid "$sym/$name")
            if [ -n "$jni_id" ] && [ "$jni_id" = "$sym_id" ]; then
                pass "$label: stripped 与 symbols/ 的 BuildID 一致($jni_id)"
            else
                fail "$label: BuildID 不一致(jniLibs='${jni_id:-<无>}' symbols='${sym_id:-<无>}')"
            fi
            sym_size=$(wc -c < "$sym/$name" | tr -d ' ')
            jni_size=$(wc -c < "$f" | tr -d ' ')
            [ "$sym_size" -ge "$jni_size" ] \
                && pass "$label: symbols 副本不小于 stripped($sym_size ≥ $jni_size bytes)" \
                || fail "$label: symbols 副本比 stripped 小($sym_size < $jni_size),符号可能不完整"
        elif [ "$kind" = ndk-prebuilt ]; then
            pass "$label: NDK 预编译库,按 $kind 跳过 symbols 对比"
        else
            fail "$label: 缺少 symbols/$abi/$name(未 strip 的符号副本)"
        fi

        # ---- SYMBOL-INFO 记录与实物一致
        rec=$(symbol_field "$abi" "$name" build_id)
        [ -n "$rec" ] && [ "$rec" = "$(elf_buildid "$f")" ] \
            && pass "$label: SYMBOL-INFO 的 build_id 与实物一致" \
            || fail "$label: SYMBOL-INFO 的 build_id 缺失或与实物不符('${rec:-<无>}')"
        rec=$(symbol_field "$abi" "$name" stripped_sha256)
        got=$(shasum -a 256 "$f" | awk '{ print $1 }')
        [ -n "$rec" ] && [ "$rec" = "$got" ] \
            && pass "$label: SYMBOL-INFO 的 stripped_sha256 与实物一致" \
            || fail "$label: SYMBOL-INFO 的 stripped_sha256 与实物不符"
        rec=$(symbol_field "$abi" "$name" soname)
        [ "$rec" = "$name" ] && pass "$label: SYMBOL-INFO 的 soname 与文件名一致" \
                             || fail "$label: SYMBOL-INFO 的 soname='$rec' 与文件名 $name 不符"

        # ---- 构建机绝对路径
        check_build_paths "$f" "$label"
    done
    [ "$count" -gt 0 ] || fail "$abi: jniLibs/$abi 里没有 .so"
    pass "$abi: 共检查 $count 个 .so"

    # symbols/ 里不能有 jniLibs/ 不存在的库,也不能残留其它文件类型
    if [ -d "$sym" ]; then
        for f in "$sym"/*; do
            [ -e "$f" ] || continue
            [ -f "$f" ] || continue
            base=$(basename "$f")
            case "$base" in
                *.so) [ -f "$jni/$base" ] || fail "$abi: symbols/$abi/$base 在 jniLibs/$abi 里没有对应文件" ;;
                *)    fail "$abi: symbols/$abi/ 里有非预期文件 $base" ;;
            esac
        done
    fi
    # 带版本号的 .so / dylib 不允许出现
    for d in "$jni" "$sym"; do
        [ -d "$d" ] || continue
        bad=$(find "$d" -maxdepth 1 -type f \( -name '*.dylib' -o -name '*.so.*' \) 2>/dev/null)
        [ -z "$bad" ] || fail "$d: 不允许 .dylib / 带版本号的 .so:$(printf '%s ' $bad)"
    done
done

# BUILD-INFO 记录的每个 ABI 库清单必须与 jniLibs/ 实际内容一致(闭包挑选没有漏/多)
if [ -f "$BI" ]; then
    for abi in arm64-v8a armeabi-v7a; do
        declared=$(info "libs.$abi")
        actual=$(cd "$OUT/jniLibs/$abi" 2>/dev/null && ls -1 *.so 2>/dev/null | LC_ALL=C sort | tr '\n' ' ')
        declared_sorted=$(printf '%s' "$declared" | tr ' ' '\n' | awk 'NF' | LC_ALL=C sort | tr '\n' ' ')
        if [ -d "$OUT/jniLibs/$abi" ] && [ "$declared_sorted" = "$actual" ]; then
            pass "$abi: BUILD-INFO 的库清单与 jniLibs/ 一致($(printf '%s\n' "$actual" | wc -w | tr -d ' ') 个)"
        else
            [ -n "$declared_sorted" ] \
                && fail "$abi: BUILD-INFO libs.$abi='${declared_sorted% }' 与实物 '${actual% }' 不一致" \
                || fail "$abi: BUILD-INFO 没有 libs.$abi 记录"
        fi
        cnt=$(info "libs.$abi.count")
        actual_count=$(printf '%s\n' "$actual" | wc -w | tr -d ' ')
        [ "$cnt" = "$actual_count" ] \
            && pass "$abi: BUILD-INFO libs.$abi.count=$cnt" \
            || fail "$abi: BUILD-INFO libs.$abi.count='${cnt:-<无>}' 与实物不符"
    done
fi

# ---------------------------------------------------------------------------
# 3. AAR
# ---------------------------------------------------------------------------
hdr "3. AAR($(basename "$AAR"))"
if [ ! -f "$AAR" ]; then
    fail "缺少 AAR:$(basename "$AAR")"
else
    AAR_DIR=$WORK/aar
    mkdir -p "$AAR_DIR"
    python3 - "$AAR" "$AAR_DIR" "$OUT" "$SYMBOL_INFO" <<'PY' > "$WORK/aar-check.log" 2>&1
import json
import os
import re
import sys
import zipfile

aar, extract_dir, out_dir, symbol_info = sys.argv[1:5]
fails = []
oks = []

def ok(msg):
    oks.append(msg)

def bad(msg):
    fails.append(msg)

# ---- ZIP 完整性
try:
    with zipfile.ZipFile(aar) as zf:
        broken = zf.testzip()
        names = zf.namelist()
except Exception as exc:  # noqa: BLE001
    print("FAIL|AAR 不是合法 ZIP: %s" % exc)
    sys.exit(0)
if broken:
    bad("AAR 内文件损坏: %s" % broken)
else:
    ok("AAR 是合法 ZIP(%d 个条目)" % len(names))

def read(name):
    with zipfile.ZipFile(aar) as zf:
        return zf.read(name)


def info(key):
    """从发布目录的 BUILD-INFO.txt 读一个 key(与 shell 侧 info() 同一套语义)。"""
    path = os.path.join(out_dir, "BUILD-INFO.txt")
    try:
        with open(path, encoding="utf-8") as fh:
            for raw in fh:
                if raw.startswith(key + "="):
                    return raw.split("=", 1)[1].strip()
    except OSError:
        return None
    return None


want_api = info("android_api")
want_ndk = info("android_ndk_major")
uchardet_linked = info("uchardet") == "linked"

# ---- AndroidManifest
if "AndroidManifest.xml" not in names:
    bad("AAR 缺少 AndroidManifest.xml")
else:
    manifest = read("AndroidManifest.xml").decode("utf-8", "replace")
    if 'package="dev.lux.ffmpeg"' in manifest:
        ok('AndroidManifest.xml 的 package="dev.lux.ffmpeg"')
    else:
        bad("AndroidManifest.xml 的 package 不是 dev.lux.ffmpeg")
    # minSdk 跟着构建产物走:必须等于 BUILD-INFO 的 android_api(默认 26,可为 28+)。
    expect = 'android:minSdkVersion="%s"' % want_api
    if want_api and expect in manifest:
        ok("AndroidManifest.xml 的 minSdkVersion=%r 与 BUILD-INFO android_api 一致" % want_api)
    else:
        bad("AndroidManifest.xml 的 minSdkVersion 不是 BUILD-INFO 的 android_api=%r" % want_api)

# ---- classes.jar(最小合法空 JAR)
if "classes.jar" not in names:
    bad("AAR 缺少 classes.jar")
else:
    jar_tmp = os.path.join(extract_dir, "classes.jar")
    with open(jar_tmp, "wb") as fh:
        fh.write(read("classes.jar"))
    try:
        with zipfile.ZipFile(jar_tmp) as jar:
            broken = jar.testzip()
            jar_names = jar.namelist()
        if broken:
            bad("classes.jar 内文件损坏: %s" % broken)
        elif "META-INF/MANIFEST.MF" not in jar_names:
            bad("classes.jar 没有 META-INF/MANIFEST.MF")
        else:
            ok("classes.jar 可解析且带 MANIFEST.MF(%d 个条目)" % len(jar_names))
    except Exception as exc:  # noqa: BLE001
        bad("classes.jar 不是合法 JAR: %s" % exc)

if "proguard.txt" in names:
    ok("AAR 含 proguard.txt")
else:
    bad("AAR 缺少 proguard.txt")

# ---- jni/<abi>/*.so 与 jniLibs/ 逐字节一致
jni_libs = {}
for name in names:
    parts = name.split("/")
    if len(parts) == 3 and parts[0] == "jni" and parts[2].endswith(".so"):
        jni_libs.setdefault(parts[1], set()).add(parts[2])
if not jni_libs:
    bad("AAR 的 jni/<abi>/ 下没有 .so")
for abi, libs in sorted(jni_libs.items()):
    src_dir = os.path.join(out_dir, "jniLibs", abi)
    if not os.path.isdir(src_dir):
        bad("AAR 的 jni/%s/ 在 jniLibs/ 里没有对应 ABI" % abi)
        continue
    on_disk = {f for f in os.listdir(src_dir) if f.endswith(".so")}
    if libs != on_disk:
        bad("AAR jni/%s/ 与 jniLibs/%s/ 清单不一致(多:%s 少:%s)"
            % (abi, abi, sorted(libs - on_disk), sorted(on_disk - libs)))
    else:
        same = 0
        for lib in sorted(libs):
            if read("jni/%s/%s" % (abi, lib)) == open(os.path.join(src_dir, lib), "rb").read():
                same += 1
            else:
                bad("AAR jni/%s/%s 与 jniLibs/%s/%s 不是逐字节一致" % (abi, lib, abi, lib))
        if same == len(libs):
            ok("AAR jni/%s/ 的 %d 个 .so 与 jniLibs/ 逐字节一致" % (abi, len(libs)))

# ---- Prefab v2
# 必需的模块集合随 uchardet 状态变化:API>=28 的构建会把 libuchardet.so 带进闭包,
# 那时 prefab 里必须有 uchardet 模块,否则客户端拿不到同一个库。
REQUIRED_MODULES = {
    "mpv", "avcodec", "avformat", "avutil", "avfilter", "swscale", "swresample",
    "placebo", "fribidi", "shaderc",
}
if uchardet_linked:
    REQUIRED_MODULES.add("uchardet")

prefab = {}
if "prefab/prefab.json" not in names:
    bad("AAR 缺少 prefab/prefab.json")
else:
    try:
        prefab = json.loads(read("prefab/prefab.json").decode("utf-8"))
        ok("prefab/prefab.json 是合法 JSON(name=%s, version=%s)"
           % (prefab.get("name"), prefab.get("version")))
    except Exception as exc:  # noqa: BLE001
        bad("prefab/prefab.json 不是合法 JSON: %s" % exc)
if prefab:
    if prefab.get("schema_version") == 2:
        ok("prefab.json schema_version=2")
    else:
        bad("prefab.json schema_version=%r,期望 2" % (prefab.get("schema_version"),))
    if prefab.get("name") == "lux-ffmpeg":
        ok("prefab.json 包名固定为 lux-ffmpeg")
    else:
        bad("prefab.json name=%r,期望稳定的 lux-ffmpeg(不能随 tag 变化)" % (prefab.get("name"),))
    version = prefab.get("version")
    if isinstance(version, str) and re.fullmatch(r"[0-9]+(\.[0-9]+){0,2}", version):
        ok("prefab.json version=%s(数字/semver 形式)" % version)
    else:
        bad("prefab.json version=%r 不是有效版本字符串" % (version,))
    if not isinstance(prefab.get("dependencies"), list):
        bad("prefab.json dependencies 必须是 list")

modules = sorted({n.split("/")[2] for n in names
                  if n.startswith("prefab/modules/") and n.count("/") >= 3})
if not modules:
    bad("prefab/modules/ 下没有模块")
missing_modules = sorted(REQUIRED_MODULES - set(modules))
if missing_modules:
    bad("prefab 模块缺失: %s" % ", ".join(missing_modules))
else:
    ok("prefab 模块覆盖必需集合(%d 个:%s)" % (len(modules), ", ".join(modules)))
if "uchardet" in modules and not uchardet_linked:
    bad("prefab 里有 uchardet 模块,但 BUILD-INFO 记录 uchardet=not-linked")

for module in modules:
    mjson = "prefab/modules/%s/module.json" % module
    if mjson not in names:
        bad("%s: 缺少 module.json" % module)
        continue
    try:
        meta = json.loads(read(mjson).decode("utf-8"))
    except Exception as exc:  # noqa: BLE001
        bad("%s: module.json 不是合法 JSON: %s" % (module, exc))
        continue
    # Prefab v2:模块自己的库由 library_name 指定(lib+模块名,不带 .so);
    # export_libraries 只放"额外的传递依赖",放 "-l<module>" 会变成自引用。
    exports = meta.get("export_libraries")
    if not isinstance(exports, list):
        bad("%s: module.json 的 export_libraries 不是 list" % module)
    elif exports:
        bad("%s: module.json 的 export_libraries 应为空(自己的库由 library_name 指定),实测 %r"
            % (module, exports))
    else:
        ok("%s: module.json export_libraries=[]" % module)
    want_library_name = "lib" + module
    if meta.get("library_name") == want_library_name:
        ok("%s: module.json library_name=%s" % (module, want_library_name))
    else:
        bad("%s: module.json library_name=%r,期望 %r"
            % (module, meta.get("library_name"), want_library_name))

    want_lib = "lib%s.so" % module
    for abi in sorted(jni_libs):
        prefix = "prefab/modules/%s/libs/android.%s/" % (module, abi)
        # 路径形如 prefab/modules/<m>/libs/android.<abi>/<file>:split("/")[5] 才是文件名。
        plibs = sorted({n.split("/")[5] for n in names
                        if n.startswith(prefix) and n.count("/") == 5 and n.endswith(".so")})
        if want_lib not in plibs:
            bad("%s/%s: 缺少 %s" % (module, abi, prefix + want_lib))
        else:
            pdata = read(prefix + want_lib)
            jni_name = "jni/%s/%s" % (abi, want_lib)
            if jni_name in names and pdata == read(jni_name):
                ok("%s/%s: prefab 库与 jni/%s/%s 逐字节一致" % (module, abi, abi, want_lib))
            else:
                bad("%s/%s: prefab 库与 jni/%s/%s 不一致或缺失" % (module, abi, abi, want_lib))
            disk = os.path.join(out_dir, "jniLibs", abi, want_lib)
            if os.path.isfile(disk) and pdata == open(disk, "rb").read():
                ok("%s/%s: prefab 库与 jniLibs/%s/%s 逐字节一致" % (module, abi, abi, want_lib))
            else:
                bad("%s/%s: prefab 库与 jniLibs/%s/%s 不一致或缺失" % (module, abi, abi, want_lib))
        extras = [x for x in plibs if x != want_lib]
        if extras:
            bad("%s/%s: libs/android.%s/ 有多余库文件: %s"
                % (module, abi, abi, ", ".join(extras)))
        abi_json = prefix + "abi.json"
        if abi_json not in names:
            bad("%s: 缺少 %s" % (module, abi_json))
            continue
        try:
            meta_abi = json.loads(read(abi_json).decode("utf-8"))
        except Exception as exc:  # noqa: BLE001
            bad("%s: %s 不是合法 JSON: %s" % (module, abi_json, exc))
            continue
        for key, want in (("abi", abi), ("api", want_api), ("ndk", want_ndk)):
            got = meta_abi.get(key)
            if str(got) != str(want):
                bad("%s/%s: abi.json %s=%r,期望 %s" % (module, abi, key, got, want))
        if meta_abi.get("stl") != "c++_shared":
            bad("%s/%s: abi.json stl=%r,期望 c++_shared" % (module, abi, meta_abi.get("stl")))
    # 头文件目录可缺失(纯库模块),但有就必须非空
    inc_prefix = "prefab/modules/%s/include/" % module
    inc_files = [n for n in names if n.startswith(inc_prefix)]
    if inc_files:
        ok("%s: prefab include/ 有 %d 个头文件" % (module, len(inc_files)))

# mpv 头文件必须在 AAR 里能找到 client.h / render.h
for want in ("client.h", "render.h", "render_gl.h", "stream_cb.h"):
    hit = [n for n in names if n.startswith("prefab/modules/mpv/include/") and n.endswith("/" + want)]
    if hit:
        ok("mpv 头文件 %s 在 prefab/modules/mpv/include/ 下" % want)
    else:
        bad("mpv 头文件 %s 不在 prefab/modules/mpv/include/ 下" % want)

# libc++_shared.so 必须在 jni/ 里(prefab 的 stl=c++_shared 依赖它随包)
for abi in sorted(jni_libs):
    if "libc++_shared.so" not in jni_libs[abi]:
        bad("AAR jni/%s/ 缺少 libc++_shared.so" % abi)

for msg in oks:
    print("PASS|" + msg)
for msg in fails:
    print("FAIL|" + msg)
PY
    PY_RC=$?
    while IFS='|' read -r status msg; do
        case "$status" in
            PASS) pass "AAR: $msg" ;;
            FAIL) fail "AAR: $msg" ;;
            '') ;;
            *)    printf '  %s\n' "$status|$msg" ;;
        esac
    done < "$WORK/aar-check.log"
    if ! grep -q '^\(PASS\|FAIL\)|' "$WORK/aar-check.log"; then
        fail "AAR 检查脚本没有产出结果(rc=$PY_RC):$(tail -2 "$WORK/aar-check.log" | tr '\n' ' ')"
    fi
fi

# ---------------------------------------------------------------------------
# 4. SDK tar.gz
# ---------------------------------------------------------------------------
hdr "4. SDK tar.gz($(basename "$SDK_TAR"))"
if [ ! -f "$SDK_TAR" ]; then
    fail "缺少 SDK 包:$(basename "$SDK_TAR")"
else
    TAR_LIST=$WORK/sdk-list.txt
    if tar -tzf "$SDK_TAR" > "$TAR_LIST" 2>"$WORK/sdk-tar.err"; then
        pass "tar.gz 可读($(wc -l < "$TAR_LIST" | tr -d ' ') 个条目)"
    else
        fail "tar.gz 损坏:$(head -2 "$WORK/sdk-tar.err" | tr '\n' ' ')"
    fi
    SDK_TOP=lux-ffmpeg-android-sdk-$TAG
    case "$(head -1 "$TAR_LIST")" in
        "$SDK_TOP"/*) ;;
        "$SDK_TOP") ;;
        *) fail "tar.gz 顶层目录不是 $SDK_TOP(实测:$(head -1 "$TAR_LIST"))" ;;
    esac
    if [ -s "$TAR_LIST" ]; then
        for f in \
            "include/libavcodec/avcodec.h" \
            "include/libavcodec/mediacodec.h" \
            "include/libavutil/hwcontext_mediacodec.h" \
            "include/mpv/client.h" \
            "include/mpv/render.h" \
            "BUILD-INFO.txt" \
            "NOTICE-ANDROID.md" \
            "COPYING.LGPLv2.1" \
            "jniLibs/arm64-v8a/libmpv.so" \
            "jniLibs/arm64-v8a/libavcodec.so" \
            "jniLibs/arm64-v8a/libc++_shared.so" \
            "jniLibs/armeabi-v7a/libmpv.so" \
            "jniLibs/armeabi-v7a/libavcodec.so" \
            "jniLibs/armeabi-v7a/libc++_shared.so"; do
            if grep -qxF "$SDK_TOP/$f" "$TAR_LIST"; then
                pass "tar.gz 含 $f"
            else
                fail "tar.gz 缺少 $f"
            fi
        done
        if grep -q "^$SDK_TOP/licenses/" "$TAR_LIST"; then
            pass "tar.gz 含 licenses/"
        else
            fail "tar.gz 缺少 licenses/"
        fi
        # 解包比对:tar 里的 .so 必须与 jniLibs/ 逐字节一致,BUILD-INFO 必须与发布目录一致
        if tar -xzf "$SDK_TAR" -C "$WORK" "$SDK_TOP/BUILD-INFO.txt" \
               "$SDK_TOP/jniLibs" >/dev/null 2>&1; then
            if cmp -s "$WORK/$SDK_TOP/BUILD-INFO.txt" "$BI"; then
                pass "tar.gz 里的 BUILD-INFO.txt 与发布目录一致"
            else
                fail "tar.gz 里的 BUILD-INFO.txt 与发布目录不一致"
            fi
            same=0; diff=0
            for abi in arm64-v8a armeabi-v7a; do
                for f in "$OUT/jniLibs/$abi"/*.so; do
                    [ -f "$f" ] || continue
                    name=$(basename "$f")
                    if cmp -s "$f" "$WORK/$SDK_TOP/jniLibs/$abi/$name"; then
                        same=$((same + 1))
                    else
                        diff=$((diff + 1))
                        fail "tar.gz jniLibs/$abi/$name 与 jniLibs/ 不一致"
                    fi
                done
            done
            [ "$diff" -eq 0 ] && pass "tar.gz 里的 $same 个 .so 与 jniLibs/ 逐字节一致"
        else
            fail "解包 tar.gz 失败"
        fi
    fi
fi

# ---------------------------------------------------------------------------
# 5. 元数据一致性(BUILD-INFO / NOTICE / 许可文本)
# ---------------------------------------------------------------------------
hdr "5. 元数据(BUILD-INFO / NOTICE / 配置指纹)"
if [ ! -f "$BI" ]; then
    fail "缺少 BUILD-INFO.txt"
else
    [ "$(info license)" = "LGPL-2.1-or-later" ] \
        && pass "license=LGPL-2.1-or-later" || fail "license 不是 LGPL-2.1-or-later"
    for k in config_gpl config_nonfree config_version3; do
        [ "$(info "$k")" = "0" ] && pass "$k=0" || fail "$k 不是 0($k='$(info "$k")')"
    done
    api=$(info android_api)
    case "$api" in
        ''|*[!0-9]*) fail "android_api 必须是数字('${api:-<无>}')" ;;
        *) [ "$api" -ge 26 ] && pass "android_api=$api(≥ 26)" \
                              || fail "android_api=$api 低于 26(Android 8.0)" ;;
    esac
    min_sdk=$(info android_min_sdk)
    [ "$min_sdk" = "$api" ] && pass "android_min_sdk=$min_sdk 与 android_api 一致" \
                            || fail "android_min_sdk='${min_sdk:-<无>}' 与 android_api='${api:-<无>}' 不一致"
    ndk_major=$(info android_ndk_major)
    case "$ndk_major" in
        ''|*[!0-9]*) fail "android_ndk_major 无效:'${ndk_major:-<无>}'" ;;
        *) [ "$ndk_major" -ge 23 ] && pass "android_ndk_major=$ndk_major(≥ r23)" \
                                   || fail "android_ndk_major=$ndk_major 低于 r23" ;;
    esac
    [ -n "$(info android_ndk_version)" ] && pass "android_ndk_version=$(info android_ndk_version)" \
                                        || fail "android_ndk_version 为空"
    # ---- uchardet:状态 ↔ 实际打包内容 ↔ note 文案必须三方一致
    uch=$(info uchardet)
    uch_note=$(info uchardet_note)
    case "$uch" in
        linked|not-linked) pass "uchardet=$uch" ;;
        *) fail "uchardet='${uch:-<无>}' 不是 linked/not-linked" ;;
    esac
    for abi in arm64-v8a armeabi-v7a; do
        if [ -f "$OUT/jniLibs/$abi/libuchardet.so" ]; then has=1; else has=0; fi
        if [ "$uch" = linked ]; then
            [ "$has" = 1 ] && pass "$abi: uchardet=linked,libuchardet.so 在 jniLibs/ 里" \
                           || fail "$abi: uchardet=linked 但 jniLibs/$abi 缺少 libuchardet.so"
        else
            [ "$has" = 0 ] && pass "$abi: uchardet=not-linked,jniLibs 不含 libuchardet.so" \
                           || fail "$abi: uchardet=not-linked 但 jniLibs/$abi 出现了 libuchardet.so"
        fi
    done
    if [ "$uch" = linked ]; then
        case "$uch_note" in
            *-Duchardet=disabled*|*不进*APK*|*不进*jniLibs*)
                fail "uchardet=linked 但 uchardet_note 自相矛盾:'$uch_note'" ;;
            *) pass "uchardet_note 与 uchardet=linked 一致" ;;
        esac
    else
        case "$uch_note" in
            *动态链接了*libuchardet.so*)
                fail "uchardet=not-linked 但 uchardet_note 说已经链接:'$uch_note'" ;;
            *) pass "uchardet_note 与 uchardet=not-linked 一致" ;;
        esac
    fi

    # ---- mpv provenance:发布包只保证"内容 + 指纹";libmpv.so 与 mpv 补丁集的一致性
    # 由打包源的 MPV-BUILD-INFO.txt 在 build-android-package.sh / verify-android.sh 里把关,
    # 这里核对发布包里确实留下了这层记录(能追到具体构建信息)。
    prov=$(info mpv_provenance)
    [ -n "$prov" ] && pass "BUILD-INFO 记录了 mpv provenance 的来源说明" \
                   || fail "BUILD-INFO 缺少 mpv_provenance(打包时对 MPV-BUILD-INFO.txt 的核对记录)"
    for t in $(info android_targets); do
        prov_bi=$(info "mpv.provenance.$t.build_info")
        prov_uch=$(info "mpv.provenance.$t.uchardet")
        [ -n "$prov_bi" ] && pass "$t: BUILD-INFO 记录了 mpv provenance 文件 $prov_bi" \
                          || fail "$t: 缺少 mpv.provenance.$t.build_info"
        [ -n "$prov_uch" ] && pass "$t: BUILD-INFO 记录了构建期 uchardet=$prov_uch" \
                           || fail "$t: 缺少 mpv.provenance.$t.uchardet"
    done

    # ---- 补丁集(与当前仓库的补丁集对账;发布包必须由同一套补丁构建)
    want_digest=$("$LUX/build/apply-patches.sh" digest 2>/dev/null || true)
    if [ -n "$want_digest" ] && [ "$(info patches_digest)" = "$want_digest" ]; then
        pass "patches_digest 与当前补丁集一致($want_digest)"
    else
        fail "patches_digest='$(info patches_digest)' 与当前补丁集 '${want_digest:-<读不到>}' 不一致"
    fi
    want_count=$("$LUX/build/apply-patches.sh" count 2>/dev/null || true)
    [ "$(info patches_count)" = "$want_count" ] \
        && pass "patches_count=$(info patches_count)" \
        || fail "patches_count='$(info patches_count)' 与当前 '$want_count' 不一致"
    mpv_digest=$(while IFS= read -r p; do
        [ -n "$p" ] || continue
        shasum -a 256 "$LUX/patches/mpv/$p" | awk '{ print $1 }'
    done < <(sed -e 's/#.*//' "$LUX/config/mpv-patches.txt" | awk 'NF { print $1 }') |
        shasum -a 256 | awk '{ print $1 }')
    [ "$(info mpv_patches_digest)" = "$mpv_digest" ] \
        && pass "mpv_patches_digest 与当前 mpv 补丁集一致($mpv_digest)" \
        || fail "mpv_patches_digest='$(info mpv_patches_digest)' 与当前 '$mpv_digest' 不一致"
    mpv_count=$(sed -e 's/#.*//' "$LUX/config/mpv-patches.txt" | awk 'NF' | wc -l | tr -d ' ')
    [ "$(info mpv_patches_count)" = "$mpv_count" ] \
        && pass "mpv_patches_count=$mpv_count" \
        || fail "mpv_patches_count='$(info mpv_patches_count)' 与当前 '$mpv_count' 不一致"

    # ---- 配置指纹:必须覆盖 ffmpeg-common.conf + 平台 conf
    cfg_files=$(info configure_files)
    case ",$cfg_files," in
        *,lux/config/ffmpeg-common.conf,*) pass "configure_files 含 lux/config/ffmpeg-common.conf" ;;
        *) fail "configure_files='${cfg_files:-<无>}' 没有覆盖 lux/config/ffmpeg-common.conf" ;;
    esac
    case ",$cfg_files," in
        *,lux/config/ffmpeg-android.conf,*) pass "configure_files 含 lux/config/ffmpeg-android.conf" ;;
        *) fail "configure_files='${cfg_files:-<无>}' 没有覆盖 lux/config/ffmpeg-android.conf" ;;
    esac
    concat=$WORK/configure-concat
    : > "$concat"
    missing_cfg=""
    for f in $(printf '%s' "$cfg_files" | tr ',' ' '); do
        if [ -f "$REPO/$f" ]; then cat "$REPO/$f" >> "$concat"; else missing_cfg="$missing_cfg $f"; fi
    done
    [ -z "$missing_cfg" ] || fail "configure_files 里这些文件在仓库里不存在:$missing_cfg"
    want_cfg=$(shasum -a 256 "$concat" | awk '{ print $1 }')
    [ "$(info configure_sha256)" = "$want_cfg" ] \
        && pass "configure_sha256 与 ffmpeg-common.conf + ffmpeg-android.conf 的联合哈希一致($want_cfg)" \
        || fail "configure_sha256='$(info configure_sha256)' 与联合哈希 '$want_cfg' 不一致"
    for f in $(printf '%s' "$cfg_files" | tr ',' ' '); do
        [ -f "$REPO/$f" ] || continue
        key=configure.$(basename "$f").sha256
        got=$(info "$key")
        want=$(shasum -a 256 "$REPO/$f" | awk '{ print $1 }')
        [ "$got" = "$want" ] && pass "$key 与仓库文件一致" \
                             || fail "$key='${got:-<无>}' 与仓库文件 '$want' 不一致"
    done
    want_lock=$(shasum -a 256 "$LUX/config/deps.lock" | awk '{ print $1 }')
    [ "$(info deps_lock_sha256)" = "$want_lock" ] \
        && pass "deps_lock_sha256 与 lux/config/deps.lock 一致($want_lock)" \
        || fail "deps_lock_sha256='$(info deps_lock_sha256)' 与当前 deps.lock '$want_lock' 不一致"

    [ -f "$OUT/COPYING.LGPLv2.1" ] && pass "COPYING.LGPLv2.1 存在" || fail "缺少 COPYING.LGPLv2.1"
    [ -d "$OUT/licenses" ] && pass "licenses/ 存在" || fail "缺少 licenses/"
fi

if [ ! -f "$NOTICE" ]; then
    fail "缺少 NOTICE-ANDROID.md"
else
    miss_notice=""
    for abi in arm64-v8a armeabi-v7a; do
        for f in "$OUT/jniLibs/$abi"/*.so; do
            [ -f "$f" ] || continue
            name=$(basename "$f")
            grep -qF "\`$name\`" "$NOTICE" || miss_notice="$miss_notice $abi/$name"
        done
    done
    [ -z "$miss_notice" ] && pass "NOTICE-ANDROID.md 列出了两个 ABI 的全部 .so" \
                          || fail "NOTICE-ANDROID.md 没有列出:$miss_notice"
    for k in patches_digest mpv_patches_digest configure_sha256 deps_lock_sha256; do
        v=$(info "$k")
        if [ -n "$v" ] && grep -qF "$v" "$NOTICE"; then
            pass "NOTICE-ANDROID.md 含 $k 的值"
        else
            fail "NOTICE-ANDROID.md 里找不到 $k 的值('${v:-<无>}')"
        fi
    done
    grep -qF 'NDK' "$NOTICE" && pass "NOTICE-ANDROID.md 记录了 NDK 来源" \
                              || fail "NOTICE-ANDROID.md 没有 NDK 说明"
fi

# ---------------------------------------------------------------------------
# 汇总
# ---------------------------------------------------------------------------
hdr "summary"
printf 'package: %s\n' "$OUT"
printf 'failures: %d, warnings: %d\n' "$FAILS" "$WARNS"
if [ "$FAILS" -gt 0 ]; then
    printf 'RESULT: FAIL\n'
    exit 1
fi
printf 'RESULT: PASS\n'
exit 0
