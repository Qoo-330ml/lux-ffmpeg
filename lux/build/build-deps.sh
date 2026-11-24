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

# 依赖源码 / pydeps 缓存:优先本 worktree 的 lux/.build/deps/;缺失时只读回退主检出
# (git worktree list 的第一条工作树)的同一目录 —— 在 worktree 里构建时不再重复联网下载,
# 也不往主检出写任何东西。所有构建输出仍落在本 worktree 的 lux/.build/ 内。
# LUX_DEPS_SRC / LUX_DEPS_PYDEPS 可显式覆盖。
deps_cache_dir() { # $1 src|pydeps  $2 覆盖值(可为空)
  local leaf=$1 cand main
  cand="${2:-$REPO/lux/.build/deps/$leaf}"
  if [ -d "$cand" ]; then printf '%s\n' "$cand"; return 0; fi
  main="$(git -C "$REPO" worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')"
  if [ -n "$main" ] && [ "$main" != "$REPO" ] && [ -d "$main/lux/.build/deps/$leaf" ]; then
    printf '%s\n' "$main/lux/.build/deps/$leaf"; return 0
  fi
  printf '%s\n' "$cand"
}
SRC="$(deps_cache_dir src "${LUX_DEPS_SRC:-}")"
PYDEPS="$(deps_cache_dir pydeps "${LUX_DEPS_PYDEPS:-}")"
TARGET="${1:?target required}"; shift
. "$REPO/lux/config/deps-target.sh"
deps_target_setup "$TARGET"          # 设置 SDK/CC/CFLAGS/PREFIX/MESON 交叉文件等
[ -d "$SRC" ] || { echo "缺少依赖源码 $SRC — 先跑 ./lux/build/fetch-deps.sh" >&2; exit 1; }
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
extract() { # $1 archive basename
  rm -rf "$WORK/$2"; mkdir -p "$WORK"
  tar -C "$WORK" -xf "$SRC/$1"
  local top; top=$(tar -tf "$SRC/$1" | head -1 | cut -d/ -f1)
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
        local tmp="$WORK/.unpack-$$"; rm -rf "$tmp"; mkdir -p "$tmp"
        tar -C "$tmp" -xf "$SRC/$1"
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
      rm -rf "$WORK/vulkan-headers"; mkdir -p "$WORK/vulkan-headers"
      tar -C "$WORK/vulkan-headers" -xzf "$SRC/e3b1eec08173d6b825cd3ac88c885a63b621504a.tar.gz"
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
      rm -rf "$WORK/fast_float"; mkdir -p "$WORK/fast_float"
      tar -C "$WORK/fast_float" -xzf "$SRC/v8.0.2.tar.gz" --strip-components=1
      rm -rf "$WORK/libplacebo/build-$TARGET"
      # iOS/macOS 的 clang 原生提供 C11 原子操作(compiler-rt),Apple 的 SDK 没有 libatomic;
      # libplacebo 的 cc.links 探测在 iOS 交叉链接下失败,会误加 find_library('atomic')。这里去掉该探测。
      # Android:保留探测,armv7a 上 clang 的 compiler-rt 提供 __atomic_* 时它会正确判定不需要 -latomic。
      case "$TARGET" in ios-*) python3 -I -c "import sys,pathlib; p=pathlib.Path(sys.argv[1]); s=p.read_text(); p.write_text(s.replace(\"if not cc.links(atomic_test)\", \"if false\"))" "$WORK/libplacebo/src/meson.build" ;; esac
      # -Ddovi=enabled 编译 DV reshaping shader(PL_HAVE_DOVI);-Dlibdovi=disabled
      # 不引入 Rust/libdovi,raw RPU 解析器(PL_HAVE_LIBDOVI)保持 no-op。
      meson setup "$WORK/libplacebo/build-$TARGET" "$WORK/libplacebo" --prefix="$PREFIX" --buildtype=release \
        --default-library=shared $DEPS_MESON_CROSS \
        -Dc_args="$DEPS_DEBUG_CFLAGS" \
        -Dcpp_args="$DEPS_DEBUG_CFLAGS -I$WORK/fast_float/include" \
        -Dc_link_args="$DEPS_LDFLAGS $LINK_VULKAN$lpl_soname" -Dcpp_link_args="$DEPS_LDFLAGS $LINK_VULKAN$lpl_soname" \
        -Dvulkan=enabled -Dvk-proc-addr=$lpl_addr -Dopengl=enabled -Dgl-proc-addr=disabled -Dvulkan-registry="$VK_XML" -Dshaderc=enabled -Dglslang=disabled \
        -Dlcms=enabled -Ddovi=enabled -Dlibdovi=disabled -Dunwind=disabled -Dd3d11=disabled \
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
    *) echo "unknown dep: $name" >&2; return 1 ;;
  esac
  echo "[built] $name ($TARGET)"
}
if [ $# -eq 0 ]; then set -- freetype harfbuzz fribidi libunibreak lcms2 libass uchardet shaderc libplacebo dav1d zlib openssl; fi
for n in "$@"; do build_one "$n"; done
