#!/usr/bin/env bash
# 构建 host 侧的 glslc(FFmpeg 的 spirv_compiler 需要它预编译 3 个滤镜的 SPIR-V)。
# 用法: ./lux/build/build-host-tools.sh [--force]
#
# 只用 deps.lock 里锁定的 shaderc / glslang / SPIRV-Tools / SPIRV-Headers 源码。
# 产物在 lux/.build/host-tools/install/bin/glslc,由 ffmpeg-ios.conf 的 --glslc= 使用。
set -euo pipefail
REPO="$(cd "$(dirname "$0")/../.." && pwd)"

# 某些 CI/沙箱会设置不完整的 GIT_CONFIG_COUNT(有 COUNT 没有 KEY_0),git 连配置都解析不了。
if [ -n "${GIT_CONFIG_COUNT:-}" ] && { [ -z "${GIT_CONFIG_KEY_0:-}" ] || [ -z "${GIT_CONFIG_VALUE_0:-}" ]; }; then
  unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0
fi

# 主检出(git worktree list 的第一条工作树);与本检出相同时置空,非 git 目录或 git 失败时也置空。
MAIN_WORKTREE="$(git -C "$REPO" worktree list --porcelain 2>/dev/null |
  awk '/^worktree / { print substr($0, 10); exit }')" || MAIN_WORKTREE=""
if [ -z "$MAIN_WORKTREE" ] || [ "$MAIN_WORKTREE" = "$REPO" ]; then
  MAIN_WORKTREE=""
fi

# 依赖源码缓存:LUX_DEPS_SRC 显式指定时必须存在(不静默回退);未指定时用本 worktree 的
# lux/.build/deps/src,单个归档缺失再按文件粒度只读回退主检出。
SRC="${LUX_DEPS_SRC:-$REPO/lux/.build/deps/src}"
if [ -n "${LUX_DEPS_SRC:-}" ] && [ ! -d "$SRC" ]; then
  echo "build-host-tools.sh: LUX_DEPS_SRC=$LUX_DEPS_SRC 不存在(显式指定的缓存目录必须存在,不会回退)" >&2
  exit 1
fi
SRC_FALLBACK=""
if [ -z "${LUX_DEPS_SRC:-}" ] && [ -n "$MAIN_WORKTREE" ] && [ -d "$MAIN_WORKTREE/lux/.build/deps/src" ]; then
  SRC_FALLBACK="$MAIN_WORKTREE/lux/.build/deps/src"
fi

. "$REPO/lux/build/deps-lock-common.sh"
LOCK="$REPO/lux/config/deps.lock"

# 归档名 -> deps.lock 里的锁定 sha256(用当前分支的 deps.lock)。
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

# 归档名 -> 路径,且已按 deps.lock 校验 sha256;本 worktree 缺失时按文件粒度回退主检出。
checked_archive() { # $1 archive basename
  local name=$1 path="$SRC/$1" want got
  if [ ! -f "$path" ]; then
    if [ -n "$SRC_FALLBACK" ] && [ -f "$SRC_FALLBACK/$name" ]; then
      path="$SRC_FALLBACK/$name"
    else
      {
        echo "build-host-tools.sh: 缺少依赖源码归档 $SRC/$name"
        [ -n "$SRC_FALLBACK" ] && echo "  主检出的 $SRC_FALLBACK/ 里也没有 $name"
        echo "  先跑 ./lux/build/fetch-deps.sh"
      } >&2
      return 1
    fi
  fi
  if ! want="$(deps_lock_sha_for "$name")"; then
    echo "build-host-tools.sh: deps.lock 里没有 $name 的条目,拒绝解包 $path" >&2
    return 1
  fi
  got="$(deps_lock_sha256 "$path")"
  if [ "$got" != "$want" ]; then
    echo "build-host-tools.sh: $path 的 sha256 与 deps.lock 不符,拒绝解包" >&2
    echo "  deps.lock: $want" >&2
    echo "  实际:      $got" >&2
    return 1
  fi
  printf '%s\n' "$path"
}

ROOT="$REPO/lux/.build/host-tools"
WORK="$ROOT/work"
PREFIX="$ROOT/install"
# macOS 用 sysctl;Linux 等宿主回退 nproc;都没有给 4。
JOBS=$(sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null || echo 4)
FORCE=0
[ "${1:-}" = "--force" ] && FORCE=1

if [ -x "$PREFIX/bin/glslc" ] && [ "$FORCE" != 1 ]; then
  echo "[host-tools] glslc already built: $PREFIX/bin/glslc"
  "$PREFIX/bin/glslc" --version | head -1
  exit 0
fi

SHADERC_ARCHIVE="$(checked_archive v2025.5.tar.gz)"

rm -rf "$WORK/shaderc"; mkdir -p "$WORK/shaderc" "$PREFIX/bin"
tar -C "$WORK/shaderc" -xzf "$SHADERC_ARCHIVE" --strip-components=1

extract_into() { # $1 archive $2 dest
  local tmp="$WORK/.unpack-$$" archive
  archive="$(checked_archive "$1")" || return 1
  rm -rf "$tmp"; mkdir -p "$tmp"
  tar -C "$tmp" -xf "$archive"
  rm -rf "$2"; mkdir -p "$(dirname "$2")"; mv "$tmp"/* "$2"
  rm -rf "$tmp"
}
mkdir -p "$WORK/shaderc/third_party"
extract_into 7a47e2531cb334982b2a2dd8513dca0a3de4373d.tar.gz "$WORK/shaderc/third_party/glslang"
extract_into 262bdab48146c937467f826699a40da0fdfc0f1a.tar.gz "$WORK/shaderc/third_party/spirv-tools"
extract_into b824a462d4256d720bebb40e78b9eb8f78bbb305.tar.gz "$WORK/shaderc/third_party/spirv-tools/external/spirv-headers"
mkdir -p "$WORK/shaderc/third_party/glslang/External" "$WORK/shaderc/third_party/spirv-tools/external"
ln -sfn ../../spirv-tools "$WORK/shaderc/third_party/glslang/External/spirv-tools"

SDK=$(xcrun --sdk macosx --show-sdk-path)
cmake -S "$WORK/shaderc" -B "$WORK/shaderc/build-host" \
  -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
  -DSHADERC_SKIP_TESTS=ON -DSHADERC_SKIP_EXAMPLES=ON -DENABLE_GLSLANG_BINARIES=ON \
  -DCMAKE_INSTALL_PREFIX="$PREFIX" \
  -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_SYSROOT="$SDK" \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
  -DCMAKE_POSITION_INDEPENDENT_CODE=ON > "$ROOT/configure.log" 2>&1 \
  || { tail -40 "$ROOT/configure.log" >&2; exit 1; }
cmake --build "$WORK/shaderc/build-host" --target glslc_exe -j"$JOBS" > "$ROOT/build.log" 2>&1 \
  || { tail -40 "$ROOT/build.log" >&2; exit 1; }

BIN=$(find "$WORK/shaderc/build-host" -path '*/glslc/glslc' -type f | head -1)
[ -n "$BIN" ] || { echo "glslc not produced" >&2; exit 1; }
cp "$BIN" "$PREFIX/bin/glslc"; chmod 755 "$PREFIX/bin/glslc"
"$PREFIX/bin/glslc" --version | head -1
echo "[host-tools] glslc -> $PREFIX/bin/glslc"
