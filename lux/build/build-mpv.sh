#!/usr/bin/env bash
# 构建动态 libmpv 0.41.0(LGPL-2.1+,-Dgpl=false)。
#
# 目标:
#   Apple  : macos-arm64 / ios-arm64 / ios-sim-arm64   产物 libmpv.<ver>.dylib(进 xcframework)
#   Android: android-arm64(arm64-v8a)/ android-armv7a(armeabi-v7a),API 26+   产物 libmpv.so
#
# 依赖来自 build-deps.sh 的前缀(见 lux/config/deps-target.sh)与 FFmpeg 的共享库:
#   Apple  : lux/.build/xcframeworks 里 F1 的 Libav*.xcframework 切片(按 framework 链接)
#   Android: lux/.build/android-shared/<target>/install 的 libav*.so(无版本号,按 .pc 链接)
#
# 用法: ./lux/build/build-mpv.sh <macos-arm64|ios-arm64|ios-sim-arm64|android-arm64|android-armv7a>
set -euo pipefail
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
TARGET="${1:?target required}"
die() { echo "build-mpv.sh: $*" >&2; exit 1; }

PLATFORM=apple
XCF_SLICE=""
case "$TARGET" in
  macos-arm64) XCF_SLICE="macos-arm64" ;;
  ios-arm64) XCF_SLICE="ios-arm64" ;;
  # xcframework 里模拟器切片的目录名是 ios-arm64-simulator(不是 ios-sim-arm64)
  ios-sim-arm64) XCF_SLICE="ios-arm64-simulator" ;;
  android-arm64|android-armv7a) PLATFORM=android ;;
  *) echo "build-mpv.sh: $TARGET not implemented yet" >&2; exit 2 ;;
esac

# 某些 CI/沙箱会设置不完整的 GIT_CONFIG_COUNT(有 COUNT 没有 KEY_0),git 连配置都解析不了。
# 调用 git 之前先清掉(与 build-deps.sh / make-release-package.sh 的处理一致)。
if [ -n "${GIT_CONFIG_COUNT:-}" ] && { [ -z "${GIT_CONFIG_KEY_0:-}" ] || [ -z "${GIT_CONFIG_VALUE_0:-}" ]; }; then
  unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0
fi

# 主检出(git worktree list 的第一条工作树)。本 worktree 的只读缓存(依赖源码 / pydeps)不全时
# 从这里回退;主检出就是自己(普通检出)时置空;非 git 目录或 git 不可用时也置空。
MAIN_WORKTREE="$(git -C "$REPO" worktree list --porcelain 2>/dev/null |
  awk '/^worktree / { print substr($0, 10); exit }')" || MAIN_WORKTREE=""
if [ -z "$MAIN_WORKTREE" ] || [ "$MAIN_WORKTREE" = "$REPO" ]; then
  MAIN_WORKTREE=""
fi

# 依赖源码目录(规则与 build-deps.sh 一致):
#   * LUX_DEPS_SRC 显式指定时必须是一个存在的目录,否则立即失败(不静默回退到主检出);
#   * 未显式指定时用本 worktree 的 lux/.build/deps/src,归档缺失再按「文件粒度」只读回退主检出。
SRC="${LUX_DEPS_SRC:-$REPO/lux/.build/deps/src}"
if [ -n "${LUX_DEPS_SRC:-}" ] && [ ! -d "$SRC" ]; then
  die "LUX_DEPS_SRC=$LUX_DEPS_SRC 不存在(显式指定的缓存目录必须存在,不会回退)"
fi
SRC_FALLBACK=""
if [ -z "${LUX_DEPS_SRC:-}" ] && [ -n "$MAIN_WORKTREE" ] && [ -d "$MAIN_WORKTREE/lux/.build/deps/src" ]; then
  SRC_FALLBACK="$MAIN_WORKTREE/lux/.build/deps/src"
fi
# pydeps(glad2)按目录粒度回退;显式指定同样必须存在。mpv 本身不用 glad,但保持与 build-deps.sh 一致。
PYDEPS="${LUX_DEPS_PYDEPS:-$REPO/lux/.build/deps/pydeps}"
if [ -n "${LUX_DEPS_PYDEPS:-}" ] && [ ! -d "$PYDEPS" ]; then
  die "LUX_DEPS_PYDEPS=$LUX_DEPS_PYDEPS 不存在(显式指定的 pydeps 目录必须存在,不会回退)"
fi
if [ -z "${LUX_DEPS_PYDEPS:-}" ] && [ ! -d "$PYDEPS" ] && [ -n "$MAIN_WORKTREE" ] &&
   [ -d "$MAIN_WORKTREE/lux/.build/deps/pydeps" ]; then
  PYDEPS="$MAIN_WORKTREE/lux/.build/deps/pydeps"
fi
export PYTHONPATH="$PYDEPS${PYTHONPATH:+:$PYTHONPATH}"

# deps.lock 的 sha256 工具(deps_lock_sha256 等)与锁文件:解包前要按当前分支的锁定值校验,
# 与 build-deps.sh / build-host-tools.sh 的 checked_archive 同口径。
. "$REPO/lux/build/deps-lock-common.sh"
LOCK="$REPO/lux/config/deps.lock"

# mpv 源码归档:本 worktree 没有时按文件粒度只读回退主检出(不写主检出)。
MPV_ARCHIVE_NAME="v0.41.0.tar.gz"
mpv_archive() {
  local path="$SRC/$MPV_ARCHIVE_NAME"
  if [ -f "$path" ]; then printf '%s\n' "$path"; return 0; fi
  if [ -n "$SRC_FALLBACK" ] && [ -f "$SRC_FALLBACK/$MPV_ARCHIVE_NAME" ]; then
    printf '%s\n' "$SRC_FALLBACK/$MPV_ARCHIVE_NAME"; return 0
  fi
  {
    echo "build-mpv.sh: 缺少 mpv 源码归档 $path"
    [ -n "$SRC_FALLBACK" ] && echo "  主检出的 $SRC_FALLBACK/ 里也没有 $MPV_ARCHIVE_NAME"
    echo "  先跑 ./lux/build/fetch-deps.sh(或用 LUX_DEPS_SRC 指向已有缓存的目录)"
  } >&2
  return 1
}

# 归档名(basename)-> deps.lock 里的锁定 sha256;锁文件里没有该归档时返回 1。
# 与 build-deps.sh 的 deps_lock_sha_for 同一套解析规则(name version sha url [key=value ...])。
deps_lock_sha_for_archive() { # $1 archive basename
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

. "$REPO/lux/config/deps-target.sh"; deps_target_setup "$TARGET"

# 写入目标:永远是本 worktree 的 lux/.build/deps/<target>/install(libmpv 落在这里)。
# 读取目标(依赖后缀)可以是外部只读前缀:LUX_DEPS_PREFIX 只影响"读"进来的 -I/-L/.pc,
# 不影响 libmpv 的安装位置,所以引用主检出的 deps 前缀也不会写进主检出。
PREFIX="$REPO/lux/.build/deps/$TARGET/install"
DEPS_READ_PREFIX="$PREFIX"
FF_INSTALL=""
if [ "$PLATFORM" = android ]; then
  DEPS_READ_PREFIX="${LUX_DEPS_PREFIX:-$PREFIX}"
  FF_INSTALL="${LUX_FFMPEG_ANDROID_DIR:-$REPO/lux/.build/android-shared/$TARGET/install}"
fi
WORK="$REPO/lux/.build/deps/$TARGET/mpv"
# iconv 探针之类的临时文件放这里(早于 $WORK 的创建与清空,构建结束即删除)。
PROBE_DIR="$REPO/lux/.build/deps/$TARGET"
mkdir -p "$PROBE_DIR"
XCF="$REPO/lux/.build/xcframeworks"
PCDIR="$REPO/lux/.build/deps/$TARGET/pc-ffmpeg"
# 安装前缀只用于“写进二进制”的 meson 配置与默认路径;真实产物仍安装到 PREFIX。
# 固定的占位路径不会把构建机目录带进发布产物,也不依赖 PREFIX 的位置。
INSTALL_PREFIX="/lux-install"
STAGE="$WORK/install-stage"

# 前缀就绪检查放在解包之前:缺依赖时立刻停下,不要先编十分钟再报错。
if [ "$PLATFORM" = android ]; then
  [ -d "$DEPS_READ_PREFIX" ] \
    || die "缺少依赖前缀 $DEPS_READ_PREFIX — 先跑 ./lux/build/build-deps.sh $TARGET,或用 LUX_DEPS_PREFIX 指向已装好的前缀"

  # iconv / uchardet 的决策要先于 uchardet.pc 的预检:
  #   mpv 的 uchardet 分支(misc/charset_conv.c 的 mp_uchardet)要调 iconv_open() 校验探测结果,
  #   所以 meson.build 里 uchardet 依赖 iconv。meson 的 dependency('iconv') 是内置包
  #   (IconvBuiltinDependency,自己做 iconv_open 的编译+链接探测,不读 pkg-config),
  #   而 bionic 的 iconv 是 API 28 才加的(<iconv.h> 把 iconv_* 标成 __INTRODUCED_IN(28))。
  #   这里用同样的方式(直接编译+链接)在目标 API 上探一次:API 26/27 会失败 → 关掉 uchardet,
  #   此时也不该要求前缀里有 uchardet.pc(精简前缀、只装必需依赖也能编)。
  #   探针文件放在目标自己的 .build 目录里,构建结束即删除;也不需要生成 iconv.pc。
  ICONV_PROBE_RC=1
  printf '#include <iconv.h>\nint main(void){iconv_t c = iconv_open("UTF-8", "UTF-8"); iconv_close(c); return 0;}\n' \
    | "$DEPS_CC" -x c -o "$PROBE_DIR/iconv-probe" - > "$PROBE_DIR/iconv-probe.log" 2>&1 && ICONV_PROBE_RC=0
  rm -f "$PROBE_DIR/iconv-probe" "$PROBE_DIR/iconv-probe.log"
  if [ "$ICONV_PROBE_RC" -eq 0 ]; then
    UCHARDET=enabled
  else
    UCHARDET=disabled
    echo "[skip] uchardet: 本 NDK/API 级别(API $DEPS_ANDROID_API)没有 iconv(bionic 从 API 28 才提供),
       mpv 的 uchardet 分支必须调 iconv_open(),故 Android 侧关闭 uchardet。用 LUX_ANDROID_API=28 或更高可打开。"
  fi

  # uchardet 只在真正启用时才要求 uchardet.pc。
  for pc in libplacebo fribidi libass lcms2 vulkan; do
    [ -f "$DEPS_READ_PREFIX/lib/pkgconfig/$pc.pc" ] \
      || die "缺少 $DEPS_READ_PREFIX/lib/pkgconfig/$pc.pc — 先跑 ./lux/build/build-deps.sh $TARGET(或用 LUX_DEPS_PREFIX 指向已装好的前缀)"
  done
  if [ "$UCHARDET" = enabled ] && [ ! -f "$DEPS_READ_PREFIX/lib/pkgconfig/uchardet.pc" ]; then
    die "缺少 $DEPS_READ_PREFIX/lib/pkgconfig/uchardet.pc:目标 API $DEPS_ANDROID_API 有 iconv、会启用 uchardet — 先跑 ./lux/build/build-deps.sh $TARGET(或用 LUX_DEPS_PREFIX 指向已装好的前缀)"
  fi
  [ -d "$FF_INSTALL/include" ] && [ -d "$FF_INSTALL/lib" ] \
    || die "缺少 FFmpeg 共享库安装 $FF_INSTALL — 先跑 ./lux/build/build-ffmpeg-android.sh $TARGET,或用 LUX_FFMPEG_ANDROID_DIR 指向已装好的前缀"
  for name in avutil swresample avcodec avformat avfilter swscale; do
    [ -f "$FF_INSTALL/lib/lib$name.so" ] \
      || die "缺少 $FF_INSTALL/lib/lib$name.so — 先跑 ./lux/build/build-ffmpeg-android.sh $TARGET"
  done
fi

# PCDIR 里放的是本脚本生成的 libav*.pc:每次重建都清空,避免切换 LUX_ANDROID_API /
# 目标后残留上一次的 .pc(例如 API 28 时生成过的 iconv.pc)。
rm -rf "$WORK" "$PCDIR"; mkdir -p "$WORK" "$PCDIR" "$PCDIR/include"
MPV_ARCHIVE="$(mpv_archive)" || exit 1
# 解包前按当前分支 lux/config/deps.lock 的锁定值复算 sha256(与 build-deps.sh 的
# checked_archive 同口径):回退读主检出的缓存、或缓存被换掉时,字节不符立即停下,
# 不把错的源码编进产物。
MPV_LOCK_SHA="$(deps_lock_sha_for_archive "$MPV_ARCHIVE_NAME")" \
  || die "lux/config/deps.lock 里没有 $MPV_ARCHIVE_NAME 的条目,拒绝解包 $MPV_ARCHIVE"
MPV_GOT_SHA="$(deps_lock_sha256 "$MPV_ARCHIVE")"
[ "$MPV_GOT_SHA" = "$MPV_LOCK_SHA" ] || die "$MPV_ARCHIVE 的 sha256 与 deps.lock 不符,拒绝解包
  deps.lock: $MPV_LOCK_SHA
  实际:      $MPV_GOT_SHA"
tar -C "$WORK" -xzf "$MPV_ARCHIVE" --strip-components=1

# 0a. mpv 源码补丁(lux/patches/mpv/,清单 lux/config/mpv-patches.txt)。
#     只改 mpv;FFmpeg 补丁集仍走 lux/config/patches.txt,两者互不影响。
#     WORK 每次都是新解包,所以补丁总能以 -N 零 fuzz 应用;失败即中止。
#     补丁本身按平台自我门控(meson 里用 TargetConditionals.h 判定 iOS),Android 目标
#     照样应用也不会编进 iOS 的 .m 文件。
MPV_PATCH_DIR="$REPO/lux/patches/mpv"
MPV_PATCH_LIST="$REPO/lux/config/mpv-patches.txt"
if [ -f "$MPV_PATCH_LIST" ]; then
  while IFS= read -r patch_name; do
    [ -n "$patch_name" ] || continue
    patch_file="$MPV_PATCH_DIR/$patch_name"
    [ -f "$patch_file" ] || { echo "build-mpv.sh: 缺少 mpv 补丁: $patch_file" >&2; exit 1; }
    patch -d "$WORK" -p1 -N -s -i "$patch_file" \
      || { echo "build-mpv.sh: mpv 补丁应用失败: $patch_name" >&2; exit 1; }
    echo "[patch] $patch_name"
  done < <(sed -e 's/#.*//' "$MPV_PATCH_LIST" | awk 'NF { print $1 }')
fi

# meson.build_options() 会把 --cross-file 的实参原样写进 libmpv 的 Configuration。
# 传绝对路径会把构建机目录带进产物;这里把交叉文件放进 WORK,配合下面在 WORK 里
# 执行的 meson setup 用相对文件名传参,配置字符串里只会留下 meson-cross.ini。
cp "$REPO/lux/.build/deps/$TARGET/meson-cross.ini" "$WORK/meson-cross.ini"
DEPS_MESON_CROSS="--cross-file=meson-cross.ini"

# 0. iOS 切片的源码补丁(幂等):iOS SDK 不声明 AudioDeviceID / AudioStreamID / AudioObjectPropertyAddress 的
#    完整声明位置(后两者在 AudioHardwareBase.h),而 audiounit 输出会编译 ao_coreaudio_utils.h 与 ao_coreaudio_chmap.c。
#    这里只在 TARGET_OS_IPHONE 下补上与 Apple 头文件同义的 uint32_t typedef,并引入 AudioHardwareBase.h。
#    Android 没有 CoreAudio,不做这一步(也避免在非 Apple 目标上碰 Apple 头文件)。
if [ "${TARGET#ios-}" != "$TARGET" ]; then
  python3 -I - "$WORK/audio/out/ao_coreaudio_utils.h" <<'PY'
import sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
if "LUX_IOS_COREAUDIO_TYPEDEFS" not in s:
    block = (
        "#include <TargetConditionals.h>\n"
        "#include <CoreAudio/AudioHardwareBase.h>\n"
        "#if TARGET_OS_IPHONE\n"
        "#ifndef LUX_IOS_COREAUDIO_TYPEDEFS\n"
        "#define LUX_IOS_COREAUDIO_TYPEDEFS\n"
        "typedef uint32_t AudioDeviceID;\n"
        "typedef uint32_t AudioStreamID;\n"
        "#endif\n"
        "#endif\n"
    )
    lines = s.split("\n")
    idx = next((i for i, l in enumerate(lines) if l.startswith("#include") or l.startswith("#define")), 0)
    lines.insert(idx, block)
    open(p, "w", encoding="utf-8").write("\n".join(lines))
    print("patched", p)
else:
    print("already patched", p)
PY
fi

# 1. FFmpeg 的 pkg-config 文件。mpv 用 dependency('libavcodec') 等做版本检查,所以要 6 个 .pc。
if [ "$PLATFORM" = android ]; then
  # 版本号从 FFmpeg 安装目录的头文件现场读,不硬编码;库文件与头文件都指向 FF_INSTALL
  # (只读引用:链接用的 -L/-I 不写进产物的 DT_NEEDED/RUNPATH)。
  # FFmpeg 7 起把 *_VERSION_MAJOR 拆进 <lib>/version_major.h(其余两个仍在 version.h),
  # 所以两个头都要看;缺哪个都不影响,只要三个数字都读到。
  ff_pc_version() { # $1 = 头文件子目录(libavutil) $2 = 宏前缀(LIBAVUTIL) -> X.Y.Z
    local dir="$FF_INSTALL/include/$1" v vh
    local files=()
    for vh in "$dir/version.h" "$dir/version_major.h"; do
      [ -f "$vh" ] && files+=("$vh")
    done
    if [ "${#files[@]}" -eq 0 ]; then
      echo "build-mpv.sh: 缺少 $dir/version*.h(FFmpeg 共享库安装不完整)" >&2
      return 1
    fi
    v="$(awk -v p="$2" '
      $1 == "#define" && index($2, p "_VERSION_") == 1 {
        k = substr($2, length(p) + 10)
        if (k == "MAJOR" || k == "MINOR" || k == "MICRO") { if (!(k in seen)) { seen[k] = 1; val[k] = $3 } }
      }
      END { print val["MAJOR"] "." val["MINOR"] "." val["MICRO"] }
    ' "${files[@]}")"
    case "$v" in
      [0-9]*.[0-9]*.[0-9]*) printf '%s\n' "$v"; return 0 ;;
      *)
        # 只 return 1:本函数在 $(...) 里调用,dies(exit)只会退出子 shell,
        # 调用方会拿到空版本号并继续生成 Version: 为空的 .pc。
        echo "build-mpv.sh: 无法从 $dir/version*.h 读出 ${2}_VERSION_{MAJOR,MINOR,MICRO}(读到 '$v')" >&2
        return 1 ;;
    esac
  }
  gen_pc() { # $1 pc 名 $2 链接库名(-l 后的部分) $3 版本
    cat > "$PCDIR/$1.pc" <<PC
Name: $1
Description: $1 (lux-ffmpeg Android shared library)
Version: $3
Libs: -L$FF_INSTALL/lib -l$2
Cflags: -I$FF_INSTALL/include
PC
  }
  # 先赋值再判状态:直接写成 gen_pc x y "$(ff_pc_version ...)" 时,命令替换失败
  # 不会传递到 gen_pc 的退出码,会静默生成 Version 为空的 .pc。
  while read -r pc_name pc_lib pc_prefix; do
    ver="$(ff_pc_version "$pc_name" "$pc_prefix")" \
      || die "读不出 $pc_name 的版本号,无法生成 $PCDIR/$pc_name.pc(检查 $FF_INSTALL/include/$pc_name/version*.h)"
    gen_pc "$pc_name" "$pc_lib" "$ver"
  done <<'SPEC'
libavutil avutil LIBAVUTIL
libswresample swresample LIBSWRESAMPLE
libavcodec avcodec LIBAVCODEC
libavformat avformat LIBAVFORMAT
libavfilter avfilter LIBAVFILTER
libswscale swscale LIBSWSCALE
SPEC
  # iconv / uchardet 的探测在上面(前缀预检阶段)已经做完:这里只生成 FFmpeg 的 .pc,
  # 不需要(也不应该)再写 iconv.pc —— meson 的 dependency('iconv') 是内置包,自己探测。
else
  # 为 lux-ffmpeg 的六个动态库写 pkg-config 文件(指向 xcframework 的对应切片,不链接静态库)
  FW="$XCF/Libavutil.xcframework/$XCF_SLICE"
  for lib in Libavutil Libswresample Libavcodec Libavformat Libavfilter Libswscale; do
    name="$(echo "$lib" | tr 'A-Z' 'a-z')"
    ln -sfn "$XCF/$lib.xcframework/$XCF_SLICE/$lib.framework/Headers/$name" "$PCDIR/include/$name"
  done
  # 版本号取自 F1 的 BUILD-INFO(libavcodec 62.28.103 等);mpv 的 pkg-config 版本检查需要这些数字
  gen_pc() { # $1 pc-name $2 framework $3 version
    cat > "$PCDIR/$1.pc" <<PC
Name: $1
Description: $2 (lux-ffmpeg F1 dynamic framework)
Version: $3
Cflags: -I$PCDIR/include
Libs: -F$XCF/$2.xcframework/$XCF_SLICE -framework $2
PC
  }
  gen_pc libavutil Libavutil 60.26.103
  gen_pc libswresample Libswresample 6.3.103
  gen_pc libavcodec Libavcodec 62.28.103
  gen_pc libavformat Libavformat 62.12.103
  gen_pc libavfilter Libavfilter 11.14.103
  gen_pc libswscale Libswscale 9.5.103
fi
export PKG_CONFIG_LIBDIR="$DEPS_READ_PREFIX/lib/pkgconfig:$PCDIR"
export PKG_CONFIG_PATH=""

# 2. meson 配置(选项名取自 mpv 0.41 的 meson.options)
# P2 出口:分发的 Libmpv.framework 要有带 DWARF 的 dSYM,所以在 c_args 里加 -g。
# buildtype 仍是 release(-O2 / -DNDEBUG),只多出调试信息,不改变代码生成。
# Android 同样保留 -g:打包脚本统一产出 unstripped + stripped 两份,这里不 strip。
# meson 不读 CFLAGS 环境变量,命令行 -Dc_args 会整体替换交叉文件里的默认值,
# 因此这里必须带上 DEPS_CFLAGS 全量再追加 -g(链接标志同理整份带上 DEPS_LDFLAGS)。
MPV_CFLAGS="$DEPS_CFLAGS -g"
# Android 也保留 -g,但 -g 会把构建机路径写进 DWARF(每个头文件的 .debug_line 条目、
# 源文件路径与 DW_AT_comp_dir)。单检出(依赖前缀在 $REPO 内)与外部只读前缀两种情况下,
# 这些路径都会命中 $REPO 或外部构建目录,所以统一映射成占位前缀:
#   * -fdebug-compilation-dir 处理 DW_AT_comp_dir;
#   * -ffile-prefix-map 处理 .debug_line 的文件名与 __FILE__。
# $REPO 一定映射(mpv 源码树、$WORK 与默认的依赖前缀都在它下面);依赖 / FFmpeg 前缀
# 若在 $REPO 之外(例如 LUX_DEPS_PREFIX 指向别的检出),再各映射一份 —— 否则它们的
# 绝对路径会经 pkg-config 的 -I 进 DWARF。NDK 的 sysroot 头文件(<ndk>/toolchains/llvm/
# prebuilt/<host>/sysroot/usr/include/...)同样会被 -g 记进 .debug_line,所以 NDK 根也映射一份。
# 产物里因此只剩 /lux-build、/lux-deps、/lux-ffmpeg、/lux-ndk、/lux-install 这类占位路径。
PREFIX_MAPS=()
if [ "$PLATFORM" = android ]; then
  # 无论依赖/FFmpeg 前缀是否落在 $REPO 内(单检出默认如此),都单独映射成 /lux-deps / /lux-ffmpeg
  # 且排在 $REPO=/lux-build 之前:否则单检出下会落成 /lux-build/lux/.build/...,
  # 非调试段的 __FILE__(如 libplacebo/utils/libav_internal.h)里就会残留 "/lux/.build/"。
  # Clang 的 -ffile-prefix-map 按最长前缀匹配,下面 config.h 文本替换也按最长前缀优先。
  [ -n "$DEPS_READ_PREFIX" ] && PREFIX_MAPS+=("$DEPS_READ_PREFIX=/lux-deps")
  [ -n "$FF_INSTALL" ]      && PREFIX_MAPS+=("$FF_INSTALL=/lux-ffmpeg")
  PREFIX_MAPS+=("$REPO=/lux-build")
  # NDK 路径可能是符号链接(/Users/... → /Volumes/...),逻辑路径与实际解析路径都映射。
  if [ -n "${DEPS_ANDROID_NDK:-}" ]; then
    PREFIX_MAPS+=("$DEPS_ANDROID_NDK=/lux-ndk")
    ndk_phys="$(cd "$DEPS_ANDROID_NDK" && pwd -P)" || ndk_phys="$DEPS_ANDROID_NDK"
    [ "$ndk_phys" = "$DEPS_ANDROID_NDK" ] || PREFIX_MAPS+=("$ndk_phys=/lux-ndk")
  fi
  MPV_CFLAGS="$MPV_CFLAGS -fdebug-compilation-dir=$INSTALL_PREFIX"
  for m in "${PREFIX_MAPS[@]}"; do
    MPV_CFLAGS="$MPV_CFLAGS -ffile-prefix-map=$m"
  done
fi
MESON_COMMON_OPTS=(
  -Dlibmpv=true -Dcplayer=false -Dgpl=false
  -Dlcms2=enabled
  -Dlua=disabled -Djavascript=disabled -Dlibbluray=disabled -Dlibarchive=disabled
  -Dvapoursynth=disabled -Dzimg=disabled -Drubberband=disabled -Dlibavdevice=disabled
  -Dzlib=enabled -Dtests=false -Dmanpage-build=disabled -Dhtml-build=disabled
  -Dpdf-build=disabled
)
if [ "$PLATFORM" = android ]; then
  # Android 后端:
  #   * 音频:AAudio(API 26 起是 NDK 原生)+ OpenSL ES;audiotrack 保持 mpv 默认(auto,
  #     Android 上不需要额外依赖,构建后由 config.h 的 HAVE_AUDIOTRACK 断言它确实编进来了);
  #   * 图形:gl + plain-gl + egl-android(编进 context_android.c / egl_helpers.c),
  #     vulkan(编进 context_android.c 的 ra_ctx_vulkan_android);shaderc 只在 win32 需要;
  #   * 硬解:android-media-ndk(编进 hwdec_aimagereader.c;vo_mediacodec_embed.c 与
  #     misc/jni.c 由 meson.build 的 features['android'] 分支无条件编入)。
  #   MoltenVK_LIBS(-Wl,-needed_library,...libMoltenVK.dylib)是 Apple 专属,Android 不传:
  #   Android 的 vulkan 走 NDK 的 libvulkan.so 加载器(运行时由系统提供)。
  #
  # -Wl,--no-undefined:目标 API 的 NDK stub 里解析不到的任何符号都在链接期报错,绝不溜进
  # 产物。Android 的 System.loadLibrary() 会因 "cannot locate symbol" 直接拒绝加载,而
  # 共享库默认允许未定义符号,这类问题只有到运行期才暴露(例如 vkGetPhysicalDeviceProperties2
  # 是 API 28 才进 libvulkan.so,API 26 的产物直接引用它就会在 Android 8.0 上加载失败)。
  MPV_LDFLAGS="$DEPS_LDFLAGS -Wl,--no-undefined"
  MESON_PLATFORM_OPTS=(
    -Daaudio=enabled -Dopensles=enabled
    -Dgl=enabled -Dplain-gl=enabled -Degl-android=enabled
    -Dvulkan=enabled -Dshaderc=disabled
    -Dandroid-media-ndk=enabled
    -Duchardet="$UCHARDET"
  )
else
  # B+:libmpv 的 iOS MoltenVK 上下文直接引用 vkGetInstanceProcAddr / vkDestroySurfaceKHR
  # 等 5 个符号;libplacebo 现在动态链 MoltenVK,不再把这些符号导出给 libmpv,
  # 所以这里显式链接同一份共享 libMoltenVK.dylib(不是第二份静态拷贝)。
  # mpv 的 meson 默认带 -Wl,-dead_strip_dylibs + -undefined,dynamic_lookup:
  # 不强制保留时,链接器会把 libMoltenVK.dylib 当未使用依赖丢掉。
  # -needed_library 让 LC_LOAD_DYLIB 一定出现在产物里(libmpv 的 vk* 走 dynamic_lookup)。
  MOLTENVK_LIBS="-Wl,-needed_library,$PREFIX/lib/libMoltenVK.dylib"
  MPV_LDFLAGS="$DEPS_LDFLAGS $MOLTENVK_LIBS"
  # shaderc 在 mpv 0.41 里只为 win32-desktop 需要;SPIR-V 编译由 libplacebo 完成,这里关闭
  # RemoteIO 子类型只存在于 iOS 的 AudioToolbox;macOS 切片启用 coreaudio(支持外置 DAC /
  # 音频设备切换 / 独占直通,LGPL-2.1+)并保留 avfoundation 兜底;iOS 切片走 audiounit。
  AUDIOUNIT=disabled
  COREAUDIO=enabled
  IOS_GL=disabled
  AVFOUNDATION=enabled
  case "$TARGET" in ios-*) AUDIOUNIT=enabled; COREAUDIO=disabled; IOS_GL=enabled; AVFOUNDATION=disabled ;; esac
  MESON_PLATFORM_OPTS=(
    -Duchardet=enabled
    -Dcocoa=disabled -Dmacos-cocoa-cb=disabled -Dswift-build=disabled
    -Daudiounit="$AUDIOUNIT" -Dcoreaudio="$COREAUDIO" -Davfoundation="$AVFOUNDATION"
    -Dgl=enabled -Dplain-gl=enabled -Dios-gl="$IOS_GL"
    -Dvideotoolbox-gl=disabled -Dvideotoolbox-pl=enabled
    -Dvulkan=enabled -Dshaderc=disabled
  )
fi
JOBS="$(sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null || echo 4)"
rm -rf "$WORK/build"
# 在 WORK 里执行,让 --cross-file=meson-cross.ini 保持相对路径(见上)。
( cd "$WORK" && meson setup "$WORK/build" "$WORK" --prefix="$INSTALL_PREFIX" --buildtype=release \
  --default-library=shared "$DEPS_MESON_CROSS" \
  -Dc_args="$MPV_CFLAGS" -Dc_link_args="$MPV_LDFLAGS" \
  "${MESON_COMMON_OPTS[@]}" "${MESON_PLATFORM_OPTS[@]}" \
  ) > "$WORK/configure.log" 2>&1 || { tail -40 "$WORK/configure.log" >&2; exit 1; }
# meson 把 --buildtype 与 -Dc_args / -Dc_link_args 原样写进 config.h 的 CONFIGURATION
# (mpv 会把它编进 "--version" 的 Configuration 行)。上面为清 DWARF 加的 -ffile-prefix-map
# 把构建机路径也带进了这个字符串,而它不受 -ffile-prefix-map 影响(宏字符串不是 #include
# 路径)。所以在 setup 之后、编译之前用同一套映射把 config.h 里的构建路径换成占位前缀:
# 发布产物里既看不到本检出/外部构建路径,Configuration 行也与实际编译用的前缀一致
# (映射项本身在 Configuration 里会显示成 -ffile-prefix-map=/lux-build=/lux-build 这样的空映射)。
if [ "$PLATFORM" = android ]; then
  python3 -I - "$WORK/build/config.h" "${PREFIX_MAPS[@]}" <<'PY'
import sys
path, maps = sys.argv[1], sorted([a.split('=', 1) for a in sys.argv[2:]], key=lambda p: len(p[0]), reverse=True)
s = open(path, encoding='utf-8').read()
n = 0
for old, new in maps:
    n += s.count(old)
    s = s.replace(old, new)
if n:
    open(path, 'w', encoding='utf-8').write(s)
print('config.h: %d 处构建路径已换成占位前缀' % n)
PY
fi
# 3. 编译与安装
ninja -C "$WORK/build" -j"$JOBS" > "$WORK/build.log" 2>&1 || { grep -a -m5 'error' "$WORK/build.log" >&2; tail -20 "$WORK/build.log" >&2; exit 1; }
# 安装先落到 DESTDIR,再把占位前缀 /lux-install 下的内容合并回 PREFIX:
# 这样二进制里记录的是 --prefix=/lux-install(以及 /lux-install/etc/mpv),
# 不会出现 deps/<target>/install 的绝对路径,产物位置也保持不变。
rm -rf "$STAGE"
DESTDIR="$STAGE" ninja -C "$WORK/build" install >> "$WORK/build.log" 2>&1
[ -d "$STAGE$INSTALL_PREFIX" ] || { echo "build-mpv.sh: 安装暂存目录缺失: $STAGE$INSTALL_PREFIX" >&2; exit 1; }
mkdir -p "$PREFIX"
( cd "$STAGE$INSTALL_PREFIX" && tar -cf - . ) | ( cd "$PREFIX" && tar -xf - )
rm -rf "$STAGE"

# config.h 里的开关(构建目录里,-D 选项的最终结果,不是"我们希望它是什么")。
config_h_is() { # $1 define 名 $2 期望值(0/1)
  # 用 awk 命中即退出,不写成 `sed ... | head -1`:head 提前退出会让上游吃 SIGPIPE,
  # 配合 set -o pipefail 时整条管道会被判成失败。
  local v
  v="$(awk -v n="$1" '$1 == "#define" && $2 == n && $3 ~ /^[01]$/ { print $3; exit }' "$WORK/build/config.h")"
  [ "${v:-}" = "$2" ]
}

# 4. 回归检查:安装后的 libmpv 不得再把本检出的绝对路径带进产物。
#    Android 用下面这个严格版本(先把 strings 落到文件再 grep):`strings | grep -q` 会在
#    第一个匹配后让 strings 吃 SIGPIPE,配合 set -o pipefail 时这条管道反而"成功",检查就失效了。
#
#    关于依赖的 DWARF:harfbuzz / freetype / libass / lcms2 / libunibreak 是以 .a 静态链进来的,
#    它们自带的调试信息里记的是"当初编依赖那个检出"的构建目录。本脚本的 -ffile-prefix-map
#    只能改自己编的东西,改不了链接进来的字节,所以单检出场景(依赖也在本检出里编)下这些
#    DWARF 路径必然含 $REPO。这不是 mpv 自身的泄漏,因此只放行两处并打印 warn:
#      * 恰好等于 <deps-root>(install 的上一级);
#      * <deps-root>/work/ 以下是 build-deps.sh 的依赖构建目录。
#    mpv 自己的构建目录是 <deps-root>/mpv,源码树与其余路径都仍然严格失败。
check_no_build_path() { # $1 库文件
  local strings_file="$WORK/strings.txt" repo_hits="$WORK/repo-strings.txt" deps_root line
  local exempt="" hits=""
  strings "$1" > "$strings_file"
  grep -F "$REPO" "$strings_file" > "$repo_hits" || true
  deps_root="${DEPS_READ_PREFIX%/install}"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in
      "$deps_root"/work/*|"$deps_root"|\
      "$REPO.worktrees/"*/lux/.build/deps/"$TARGET"/work/*|\
      "$REPO.worktrees/"*/lux/.build/deps/"$TARGET")
        exempt="$exempt$line"$'\n' ;;
      *) hits="$hits$line"$'\n' ;;
    esac
  done < "$repo_hits"
  if [ -n "$exempt" ]; then
    echo "[warn] $(basename "$1"): 链接进来的依赖静态库自带 DWARF 构建路径(不是 mpv 泄漏):" >&2
    printf '%s' "$exempt" | awk 'NR <= 3 { print "  " $0 }' >&2
  fi
  if [ -n "$hits" ]; then
    echo "build-mpv.sh: $1 仍包含构建路径 $REPO:" >&2
    printf '%s' "$hits" | awk 'NR <= 5 { print "  " $0 }' >&2
    exit 1
  fi
}

# mpv 自己编出来的目标文件里不允许有任何构建机路径(build_paths_list 是 4 条:见下)。
# 依赖的 .a 不在其中 —— 它们是 build-deps.sh 编的,自带的 DWARF 只进 .debug_*,
# 由后面 strip 过的副本统一兜底。这条检查是"mpv 自身零泄漏"的直接证据。
check_mpv_objects_no_build_path() {
  local hit
  find "$WORK/build" -name '*.o' -exec strings {} + > "$WORK/strings-objects.txt"
  for hit in "$@"; do
    [ -n "$hit" ] || continue
    if grep -qF "$hit" "$WORK/strings-objects.txt"; then
      echo "build-mpv.sh: mpv 自己编出来的 .o 里仍带构建路径 $hit:" >&2
      grep -F "$hit" "$WORK/strings-objects.txt" | awk 'NR <= 3 { print "  " $0 }' >&2
      exit 1
    fi
  done
}

# 非调试段的严格检查:复制一份、--strip-debug 之后扫全量 strings,要求构建机路径为 0。
# 打包产物里的 stripped 版本就是这份内容,所以这里不做任何豁免:
#   $REPO(含 $WORK/源码树)、$DEPS_READ_PREFIX、$FF_INSTALL、$DEPS_ANDROID_NDK 一个都不许有。
# 上一条保留对依赖静态库 DWARF 的豁免,是因为那些路径只存在于 .debug_* 段,strip 之后就没了。
check_stripped_no_build_path() { # $1 库文件
  local src=$1 tmp="$WORK/libmpv-stripped.so" path found hits=""
  cp "$src" "$tmp"
  "$DEPS_STRIP" --strip-debug "$tmp" || die "strip --strip-debug 失败: $tmp"
  strings "$tmp" > "$WORK/strings-stripped.txt"
  for path in "$REPO" "$DEPS_READ_PREFIX" "$FF_INSTALL" "${DEPS_ANDROID_NDK:-}" "/lux/.build/"; do
    [ -n "$path" ] || continue
    found="$(grep -F "$path" "$WORK/strings-stripped.txt" || true)"
    [ -z "$found" ] || hits="$hits  [$path]"$'\n'"$(printf '%s' "$found" | awk 'NR <= 2 { print "      " $0 }')"$'\n'
  done
  if [ -n "$hits" ]; then
    echo "build-mpv.sh: $src 的非调试段里仍有构建机路径(strip --strip-debug 后):" >&2
    printf '%s' "$hits" >&2
    exit 1
  fi
  rm -f "$tmp"
}

# Apple 的加载命令检查(otool 输出先落盘再逐条判定,不走 `... | grep -q`,避免 SIGPIPE)。
# $1 = dylib,$2 = 允许出现 $REPO 的前缀(依赖安装前缀,打包阶段会被改写成 @rpath/...)。
check_apple_load_paths() {
  local lib=$1 allowed_prefix=$2 entry rp bad=""
  # 临时文件名刻意区分大小写不敏感:otool-L.txt 与 otool-l.txt 在 macOS 上是同一个文件。
  otool -D "$lib" > "$WORK/otool-id.txt"      # LC_ID_DYLIB(install name)
  otool -L "$lib" > "$WORK/otool-loads.txt"   # id + 各条 LC_LOAD_DYLIB
  otool -l "$lib" > "$WORK/otool-cmds.txt"    # 全部加载命令(取 LC_RPATH)
  # 去掉每段的第一行(被检查的文件名)与 "(compatibility version ...)" 后缀,只剩路径。
  {
    tail -n +2 "$WORK/otool-id.txt"
    tail -n +2 "$WORK/otool-loads.txt"
  } | sed -e 's/^[[:space:]]*//' -e 's/ (compatibility version.*$//' > "$WORK/otool-paths.txt"
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    case "$entry" in
      *"$REPO"*)
        case "$entry" in
          "$allowed_prefix"*) ;;                                  # 依赖前缀:打包阶段改写
          *) bad="$bad  LC: $entry"$'\n' ;;
        esac
        ;;
    esac
  done < "$WORK/otool-paths.txt"
  while IFS= read -r rp; do
    [ -n "$rp" ] || continue
    case "$rp" in *"$REPO"*) bad="$bad  LC_RPATH: $rp"$'\n' ;; esac
  done < <(awk '/^[[:space:]]*cmd LC_RPATH$/ { want = 1; next }
               want && /^[[:space:]]*path / { print $2; want = 0 }' "$WORK/otool-cmds.txt")
  if [ -n "$bad" ]; then
    echo "build-mpv.sh: $lib 的 Mach-O 加载命令仍指向构建路径 $REPO:" >&2
    printf '%s' "$bad" >&2
    exit 1
  fi
}
if [ "$PLATFORM" = android ]; then
  # Android 出口断言(APK 按文件名打包 .so,链接期/运行期的名字必须全部对得上)。
  #
  # 无版本号 SONAME:meson 在 host_machine.system() == 'android' 时明确跳过 shared library
  # 版本化(mesonbuild/build.py:"Android doesn't support shared_library versioning"),
  # 所以 mpv 的 library('mpv', ..., version: client_api_version) 在 Android 上仍然只产出
  # libmpv.so, SONAME 也是 libmpv.so。因此这里不需要改 mpv 的 meson.build,也不加
  # -Wl,-soname(重复传 soname 反而容易和 meson 打架);改为构建后断言这个前提:
  # 一旦 meson/上游行为变了(出现 libmpv.so.2 / SONAME 带 .2),构建当场失败,
  # 而不是出一个打包后才发现 DT_NEEDED 对不上的产物。
  MPV_LIB="$PREFIX/lib/libmpv.so"
  [ -f "$MPV_LIB" ] || die "缺少 $MPV_LIB"
  # 必须是单一的无版本号 libmpv.so;出现 libmpv.so.2 / libmpv.so.2.5.0 就说明 meson 又给
  # Android 做了 shared library 版本化,打包后的 DT_NEEDED 会对不上。
  versioned="$(cd "$PREFIX/lib" && ls -1 libmpv.so.* 2>/dev/null || true)"
  [ -z "$versioned" ] || die "$PREFIX/lib 里出现了版本化产物(Android 必须只有 libmpv.so):$(echo "$versioned" | tr '\n' ' ')"
  "$DEPS_READELF" -W -d "$MPV_LIB" > "$WORK/readelf-dynamic.txt"
  grep -q 'SONAME.*\[libmpv\.so\]' "$WORK/readelf-dynamic.txt" \
    || die "SONAME 不是无版本号的 libmpv.so:$(grep SONAME "$WORK/readelf-dynamic.txt" || echo '<无 SONAME>')"
  if grep -Eq 'RPATH|RUNPATH|TEXTREL' "$WORK/readelf-dynamic.txt"; then
    die "$MPV_LIB 含 RPATH/RUNPATH/TEXTREL:$(grep -E 'RPATH|RUNPATH|TEXTREL' "$WORK/readelf-dynamic.txt")"
  fi
  # 16KB 页对齐(Android 15 起的要求,DEPS_LDFLAGS 的 -Wl,-z,max-page-size=16384 生效证明)
  load_aligns="$("$DEPS_READELF" -W -l "$MPV_LIB" | awk '$1 == "LOAD" { print $NF }')"
  [ -n "$load_aligns" ] || die "读不出 $MPV_LIB 的 LOAD 段"
  bad_align="$(printf '%s\n' "$load_aligns" | grep -vE '^0x(4000|10000|20000)$' || true)"
  [ -z "$bad_align" ] \
    || die "LOAD 段没有按 16KB 对齐(-Wl,-z,max-page-size=16384 未生效):$(printf '%s' "$load_aligns" | tr '\n' ' ')"
  check_mpv_objects_no_build_path "$REPO" "$DEPS_READ_PREFIX" "$FF_INSTALL" "${DEPS_ANDROID_NDK:-}"
  check_no_build_path "$MPV_LIB"
  check_stripped_no_build_path "$MPV_LIB"
  # 后端与许可开关:全部来自构建目录的 config.h(HAVE_<FEATURE> 由 meson 的 features 生成)。
  # audiotrack 没有额外依赖、走 mpv 默认(auto),所以这里断言它确实在 Android 上被启用。
  for want in HAVE_ANDROID=1 HAVE_AAUDIO=1 HAVE_OPENSLES=1 HAVE_AUDIOTRACK=1 \
              HAVE_EGL_ANDROID=1 HAVE_VULKAN=1 HAVE_ANDROID_MEDIA_NDK=1 \
              HAVE_GL=1 HAVE_ZLIB=1 HAVE_GPL=0; do
    config_h_is "${want%%=*}" "${want##*=}" \
      || die "config.h 的 ${want%%=*} 不是 ${want##*=}(实际:$(awk -v n="${want%%=*}" '$1 == "#define" && $2 == n { print $3; exit }' "$WORK/build/config.h"))"
  done
  # uchardet 跟随 iconv 的可用性(API >= 28 才有),断言它与本次决策一致。
  want_uchardet=0
  [ "$UCHARDET" = enabled ] && want_uchardet=1
  config_h_is HAVE_UCHARDET "$want_uchardet" \
    || die "config.h 的 HAVE_UCHARDET 不是 $want_uchardet(UCHARDET=$UCHARDET)"
  # 导出符号:客户端 API 与渲染 API 必须在,mpv 的 JNI 入口(misc/jni.c)要链到
  # FFmpeg 的 av_jni_* 上。mpv 0.41 没有 mpv_lavc_set_java_vm,这里以 av_jni_get_java_vm /
  # av_jni_set_java_vm 之一出现作为 JNI 入口存在的证据。
  "$DEPS_NM" -D "$MPV_LIB" > "$WORK/nm-dynamic.txt"
  for sym in mpv_create mpv_render_context_create; do
    grep -qE " [TtWw] $sym\$" "$WORK/nm-dynamic.txt" || die "缺少导出符号 $sym"
  done
  # FFmpeg 的共享库带符号版本(如 av_jni_get_java_vm@LIBAVCODEC_62),所以匹配时允许 @ 后缀。
  if ! grep -qE ' av_jni_(get|set)_java_vm(@[^ ]*)?$' "$WORK/nm-dynamic.txt"; then
    die "没有 mpv JNI 入口(misc/jni.c 未编入或 av_jni_* 未被引用)"
  fi
  # 记录构建元信息(补丁集指纹 / API / uchardet 决策),供 verify-android 与打包脚本对账,
  # 避免“改了 mpv 补丁但未重编 libmpv.so”时元数据自证。
  MPV_PATCH_COUNT=0
  MPV_PATCH_DIGEST=""
  MPV_PATCH_LIST_SHA=""
  if [ -f "$MPV_PATCH_LIST" ]; then
    MPV_PATCH_COUNT=$(sed -e 's/#.*//' "$MPV_PATCH_LIST" | awk 'NF' | wc -l | tr -d ' ')
    MPV_PATCH_LIST_SHA=$(shasum -a 256 "$MPV_PATCH_LIST" | awk '{ print $1 }')
    MPV_PATCH_DIGEST=$(while IFS= read -r _p; do
      [ -n "$_p" ] || continue
      shasum -a 256 "$MPV_PATCH_DIR/$_p" | awk '{ print $1 }'
    done < <(sed -e 's/#.*//' "$MPV_PATCH_LIST" | awk 'NF { print $1 }') | shasum -a 256 | awk '{ print $1 }')
  fi
  {
    printf 'mpv_version=0.41.0\n'
    printf 'target=%s\n' "$TARGET"
    printf 'platform=%s\n' "$PLATFORM"
    printf 'android_api=%s\n' "${DEPS_ANDROID_API:-26}"
    printf 'uchardet=%s\n' "${UCHARDET:-disabled}"
    printf 'mpv_patches_count=%s\n' "$MPV_PATCH_COUNT"
    printf 'mpv_patches_digest=%s\n' "$MPV_PATCH_DIGEST"
    printf 'mpv_patches_txt_sha256=%s\n' "$MPV_PATCH_LIST_SHA"
  } > "$PREFIX/MPV-BUILD-INFO.txt"
else
  # Apple:检查 Mach-O 加载命令(LC_ID_DYLIB / LC_LOAD_DYLIB / LC_RPATH),不再扫整份 strings。
  #   * 这里保持原有 Apple 构建语义:链接参数与产物内容都没变,只是把检查从"扫 strings"
  #     换成"看加载命令";-Dc_link_args 里的 -needed_library,$PREFIX/lib/libMoltenVK.dylib
  #     仍会出现在 config.h 的 CONFIGURATION 字符串里,检查时排除已知的 $PREFIX/lib 依赖
  #     (该项与 Android 无关,后续 Apple 路径清理单独处理);
  #   * 而且原写法 `strings "$lib" | grep -qF` 在 set -o pipefail 下会被 SIGPIPE(141)
  #     打成"失败",这条检查其实从来没有生效过。
  # 判定规则(用主检出里已发布的 Apple 产物校验过,不会误杀):
  #   * 允许 @rpath/ @loader_path/ @executable_path/ 相对项与系统路径(/usr/lib、/System);
  #   * 允许 $PREFIX/ 下的绝对路径:libMoltenVK.dylib(-needed_library)、libfribidi.*、
  #     libplacebo.* 现在都是 $PREFIX/lib 里的绝对路径,打包阶段 build-mpv-frameworks.sh
  #     会统一改写成 @rpath/...(现有 libmpv.2.dylib 的 otool -L 即是改写后的样子);
  #   * 其余任何含 $REPO 的条目都算泄漏($WORK 构建目录、源码树等),直接失败。
  for want in HAVE_ZLIB=1 HAVE_GPL=0; do
    config_h_is "${want%%=*}" "${want##*=}" \
      || die "config.h 的 ${want%%=*} 不是 ${want##*=}(实际:$(awk -v n="${want%%=*}" '$1 == "#define" && $2 == n { print $3; exit }' "$WORK/build/config.h"))"
  done
  for lib in "$PREFIX"/lib/libmpv.*.dylib; do
    [ -f "$lib" ] || continue
    check_apple_load_paths "$lib" "$PREFIX/"
  done
fi
echo "[built] libmpv 0.41.0 ($TARGET) -> $PREFIX/lib"
