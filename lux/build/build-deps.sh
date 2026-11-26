#!/usr/bin/env bash
# 构建 libmpv / FFmpeg 的第三方依赖(F2-2、P1 D4)。源码来自 lux/.build/deps/src(先跑 fetch-deps.sh 校验)。
# 用法: ./lux/build/build-deps.sh <macos-arm64|ios-arm64|ios-sim-arm64|android-arm64|android-armv7a> [库名 ...]
# 产物:lux/.build/deps/<target>/install(静态库 .a 与动态库 .so/.dylib 分开装,不混用)。
# 许可:动态的只有 fribidi(LGPL-2.1+)、uchardet(LGPL-2.1+ 选择)、shaderc 与 libplacebo;
#       其余为静态并入 libmpv/libplacebo。
#       Android 下动态库的文件名与 SONAME 一律是无版本号的 lib<name>.so —— APK 按文件名打包,
#       DT_NEEDED 必须与打包后的文件名完全一致(见各分支里的 -soname 与 meson/cmake 定点补丁)。
# dav1d(BSD-2-Clause)是 FFmpeg 的 libdav1d 解码器依赖,静态并入 libavcodec.a,不单独出 framework。
set -euo pipefail
REPO="$(cd "$(dirname "$0")/../.." && pwd)"

# 某些 CI/沙箱会设置不完整的 GIT_CONFIG_COUNT(有 COUNT 没有 KEY_0),git 连配置都解析不了。
# 调用 git 之前先清掉(与 make-release-package.sh 的处理一致)。
if [ -n "${GIT_CONFIG_COUNT:-}" ] && { [ -z "${GIT_CONFIG_KEY_0:-}" ] || [ -z "${GIT_CONFIG_VALUE_0:-}" ]; }; then
  unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0
fi

# 主检出(git worktree list 的第一条工作树)。本 worktree 的缓存不全时从这里只读回退;
# 主检出就是自己(普通检出)时置空,表示没有可回退的地方;非 git 目录或 git 不可用时也置空。
MAIN_WORKTREE="$(git -C "$REPO" worktree list --porcelain 2>/dev/null |
  awk '/^worktree / { print substr($0, 10); exit }')" || MAIN_WORKTREE=""
if [ -z "$MAIN_WORKTREE" ] || [ "$MAIN_WORKTREE" = "$REPO" ]; then
  MAIN_WORKTREE=""
fi

# 依赖源码目录:
#   * LUX_DEPS_SRC 显式指定时必须是一个存在的目录,否则立即失败(不静默回退到主检出);
#   * 未显式指定时用本 worktree 的 lux/.build/deps/src,单个归档缺失再由 archive_path 按
#     「文件粒度」只读回退主检出 —— 只 fetch 了部分依赖的 worktree 也能构建,且不会把两个
#     目录的归档混着用(每个归档要么本地要么主检出,不会各取一半拼起来)。
SRC="${LUX_DEPS_SRC:-$REPO/lux/.build/deps/src}"
if [ -n "${LUX_DEPS_SRC:-}" ] && [ ! -d "$SRC" ]; then
  echo "build-deps.sh: LUX_DEPS_SRC=$LUX_DEPS_SRC 不存在(显式指定的缓存目录必须存在,不会回退)" >&2
  exit 1
fi
SRC_FALLBACK=""
if [ -z "${LUX_DEPS_SRC:-}" ] && [ -n "$MAIN_WORKTREE" ] && [ -d "$MAIN_WORKTREE/lux/.build/deps/src" ]; then
  SRC_FALLBACK="$MAIN_WORKTREE/lux/.build/deps/src"
fi
# pydeps(glad2)是一个整体 Python 包目录,按目录粒度回退;显式指定同样必须存在。
PYDEPS="${LUX_DEPS_PYDEPS:-$REPO/lux/.build/deps/pydeps}"
if [ -n "${LUX_DEPS_PYDEPS:-}" ] && [ ! -d "$PYDEPS" ]; then
  echo "build-deps.sh: LUX_DEPS_PYDEPS=$LUX_DEPS_PYDEPS 不存在(显式指定的 pydeps 目录必须存在,不会回退)" >&2
  exit 1
fi
if [ -z "${LUX_DEPS_PYDEPS:-}" ] && [ ! -d "$PYDEPS" ] && [ -n "$MAIN_WORKTREE" ] &&
   [ -d "$MAIN_WORKTREE/lux/.build/deps/pydeps" ]; then
  PYDEPS="$MAIN_WORKTREE/lux/.build/deps/pydeps"
fi

# deps.lock 的解析 / sha256 工具(fetch-deps.sh 与 check-deps-lock.sh 也用这一份)。
. "$REPO/lux/build/deps-lock-common.sh"
LOCK="$REPO/lux/config/deps.lock"
TARGET="${1:?target required}"; shift
. "$REPO/lux/config/deps-target.sh"
deps_target_setup "$TARGET"          # 设置 SDK/CC/CFLAGS/PREFIX/MESON 交叉文件等
PREFIX="$DEPS_PREFIX"
WORK="$REPO/lux/.build/deps/$TARGET/work"
mkdir -p "$WORK" "$PREFIX"
export PKG_CONFIG_LIBDIR="$PREFIX/lib/pkgconfig:$PREFIX/share/pkgconfig"
export PKG_CONFIG_PATH=""
export CC="$DEPS_CC" CXX="$DEPS_CXX" AR="$DEPS_AR" RANLIB="$DEPS_RANLIB"
# libplacebo 的 glad 生成器(glad2 2.0.8,PyPI),装在项目内的 pydeps 目录。
# 安装方式见 lux/build/install-glad.sh:--require-hashes + lux/config/requirements-glad.txt。
export PYTHONPATH="$PYDEPS${PYTHONPATH:+:$PYTHONPATH}"
# P2 出口:分发的 framework 要有带 DWARF 的 dSYM,所以所有依赖都以 -g 构建。
# buildtype 仍是 release、优化仍是 -O2:只多出调试信息,不改变代码生成。
# 注意 meson 不读 CFLAGS/CXXFLAGS 环境变量——交叉文件里的 [built-in options] 只是默认值,
# 命令行的 -Dc_args/-Dcpp_args 会整体替换它,因此给 meson 传参时要带上 DEPS_CFLAGS
# 全量再追加 -g(见 meson_build、fribidi 与 libplacebo)。
DEPS_DEBUG_CFLAGS="$DEPS_CFLAGS -g"
export CFLAGS="$DEPS_DEBUG_CFLAGS" CXXFLAGS="$DEPS_DEBUG_CFLAGS" LDFLAGS="$DEPS_LDFLAGS"
# macOS 用 sysctl;Linux 等宿主回退 nproc;都没有给 4(meson/autotools 交叉构建不依赖精确值)。
JOBS=$(sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null || echo 4)
# 归档名(basename) -> deps.lock 里的锁定 sha256;deps.lock 里没有该归档时返回 1。
# 用「当前分支」的 lux/config/deps.lock 查,避免 worktree/主检出的 deps.lock 版本不同
# 时把旧字节当成新依赖用。
deps_lock_sha_for() { # $1 archive basename
  local name version sha url rest base
  while read -r name version sha url rest || [ -n "${name:-}" ]; do
    case "${name:-}" in ''|\#*) continue ;; esac
    [ -n "${url:-}" ] || continue
    base="${url##*/}"
    if [ "$base" = "$1" ]; then printf '%s\n' "$sha"; return 0; fi
  done < "$LOCK"
  return 1
}

# 归档名 -> 实际路径。本 worktree 的 src 里没有这个文件时,按文件粒度只读回退主检出
# (LUX_DEPS_SRC 显式指定时不回退,见上面的检查)。
archive_path() { # $1 archive basename
  local name=$1 path="$SRC/$1"
  if [ -f "$path" ]; then printf '%s\n' "$path"; return 0; fi
  if [ -n "$SRC_FALLBACK" ] && [ -f "$SRC_FALLBACK/$name" ]; then
    printf '%s\n' "$SRC_FALLBACK/$name"; return 0
  fi
  {
    echo "build-deps.sh: 缺少依赖源码归档 $path"
    [ -n "$SRC_FALLBACK" ] && echo "  主检出的 $SRC_FALLBACK/ 里也没有 $name"
    echo "  先跑 ./lux/build/fetch-deps.sh(或用 LUX_DEPS_SRC 指向已有缓存的目录)"
  } >&2
  return 1
}

# 归档名 -> 路径,且已按当前分支 deps.lock 校验过 sha256。任何解包都必须先过这一关:
# 回退读主检出或缓存被换掉时,字节不符要立即停下,而不是把错的源码编进产物。
checked_archive() { # $1 archive basename
  local path want got
  path="$(archive_path "$1")" || return 1
  if ! want="$(deps_lock_sha_for "$1")"; then
    echo "build-deps.sh: deps.lock 里没有 $1 的条目,拒绝解包 $path" >&2
    return 1
  fi
  got="$(deps_lock_sha256 "$path")"
  if [ "$got" != "$want" ]; then
    echo "build-deps.sh: $path 的 sha256 与 deps.lock 不符,拒绝解包" >&2
    echo "  deps.lock: $want" >&2
    echo "  实际:      $got" >&2
    return 1
  fi
  printf '%s\n' "$path"
}

extract() { # $1 archive basename $2 work dir name
  local archive
  archive="$(checked_archive "$1")" || return 1
  rm -rf "$WORK/$2"; mkdir -p "$WORK"
  tar -C "$WORK" -xf "$archive"
  local top; top=$(tar -tf "$archive" | head -1 | cut -d/ -f1)
  mv "$WORK/$top" "$WORK/$2"
}
meson_build() { # $1 name $2 srcdir [extra meson args...]
  local name=$1 dir=$2; shift 2
  rm -rf "$dir/build-$TARGET"
  meson setup "$dir/build-$TARGET" "$dir" --prefix="$PREFIX" --buildtype=release \
    --default-library=static $DEPS_MESON_CROSS \
    -Dc_args="$DEPS_DEBUG_CFLAGS" -Dcpp_args="$DEPS_DEBUG_CFLAGS" "$@" > "$WORK/$name.log" 2>&1 || { tail -40 "$WORK/$name.log"; return 1; }
  ninja -C "$dir/build-$TARGET" -j"$JOBS" >> "$WORK/$name.log" 2>&1 && ninja -C "$dir/build-$TARGET" install >> "$WORK/$name.log" 2>&1
}
want() { [ $# -eq 0 ] || { for w in "$WANT"; do :; done; }; }
# 对已解包的源码做定点替换。没命中就直接失败:上游换了写法时宁可停下来,
# 也不要静默生成带版本号的 SONAME(Android 上 DT_NEEDED 必须等于打包文件名)。
drop_text() { # $1 file $2 old $3 new
  python3 -I -c 'import sys,pathlib; p=pathlib.Path(sys.argv[1]); s=p.read_text(); old=sys.argv[2]; assert old in s, "未找到待替换文本: "+repr(old); p.write_text(s.replace(old, sys.argv[3], 1))' "$1" "$2" "$3"
}
replace_all_text() { # $1 file $2 old $3 new
  python3 -I -c 'import sys,pathlib; p=pathlib.Path(sys.argv[1]); s=p.read_text(); old=sys.argv[2]; assert old in s, "未找到待替换文本: "+repr(old); p.write_text(s.replace(old, sys.argv[3]))' "$1" "$2" "$3"
}
drop_text_re() { # $1 file $2 python 正则(整段删除)
  python3 -I -c 'import re,sys,pathlib; p=pathlib.Path(sys.argv[1]); s=p.read_text(); new=re.sub(sys.argv[2], "", s, count=1); assert new != s, "正则未命中: "+sys.argv[2]; p.write_text(new)' "$1" "$2"
}
# Vulkan 头文件版本 -> pkg-config 的 Version(1.4.357)。libplacebo 用
# cc.has_header_symbol 检查 VK_VERSION_1_4,所以必须用锁定的 Vulkan-Headers 而不是 NDK 自带的
# (r27 的 vulkan_core.h 只到 1.3)。
vk_pc_version() { # $1 vulkan_core.h
  local v patch
  v="$(sed -n 's/^#define VK_HEADER_VERSION_COMPLETE VK_MAKE_API_VERSION([^,]*, *\([0-9][0-9]*\), *\([0-9][0-9]*\),.*/\1.\2/p' "$1" | head -1)"
  patch="$(sed -n 's/^#define VK_HEADER_VERSION \([0-9][0-9]*\).*/\1/p' "$1" | head -1)"
  if [ -n "$v" ] && [ -n "$patch" ]; then
    printf '%s.%s\n' "$v" "$patch"
  elif [ -n "$patch" ]; then
    printf '1.0.%s\n' "$patch"
  else
    echo "deps-target: 无法从 $1 读出 Vulkan 版本" >&2
    return 1
  fi
}
# Android 运行时依赖:NDK 的 libc++_shared.so 必须随 APK 一起打包(libplacebo / libshaderc /
# libuchardet 都动态链接它)。放到 $PREFIX/runtime/ 而不是 $PREFIX/lib/:后者是 -L 搜索路径,
# 把 C++ 运行时放在那里容易被下游当成普通依赖链进别的库,打包脚本也不好区分「系统库」与
# 「要进 APK 的库」。清单写进 $PREFIX/ANDROID-RUNTIME-DEPS.txt,供后续打包脚本直接读。
install_android_runtime() {
  local dest="$PREFIX/runtime"
  mkdir -p "$dest"
  cp -f "$DEPS_ANDROID_CPP_SHARED" "$dest/libc++_shared.so"
  chmod 755 "$dest/libc++_shared.so"
  cat > "$PREFIX/ANDROID-RUNTIME-DEPS.txt" <<EOF
# Android 运行时依赖清单(build-deps.sh 生成,勿手改)
# 目标: $TARGET ($DEPS_ANDROID_ABI, API $DEPS_ANDROID_API)
# 需要随 APK 的 jniLibs 一起打包的 NDK 运行时库。格式: <库名> <相对本目录(install/)的路径>
libc++_shared.so runtime/libc++_shared.so
# 以下由 Android 系统镜像提供(libvulkan 自 API 24 起),无需打包:
# libc.so libm.so libdl.so liblog.so libvulkan.so
EOF
  echo "[runtime] libc++_shared.so -> $dest/libc++_shared.so"
}
if [ "$DEPS_IS_ANDROID" = yes ]; then
  install_android_runtime
fi

build_one() {
  local name=$1
  case "$name" in
    freetype)
      extract freetype-2.15.0.tar.xz freetype
      # hvf=disabled:freetype 的 hvf 模块会在 Apple 平台自动探测 /usr/lib/libhvf.dylib,并把 -lhvf 写进 freetype2.pc,
      # 经 libmpv 变成对 Hypervisor 私有库的链接依赖(非 SDK 库,App 审核风险)。字体栅格化不需要它。
      meson_build freetype "$WORK/freetype" -Dharfbuzz=disabled -Dpng=disabled -Dzlib=disabled -Dbzip2=disabled -Dbrotli=disabled -Dtests=disabled -Dhvf=disabled ;;
    harfbuzz)
      extract harfbuzz-15.0.0.tar.xz harfbuzz
      # Android 没有 CoreText(系统字体发现由宿主/字体提供方负责),必须显式关掉;
      # Apple 目标保持 coretext=enabled。交叉构建下 meson 不猜平台,显式写更稳。
      local hb_coretext=enabled
      [ "$DEPS_IS_ANDROID" = yes ] && hb_coretext=disabled
      meson_build harfbuzz "$WORK/harfbuzz" -Dfreetype=enabled -Dglib=disabled -Dgobject=disabled -Dicu=disabled -Dcairo=disabled -Dtests=disabled -Ddocs=disabled -Dcoretext=$hb_coretext ;;
    fribidi)
      extract fribidi-1.0.17.tar.xz fribidi
      local fri_extra=""
      if [ "$DEPS_IS_ANDROID" = yes ]; then
        # Android 按文件名打包 .so:文件名与 SONAME 都必须是无版本号的 libfribidi.so。
        # meson 的 version/soversion 会把两者都变成 libfribidi.so.0(并写 DT_NEEDED=libfribidi.so.0),
        # 所以这里去掉 meson 的版本号声明,再用链接参数显式写 -soname(否则 lld 不写 DT_SONAME)。
        drop_text "$WORK/fribidi/lib/meson.build" "  version: libversion,
  soversion: soversion,
" ""
        fri_extra="-Dc_link_args=$DEPS_LDFLAGS -Wl,-soname,libfribidi.so"
      fi
      rm -rf "$WORK/fribidi/build-$TARGET"
      meson setup "$WORK/fribidi/build-$TARGET" "$WORK/fribidi" --prefix="$PREFIX" --buildtype=release \
        --default-library=shared $DEPS_MESON_CROSS \
        -Dc_args="$DEPS_DEBUG_CFLAGS" -Dcpp_args="$DEPS_DEBUG_CFLAGS" \
        -Ddocs=false -Dtests=false -Dbin=false ${fri_extra:+"$fri_extra"} > "$WORK/fribidi.log" 2>&1
      ninja -C "$WORK/fribidi/build-$TARGET" -j"$JOBS" >> "$WORK/fribidi.log" 2>&1
      ninja -C "$WORK/fribidi/build-$TARGET" install >> "$WORK/fribidi.log" 2>&1 ;;
    libunibreak)
      extract libunibreak-8.0.tar.gz libunibreak
      ( cd "$WORK/libunibreak" && ./configure --host="$DEPS_HOST" --prefix="$PREFIX" --enable-static --disable-shared > "$WORK/libunibreak.log" 2>&1 \
        && make -j"$JOBS" >> "$WORK/libunibreak.log" 2>&1 && make install >> "$WORK/libunibreak.log" 2>&1 ) ;;
    lcms2)
      extract lcms2-2.19.1.tar.gz lcms2
      ( cd "$WORK/lcms2" && ./configure --host="$DEPS_HOST" --prefix="$PREFIX" --enable-static --disable-shared --without-jpeg --without-tiff --without-zlib > "$WORK/lcms2.log" 2>&1 \
        && make -j"$JOBS" >> "$WORK/lcms2.log" 2>&1 && make install >> "$WORK/lcms2.log" 2>&1 ) ;;
    libass)
      extract libass-0.17.5.tar.xz libass
      ( cd "$WORK/libass" && ./configure --host="$DEPS_HOST" --prefix="$PREFIX" --enable-static --disable-shared --disable-fontconfig --disable-require-system-font-provider --disable-test > "$WORK/libass.log" 2>&1 \
        && make -j"$JOBS" >> "$WORK/libass.log" 2>&1 && make install >> "$WORK/libass.log" 2>&1 ) ;;
    shaderc)
      # 静态 shaderc_combined(Apache-2.0)。依赖 glslang / SPIRV-Tools / SPIRV-Headers,按 shaderc DEPS 的提交钉死。
      # Android 另外出共享 libshaderc.so(见下),供 libplacebo / libavfilter 动态链接。
      extract v2025.5.tar.gz shaderc
      mkdir -p "$WORK/shaderc/third_party"
      rm -rf "$WORK/shaderc/third_party/glslang" "$WORK/shaderc/third_party/spirv-tools"
      extract_into() { # $1 archive $2 dest
        local tmp="$WORK/.unpack-$$" archive
        archive="$(checked_archive "$1")" || return 1
        rm -rf "$tmp"; mkdir -p "$tmp"
        tar -C "$tmp" -xf "$archive"
        rm -rf "$2"; mv "$tmp"/* "$2"; rm -rf "$tmp"
      }
      extract_into 7a47e2531cb334982b2a2dd8513dca0a3de4373d.tar.gz "$WORK/shaderc/third_party/glslang"
      extract_into 262bdab48146c937467f826699a40da0fdfc0f1a.tar.gz "$WORK/shaderc/third_party/spirv-tools"
      extract_into b824a462d4256d720bebb40e78b9eb8f78bbb305.tar.gz "$WORK/shaderc/third_party/spirv-tools/external/spirv-headers"
      mkdir -p "$WORK/shaderc/third_party/glslang/External" "$WORK/shaderc/third_party/spirv-tools/external"
      ln -sfn ../../spirv-tools "$WORK/shaderc/third_party/glslang/External/spirv-tools"
      rm -rf "$WORK/shaderc/build-$TARGET"
      if [ "$DEPS_IS_ANDROID" = yes ]; then
        # 共享库按 libshaderc.so 安装:CMake 会把 SO-NAME 直接写成目标的输出文件名
        # (默认 libshaderc_shared.so,而且它还带 SOVERSION 1 → libshaderc_shared.so.1),
        # 这样 libplacebo / libavfilter 的 DT_NEEDED 就会是 libshaderc_shared.so。
        # 把目标的 OUTPUT_NAME 改成 shaderc、去掉 SOVERSION,产物与 SONAME 就都是 libshaderc.so;
        # 链接参数里再显式写一次 -soname(与 CMake 生成的一致,顺序上不会被覆盖成别的名字)。
        drop_text "$WORK/shaderc/libshaderc/CMakeLists.txt" \
          "set_target_properties(shaderc_shared PROPERTIES SOVERSION 1)" \
          "set_target_properties(shaderc_shared PROPERTIES OUTPUT_NAME shaderc)"
        cmake -S "$WORK/shaderc" -B "$WORK/shaderc/build-$TARGET" -DCMAKE_INSTALL_PREFIX="$PREFIX" \
          -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
          -DCMAKE_C_FLAGS="$DEPS_CFLAGS -g" -DCMAKE_CXX_FLAGS="$DEPS_CFLAGS -g" \
          -DSHADERC_SKIP_TESTS=ON -DSHADERC_SKIP_EXAMPLES=ON -DENABLE_GLSLANG_BINARIES=OFF \
          $DEPS_CMAKE_SYSTEM \
          -DCMAKE_SHARED_LINKER_FLAGS="$DEPS_LDFLAGS -Wl,-soname,libshaderc.so" \
          -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
          -DCMAKE_POSITION_INDEPENDENT_CODE=ON > "$WORK/shaderc.log" 2>&1 \
          || { tail -30 "$WORK/shaderc.log" >&2; return 1; }
      else
        cmake -S "$WORK/shaderc" -B "$WORK/shaderc/build-$TARGET" -DCMAKE_INSTALL_PREFIX="$PREFIX" \
          -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
          -DCMAKE_C_FLAGS="-g" -DCMAKE_CXX_FLAGS="-g" \
          -DSHADERC_SKIP_TESTS=ON -DSHADERC_SKIP_EXAMPLES=ON -DENABLE_GLSLANG_BINARIES=OFF \
          -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_SYSROOT="$DEPS_SDK" $DEPS_CMAKE_SYSTEM \
          -DCMAKE_OSX_DEPLOYMENT_TARGET="${DEPS_MIN_VERSION:-14.0}" -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
          -DCMAKE_POSITION_INDEPENDENT_CODE=ON > "$WORK/shaderc.log" 2>&1 \
          || { tail -30 "$WORK/shaderc.log" >&2; return 1; }
      fi
      cmake --build "$WORK/shaderc/build-$TARGET" --target shaderc_combined -j"$JOBS" >> "$WORK/shaderc.log" 2>&1 \
        || { tail -30 "$WORK/shaderc.log" >&2; return 1; }
      cp "$WORK/shaderc/build-$TARGET/libshaderc_combined.a" "$PREFIX/lib/" 2>/dev/null \
        || find "$WORK/shaderc/build-$TARGET" -name 'libshaderc_combined.a' -exec cp {} "$PREFIX/lib/" \;
      # B+:shaderc_shared 是唯一会导出 shaderc_* C API 的产物。
      # 直接拿 shaderc_combined.a 链 dylib 时符号是 private external,导不出去。
      cmake --build "$WORK/shaderc/build-$TARGET" --target shaderc_shared -j"$JOBS" >> "$WORK/shaderc.log" 2>&1 \
        || { tail -30 "$WORK/shaderc.log" >&2; return 1; }
      local shaderc_desc="shaderc (shared dylib, Apache-2.0)" shaderc_libs="-lshaderc -lc++"
      if [ "$DEPS_IS_ANDROID" = yes ]; then
        SHARED_LIB=$(find "$WORK/shaderc/build-$TARGET" -name 'libshaderc.so' -type f | head -1)
        [ -n "$SHARED_LIB" ] || { echo "libshaderc.so not produced" >&2; return 1; }
        cp "$SHARED_LIB" "$PREFIX/lib/libshaderc.so"
        # libc++ 由 NDK 的 clang++ 自动带入(-DANDROID_STL=c++_shared),.pc 里不必再写。
        shaderc_desc="shaderc (shared, Apache-2.0)"
        shaderc_libs="-lshaderc"
      else
        SHARED_LIB=$(find "$WORK/shaderc/build-$TARGET" -name 'libshaderc_shared*.dylib' -not -name 'libshaderc_shared.dylib' | sort | head -1)
        [ -n "$SHARED_LIB" ] || { echo "libshaderc_shared dylib not produced" >&2; return 1; }
        cp "$SHARED_LIB" "$PREFIX/lib/libshaderc.dylib"
        install_name_tool -id "@rpath/Libshaderc.framework/Libshaderc" "$PREFIX/lib/libshaderc.dylib"
      fi
      mkdir -p "$PREFIX/include"; cp -R "$WORK/shaderc/libshaderc/include/shaderc" "$PREFIX/include/"
      mkdir -p "$PREFIX/lib/pkgconfig"
      cat > "$PREFIX/lib/pkgconfig/shaderc.pc" <<PC
prefix=$PREFIX
includedir=\${prefix}/include
libdir=\${prefix}/lib
Name: shaderc
Description: $shaderc_desc
Version: 2025.5
Cflags: -I\${includedir}
Libs: -L\${libdir} $shaderc_libs
PC
      ;;
    libplacebo)
      # 动态库(LGPL-2.1+)。Apple:B+ 的 MoltenVK 与 shaderc 都走共享 dylib
      # (vulkan.pc / shaderc.pc 提供),libplacebo 不再把两者静态吞进自己。
      # Android:Vulkan 由系统 NDK 提供(libvulkan.so),libplacebo 直接链接 -lvulkan。
      extract libplacebo-v7.360.1.tar.gz libplacebo
      # glad 头文件已入库(vendor/glad-2.0.8,见其 README.md)。替换 glad 的构建期生成步骤,
      # 只保留它提供的 glad_dep;加载函数由宿主通过 get_proc_address 提供,因此关闭内置加载器。
      cp -R "$REPO/lux/vendor/glad-2.0.8/include/glad" "$WORK/libplacebo/src/opengl/include/"
      printf "%s\n" "glad_dep = declare_dependency(include_directories: include_directories('..'))" > "$WORK/libplacebo/src/opengl/include/glad/meson.build"
      # vk.xml 来自锁定的 Vulkan-Headers 归档(与 MoltenVK 同一提交),用于生成 Vulkan 辅助代码
      local vk_archive
      vk_archive="$(checked_archive e3b1eec08173d6b825cd3ac88c885a63b621504a.tar.gz)" || return 1
      rm -rf "$WORK/vulkan-headers"; mkdir -p "$WORK/vulkan-headers"
      tar -C "$WORK/vulkan-headers" -xzf "$vk_archive"
      VK_XML="$(find "$WORK/vulkan-headers" -path '*/registry/vk.xml' | head -1)"
      [ -n "$VK_XML" ] || { echo "vk.xml not found in Vulkan-Headers archive" >&2; return 1; }
      local lpl_addr=disabled lpl_soname=""
      if [ "$DEPS_IS_ANDROID" = yes ]; then
        # 头文件用锁定的 Vulkan-Headers:NDK r27 自带的 vulkan_core.h 只到 1.3,而 libplacebo
        # 要求 VK_VERSION_1_4;运行时的 loader 仍是系统 libvulkan.so(API 26 起可用)。
        # 装进 $PREFIX/include 并写 vulkan.pc,libplacebo 的 dependency('vulkan') 就能找到。
        local vk_core_h vk_version vk_stub vk_inc
        vk_core_h="$(find "$WORK/vulkan-headers" -path '*/include/vulkan/vulkan_core.h' | head -1)"
        [ -n "$vk_core_h" ] || { echo "vulkan_core.h not found in Vulkan-Headers archive" >&2; return 1; }
        vk_version="$(vk_pc_version "$vk_core_h")" || return 1
        vk_stub="$("$DEPS_CC" -print-file-name=libvulkan.so)"
        # vulkan/vulkan_core.h 还会 #include "vk_video/..."(视频编解码结构体),两个目录都要装。
        vk_inc="$(dirname "$(dirname "$vk_core_h")")"
        mkdir -p "$PREFIX/include" "$PREFIX/lib/pkgconfig"
        rm -rf "$PREFIX/include/vulkan" "$PREFIX/include/vk_video"
        cp -R "$vk_inc/vulkan" "$vk_inc/vk_video" "$PREFIX/include/"
        local vk_libs="-lvulkan"
        case "$vk_stub" in
          /*) [ -f "$vk_stub" ] && vk_libs="-L$(dirname "$vk_stub") -lvulkan" ;;
        esac
        cat > "$PREFIX/lib/pkgconfig/vulkan.pc" <<PC
prefix=$PREFIX
Name: Vulkan
Description: Android NDK Vulkan loader (headers from the locked Vulkan-Headers)
Version: $vk_version
Cflags: -I\${prefix}/include
Libs: $vk_libs
PC
        # Android 按文件名打包 .so:libplacebo 的 SONAME 必须是无版本号的 libplacebo.so,
        # 否则 libmpv.so 的 DT_NEEDED 会写成 libplacebo.so.360。去掉 meson 的 soversion,
        # 再用链接参数写 SONAME。
        drop_text "$WORK/libplacebo/src/meson.build" "  soversion: apiver,
" ""
        # vk-proc-addr=enabled:直接链 libvulkan.so 的 vkGetInstanceProcAddr,
        # mpv 的 context_android.c 用 pl_vk_inst_create 初始化 Android Vulkan,不必宿主注入函数指针。
        lpl_addr=enabled
        lpl_soname=" -Wl,-soname,libplacebo.so"
      fi
      # 链接参数取自 vulkan.pc(Apple: MoltenVK 静态并入;Android: -lvulkan)。
      LINK_VULKAN="$(PKG_CONFIG_LIBDIR="$PREFIX/lib/pkgconfig" pkg-config --libs vulkan)"
      [ -n "$LINK_VULKAN" ] || { echo "vulkan.pc not found in $PREFIX" >&2; return 1; }
      # fast_float(header-only,MIT/Apache-2.0)为 libplacebo 的 3rdparty 子模块;按锁定的 v8.0.2 归档解开并加入 include 路径
      local ff_archive
      ff_archive="$(checked_archive v8.0.2.tar.gz)" || return 1
      rm -rf "$WORK/fast_float"; mkdir -p "$WORK/fast_float"
      tar -C "$WORK/fast_float" -xzf "$ff_archive" --strip-components=1
      rm -rf "$WORK/libplacebo/build-$TARGET"
      # iOS/macOS 的 clang 原生提供 C11 原子操作(compiler-rt),Apple 的 SDK 没有 libatomic;
      # libplacebo 的 cc.links 探测在 iOS 交叉链接下失败,会误加 find_library('atomic')。这里去掉该探测。
      # Android:保留探测,armv7a 上 clang 的 compiler-rt 提供 __atomic_* 时它会正确判定不需要 -latomic。
      case "$TARGET" in ios-*) python3 -I -c "import sys,pathlib; p=pathlib.Path(sys.argv[1]); s=p.read_text(); p.write_text(s.replace(\"if not cc.links(atomic_test)\", \"if false\"))" "$WORK/libplacebo/src/meson.build" ;; esac
      # -Ddovi=enabled 编译 DV reshaping shader(PL_HAVE_DOVI);-Dlibdovi=enabled
      # 静态并入 MIT 许可的 libdovi(dovi.pc),启用原始 RPU / Profile 7 L1 动态亮度解析(PL_HAVE_LIBDOVI)。
      meson setup "$WORK/libplacebo/build-$TARGET" "$WORK/libplacebo" --prefix="$PREFIX" --buildtype=release \
        --default-library=shared $DEPS_MESON_CROSS \
        -Dc_args="$DEPS_DEBUG_CFLAGS" \
        -Dcpp_args="$DEPS_DEBUG_CFLAGS -I$WORK/fast_float/include" \
        -Dc_link_args="$DEPS_LDFLAGS $LINK_VULKAN$lpl_soname" -Dcpp_link_args="$DEPS_LDFLAGS $LINK_VULKAN$lpl_soname" \
        -Dvulkan=enabled -Dvk-proc-addr=$lpl_addr -Dopengl=enabled -Dgl-proc-addr=disabled -Dvulkan-registry="$VK_XML" -Dshaderc=enabled -Dglslang=disabled \
        -Dlcms=enabled -Ddovi=enabled -Dlibdovi=enabled -Dunwind=disabled -Dd3d11=disabled \
        -Ddemos=false -Dtests=false > "$WORK/libplacebo.log" 2>&1 || { tail -40 "$WORK/libplacebo.log" >&2; return 1; }
      ninja -C "$WORK/libplacebo/build-$TARGET" -j"$JOBS" >> "$WORK/libplacebo.log" 2>&1 \
        && ninja -C "$WORK/libplacebo/build-$TARGET" install >> "$WORK/libplacebo.log" 2>&1 || { tail -40 "$WORK/libplacebo.log" >&2; return 1; } ;;
    dav1d)
      # AV1 软解(BSD-2-Clause)。FFmpeg 的 libdav1d 解码器在 configure 期用 pkg-config 找它,
      # 链接期静态并入 libavcodec.a。tools/tests/examples 一律不构建;xxhash 只是工具的
      # 校验和依赖,显式关掉,避免探测到 Homebrew 的 libxxhash 而把外部库带进来。
      extract dav1d-1.5.4.tar.xz dav1d
      meson_build dav1d "$WORK/dav1d" -Denable_tools=false -Denable_tests=false \
        -Denable_examples=false -Denable_docs=false -Dxxhash_muxer=disabled ;;
    zlib)
      # zlib(zlib 许可,非 copyleft)。只出静态 libz.a:FFmpeg 的 tscc 解码器经
      # inflate_wrapper 需要它(zlib 1.4,见 lux/config/deps.lock)。minizip / 示例 /
      # 测试一律不构建。
      extract zlib-1.4.tar.gz zlib
      # zlib 的 configure 在 Darwin 宿主上把 AR 固定成 Apple libtool(ARFLAGS=-o);
      # libtool 只认 mach-o,遇到 Android 的 ELF .o 会逐个告警跳过,留下一个空的 libz.a。
      # Android 下用 make 命令行覆盖成 NDK 的 llvm-ar(Apple 目标保持原样)。
      local zlib_ar=""
      [ "$DEPS_IS_ANDROID" = yes ] && zlib_ar="AR=$DEPS_AR ARFLAGS=rcs"
      ( cd "$WORK/zlib" && \
        CC="$DEPS_CC" CFLAGS="$DEPS_CFLAGS" LDFLAGS="$DEPS_LDFLAGS" \
        AR="$DEPS_AR" RANLIB="$DEPS_RANLIB" \
        ./configure --prefix="$PREFIX" --static > "$WORK/zlib.log" 2>&1 \
        && make ${zlib_ar:+$zlib_ar} -j"$JOBS" >> "$WORK/zlib.log" 2>&1 \
        && make ${zlib_ar:+$zlib_ar} install >> "$WORK/zlib.log" 2>&1 ) \
        || { tail -30 "$WORK/zlib.log" >&2; return 1; } ;;
    openssl)
      # OpenSSL 3.5 LTS(Apache-2.0)。D3 的 TLS 后端:Secure Transport 只到 TLS 1.2,
      # 连不上只支持 TLS 1.3 的服务端(见 lux/docs/tls-13-probe.md)。
      # 静态(no-shared / no-module)+ 不构建测试/文档;apps 保留,测试用其中的 s_server。
      extract openssl-3.5.9.tar.gz openssl
      local ossl_target ossl_flags ossl_android=""
      case "$TARGET" in
        macos-arm64)   ossl_target=darwin64-arm64-cc
                       ossl_flags="-mmacosx-version-min=${DEPS_MIN_VERSION}" ;;
        ios-arm64)     ossl_target=ios64-xcrun
                       ossl_flags="-miphoneos-version-min=${DEPS_MIN_VERSION} -isysroot $DEPS_SDK" ;;
        ios-sim-arm64) ossl_target=iossimulator-xcrun
                       # Configure 会把不认识的裸词当成第二个 target("-arch arm64" 会被拆开),
                       # 所以 -arch 由已导出的 CFLAGS(DEPS_CFLAGS)带入,这里只补 SDK/最低版本。
                       ossl_flags="-mios-simulator-version-min=${DEPS_MIN_VERSION} -isysroot $DEPS_SDK" ;;
        android-arm64|android-armv7a)
                       # OpenSSL 自带 android 目标:自己按 $ANDROID_NDK_ROOT 找 NDK,并接管
                       # CC/AR/RANLIB(必须是 PATH 上的、位于 NDK prebuilt 目录里的 clang)。
                       # 32 位用 android-arm(armv7-a + NEON,float ABI 由 DEPS_CFLAGS 的 softfp 定)。
                       case "$TARGET" in
                         android-arm64)  ossl_target=android-arm64 ;;
                         android-armv7a) ossl_target=android-arm ;;
                       esac
                       # API 级别靠 Configure 的 -D(进 CPPDEFINES)传入:15-android.conf 从
                       # $useradd{CPPDEFINES} 里读 __ANDROID_API__ 来决定 <triple><api>-clang。
                       ossl_flags="-D__ANDROID_API__=$DEPS_ANDROID_API"
                       ossl_android=yes ;;
      esac
      ( cd "$WORK/openssl" \
        && if [ -n "$ossl_android" ]; then
             export ANDROID_NDK_ROOT="$DEPS_ANDROID_NDK"
             export PATH="$DEPS_ANDROID_TOOLCHAIN/bin:$PATH"
           fi \
        && ./Configure "$ossl_target" no-shared no-module no-tests no-docs \
             --prefix="$PREFIX" --openssldir="$PREFIX/ssl" $ossl_flags > "$WORK/openssl.log" 2>&1 \
        && make -j"$JOBS" >> "$WORK/openssl.log" 2>&1 \
        && make install_sw >> "$WORK/openssl.log" 2>&1 \
        && make install_ssldirs >> "$WORK/openssl.log" 2>&1 ) \
        || { tail -40 "$WORK/openssl.log" >&2; return 1; } ;;
    uchardet)
      # 动态库(LGPL-2.1+,选 LGPL 许可),独立 framework 的候选;这里只构建 dylib 版本
      extract uchardet-0.0.8.tar.xz uchardet
      rm -rf "$WORK/uchardet/build-$TARGET"
      if [ "$DEPS_IS_ANDROID" = yes ]; then
        # 文件名与 SONAME 都必须是 libuchardet.so(CMake 默认会生成 libuchardet.so.0.0.8
        # 且 SONAME=libuchardet.so.0)。去掉 VERSION/SOVERSION 属性,再用链接参数写 SONAME;
        # 这样 DT_NEEDED 与 APK 里的文件名一致。libc++_shared 由 -DANDROID_STL 带入。
        drop_text_re "$WORK/uchardet/src/CMakeLists.txt" '(?m)^\t*VERSION\n\t*\$\{UCHARDET_VERSION\}\n\t*SOVERSION\n\t*\$\{UCHARDET_VERSION_MAJOR\}\n'
        cmake -S "$WORK/uchardet" -B "$WORK/uchardet/build-$TARGET" -DCMAKE_INSTALL_PREFIX="$PREFIX" \
          -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=ON -DBUILD_STATIC=OFF \
          -DCMAKE_C_FLAGS="$DEPS_CFLAGS -g" -DCMAKE_CXX_FLAGS="$DEPS_CFLAGS -g" \
          $DEPS_CMAKE_SYSTEM \
          -DCMAKE_SHARED_LINKER_FLAGS="$DEPS_LDFLAGS -Wl,-soname,libuchardet.so" \
          -DCMAKE_POLICY_VERSION_MINIMUM=3.5 > "$WORK/uchardet.log" 2>&1
      else
        cmake -S "$WORK/uchardet" -B "$WORK/uchardet/build-$TARGET" -DCMAKE_INSTALL_PREFIX="$PREFIX" \
          -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=ON -DBUILD_STATIC=OFF \
          -DCMAKE_C_FLAGS="-g" \
          -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_SYSROOT="$DEPS_SDK" $DEPS_CMAKE_SYSTEM \
          -DCMAKE_OSX_DEPLOYMENT_TARGET="${DEPS_MIN_VERSION:-14.0}" -DCMAKE_POLICY_VERSION_MINIMUM=3.5 > "$WORK/uchardet.log" 2>&1
      fi
      cmake --build "$WORK/uchardet/build-$TARGET" -j"$JOBS" >> "$WORK/uchardet.log" 2>&1
      cmake --install "$WORK/uchardet/build-$TARGET" >> "$WORK/uchardet.log" 2>&1 ;;
    libxml2)
      # libxml2(MIT)。只出静态 libxml2.a,供 FFmpeg 的 dash demuxer 解析 MPD 清单;
      # 关掉 iconv/icu/zlib/lzma/python/http/modules/programs/tests,避免带入宿主外部动态库。
      extract libxml2-2.15.4.tar.xz libxml2
      rm -rf "$WORK/libxml2/build-$TARGET"
      local xml_cmake_plat=()
      if [ "$DEPS_IS_ANDROID" = yes ]; then
        xml_cmake_plat=(-DCMAKE_C_FLAGS="$DEPS_CFLAGS -g")
      else
        xml_cmake_plat=(-DCMAKE_C_FLAGS="-g" -DCMAKE_OSX_ARCHITECTURES=arm64
          -DCMAKE_OSX_SYSROOT="$DEPS_SDK" -DCMAKE_OSX_DEPLOYMENT_TARGET="${DEPS_MIN_VERSION:-14.0}")
      fi
      cmake -S "$WORK/libxml2" -B "$WORK/libxml2/build-$TARGET" -DCMAKE_INSTALL_PREFIX="$PREFIX" \
        -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
        "${xml_cmake_plat[@]}" $DEPS_CMAKE_SYSTEM \
        -DLIBXML2_WITH_ICONV=OFF -DLIBXML2_WITH_ICU=OFF -DLIBXML2_WITH_ZLIB=OFF \
        -DLIBXML2_WITH_LZMA=OFF -DLIBXML2_WITH_PYTHON=OFF -DLIBXML2_WITH_PROGRAMS=OFF \
        -DLIBXML2_WITH_TESTS=OFF -DLIBXML2_WITH_DOCS=OFF -DLIBXML2_WITH_MODULES=OFF \
        -DLIBXML2_WITH_HTTP=OFF > "$WORK/libxml2.log" 2>&1 \
        || { tail -40 "$WORK/libxml2.log" >&2; return 1; }
      cmake --build "$WORK/libxml2/build-$TARGET" -j"$JOBS" >> "$WORK/libxml2.log" 2>&1 \
        && cmake --install "$WORK/libxml2/build-$TARGET" >> "$WORK/libxml2.log" 2>&1 \
        || { tail -40 "$WORK/libxml2.log" >&2; return 1; } ;;
    libvpx)
      # libvpx(BSD-3-Clause)。只出静态 libvpx.a 且仅编译 VP8/VP9 解码器(含 10/12-bit),
      # 供 FFmpeg 的 libvpx_vp8 / libvpx_vp9 解码器还原 WebM Alpha 透明通道(YUVA420P)。
      extract v1.17.0.tar.gz libvpx
      local vpx_target="" vpx_extra=()
      case "$TARGET" in
        macos-arm64)
          vpx_target=arm64-darwin24-gcc
          vpx_extra=(--extra-cflags="-mmacosx-version-min=${DEPS_MIN_VERSION} -g")
          ;;
        ios-arm64)
          drop_text "$WORK/libvpx/build/make/configure.sh" 'IOS_VERSION_MIN="7.0"' "IOS_VERSION_MIN=\"${DEPS_MIN_VERSION}\""
          drop_text "$WORK/libvpx/build/make/configure.sh" 'ASFLAGS="-arch ${tgt_isa} -g"' 'ASFLAGS="-arch ${tgt_isa} -miphoneos-version-min=${IOS_VERSION_MIN} -isysroot $(show_darwin_sdk_path iphoneos) -g"'
          vpx_target=arm64-darwin-gcc
          vpx_extra=(--extra-cflags="-g")
          ;;
        ios-sim-arm64)
          drop_text "$WORK/libvpx/build/make/configure.sh" 'IOS_VERSION_MIN="7.0"' "IOS_VERSION_MIN=\"${DEPS_MIN_VERSION}\""
          drop_text "$WORK/libvpx/build/make/configure.sh" 'XCRUN_FIND="xcrun --sdk iphoneos --find"' 'XCRUN_FIND="xcrun --sdk iphonesimulator --find"'
          replace_all_text "$WORK/libvpx/build/make/configure.sh" 'show_darwin_sdk_path iphoneos' 'show_darwin_sdk_path iphonesimulator'
          replace_all_text "$WORK/libvpx/build/make/configure.sh" '-miphoneos-version-min=' '-mios-simulator-version-min='
          drop_text "$WORK/libvpx/build/make/configure.sh" '-ios_version_min' '-ios_simulator_version_min'
          drop_text "$WORK/libvpx/build/make/configure.sh" 'ASFLAGS="-arch ${tgt_isa} -g"' 'ASFLAGS="-arch ${tgt_isa} -mios-simulator-version-min=${IOS_VERSION_MIN} -isysroot $(show_darwin_sdk_path iphonesimulator) -g"'
          vpx_target=arm64-darwin-gcc
          vpx_extra=(--extra-cflags="-g")
          ;;
        android-arm64)
          vpx_target=arm64-android-gcc
          vpx_extra=(--extra-cflags="$DEPS_CFLAGS -g")
          ;;
        android-armv7a)
          vpx_target=armv7-android-gcc
          vpx_extra=(--extra-cflags="$DEPS_CFLAGS -g")
          ;;
      esac
      rm -rf "$WORK/libvpx/build-$TARGET"; mkdir -p "$WORK/libvpx/build-$TARGET"
      ( cd "$WORK/libvpx/build-$TARGET" \
        && if [ "$DEPS_IS_ANDROID" = yes ]; then
             export CC="$DEPS_CC" CXX="$DEPS_CXX" AR="$DEPS_AR" RANLIB="$DEPS_RANLIB" \
                    STRIP="$DEPS_STRIP" NM="$DEPS_NM" AS="$DEPS_CC" LD="$DEPS_CXX" \
                    ASFLAGS="$DEPS_CFLAGS -g"
           fi \
        && ../configure --target="$vpx_target" --prefix="$PREFIX" \
             --enable-static --disable-shared --enable-pic \
             --disable-examples --disable-tools --disable-docs --disable-unit-tests \
             --disable-decode-perf-tests --disable-encode-perf-tests \
             --disable-webm-io --disable-libyuv \
             --disable-vp8-encoder --disable-vp9-encoder \
             --enable-vp8-decoder --enable-vp9-decoder --enable-vp9-highbitdepth \
             "${vpx_extra[@]}" > "$WORK/libvpx.log" 2>&1 \
        && make -j"$JOBS" >> "$WORK/libvpx.log" 2>&1 \
        && make install >> "$WORK/libvpx.log" 2>&1 ) \
        || { tail -40 "$WORK/libvpx.log" >&2; return 1; } ;;
    uavs3d)
      # uavs3d(BSD-3-Clause)。只出静态 libuavs3d.a(开启 COMPILE_10BIT=ON 同时支持 8/10-bit AVS3)。
      extract 1.2.tar.gz uavs3d
      # 不编 CLI 可执行文件 uavs3dec(iOS 无需签名 bundle);固定 version.h 避免调用仓库外层 git。
      drop_text_re "$WORK/uavs3d/CMakeLists.txt" '(?s)add_executable\(uavs3dec.*\Z'
      drop_text "$WORK/uavs3d/source/CMakeLists.txt" 'execute_process(COMMAND sh ${CONFIG_DIR}/version.sh ${CONFIG_DIR})' ''
      cat > "$WORK/uavs3d/version.h" <<'VH'
#ifndef __VERSION_H__
#define __VERSION_H__
#define VER_MAJOR  1
#define VER_MINOR  2
#define VER_BUILD  0
#define VERSION_TYPE "release"
#define VERSION_STR  "1.2.0"
#define VERSION_SHA1 "release"
#endif
VH
      # Android NDK armeabi-v7a 采用 softfp ABI,去掉上游写死的 -mcpu=cortex-a9 -mfloat-abi=hard;
      # 同时把 uavs3d.pc 的 -lpthread 改为 -pthread(Android Bionic 无独立 libpthread)。
      drop_text "$WORK/uavs3d/source/CMakeLists.txt" \
        'set(ARMV7_FLAGS "-mcpu=cortex-a9 -mfpu=neon -mfloat-abi=hard")' \
        'set(ARMV7_FLAGS "-mfpu=neon -mfloat-abi=softfp")'
      drop_text "$WORK/uavs3d/source/CMakeLists.txt" '-lm -lpthread' '-lm -pthread'
      rm -rf "$WORK/uavs3d/build-$TARGET"
      local uavs_proc=arm64 uavs_plat=()
      [ "$TARGET" = android-armv7a ] && uavs_proc=armv7-a
      if [ "$DEPS_IS_ANDROID" = yes ]; then
        uavs_plat=(-DCMAKE_C_FLAGS="$DEPS_CFLAGS -g" -DCMAKE_ASM_FLAGS="$DEPS_CFLAGS -g")
      else
        uavs_plat=(-DCMAKE_C_FLAGS="-g" -DCMAKE_ASM_FLAGS="$DEPS_CFLAGS -g"
          -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_SYSROOT="$DEPS_SDK"
          -DCMAKE_OSX_DEPLOYMENT_TARGET="${DEPS_MIN_VERSION:-14.0}")
      fi
      cmake -S "$WORK/uavs3d" -B "$WORK/uavs3d/build-$TARGET" -DCMAKE_INSTALL_PREFIX="$PREFIX" \
        -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF -DCOMPILE_10BIT=ON \
        -DCMAKE_POSITION_INDEPENDENT_CODE=ON -DCMAKE_SYSTEM_PROCESSOR="$uavs_proc" \
        -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
        "${uavs_plat[@]}" $DEPS_CMAKE_SYSTEM > "$WORK/uavs3d.log" 2>&1 \
        || { tail -40 "$WORK/uavs3d.log" >&2; return 1; }
      cmake --build "$WORK/uavs3d/build-$TARGET" -j"$JOBS" >> "$WORK/uavs3d.log" 2>&1 \
        && cmake --install "$WORK/uavs3d/build-$TARGET" >> "$WORK/uavs3d.log" 2>&1 \
        || { tail -40 "$WORK/uavs3d.log" >&2; return 1; } ;;
    xevd)
      # xevd(BSD-3-Clause)。只出静态 libxevd.a(MAIN profile,向下兼容 BASE profile),供 MPEG-5 EVC 解码。
      extract v0.8.0.tar.gz xevd
      # 禁止 git describe 向上爬到外层 FFmpeg 仓库读取 tag,固定走自带的 version.txt(v0.8.0)。
      drop_text "$WORK/xevd/CMakeLists.txt" 'COMMAND git describe' 'COMMAND false'
      drop_text "$WORK/xevd/CMakeLists.txt" 'add_subdirectory(app)' ''
      # AppleClang 的 CMAKE_C_COMPILER_ID 是 AppleClang 而非 Clang,用 MATCHES 避免落入 GCC 分支。
      drop_text "$WORK/xevd/CMakeLists.txt" 'elseif("${CMAKE_C_COMPILER_ID}" STREQUAL "Clang")' 'elseif("${CMAKE_C_COMPILER_ID}" MATCHES "Clang")'
      # xevd 的 neon/ 使用 vaddvq_s32/vqtbl1q_s8 等 AArch64 专用指令,32 位 armv7a 必须走纯 C(ARM=FALSE)。
      drop_text "$WORK/xevd/CMakeLists.txt" 'if(ARM OR SYSTEM_PROCESSOR MATCHES "^(arm|aarch)")' 'if(ARM)'
      # 只安装静态库 libxevd.a,去掉同名动态库目标(${LIB_NAME}_dynamic),避免链接器优先挑中 dylib/.so。
      python3 -I -c '
import pathlib, re, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
s = re.sub(r"^\s*add_library\(\s*\$\{LIB_NAME\}_dynamic\b.*?\)\n", "", s, flags=re.M | re.S)
s = re.sub(r"^\s*set_target_properties\(\s*\$\{LIB_NAME\}_dynamic\b.*?\)\n", "", s, flags=re.M | re.S)
s = re.sub(r"^\s*target_link_libraries\(\s*\$\{LIB_NAME\}_dynamic\b.*?\)\n", "", s, flags=re.M)
s = re.sub(r"^\s*install\(TARGETS\s+\$\{LIB_NAME\}_dynamic\b.*?\)\n", "", s, flags=re.M | re.S)
p.write_text(s)
' "$WORK/xevd/src_main/CMakeLists.txt"
      rm -rf "$WORK/xevd/build-$TARGET"
      local xevd_arm=TRUE xevd_plat=()
      [ "$TARGET" = android-armv7a ] && xevd_arm=FALSE
      if [ "$DEPS_IS_ANDROID" = yes ]; then
        xevd_plat=(-DCMAKE_C_FLAGS="$DEPS_CFLAGS -g")
      else
        xevd_plat=(-DCMAKE_C_FLAGS="-g" -DCMAKE_OSX_ARCHITECTURES=arm64
          -DCMAKE_OSX_SYSROOT="$DEPS_SDK" -DCMAKE_OSX_DEPLOYMENT_TARGET="${DEPS_MIN_VERSION:-14.0}")
      fi
      cmake -S "$WORK/xevd" -B "$WORK/xevd/build-$TARGET" -DCMAKE_INSTALL_PREFIX="$PREFIX" \
        -DCMAKE_BUILD_TYPE=Release -DSET_PROF=MAIN -DARM="$xevd_arm" \
        -DCMAKE_POSITION_INDEPENDENT_CODE=ON -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
        "${xevd_plat[@]}" $DEPS_CMAKE_SYSTEM > "$WORK/xevd.log" 2>&1 \
        || { tail -40 "$WORK/xevd.log" >&2; return 1; }
      cmake --build "$WORK/xevd/build-$TARGET" -j"$JOBS" >> "$WORK/xevd.log" 2>&1 \
        && cmake --install "$WORK/xevd/build-$TARGET" >> "$WORK/xevd.log" 2>&1 \
        || { tail -40 "$WORK/xevd.log" >&2; return 1; }
      # 上游把 libxevd.a 装在 $PREFIX/lib/xevd/libxevd.a,而 xevd.pc 的 Libs 写 -L${libdir} -lxevd;
      # 复制一份到 $PREFIX/lib/libxevd.a 并补齐 -lm,保证静态链接直接命中。
      cp -f "$PREFIX/lib/xevd/libxevd.a" "$PREFIX/lib/libxevd.a"
      drop_text "$PREFIX/lib/pkgconfig/xevd.pc" 'Libs: -L${libdir} -lxevd' 'Libs: -L${libdir} -lxevd -lm' ;;
    libaribcaption)
      # libaribcaption(MIT)。仅在 Apple 目标启用(走系统 CoreText/CoreGraphics,零 FreeType 依赖);
      # Android 上它会依赖 FreeType(FTL/GPLv2),为保持 libavcodec 零 FreeType 污染在 Android 跳过。
      if [ "$DEPS_IS_ANDROID" = yes ]; then
        echo "[skipped] libaribcaption ($TARGET: Apple-only CoreText backend)"
        return 0
      fi
      extract v1.1.2.tar.gz libaribcaption
      rm -rf "$WORK/libaribcaption/build-$TARGET"
      # src/base/md5.c 导出未加前缀的 MD5_Init/MD5_Update/MD5_Final,与 OpenSSL libcrypto.a
      # 同时静态链接进同一二进制时会报 duplicate symbol;重命名到 aribcc_ 私有前缀彻底隔离。
      local arib_md5_defs="-DMD5_Init=aribcc_MD5_Init -DMD5_Update=aribcc_MD5_Update -DMD5_Final=aribcc_MD5_Final"
      cmake -S "$WORK/libaribcaption" -B "$WORK/libaribcaption/build-$TARGET" -DCMAKE_INSTALL_PREFIX="$PREFIX" \
        -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF -DARIBCC_SHARED_LIBRARY=OFF \
        -DARIBCC_BUILD_TESTS=OFF -DARIBCC_USE_CORETEXT=ON -DARIBCC_USE_FREETYPE=OFF -DARIBCC_USE_FONTCONFIG=OFF \
        -DCMAKE_POSITION_INDEPENDENT_CODE=ON -DCMAKE_C_FLAGS="-g $arib_md5_defs" -DCMAKE_CXX_FLAGS="-g $arib_md5_defs" \
        -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_SYSROOT="$DEPS_SDK" $DEPS_CMAKE_SYSTEM \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="${DEPS_MIN_VERSION:-14.0}" > "$WORK/libaribcaption.log" 2>&1 \
        || { tail -40 "$WORK/libaribcaption.log" >&2; return 1; }
      cmake --build "$WORK/libaribcaption/build-$TARGET" -j"$JOBS" >> "$WORK/libaribcaption.log" 2>&1 \
        && cmake --install "$WORK/libaribcaption/build-$TARGET" >> "$WORK/libaribcaption.log" 2>&1 \
        || { tail -40 "$WORK/libaribcaption.log" >&2; return 1; } ;;
    libdovi)
      # libdovi 3.4.0(MIT,quietvoid/dovi_tool 的 dolby_vision C-API)。静态构建 libdovi.a,
      # 供 libplacebo(-Dlibdovi=enabled)解析 Dolby Vision 原始 RPU 与 Profile 7 L1 动态亮度元数据。
      extract libdovi-3.4.0.tar.gz libdovi
      local dovi_dir="$WORK/libdovi/dolby_vision" rust_triple="" rust_env=()
      cp -f "$REPO/lux/vendor/libdovi-3.4.0/Cargo.lock" "$dovi_dir/Cargo.lock"
      drop_text "$dovi_dir/Cargo.toml" 'doctest = false' $'doctest = false\ncrate-type = ["staticlib"]'
      case "$TARGET" in
        macos-arm64)
          rust_triple=aarch64-apple-darwin
          rust_env=(MACOSX_DEPLOYMENT_TARGET="${DEPS_MIN_VERSION}" SDKROOT="$DEPS_SDK"
                    CARGO_TARGET_AARCH64_APPLE_DARWIN_LINKER="$DEPS_CC")
          ;;
        ios-arm64)
          rust_triple=aarch64-apple-ios
          rust_env=(IPHONEOS_DEPLOYMENT_TARGET="${DEPS_MIN_VERSION}" SDKROOT="$DEPS_SDK"
                    CARGO_TARGET_AARCH64_APPLE_IOS_LINKER="$DEPS_CC")
          ;;
        ios-sim-arm64)
          rust_triple=aarch64-apple-ios-sim
          rust_env=(IPHONEOS_DEPLOYMENT_TARGET="${DEPS_MIN_VERSION}" SDKROOT="$DEPS_SDK"
                    CARGO_TARGET_AARCH64_APPLE_IOS_SIM_LINKER="$DEPS_CC")
          ;;
        android-arm64)
          rust_triple=aarch64-linux-android
          rust_env=(CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="$DEPS_CC"
                    CARGO_TARGET_AARCH64_LINUX_ANDROID_AR="$DEPS_AR")
          ;;
        android-armv7a)
          rust_triple=armv7-linux-androideabi
          rust_env=(CARGO_TARGET_ARMV7_LINUX_ANDROIDEABI_LINKER="$DEPS_CC"
                    CARGO_TARGET_ARMV7_LINUX_ANDROIDEABI_AR="$DEPS_AR")
          ;;
      esac
      local dovi_vendor="" dovi_vendor_sha="141dfd171c340e224826ac32bff6c0921ccc84e961ca44b978d027cf8fc5a123"
      for cand in "$REPO/lux/release/sources/libdovi-3.4.0-crates-vendor.tar.gz" \
                  "${MAIN_WORKTREE:+$MAIN_WORKTREE/lux/release/sources/libdovi-3.4.0-crates-vendor.tar.gz}"; do
        if [ -n "$cand" ] && [ -f "$cand" ]; then dovi_vendor="$cand"; break; fi
      done
      local cargo_offline=()
      if [ -n "$dovi_vendor" ]; then
        local got_vsha; got_vsha="$(deps_lock_sha256 "$dovi_vendor")"
        if [ "$got_vsha" != "$dovi_vendor_sha" ]; then
          echo "build-deps.sh: $dovi_vendor sha256 不符(期望 $dovi_vendor_sha,实际 $got_vsha)" >&2
          return 1
        fi
        tar -C "$dovi_dir" -xzf "$dovi_vendor"
        mkdir -p "$dovi_dir/.cargo"
        cp -f "$dovi_dir/cargo-vendor-config.toml" "$dovi_dir/.cargo/config.toml"
        cargo_offline=(--offline)
      fi
      ( cd "$dovi_dir" \
        && env "${rust_env[@]}" \
             CARGO_PROFILE_RELEASE_PANIC=abort \
             CARGO_PROFILE_RELEASE_DEBUG=true \
             RUSTFLAGS="-C relocation-model=pic" \
             cargo build --release --locked "${cargo_offline[@]}" \
               --features capi --target "$rust_triple" > "$WORK/libdovi.log" 2>&1 ) \
        || { tail -40 "$WORK/libdovi.log" >&2; return 1; }
      mkdir -p "$PREFIX/lib" "$PREFIX/include/libdovi" "$PREFIX/lib/pkgconfig"
      cp -f "$dovi_dir/target/$rust_triple/release/libdolby_vision.a" "$PREFIX/lib/libdovi.a"
      cp -f "$REPO/lux/vendor/libdovi-3.4.0/include/libdovi/rpu_parser.h" "$PREFIX/include/libdovi/rpu_parser.h"
      cat > "$PREFIX/lib/pkgconfig/dovi.pc" <<PC
prefix=$PREFIX
exec_prefix=\${prefix}
libdir=\${prefix}/lib
includedir=\${prefix}/include

Name: dovi
Description: Dolby Vision RPU parsing library (MIT, static)
Version: 3.4.0
Cflags: -I\${includedir}
Libs: -L\${libdir} -ldovi
PC
      ;;
    *) echo "unknown dep: $name" >&2; return 1 ;;
  esac
  echo "[built] $name ($TARGET)"
}
if [ $# -eq 0 ]; then set -- freetype harfbuzz fribidi libunibreak lcms2 libass uchardet shaderc libdovi libplacebo dav1d zlib openssl libxml2 libvpx uavs3d xevd libaribcaption; fi
for n in "$@"; do build_one "$n"; done
