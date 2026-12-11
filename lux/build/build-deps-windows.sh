#!/usr/bin/env bash
# 构建 Windows x64 (MSYS2 CLANG64 / UCRT) 的全部第三方依赖(严格从 deps.lock 源码自编译)。
#
# 用法:
#   ./lux/build/build-deps-windows.sh windows-x64 [dep ...]
#
# 设计原则:
#   * MSYS2 仅提供编译工具链(clang/lld/ninja/meson/cmake/nasm/rustup),绝不混用
#     pacman 预编译多媒体库,守住 LGPL-2.1-or-later 与可复现对应源码包红线;
#   * 每个归档解包前按 lux/config/deps.lock 复算 sha256,字节不符即中止;
#   * 动态库(LGPL-2.1+ 或供 mpv + libplacebo 共享):
#       fribidi / uchardet / shaderc / spirv-cross / libplacebo
#   * 静态库(宽松许可 MIT/BSD/Apache-2.0/Zlib/Public Domain):
#       zlib / openssl / dav1d / libxml2 / libvpx / uavs3d / xevd / libaribcaption /
#       win-iconv / freetype / harfbuzz / libunibreak / lcms2 / libass / libdovi
#   * 所有临时与构建文件留在 lux/.build/ 内。
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
TARGET="${1:-windows-x64}"; shift || true
[ "$TARGET" = "windows-x64" ] || { echo "build-deps-windows.sh: 不支持的目标 $TARGET(当前仅支持 windows-x64)" >&2; exit 2; }

if [ -n "${GIT_CONFIG_COUNT:-}" ] && { [ -z "${GIT_CONFIG_KEY_0:-}" ] || [ -z "${GIT_CONFIG_VALUE_0:-}" ]; }; then
    unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0
fi

. "$REPO/lux/config/deps-target.sh"
deps_target_setup "$TARGET"
. "$REPO/lux/build/deps-lock-common.sh"

LOCK="$REPO/lux/config/deps.lock"
SRC="${LUX_DEPS_SRC:-$REPO/lux/.build/deps/src}"
WORK="$REPO/lux/.build/deps/$TARGET/work"
WORK_WIN="$(deps_win_path "$WORK")"
PREFIX="$DEPS_PREFIX"
PREFIX_WIN="$DEPS_PREFIX_WIN"
export TMPDIR="$REPO/lux/.build/tmp"
export TEMP="$TMPDIR"
export TMP="$TMPDIR"
mkdir -p "$WORK" "$PREFIX/lib/pkgconfig" "$PREFIX/include" "$PREFIX/bin" "$TMPDIR"

export PKG_CONFIG="${DEPS_PKG_CONFIG:-pkg-config}"
export PKG_CONFIG_LIBDIR="$PREFIX/lib/pkgconfig"
export PKG_CONFIG_PATH=""
export CC="$DEPS_CC" CXX="$DEPS_CXX" AR="$DEPS_AR" RANLIB="$DEPS_RANLIB"
export CFLAGS="$DEPS_CFLAGS -I$PREFIX_WIN/include"
export CXXFLAGS="$DEPS_CFLAGS -I$PREFIX_WIN/include"
export LDFLAGS="$DEPS_LDFLAGS -L$PREFIX_WIN/lib"
DEPS_DEBUG_CFLAGS="$DEPS_CFLAGS -g"
JOBS="${LUX_JOBS:-$(nproc 2>/dev/null || echo 4)}"

die() { echo "build-deps-windows.sh: $*" >&2; exit 1; }

# 原生 MSYS2 下,autotools / OpenSSL / libvpx 可能会把 POSIX 路径 (/d/a/...) 写进 .pc,
# 原生 pkgconf.exe 不转换 .pc 文件内容,统一规范为 Windows 混合路径 (D:/a/...)。
normalize_pc_files() {
    [ "$DEPS_IS_CROSS" = no ] || return 0
    [ "$PREFIX" != "$PREFIX_WIN" ] || return 0
    local pc
    for pc in "$PREFIX"/lib/pkgconfig/*.pc; do
        [ -f "$pc" ] || continue
        sed -i "s|$PREFIX|$PREFIX_WIN|g" "$pc"
    done
}

deps_lock_sha_for() { # $1 = archive basename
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

checked_archive() { # $1 = archive basename
    local f="$SRC/$1" want got
    [ -f "$f" ] || die "缺少依赖源码归档 $f — 先跑 ./lux/build/fetch-deps.sh"
    want="$(deps_lock_sha_for "$1")" || die "deps.lock 里没有 $1 的条目"
    got="$(deps_lock_sha256 "$f")"
    [ "$got" = "$want" ] || die "$f sha256 不符(期望 $want, 实际 $got)"
    printf '%s\n' "$f"
}

extract() { # $1 = archive basename, $2 = subdir name
    local arch; arch="$(checked_archive "$1")" || return 1
    rm -rf "$WORK/$2"; mkdir -p "$WORK/$2"
    tar -C "$WORK/$2" -xf "$arch" --strip-components=1
}

extract_into() { # $1 = archive basename, $2 = dest dir
    local arch; arch="$(checked_archive "$1")" || return 1
    rm -rf "$2"; mkdir -p "$2"
    tar -C "$2" -xf "$arch" --strip-components=1
}

meson_build() { # $1=name $2=srcdir [extra opts...]
    local name="$1" s="$2"; shift 2
    local b="$s/build-$TARGET"
    rm -rf "$b"
    meson setup "$b" "$s" --prefix="$PREFIX_WIN" --libdir=lib --buildtype=release \
        --default-library=static $DEPS_MESON_CROSS \
        -Dc_args="$DEPS_DEBUG_CFLAGS -I$PREFIX_WIN/include" \
        -Dcpp_args="$DEPS_DEBUG_CFLAGS -I$PREFIX_WIN/include" \
        -Dc_link_args="$DEPS_LDFLAGS -L$PREFIX_WIN/lib" \
        -Dcpp_link_args="$DEPS_LDFLAGS -L$PREFIX_WIN/lib" \
        "$@" > "$WORK/$name.log" 2>&1 || { tail -40 "$WORK/$name.log" >&2; return 1; }
    ninja -C "$b" -j"$JOBS" >> "$WORK/$name.log" 2>&1 \
        && ninja -C "$b" install >> "$WORK/$name.log" 2>&1 \
        || { tail -40 "$WORK/$name.log" >&2; return 1; }
}

build_one() {
    local name="$1"
    echo "[build] $name ($TARGET)"
    case "$name" in
        zlib)
            extract zlib-1.4.tar.gz zlib
            rm -rf "$WORK/zlib/build-$TARGET"
            cmake -G Ninja -S "$WORK/zlib" -B "$WORK/zlib/build-$TARGET" \
                -DCMAKE_INSTALL_PREFIX="$PREFIX_WIN" -DCMAKE_INSTALL_LIBDIR=lib -DCMAKE_BUILD_TYPE=Release \
                -DBUILD_SHARED_LIBS=OFF -DZLIB_BUILD_TESTING=OFF -DZLIB_BUILD_MINIZIP=OFF \
                -DCMAKE_C_FLAGS="$DEPS_DEBUG_CFLAGS" $DEPS_CMAKE_SYSTEM \
                > "$WORK/zlib.log" 2>&1 \
                && cmake --build "$WORK/zlib/build-$TARGET" -j"$JOBS" >> "$WORK/zlib.log" 2>&1 \
                && cmake --install "$WORK/zlib/build-$TARGET" >> "$WORK/zlib.log" 2>&1 \
                || { tail -40 "$WORK/zlib.log" >&2; return 1; }
            # CMake 在 MinGW 下可能生成 libzs.a; 统一补软链/副本 libz.a 供 FFmpeg/libxml2 链接
            if [ ! -f "$PREFIX/lib/libz.a" ] && [ -f "$PREFIX/lib/libzs.a" ]; then
                cp -f "$PREFIX/lib/libzs.a" "$PREFIX/lib/libz.a"
            fi
            cat > "$PREFIX/lib/pkgconfig/zlib.pc" <<PC
prefix=$PREFIX_WIN
exec_prefix=\${prefix}
libdir=\${prefix}/lib
includedir=\${prefix}/include

Name: zlib
Description: zlib compression library (static)
Version: 1.4
Libs: -L\${libdir} -lz
Cflags: -I\${includedir}
PC
            ;;

        win-iconv)
            # Public Domain: 直接调用 Win32 NLS(MultiByteToWideChar/WideCharToMultiByte),
            # 供 mpv 的 uchardet 分支做 iconv_open() 校验与外挂字幕转码,零额外 DLL 负担。
            extract v0.0.11.tar.gz win-iconv
            rm -rf "$WORK/win-iconv/build-$TARGET"
            cmake -G Ninja -S "$WORK/win-iconv" -B "$WORK/win-iconv/build-$TARGET" \
                -DCMAKE_INSTALL_PREFIX="$PREFIX_WIN" -DCMAKE_INSTALL_LIBDIR=lib -DCMAKE_BUILD_TYPE=Release \
                -DWIN_ICONV_BUILD_STATIC=ON -DWIN_ICONV_BUILD_SHARED=OFF \
                -DWIN_ICONV_BUILD_EXECUTABLE=OFF -DWIN_ICONV_BUILD_TEST=OFF \
                -DCMAKE_C_FLAGS="$DEPS_DEBUG_CFLAGS" $DEPS_CMAKE_SYSTEM \
                > "$WORK/win-iconv.log" 2>&1 \
                && cmake --build "$WORK/win-iconv/build-$TARGET" -j"$JOBS" >> "$WORK/win-iconv.log" 2>&1 \
                && cmake --install "$WORK/win-iconv/build-$TARGET" >> "$WORK/win-iconv.log" 2>&1 \
                || { tail -40 "$WORK/win-iconv.log" >&2; return 1; }
            ;;

        openssl)
            # OpenSSL 3.5 LTS (Apache-2.0, 静态并入), 与 Apple/Android 保持全端 TLS 1.3 一致。
            extract openssl-3.5.9.tar.gz openssl
            ( cd "$WORK/openssl" \
                && CC="$DEPS_CC" AR="$DEPS_AR" RANLIB="$DEPS_RANLIB" RC="$DEPS_WINDRES" \
                   ./Configure mingw64 no-shared no-module no-tests no-docs no-apps \
                   --prefix="$PREFIX" --libdir=lib --openssldir="$PREFIX/ssl" \
                   > "$WORK/openssl.log" 2>&1 \
                && make -j"$JOBS" >> "$WORK/openssl.log" 2>&1 \
                && make install_sw >> "$WORK/openssl.log" 2>&1 ) \
                || { tail -40 "$WORK/openssl.log" >&2; return 1; }
            ;;

        dav1d)
            extract dav1d-1.5.4.tar.xz dav1d
            meson_build dav1d "$WORK/dav1d" -Denable_tools=false -Denable_tests=false \
                -Denable_examples=false -Denable_docs=false -Dxxhash_muxer=disabled
            ;;

        libxml2)
            extract libxml2-2.15.4.tar.xz libxml2
            rm -rf "$WORK/libxml2/build-$TARGET"
            cmake -G Ninja -S "$WORK/libxml2" -B "$WORK/libxml2/build-$TARGET" \
                -DCMAKE_INSTALL_PREFIX="$PREFIX_WIN" -DCMAKE_INSTALL_LIBDIR=lib -DCMAKE_BUILD_TYPE=Release \
                -DBUILD_SHARED_LIBS=OFF -DLIBXML2_WITH_ICONV=OFF -DLIBXML2_WITH_ZLIB=ON \
                -DLIBXML2_WITH_LZMA=OFF -DLIBXML2_WITH_PYTHON=OFF -DLIBXML2_WITH_TESTS=OFF \
                -DLIBXML2_WITH_PROGRAMS=OFF -DLIBXML2_WITH_HTTP=OFF -DLIBXML2_WITH_FTP=OFF \
                -DCMAKE_PREFIX_PATH="$PREFIX_WIN" -DCMAKE_C_FLAGS="$DEPS_DEBUG_CFLAGS" \
                $DEPS_CMAKE_SYSTEM > "$WORK/libxml2.log" 2>&1 \
                && cmake --build "$WORK/libxml2/build-$TARGET" -j"$JOBS" >> "$WORK/libxml2.log" 2>&1 \
                && cmake --install "$WORK/libxml2/build-$TARGET" >> "$WORK/libxml2.log" 2>&1 \
                || { tail -40 "$WORK/libxml2.log" >&2; return 1; }
            ;;

        libvpx)
            extract v1.17.0.tar.gz libvpx
            rm -rf "$WORK/libvpx/build-$TARGET"; mkdir -p "$WORK/libvpx/build-$TARGET"
            ( cd "$WORK/libvpx/build-$TARGET" \
                && CC="$DEPS_CC" CXX="$DEPS_CXX" AR="$DEPS_AR" STRIP="$DEPS_STRIP" AS=nasm \
                   ../configure --target=x86_64-win64-gcc --as=nasm --prefix="$PREFIX" \
                   --enable-static --disable-shared --disable-examples --disable-tools \
                   --disable-docs --disable-unit-tests --disable-vp8-encoder --disable-vp9-encoder \
                   --enable-vp8-decoder --enable-vp9-decoder --enable-vp9-highbitdepth \
                   > "$WORK/libvpx.log" 2>&1 \
                && make -j"$JOBS" >> "$WORK/libvpx.log" 2>&1 \
                && make install >> "$WORK/libvpx.log" 2>&1 ) \
                || { tail -40 "$WORK/libvpx.log" >&2; return 1; }
            ;;

        uavs3d)
            extract 1.2.tar.gz uavs3d
            rm -rf "$WORK/uavs3d/build-$TARGET"
            cmake -G Ninja -S "$WORK/uavs3d" -B "$WORK/uavs3d/build-$TARGET" \
                -DCMAKE_INSTALL_PREFIX="$PREFIX_WIN" -DCMAKE_INSTALL_LIBDIR=lib -DCMAKE_BUILD_TYPE=Release \
                -DBUILD_SHARED_LIBS=OFF -DCOMPILE_10BIT=1 \
                -DCMAKE_C_FLAGS="$DEPS_DEBUG_CFLAGS" -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
                $DEPS_CMAKE_SYSTEM > "$WORK/uavs3d.log" 2>&1 \
                && cmake --build "$WORK/uavs3d/build-$TARGET" -j"$JOBS" >> "$WORK/uavs3d.log" 2>&1 \
                && cmake --install "$WORK/uavs3d/build-$TARGET" >> "$WORK/uavs3d.log" 2>&1 \
                || { tail -40 "$WORK/uavs3d.log" >&2; return 1; }
            ;;

        xevd)
            extract v0.8.0.tar.gz xevd
            python3 -I -c '
import pathlib, re, sys
root = pathlib.Path(sys.argv[1])
cm = root / "CMakeLists.txt"
s = cm.read_text().replace("COMMAND git describe", "COMMAND false").replace("add_subdirectory(app)", "")
cm.write_text(s)
sm = root / "src_main" / "CMakeLists.txt"
t = sm.read_text()
t = re.sub(r"^\s*add_library\(\s*\$\{LIB_NAME\}_dynamic\b.*?\)\n", "", t, flags=re.M | re.S)
t = re.sub(r"^\s*set_target_properties\(\s*\$\{LIB_NAME\}_dynamic\b.*?\)\n", "", t, flags=re.M | re.S)
t = re.sub(r"^\s*target_link_libraries\(\s*\$\{LIB_NAME\}_dynamic\b.*?\)\n", "", t, flags=re.M)
t = re.sub(r"^\s*install\(TARGETS\s+\$\{LIB_NAME\}_dynamic\b.*?\)\n", "", t, flags=re.M | re.S)
sm.write_text(t)
' "$(deps_win_path "$WORK/xevd")"
            rm -rf "$WORK/xevd/build-$TARGET"
            cmake -G Ninja -S "$WORK/xevd" -B "$WORK/xevd/build-$TARGET" \
                -DCMAKE_INSTALL_PREFIX="$PREFIX_WIN" -DCMAKE_INSTALL_LIBDIR=lib -DCMAKE_BUILD_TYPE=Release \
                -DBUILD_SHARED_LIBS=OFF -DXEVD_APP_STATIC_BUILD=ON \
                -DCMAKE_C_FLAGS="$DEPS_DEBUG_CFLAGS" -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
                $DEPS_CMAKE_SYSTEM > "$WORK/xevd.log" 2>&1 \
                && cmake --build "$WORK/xevd/build-$TARGET" -j"$JOBS" >> "$WORK/xevd.log" 2>&1 \
                && cmake --install "$WORK/xevd/build-$TARGET" >> "$WORK/xevd.log" 2>&1 \
                || { tail -40 "$WORK/xevd.log" >&2; return 1; }
            ;;

        libaribcaption)
            # MIT: Windows 走原生 DirectWrite,不依赖 FreeType/Fontconfig;
            # 重命名私有 MD5 符号避免与静态 OpenSSL libcrypto.a 发生 duplicate symbol
            extract v1.1.2.tar.gz libaribcaption
            rm -rf "$WORK/libaribcaption/build-$TARGET"
            local arib_md5_defs="-DMD5_Init=aribcc_MD5_Init -DMD5_Update=aribcc_MD5_Update -DMD5_Final=aribcc_MD5_Final"
            cmake -G Ninja -S "$WORK/libaribcaption" -B "$WORK/libaribcaption/build-$TARGET" \
                -DCMAKE_INSTALL_PREFIX="$PREFIX_WIN" -DCMAKE_INSTALL_LIBDIR=lib -DCMAKE_BUILD_TYPE=Release \
                -DBUILD_SHARED_LIBS=OFF -DARIBCC_SHARED_LIBRARY=OFF -DARIBCC_BUILD_TESTS=OFF \
                -DARIBCC_USE_DIRECTWRITE=ON -DARIBCC_USE_FREETYPE=OFF -DARIBCC_USE_FONTCONFIG=OFF \
                -DCMAKE_C_FLAGS="$DEPS_DEBUG_CFLAGS $arib_md5_defs" \
                -DCMAKE_CXX_FLAGS="$DEPS_DEBUG_CFLAGS $arib_md5_defs" \
                $DEPS_CMAKE_SYSTEM > "$WORK/libaribcaption.log" 2>&1 \
                && cmake --build "$WORK/libaribcaption/build-$TARGET" -j"$JOBS" >> "$WORK/libaribcaption.log" 2>&1 \
                && cmake --install "$WORK/libaribcaption/build-$TARGET" >> "$WORK/libaribcaption.log" 2>&1 \
                || { tail -40 "$WORK/libaribcaption.log" >&2; return 1; }
            ;;

        freetype)
            extract freetype-2.15.0.tar.xz freetype
            meson_build freetype "$WORK/freetype" -Dbzip2=disabled -Dpng=disabled \
                -Dzlib=disabled -Dbrotli=disabled -Dharfbuzz=disabled -Dtests=disabled
            ;;

        harfbuzz)
            extract harfbuzz-15.0.0.tar.xz harfbuzz
            meson_build harfbuzz "$WORK/harfbuzz" -Dglib=disabled -Dgobject=disabled \
                -Dcairo=disabled -Dicu=disabled -Dgraphite=disabled -Dgraphite2=disabled \
                -Dfreetype=enabled -Dgdi=disabled -Ddirectwrite=disabled \
                -Dtests=disabled -Ddocs=disabled -Dutilities=disabled
            ;;

        libunibreak)
            extract libunibreak-8.0.tar.gz libunibreak
            ( cd "$WORK/libunibreak" \
                && ./configure --host="$DEPS_HOST" --prefix="$PREFIX" --enable-static --disable-shared \
                   > "$WORK/libunibreak.log" 2>&1 \
                && make -j"$JOBS" >> "$WORK/libunibreak.log" 2>&1 \
                && make install >> "$WORK/libunibreak.log" 2>&1 ) \
                || { tail -40 "$WORK/libunibreak.log" >&2; return 1; }
            ;;

        lcms2)
            extract lcms2-2.19.1.tar.gz lcms2
            meson_build lcms2 "$WORK/lcms2" -Dutils=false -Djpeg=disabled -Dtiff=disabled
            ;;

        fribidi)
            # LGPL-2.1+: 必须为独立可替换共享 DLL (libfribidi-0.dll)
            extract fribidi-1.0.17.tar.xz fribidi
            rm -rf "$WORK/fribidi/build-$TARGET"
            meson setup "$WORK/fribidi/build-$TARGET" "$WORK/fribidi" \
                --prefix="$PREFIX_WIN" --libdir=lib --buildtype=release --default-library=shared \
                $DEPS_MESON_CROSS \
                -Dc_args="$DEPS_DEBUG_CFLAGS" -Dc_link_args="$DEPS_LDFLAGS" \
                -Ddocs=false -Dbin=false -Dtests=false > "$WORK/fribidi.log" 2>&1 \
                && ninja -C "$WORK/fribidi/build-$TARGET" -j"$JOBS" >> "$WORK/fribidi.log" 2>&1 \
                && ninja -C "$WORK/fribidi/build-$TARGET" install >> "$WORK/fribidi.log" 2>&1 \
                || { tail -40 "$WORK/fribidi.log" >&2; return 1; }
            ;;

        libass)
            # ISC(静态并入 libmpv),强制走 Windows 原生 DirectWrite,禁用 Fontconfig 避免冷启动卡顿
            extract libass-0.17.5.tar.xz libass
            ( cd "$WORK/libass" \
                && ./configure --host="$DEPS_HOST" --prefix="$PREFIX" \
                   --enable-static --disable-shared \
                   --enable-directwrite --disable-fontconfig --enable-require-system-font-provider \
                   --disable-test > "$WORK/libass.log" 2>&1 \
                && make -j"$JOBS" >> "$WORK/libass.log" 2>&1 \
                && make install >> "$WORK/libass.log" 2>&1 ) \
                || { tail -40 "$WORK/libass.log" >&2; return 1; }
            ;;

        uchardet)
            # MPL-1.1/GPL-2.0+/LGPL-2.1+(选 LGPL-2.1+): 独立共享 DLL
            extract uchardet-0.0.8.tar.xz uchardet
            rm -rf "$WORK/uchardet/build-$TARGET"
            cmake -G Ninja -S "$WORK/uchardet" -B "$WORK/uchardet/build-$TARGET" \
                -DCMAKE_INSTALL_PREFIX="$PREFIX_WIN" -DCMAKE_INSTALL_LIBDIR=lib -DCMAKE_BUILD_TYPE=Release \
                -DBUILD_SHARED_LIBS=ON -DBUILD_STATIC=OFF -DBUILD_BINARY=OFF -DBUILD_TESTING=OFF \
                -DCMAKE_C_FLAGS="$DEPS_DEBUG_CFLAGS" -DCMAKE_CXX_FLAGS="$DEPS_DEBUG_CFLAGS" \
                -DCMAKE_SHARED_LINKER_FLAGS="$DEPS_LDFLAGS" \
                -DCMAKE_POLICY_VERSION_MINIMUM=3.5 $DEPS_CMAKE_SYSTEM \
                > "$WORK/uchardet.log" 2>&1 \
                && cmake --build "$WORK/uchardet/build-$TARGET" -j"$JOBS" >> "$WORK/uchardet.log" 2>&1 \
                && cmake --install "$WORK/uchardet/build-$TARGET" >> "$WORK/uchardet.log" 2>&1 \
                || { tail -40 "$WORK/uchardet.log" >&2; return 1; }
            ;;

        shaderc)
            # Apache-2.0: 共享 DLL 供 libplacebo 与 libmpv (D3D11) 复用同一份编译器实例
            extract v2025.5.tar.gz shaderc
            mkdir -p "$WORK/shaderc/third_party"
            rm -rf "$WORK/shaderc/third_party/glslang" "$WORK/shaderc/third_party/spirv-tools"
            extract_into 7a47e2531cb334982b2a2dd8513dca0a3de4373d.tar.gz "$WORK/shaderc/third_party/glslang"
            extract_into 262bdab48146c937467f826699a40da0fdfc0f1a.tar.gz "$WORK/shaderc/third_party/spirv-tools"
            extract_into b824a462d4256d720bebb40e78b9eb8f78bbb305.tar.gz "$WORK/shaderc/third_party/spirv-tools/external/spirv-headers"
            mkdir -p "$WORK/shaderc/third_party/glslang/External"
            rm -rf "$WORK/shaderc/third_party/glslang/External/spirv-tools"
            cp -R "$WORK/shaderc/third_party/spirv-tools" "$WORK/shaderc/third_party/glslang/External/spirv-tools"
            rm -rf "$WORK/shaderc/build-$TARGET"
            cmake -G Ninja -S "$WORK/shaderc" -B "$WORK/shaderc/build-$TARGET" \
                -DCMAKE_INSTALL_PREFIX="$PREFIX_WIN" -DCMAKE_BUILD_TYPE=Release \
                -DSHADERC_SKIP_TESTS=ON -DSHADERC_SKIP_EXAMPLES=ON -DSHADERC_SKIP_COPYRIGHT_CHECK=ON \
                -DSPIRV_SKIP_TESTS=ON -DSPIRV_SKIP_EXECUTABLES=ON -DENABLE_GLSLANG_BINARIES=OFF \
                -DENABLE_CTEST=OFF -DCMAKE_C_FLAGS="$DEPS_DEBUG_CFLAGS" \
                -DCMAKE_CXX_FLAGS="$DEPS_DEBUG_CFLAGS" -DCMAKE_SHARED_LINKER_FLAGS="$DEPS_LDFLAGS" \
                $DEPS_CMAKE_SYSTEM > "$WORK/shaderc.log" 2>&1 \
                && cmake --build "$WORK/shaderc/build-$TARGET" --target shaderc_shared -j"$JOBS" >> "$WORK/shaderc.log" 2>&1 \
                || { tail -40 "$WORK/shaderc.log" >&2; return 1; }
            local sh_dll sh_imp
            sh_dll="$(find "$WORK/shaderc/build-$TARGET" -name '*shaderc_shared*.dll' -type f | head -1)"
            sh_imp="$(find "$WORK/shaderc/build-$TARGET" -name '*shaderc_shared*.dll.a' -type f | head -1)"
            [ -n "$sh_dll" ] && [ -n "$sh_imp" ] || die "shaderc_shared DLL/导入库未产出"
            cp -f "$sh_dll" "$PREFIX/bin/"
            cp -f "$sh_imp" "$PREFIX/lib/libshaderc_shared.dll.a"
            mkdir -p "$PREFIX/include"
            cp -R "$WORK/shaderc/libshaderc/include/shaderc" "$PREFIX/include/"
            cat > "$PREFIX/lib/pkgconfig/shaderc.pc" <<PC
prefix=$PREFIX_WIN
exec_prefix=\${prefix}
libdir=\${prefix}/lib
includedir=\${prefix}/include

Name: shaderc
Description: shaderc (shared DLL, Apache-2.0)
Version: 2025.5
Cflags: -I\${includedir}
Libs: -L\${libdir} -lshaderc_shared
PC
            ;;

        spirv-cross)
            # Apache-2.0: 供 libplacebo (-Dd3d11=enabled) 与 mpv (-Dd3d11=enabled) 转译 SPIR-V -> HLSL
            extract 6c09849fe88c48eaed08413aa022aaa136a3a057.tar.gz spirv-cross
            rm -rf "$WORK/spirv-cross/build-$TARGET"
            cmake -G Ninja -S "$WORK/spirv-cross" -B "$WORK/spirv-cross/build-$TARGET" \
                -DCMAKE_INSTALL_PREFIX="$PREFIX_WIN" -DCMAKE_INSTALL_LIBDIR=lib -DCMAKE_BUILD_TYPE=Release \
                -DSPIRV_CROSS_SHARED=ON -DSPIRV_CROSS_STATIC=OFF \
                -DSPIRV_CROSS_CLI=OFF -DSPIRV_CROSS_ENABLE_TESTS=OFF \
                -DSPIRV_CROSS_ENABLE_HLSL=ON -DSPIRV_CROSS_ENABLE_GLSL=ON \
                -DSPIRV_CROSS_ENABLE_MSL=OFF -DSPIRV_CROSS_ENABLE_CPP=OFF \
                -DSPIRV_CROSS_ENABLE_REFLECT=OFF \
                -DCMAKE_C_FLAGS="$DEPS_DEBUG_CFLAGS" -DCMAKE_CXX_FLAGS="$DEPS_DEBUG_CFLAGS" \
                -DCMAKE_SHARED_LINKER_FLAGS="$DEPS_LDFLAGS" \
                $DEPS_CMAKE_SYSTEM > "$WORK/spirv-cross.log" 2>&1 \
                && cmake --build "$WORK/spirv-cross/build-$TARGET" -j"$JOBS" >> "$WORK/spirv-cross.log" 2>&1 \
                && cmake --install "$WORK/spirv-cross/build-$TARGET" >> "$WORK/spirv-cross.log" 2>&1 \
                || { tail -40 "$WORK/spirv-cross.log" >&2; return 1; }
            ;;

        libdovi)
            # MIT: quietvoid/dovi_tool C API, 静态并入 libplacebo 以支持 DoVi P5/P7/P8 RPU 动态亮度解析
            command -v cargo >/dev/null 2>&1 || die "缺少 cargo(需 Rust 工具链与 $DEPS_RUST_TARGET)"
            extract libdovi-3.4.0.tar.gz libdovi
            local dovi_dir="$WORK/libdovi/dolby_vision"
            cp -f "$REPO/lux/vendor/libdovi-3.4.0/Cargo.lock" "$dovi_dir/Cargo.lock"
            python3 -I -c 'import sys, pathlib; p = pathlib.Path(sys.argv[1]); s = p.read_text(); assert "doctest = false" in s; p.write_text(s.replace("doctest = false", "doctest = false\ncrate-type = [\"staticlib\"]", 1))' \
                "$(deps_win_path "$dovi_dir/Cargo.toml")"
            local dovi_vendor="$REPO/lux/release/sources/libdovi-3.4.0-crates-vendor.tar.gz"
            local cargo_offline=()
            if [ -f "$dovi_vendor" ]; then
                tar -C "$dovi_dir" -xzf "$dovi_vendor"
                mkdir -p "$dovi_dir/.cargo"
                cp -f "$dovi_dir/cargo-vendor-config.toml" "$dovi_dir/.cargo/config.toml"
                cargo_offline=(--offline)
            fi
            ( cd "$dovi_dir" \
                && CARGO_PROFILE_RELEASE_PANIC=abort \
                   CARGO_PROFILE_RELEASE_DEBUG=true \
                   cargo build --release --locked "${cargo_offline[@]}" \
                     --features capi --target "$DEPS_RUST_TARGET" > "$WORK/libdovi.log" 2>&1 ) \
                || { tail -40 "$WORK/libdovi.log" >&2; return 1; }
            local dovi_a
            dovi_a="$(find "$WORK/libdovi" -path "*/$DEPS_RUST_TARGET/release/*" \( -name 'libdolby_vision.a' -o -name 'dolby_vision.lib' \) -type f | head -1)"
            [ -n "$dovi_a" ] || die "libdovi 静态库未产出(检查 $WORK/libdovi.log)"
            mkdir -p "$PREFIX/include/libdovi"
            cp -f "$dovi_a" "$PREFIX/lib/libdovi.a"
            cp -f "$REPO/lux/vendor/libdovi-3.4.0/include/libdovi/rpu_parser.h" "$PREFIX/include/libdovi/rpu_parser.h"
            cat > "$PREFIX/lib/pkgconfig/dovi.pc" <<PC
prefix=$PREFIX_WIN
exec_prefix=\${prefix}
libdir=\${prefix}/lib
includedir=\${prefix}/include

Name: dovi
Description: Dolby Vision RPU parsing library (MIT, static)
Version: 3.4.0
Cflags: -I\${includedir}
Libs: -L\${libdir} -ldovi -lws2_32 -luserenv -lntdll -lbcrypt -lsynchronization
PC
            ;;

        libplacebo)
            # LGPL-2.1+: 独立共享 DLL (libplacebo-360.dll), 开启原生 D3D11 + OpenGL 兜底 + libdovi;
            # 即使 -Dvulkan=disabled, libplacebo 仍编译 src/vulkan/stubs.c 需纯头文件 Vulkan-Headers(零运行期依赖)
            extract libplacebo-v7.360.1.tar.gz libplacebo
            extract_into e3b1eec08173d6b825cd3ac88c885a63b621504a.tar.gz "$WORK/libplacebo/3rdparty/Vulkan-Headers"
            cp -R "$REPO/lux/vendor/glad-2.0.8/include/glad" "$WORK/libplacebo/src/opengl/include/"
            printf "%s\n" "glad_dep = declare_dependency(include_directories: include_directories('..'))" \
                > "$WORK/libplacebo/src/opengl/include/glad/meson.build"
            extract_into v8.0.2.tar.gz "$WORK/fast_float"
            rm -rf "$WORK/libplacebo/build-$TARGET"
            meson setup "$WORK/libplacebo/build-$TARGET" "$WORK/libplacebo" \
                --prefix="$PREFIX_WIN" --libdir=lib --buildtype=release --default-library=shared \
                $DEPS_MESON_CROSS \
                -Dc_args="$DEPS_DEBUG_CFLAGS -I$PREFIX_WIN/include" \
                -Dcpp_args="$DEPS_DEBUG_CFLAGS -I$PREFIX_WIN/include -I$WORK_WIN/fast_float/include" \
                -Dc_link_args="$DEPS_LDFLAGS -L$PREFIX_WIN/lib" \
                -Dcpp_link_args="$DEPS_LDFLAGS -L$PREFIX_WIN/lib" \
                -Dd3d11=enabled -Dopengl=enabled -Dgl-proc-addr=disabled -Dvulkan=disabled \
                -Dshaderc=enabled -Dglslang=disabled -Dlcms=enabled \
                -Ddovi=enabled -Dlibdovi=enabled -Dunwind=disabled \
                -Ddemos=false -Dtests=false > "$WORK/libplacebo.log" 2>&1 \
                && ninja -C "$WORK/libplacebo/build-$TARGET" -j"$JOBS" >> "$WORK/libplacebo.log" 2>&1 \
                && ninja -C "$WORK/libplacebo/build-$TARGET" install >> "$WORK/libplacebo.log" 2>&1 \
                || { tail -40 "$WORK/libplacebo.log" >&2; return 1; }
            ;;

        *)
            die "未知依赖: $name"
            ;;
    esac
    normalize_pc_files
    echo "[built] $name ($TARGET)"
}

if [ $# -eq 0 ]; then
    set -- zlib win-iconv openssl dav1d libxml2 libvpx uavs3d xevd libaribcaption \
           freetype harfbuzz libunibreak lcms2 fribidi libass uchardet \
           shaderc spirv-cross libdovi libplacebo
fi
for n in "$@"; do
    build_one "$n"
done
