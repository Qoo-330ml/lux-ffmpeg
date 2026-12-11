#!/usr/bin/env bash
# 打包 Windows x64 发布包(对齐 Apple/Android 契约):
#   lux-ffmpeg-windows-x64-<tag>.zip          主分发包(bin/*.dll 完整闭包 + include/mpv/*.h + lib/*.dll.a + licenses + BUILD-INFO)
#   lux-ffmpeg-windows-x64-symbols-<tag>.zip  未裁剪调试符号副本(供崩溃栈还原,不进客户端安装包)
#   lux-ffmpeg-source-<tag>.tar.gz            LGPL 对应源码包(受控开关,默认随包产出)
#   SHA256SUMS                                全部分发文件 sha256
#
# 用法:
#   LUX_RELEASE_TAG=20261211 ./lux/build/make-windows-package.sh windows-x64
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
LUX=$(cd "$HERE/.." && pwd)
REPO=$(cd "$LUX/.." && pwd)

TARGET="${1:-windows-x64}"
[ "$TARGET" = "windows-x64" ] || { echo "make-windows-package.sh: 不支持的目标 $TARGET" >&2; exit 2; }

. "$LUX/config/ffmpeg-windows.conf"
. "$HERE/deps-lock-common.sh"
ff_windows_target_setup "$TARGET" >/dev/null

TAG="${LUX_RELEASE_TAG:-$(date '+%Y%m%d')}"
PRODUCT="lux-ffmpeg-$TARGET-$TAG"
OUT="${LUX_WINDOWS_RELEASE_OUT:-$LUX/.build/release/$PRODUCT}"
WORK="$LUX/.build/release-work/$PRODUCT"
STAGE="$WORK/pkg"
SYM_STAGE="$WORK/symbols"
SRC_STAGE="$WORK/source"

DEPS_PRE="${LUX_DEPS_PREFIX:-$REPO/lux/.build/deps/$TARGET/install}"
FF_SHARED="${LUX_FFMPEG_WINDOWS_DIR:-$REPO/lux/.build/windows-shared/$TARGET/install}"
OBJDUMP="${DEPS_OBJDUMP:-llvm-objdump}"
STRIP="${DEPS_STRIP:-llvm-strip}"

die() { echo "[win-pkg] ERROR: $*" >&2; exit 1; }
log() { echo "[win-pkg] $*"; }

[ -f "$DEPS_PRE/bin/libmpv-2.dll" ] || die "缺少 $DEPS_PRE/bin/libmpv-2.dll — 先跑 build-mpv-windows.sh"
for stem in $LUX_WINDOWS_SHARED_STEMS; do
    ls "$FF_SHARED/bin/${stem}"-*.dll >/dev/null 2>&1 || die "缺少 $FF_SHARED/bin/${stem}-*.dll"
done

rm -rf "$OUT" "$WORK"
mkdir -p "$OUT" "$STAGE/bin" "$STAGE/include/mpv" "$STAGE/lib" "$STAGE/licenses" "$SYM_STAGE/bin" "$SRC_STAGE"

# 1. 复制主 DLL(FFmpeg 6 件套 + libmpv + LGPL/共享依赖 DLL)
log "收集主 DLL 与导入库"
cp -f "$FF_SHARED"/bin/*.dll "$STAGE/bin/"
cp -f "$DEPS_PRE"/bin/*.dll "$STAGE/bin/"
cp -f "$DEPS_PRE"/include/mpv/*.h "$STAGE/include/mpv/"
for f in "$FF_SHARED"/lib/*.dll.a "$DEPS_PRE"/lib/*.dll.a; do
    [ -f "$f" ] && cp -f "$f" "$STAGE/lib/"
done

# 2. 自动补齐 Clang64 / UCRT 运行时 DLL 闭包(仅从工具链 bin 目录收集非系统运行时,如 libc++.dll / libunwind.dll / libwinpthread-1.dll)
#    绝不允许任何外部多媒体 DLL 混入:仅允许已知编译器运行时白名单。
TOOLCHAIN_BIN="$(dirname "$(command -v "$DEPS_CC")")"
is_runtime_dll() {
    case "$(printf '%s' "$1" | tr 'A-Z' 'a-z')" in
        libc++.dll|libunwind.dll|libwinpthread-1.dll|libgcc_s_seh-1.dll|libstdc++-6.dll) return 0 ;;
        *) return 1 ;;
    esac
}

log "递归解析 PE 运行时依赖闭包(toolchain=$TOOLCHAIN_BIN)"
changed=1
while [ "$changed" -eq 1 ]; do
    changed=0
    for dll in "$STAGE"/bin/*.dll; do
        while IFS= read -r imp; do
            [ -n "$imp" ] || continue
            # 大小写无关检查是否已在 STAGE/bin
            if find "$STAGE/bin" -maxdepth 1 -iname "$imp" | grep -q .; then
                continue
            fi
            if is_runtime_dll "$imp" && [ -f "$TOOLCHAIN_BIN/$imp" ]; then
                log "  补入编译器运行时 DLL: $imp"
                cp -f "$TOOLCHAIN_BIN/$imp" "$STAGE/bin/$imp"
                changed=1
            fi
        done < <("$OBJDUMP" -p "$dll" 2>/dev/null | awk '/DLL Name:/ { print $3 }')
    done
done

# 3. 备份未裁剪 DLL 到 symbols 包,主包执行 --strip-unneeded 瘦身
log "分离未裁剪符号并裁剪主包 DLL"
for dll in "$STAGE"/bin/*.dll; do
    base="$(basename "$dll")"
    cp -f "$dll" "$SYM_STAGE/bin/$base"
    "$STRIP" --strip-unneeded "$dll" 2>/dev/null || true
done

# 4. 复制许可与元数据
cp -f "$REPO"/COPYING.LGPLv2.1 "$REPO"/COPYING.LGPLv3 "$REPO"/LICENSE.md "$STAGE/"
[ -f "$LUX/release/NOTICE.md" ] && cp -f "$LUX/release/NOTICE.md" "$STAGE/"
[ -f "$LUX/release/source-manifest.json" ] && cp -f "$LUX/release/source-manifest.json" "$STAGE/"
if [ -d "$LUX/release/licenses" ]; then
    cp -R "$LUX/release/licenses/." "$STAGE/licenses/"
fi

# 5. 生成 BUILD-INFO.txt
PATCH_COUNT=$("$HERE/apply-patches.sh" count)
PATCH_DIGEST=$("$HERE/apply-patches.sh" digest)
MPV_PATCH_COUNT=$(sed -e 's/#.*//' "$LUX/config/mpv-patches.txt" | awk 'NF' | wc -l | tr -d ' ')
sha256_stdin() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum | awk '{ print $1 }'
    else
        shasum -a 256 | awk '{ print $1 }'
    fi
}
MPV_PATCH_DIGEST=$(while IFS= read -r p; do
    [ -n "$p" ] || continue
    deps_lock_sha256 "$LUX/patches/mpv/$p"
done < <(sed -e 's/#.*//' "$LUX/config/mpv-patches.txt" | awk 'NF { print $1 }') | sha256_stdin)
GIT_COMMIT="$(git -C "$REPO" rev-parse HEAD 2>/dev/null || echo unknown)"
FF_VER="$(cat "$REPO/VERSION")"

cat > "$STAGE/BUILD-INFO.txt" <<INFO
product=$PRODUCT
target=$TARGET
license=LGPL-2.1-or-later
ffmpeg_version=$FF_VER
ffmpeg_baseline=$LUX_BASELINE_LABEL
mpv_version=0.41.0
libplacebo_version=7.360.1
tls_backend=openssl-3.5.9
video_backend=d3d11+opengl-fallback (no-angle)
hwaccel=d3d11va2+d3d11va+dxva2
audio_backend=wasapi
subtitle_provider=directwrite (libass+libaribcaption)
charset_detector=uchardet+win-iconv
ffmpeg_patches_count=$PATCH_COUNT
ffmpeg_patches_digest=$PATCH_DIGEST
mpv_patches_count=$MPV_PATCH_COUNT
mpv_patches_digest=$MPV_PATCH_DIGEST
git_commit=$GIT_COMMIT
compiler=$("$DEPS_CC" --version | head -1)
dll_list=$(cd "$STAGE/bin" && ls -1 *.dll | tr '\n' ',' | sed 's/,$//')
INFO
cp -f "$STAGE/BUILD-INFO.txt" "$OUT/BUILD-INFO.txt"

# 6. 打主包与 symbols zip
MAIN_ZIP="$OUT/$PRODUCT.zip"
SYM_ZIP="$OUT/lux-ffmpeg-$TARGET-symbols-$TAG.zip"
log "打包主分发包 -> $MAIN_ZIP"
( cd "$STAGE" && zip -q -r "$MAIN_ZIP" . )
log "打包符号归档 -> $SYM_ZIP"
( cd "$SYM_STAGE" && zip -q -r "$SYM_ZIP" . )

# 7. 打对应源码包(LGPL 合规)
if [ "${LUX_WIN_INCLUDE_SOURCE:-1}" = "1" ]; then
    SRC_TAR="$OUT/lux-ffmpeg-source-$TAG.tar.gz"
    log "打包 LGPL 对应源码 -> $SRC_TAR"
    mkdir -p "$SRC_STAGE/$PRODUCT/ffmpeg-$FF_VER" "$SRC_STAGE/$PRODUCT/lux" "$SRC_STAGE/$PRODUCT/sources"
    git -C "$REPO" archive HEAD | tar -C "$SRC_STAGE/$PRODUCT/ffmpeg-$FF_VER" -x
    rm -rf "$SRC_STAGE/$PRODUCT/ffmpeg-$FF_VER/lux"
    ( cd "$LUX" && tar --exclude='.build' -cf - . ) | tar -C "$SRC_STAGE/$PRODUCT/lux" -xf -
    if [ -d "$REPO/lux/.build/deps/src" ]; then
        cp -f "$REPO/lux/.build/deps/src"/* "$SRC_STAGE/$PRODUCT/sources/" 2>/dev/null || true
    fi
    cp -f "$STAGE/BUILD-INFO.txt" "$SRC_STAGE/$PRODUCT/"
    ( cd "$SRC_STAGE" && tar -czf "$SRC_TAR" "$PRODUCT" )
fi

# 8. 生成 SHA256SUMS
log "生成 SHA256SUMS"
(
    cd "$OUT"
    : > SHA256SUMS
    for f in *; do
        [ -f "$f" ] || continue
        [ "$f" = "SHA256SUMS" ] && continue
        printf '%s  %s\n' "$(deps_lock_sha256 "$f")" "$f" >> SHA256SUMS
    done
)

log "完成: $OUT"
ls -lh "$OUT"
