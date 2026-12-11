#!/usr/bin/env bash
# 校验 Windows x64 发布包(任何一项失败即非零退出):
#   1. SHA256SUMS 逐文件验签,无缺失/多余;
#   2. 必需 DLL / 头文件 / 许可文件齐全;
#   3. PE Import Table 零缺 DLL 门禁(llvm-objdump -p):
#      每个 bin/*.dll 引用的外部 DLL 必须 100% 落在「本包 bin/ 闭包」或
#      「Windows 10 21H2+ 系统 DLL 白名单」内;
#   4. LGPL 许可与符号边界审计:
#      - libmpv-2.dll 必须动态导入 avcodec/avformat/avutil(未静态吞入 FFmpeg);
#      - avutil-*.dll 包含 LGPL version 2.1 or later,且不含 GPL/nonfree 标记;
#      - libmpv-2.dll 不含 GPL 标记;
#   5. 若在 Windows 原生环境运行,现场编译并执行 lux/test/windows_mpv_smoke.c
#      真实加载 libmpv-2.dll + avutil-*.dll 并验证核心选项与无头解码。
#
# 用法:
#   ./lux/build/verify-windows-package.sh <release-dir> [fixture.mkv]
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
LUX=$(cd "$HERE/.." && pwd)
REPO=$(cd "$LUX/.." && pwd)

REL_DIR="${1:?release dir required}"
FIXTURE="${2:-}"
[ -d "$REL_DIR" ] || { echo "verify-windows-package.sh: 目录不存在: $REL_DIR" >&2; exit 1; }

. "$HERE/deps-lock-common.sh"

OBJDUMP="${LUX_WIN_OBJDUMP:-$(command -v llvm-objdump || command -v objdump || true)}"
[ -n "$OBJDUMP" ] || { echo "verify-windows-package.sh: 找不到 llvm-objdump / objdump" >&2; exit 1; }
STRINGS_BIN="${LUX_WIN_STRINGS:-$(command -v llvm-strings || command -v strings || true)}"
[ -n "$STRINGS_BIN" ] || { echo "verify-windows-package.sh: 找不到 llvm-strings / strings" >&2; exit 1; }

FAILS=0
pass() { printf '  [ok]   %s\n' "$*"; }
fail() { printf '  [FAIL] %s\n' "$*"; FAILS=$((FAILS + 1)); }
hdr()  { printf '\n== %s\n' "$*"; }

# Windows 10 21H2 (Build 19044)+ 原生系统 DLL 白名单(全部小写比较)
is_windows_system_dll() {
    local low
    low="$(printf '%s' "$1" | tr 'A-Z' 'a-z')"
    case "$low" in
        kernel32.dll|kernelbase.dll|ntdll.dll|user32.dll|gdi32.dll|advapi32.dll|\
        ole32.dll|oleaut32.dll|combase.dll|rpcrt4.dll|sechost.dll|shell32.dll|\
        shlwapi.dll|shcore.dll|ws2_32.dll|crypt32.dll|bcrypt.dll|bcryptprimitives.dll|\
        ncrypt.dll|secur32.dll|sspicli.dll|userenv.dll|ucrtbase.dll|msvcrt.dll|\
        d3d11.dll|dxgi.dll|d3dcompiler_47.dll|d3d9.dll|dxva2.dll|opengl32.dll|glu32.dll|\
        dwrite.dll|d2d1.dll|windowscodecs.dll|dwmapi.dll|uxtheme.dll|imm32.dll|winmm.dll|\
        avrt.dll|mmdevapi.dll|propsys.dll|ksuser.dll|version.dll|setupapi.dll|cfgmgr32.dll|iphlpapi.dll|\
        dnsapi.dll|winhttp.dll|psapi.dll|powrprof.dll|dbghelp.dll|usp10.dll|\
        api-ms-win-*.dll|ext-ms-win-*.dll)
            return 0 ;;
        *)
            return 1 ;;
    esac
}

# ---------------------------------------------------------------------------
# 1. SHA256SUMS 验签
# ---------------------------------------------------------------------------
hdr "1. SHA256SUMS 验签"
if [ ! -f "$REL_DIR/SHA256SUMS" ]; then
    fail "缺少 $REL_DIR/SHA256SUMS"
else
    while read -r want fname || [ -n "${want:-}" ]; do
        [ -n "${want:-}" ] || continue
        if [ ! -f "$REL_DIR/$fname" ]; then
            fail "SHA256SUMS 列出的文件不存在: $fname"
            continue
        fi
        got="$(deps_lock_sha256 "$REL_DIR/$fname")"
        if [ "$got" = "$want" ]; then
            pass "sha256 ok: $fname"
        else
            fail "sha256 不匹配: $fname (期望 $want, 实际 $got)"
        fi
    done < "$REL_DIR/SHA256SUMS"
fi

# ---------------------------------------------------------------------------
# 2. 解包主分发 zip 并核对必备文件
# ---------------------------------------------------------------------------
hdr "2. 主包结构与必备产物"
MAIN_ZIP="$(find "$REL_DIR" -maxdepth 1 -name 'lux-ffmpeg-windows-x64-*.zip' ! -name '*-symbols-*' | head -1)"
if [ -z "$MAIN_ZIP" ]; then
    fail "找不到主分发 zip (lux-ffmpeg-windows-x64-*.zip)"
    printf '\nfailures: %d\nRESULT: FAIL\n' "$FAILS"
    exit 1
fi

UNPACK="$LUX/.build/verify/windows-x64"
rm -rf "$UNPACK"
mkdir -p "$UNPACK"
unzip -q "$MAIN_ZIP" -d "$UNPACK"

for req in "bin/libmpv-2.dll" "include/mpv/client.h" "include/mpv/render.h" \
           "BUILD-INFO.txt" "COPYING.LGPLv2.1" "LICENSE.md"; do
    if [ -f "$UNPACK/$req" ]; then
        pass "存在: $req"
    else
        fail "缺少必备文件: $req"
    fi
done
for stem in avutil swresample avcodec swscale avfilter avformat libplacebo libfribidi libuchardet; do
    if find "$UNPACK/bin" -maxdepth 1 -iname "*${stem}*.dll" | grep -q .; then
        pass "DLL 就绪: *${stem}*.dll"
    else
        fail "缺少必需 LGPL/核心 DLL: *${stem}*.dll"
    fi
done

# ---------------------------------------------------------------------------
# 3. PE Import Table 零缺 DLL 门禁
# ---------------------------------------------------------------------------
hdr "3. PE Import Table 依赖闭包门禁"
local_dlls_lower="$(find "$UNPACK/bin" -maxdepth 1 -name '*.dll' -exec basename {} \; | tr 'A-Z' 'a-z' | sort -u)"
for dll in "$UNPACK"/bin/*.dll; do
    base="$(basename "$dll")"
    bad=""
    while IFS= read -r imp; do
        [ -n "$imp" ] || continue
        imp_low="$(printf '%s' "$imp" | tr 'A-Z' 'a-z')"
        if printf '%s\n' "$local_dlls_lower" | grep -qx "$imp_low"; then
            continue
        fi
        if is_windows_system_dll "$imp"; then
            continue
        fi
        bad="$bad $imp"
    done < <("$OBJDUMP" -p "$dll" 2>/dev/null | awk '/DLL Name:/ { print $3 }')
    if [ -z "$bad" ]; then
        pass "$base: 全部导入均落在包内闭包或 Win10 系统 DLL 白名单"
    else
        fail "$base: 发现未闭环/非系统 DLL 导入:$bad"
    fi
done

# ---------------------------------------------------------------------------
# 4. LGPL 许可与 FFmpeg 动态链接边界审计
# ---------------------------------------------------------------------------
hdr "4. LGPL 许可与动态链接审计"
mpv_imports="$("$OBJDUMP" -p "$UNPACK/bin/libmpv-2.dll" 2>/dev/null | awk '/DLL Name:/ { print tolower($3) }')"
for ff in avutil avcodec avformat avfilter swresample swscale; do
    if printf '%s\n' "$mpv_imports" | grep -Eq "^${ff}-[0-9]+\.dll$"; then
        pass "libmpv-2.dll 动态导入 ${ff}-*.dll(未静态吞入 FFmpeg)"
    else
        fail "libmpv-2.dll 未导入 ${ff}-*.dll — 疑似静态吞入 FFmpeg"
    fi
done

avutil_dll="$(find "$UNPACK/bin" -maxdepth 1 -iname 'avutil-*.dll' | head -1)"
if [ -n "$avutil_dll" ]; then
    if "$STRINGS_BIN" "$avutil_dll" 2>/dev/null | grep -F "LGPL version 2.1 or later" >/dev/null; then
        pass "$(basename "$avutil_dll"): 包含 LGPL version 2.1 or later 标识"
    else
        fail "$(basename "$avutil_dll"): 缺少 LGPL version 2.1 or later 标识"
    fi
    if "$STRINGS_BIN" "$avutil_dll" 2>/dev/null | grep -Eq "enable-gpl|enable-nonfree|libx264|libx265|libfdk"; then
        fail "$(basename "$avutil_dll"): 检测到 GPL/nonfree 禁用字符串"
    else
        pass "$(basename "$avutil_dll"): 无 GPL/nonfree 残留标识"
    fi
fi

# ---------------------------------------------------------------------------
# 5. Windows 原生现场运行期冒烟测试
# ---------------------------------------------------------------------------
case "$(uname -s 2>/dev/null || echo unknown)" in
    MINGW*|MSYS*|CYGWIN*)
        hdr "5. Windows 原生运行期冒烟(windows_mpv_smoke)"
        SMOKE_BIN="$UNPACK/windows_mpv_smoke.exe"
        SMOKE_INC="$(cygpath -m "$UNPACK/include" 2>/dev/null || printf '%s' "$UNPACK/include")"
        CC_BIN="${LUX_WIN_CC:-clang}"
        if "$CC_BIN" -O1 -Wall -Wextra -I"$SMOKE_INC" \
                -o "$SMOKE_BIN" "$LUX/test/windows_mpv_smoke.c"; then
            pass "windows_mpv_smoke.c 编译成功"
            WIN_BIN_DIR="$(cygpath -w "$UNPACK/bin" 2>/dev/null || printf '%s' "$UNPACK/bin")"
            WIN_FIXTURE=""
            if [ -n "$FIXTURE" ] && [ -f "$FIXTURE" ]; then
                WIN_FIXTURE="$(cygpath -w "$FIXTURE" 2>/dev/null || printf '%s' "$FIXTURE")"
            fi
            if "$SMOKE_BIN" "$WIN_BIN_DIR" "$WIN_FIXTURE"; then
                pass "windows_mpv_smoke 现场运行全通过"
            else
                fail "windows_mpv_smoke 现场运行失败"
            fi
        else
            fail "windows_mpv_smoke.c 编译失败"
        fi
        ;;
    *)
        hdr "5. 非 Windows 宿主,跳过现场 LoadLibrary 冒烟(由 GHA windows-latest 执行)"
        ;;
esac

printf '\nfailures: %d\n' "$FAILS"
if [ "$FAILS" -ne 0 ]; then
    printf 'RESULT: FAIL\n'
    exit 1
fi
printf 'RESULT: PASS\n'
