# 依赖构建的目标设置(F2-2)。由 build-deps.sh source。
# 只设定变量;不做任何构建。
#
# 支持的目标:
#   macos-arm64 / ios-arm64 / ios-sim-arm64   Apple(需要 Xcode 与 xcrun)
#   android-arm64   (arm64-v8a)               Android 8.0+(API 26),NDK
#   android-armv7a  (armeabi-v7a)             Android 8.0+(API 26),NDK
#   windows-x64     (x86_64-w64-windows-gnu)  Windows 10 21H2+,MSYS2 CLANG64 / llvm-mingw
#
# 出口变量:
#   Apple:   DEPS_SDK / DEPS_HOST / DEPS_MIN_VERSION / DEPS_MESON_CROSS / DEPS_CMAKE_SYSTEM ...
#   Android: DEPS_IS_ANDROID=yes / DEPS_ANDROID_{ABI,API,NDK,TOOLCHAIN,SYSROOT,CMAKE_TOOLCHAIN}
#   两者:    DEPS_PREFIX / DEPS_CFLAGS / DEPS_LDFLAGS / DEPS_CC / DEPS_CXX / DEPS_AR /
#            DEPS_RANLIB / DEPS_STRIP / DEPS_READELF / DEPS_NM / DEPS_MESON_CROSS / DEPS_CMAKE_SYSTEM
#   DEPS_CFLAGS/DEPS_LDFLAGS 是给 autotools/CMake/zlib 用的"全量"标志;meson 交叉文件里的
#   [built-in options] 与它们同源,但 meson 的 -Dc_args 会整体覆盖该默认值,所以 build-deps.sh
#   给 meson 传参时还要再带上 DEPS_CFLAGS(build-deps.sh 里 DEPS_DEBUG_CFLAGS)。

# 把参数列表渲染成 meson 交叉文件里的字符串数组:'a' -> ['a']。
deps_meson_list() {
    local out="" a
    for a in "$@"; do out="$out${out:+, }'$a'"; done
    printf '[%s]' "$out"
}

# NDK host prebuilt 目录名(如 darwin-x86_64 / darwin-arm64 / linux-x86_64)。
deps_android_host_tag() {
    local os arch
    case "$(uname -s)" in
        Darwin) os=darwin ;;
        Linux)  os=linux ;;
        *)      os="$(uname -s | tr '[:upper:]' '[:lower:]')" ;;
    esac
    case "$(uname -m)" in
        arm64|aarch64) arch=arm64 ;;
        x86_64|amd64)  arch=x86_64 ;;
        *)             arch="$(uname -m)" ;;
    esac
    printf '%s-%s\n' "$os" "$arch"
}

# 在 $1(toolchains/llvm/prebuilt)下挑一个可用的 host 目录:按宿主 tag、同 OS 的 x86_64、
# 同 OS 的任意目录、任意目录的顺序回退。r27 及更早的 NDK 只有 darwin-x86_64(Apple Silicon
# 通过 Rosetta 运行),所以不能只认 uname -m 对应的那一个。
deps_android_pick_host_prebuilt() {
    local base="$1" want os tag d
    want="$(deps_android_host_tag)"
    os="${want%%-*}"
    for tag in "$want" "$os-x86_64" "$os-arm64" "$os-aarch64"; do
        if [ -d "$base/$tag" ]; then printf '%s\n' "$base/$tag"; return 0; fi
    done
    for d in "$base/$os"-*; do
        if [ -d "$d" ]; then printf '%s\n' "$d"; return 0; fi
    done
    for d in "$base"/*; do
        if [ -d "$d" ]; then printf '%s\n' "$d"; return 0; fi
    done
    return 1
}

# 在候选目录里按「目录名的版本号元组」选版本最大的一个,输出该目录(没有候选时什么都不输出)。
# 不用 sort -V:旧 macOS 的 BSD sort 不支持它,而且管道会掩盖上游失败;也不按完整路径排序
# (不同 SDK 根的父路径会混进比较)。这里只比较 basename 里的数字段,用 awk 逐段比较。
deps_newest_version_dir() {
    awk '
      {
        path = $0
        if (path == "") next
        n = split(path, parts, "/")
        m = split(parts[n], nums, /[^0-9]+/)
        key = "v"                      # 前缀让比较走字符串而不是数字(awk 会把纯数字串当数)
        for (i = 1; i <= m; i++) if (nums[i] != "") key = key sprintf("%010d", nums[i])
        if (best == "" || key > bestkey) { best = path; bestkey = key }
      }
      END { if (best != "") print best }
    '
}

# 按 LUX_ANDROID_NDK -> ANDROID_NDK_HOME -> ANDROID_NDK_ROOT -> $ANDROID_HOME/ndk/*
# -> $ANDROID_SDK_ROOT/ndk/* -> $HOME/Library/Android/sdk/ndk/*(同组取最高版本)查找 NDK。
deps_android_find_ndk() {
    local cand root d cands="" ndk
    for cand in "${LUX_ANDROID_NDK:-}" "${ANDROID_NDK_HOME:-}" "${ANDROID_NDK_ROOT:-}"; do
        [ -n "$cand" ] || continue
        if [ -f "$cand/source.properties" ] && [ -d "$cand/toolchains/llvm/prebuilt" ]; then
            printf '%s\n' "$cand"
            return 0
        fi
        echo "deps-target: $cand 不是有效的 NDK(缺 source.properties 或 toolchains/llvm/prebuilt)" >&2
        return 1
    done
    for root in "${ANDROID_HOME:-}" "${ANDROID_SDK_ROOT:-}" "${HOME:-}/Library/Android/sdk"; do
        [ -n "$root" ] || continue
        [ -d "$root/ndk" ] || continue
        for d in "$root"/ndk/*; do
            [ -f "$d/source.properties" ] || continue
            cands="$cands$d"$'\n'
        done
    done
    if [ -n "$cands" ]; then
        ndk="$(printf '%s' "$cands" | deps_newest_version_dir)"
        if [ -n "$ndk" ] && [ -d "$ndk" ]; then
            printf '%s\n' "$ndk"
            return 0
        fi
        echo "deps-target: SDK 的 ndk/ 目录里没能选出可用的 NDK;候选: $(printf '%s' "$cands" | tr '\n' ' ')" >&2
        return 1
    fi
    cat >&2 <<'MSG'
deps-target: 找不到 Android NDK。请设置下列任一变量,或把 NDK 装到 SDK 的 ndk/ 目录下:
  LUX_ANDROID_NDK / ANDROID_NDK_HOME / ANDROID_NDK_ROOT = <ndk 根目录>
  $ANDROID_HOME/ndk/<version> / $HOME/Library/Android/sdk/ndk/<version>
最低要求:r23(本仓库实测 r27d)。
MSG
    return 1
}

deps_target_setup() {
    DEPS_IS_ANDROID=no
    DEPS_IS_WINDOWS=no
    DEPS_IS_CROSS=no
    case "$1" in
        android-arm64|android-armv7a) deps_android_target_setup "$1"; return $? ;;
        windows-x64) deps_windows_target_setup "$1"; return $? ;;
    esac
    DEPS_TARGET="$1"
    local sdk sdkname minflag
    case "$1" in
        macos-arm64)
            sdkname=macosx; minflag="-mmacosx-version-min=14.0"; DEPS_HOST="aarch64-apple-darwin" ;;
        ios-arm64)
            sdkname=iphoneos; minflag="-miphoneos-version-min=17.0"; DEPS_HOST="aarch64-apple-darwin" ;;
        ios-sim-arm64)
            sdkname=iphonesimulator; minflag="-mios-simulator-version-min=17.0"; DEPS_HOST="aarch64-apple-darwin" ;;
        *) echo "unknown deps target: $1" >&2; return 1 ;;
    esac
    sdk="$(xcrun --sdk "$sdkname" --show-sdk-path)" || { echo "xcrun SDK $sdkname unavailable" >&2; return 1; }
    DEPS_SDK="$sdk"
    DEPS_PREFIX="$REPO/lux/.build/deps/$1/install"
    DEPS_CFLAGS="-arch arm64 $minflag -isysroot $sdk -fPIC -O2"
    DEPS_LDFLAGS="-arch arm64 $minflag -isysroot $sdk"
    local cc; cc="$(xcrun --sdk "$sdkname" -f clang)"
    # meson 交叉文件:同一份给所有 meson 库用
    local cross="$REPO/lux/.build/deps/$1/meson-cross.ini"
    mkdir -p "$(dirname "$cross")"
    cat > "$cross" <<CROSS
[binaries]
c = '$cc'
cpp = '$(xcrun --sdk "$sdkname" -f clang++)'
objc = '$cc'
objcpp = '$(xcrun --sdk "$sdkname" -f clang++)'
ar = '$(xcrun --sdk "$sdkname" -f ar)'
strip = '$(xcrun --sdk "$sdkname" -f strip)'
pkg-config = '$(command -v pkg-config)'
[host_machine]
system = 'darwin'
cpu_family = 'aarch64'
cpu = 'aarch64'
endian = 'little'
[built-in options]
c_args = ['-arch', 'arm64', '${minflag}', '-isysroot', '$sdk', '-fPIC']
c_link_args = ['-arch', 'arm64', '${minflag}', '-isysroot', '$sdk']
cpp_args = ['-arch', 'arm64', '${minflag}', '-isysroot', '$sdk', '-fPIC']
cpp_link_args = ['-arch', 'arm64', '${minflag}', '-isysroot', '$sdk']
objc_args = ['-arch', 'arm64', '${minflag}', '-isysroot', '$sdk', '-fPIC']
objc_link_args = ['-arch', 'arm64', '${minflag}', '-isysroot', '$sdk']
CROSS
    DEPS_MESON_CROSS="--cross-file $cross"
    # autotools / cmake 使用的编译器与 CMake 系统名(iOS 必须声明 iOS,否则 cmake 会按 macOS 构建)
    DEPS_CC="$cc"
    DEPS_CXX="$(xcrun --sdk "$sdkname" -f clang++)"
    DEPS_AR="$(xcrun --sdk "$sdkname" -f ar)"
    DEPS_RANLIB="$(xcrun --sdk "$sdkname" -f ranlib)"
    case "$1" in
        ios-*) DEPS_CMAKE_SYSTEM="-DCMAKE_SYSTEM_NAME=iOS -DCMAKE_MACOSX_BUNDLE=OFF" ;;  # 工具不打成 bundle
        *)     DEPS_CMAKE_SYSTEM="" ;;
    esac
    DEPS_MIN_VERSION="${minflag##*=}"
}

# Android 目标(NDK 统一工具链):android-arm64 -> arm64-v8a,android-armv7a -> armeabi-v7a。
# 最低 API 26(Android 8.0);16KB 页对齐与 --build-id=sha1 写进 DEPS_LDFLAGS,因为 Android 15
# 起要求 .so 的 LOAD 段按 16KB 对齐,Google Play 也从 2025-11 起强制。
deps_android_target_setup() {
    DEPS_TARGET="$1"
    DEPS_IS_ANDROID=yes
    local abi triple cpu_family cpu ndk toolchain sysroot api arch_flags=""
    case "$1" in
        android-arm64)
            abi=arm64-v8a; triple=aarch64-linux-android; cpu_family=aarch64; cpu=aarch64 ;;
        android-armv7a)
            abi=armeabi-v7a; triple=armv7a-linux-androideabi; cpu_family=arm; cpu=armv7a
            # armeabi-v7a 保证 NEON + softfp(NDK 默认 ABI;软/硬浮点由 softfp 统一)。
            # OpenSSL / dav1d / zlib 的汇编与探测都读这几个标志。
            arch_flags="-march=armv7-a -mfpu=neon -mfloat-abi=softfp" ;;
        *) echo "unknown deps target: $1" >&2; return 1 ;;
    esac
    api="${LUX_ANDROID_API:-26}"
    case "$api" in
        ''|*[!0-9]*) echo "deps-target: LUX_ANDROID_API 必须是数字(当前 '$api')" >&2; return 1 ;;
    esac
    # 本仓库承诺的最低系统是 Android 8.0(API 26):更低的 API 没有 16KB 页/新版 NDK 运行时支持。
    if [ "$api" -lt 26 ]; then
        echo "deps-target: LUX_ANDROID_API=$api 低于下限 26(Android 8.0);请用 26 或更高" >&2
        return 1
    fi
    ndk="$(deps_android_find_ndk)" || return 1
    # 空值/非目录必须当场拦住:后面有 cd "$ndk",空串会 cd 到当前目录,错误会跑偏到很远的地方。
    if [ -z "$ndk" ] || [ ! -d "$ndk" ]; then
        echo "deps-target: NDK 路径为空或不是目录:${ndk:-<空>}" >&2
        return 1
    fi
    ndk="$(cd "$ndk" && pwd)" || { echo "deps-target: 无法进入 NDK 目录 $ndk" >&2; return 1; }
    toolchain="$(deps_android_pick_host_prebuilt "$ndk/toolchains/llvm/prebuilt")" \
        || { echo "deps-target: $ndk/toolchains/llvm/prebuilt 下没有可用的 host 目录" >&2; return 1; }
    [ -x "$toolchain/bin/${triple}${api}-clang" ] \
        || { echo "deps-target: 找不到 $toolchain/bin/${triple}${api}-clang(NDK 或 API 级别不对?)" >&2; return 1; }
    sysroot="$toolchain/sysroot"

    # NDK sysroot 里的 libc++_shared.so(所有 C++ 依赖都动态链接它,打包时要进 APK):
    # 64 位在 aarch64-linux-android/,32 位在 arm-linux-androideabi/ —— 注意不是
    # armv7a-linux-androideabi/,这里最容易写错。
    local libdir
    case "$abi" in
        arm64-v8a)   libdir=aarch64-linux-android ;;
        armeabi-v7a) libdir=arm-linux-androideabi ;;
    esac
    DEPS_ANDROID_CPP_SHARED="$sysroot/usr/lib/$libdir/libc++_shared.so"
    if [ ! -f "$DEPS_ANDROID_CPP_SHARED" ]; then
        echo "deps-target: NDK sysroot 里找不到 libc++_shared.so:$DEPS_ANDROID_CPP_SHARED" >&2
        return 1
    fi

    DEPS_ANDROID_ABI="$abi"
    DEPS_ANDROID_API="$api"
    DEPS_ANDROID_NDK="$ndk"
    DEPS_ANDROID_TOOLCHAIN="$toolchain"
    DEPS_ANDROID_SYSROOT="$sysroot"
    DEPS_ANDROID_CMAKE_TOOLCHAIN="$ndk/build/cmake/android.toolchain.cmake"
    DEPS_ANDROID_NDK_VERSION="$(sed -n 's/^Pkg\.Revision *= *//p' "$ndk/source.properties" 2>/dev/null | head -1)"
    DEPS_HOST="$triple"
    DEPS_PREFIX="$REPO/lux/.build/deps/$1/install"

    DEPS_CFLAGS="--sysroot=$sysroot -fPIC -O2"
    # max-page-size=16384:16KB 页对齐;--build-id=sha1:让 .so 带稳定的 build-id,
    # 便于把 Play 上的崩溃栈对回符号表(ndk-stack / llvm-symbolizer)。
    DEPS_LDFLAGS="--sysroot=$sysroot -Wl,-z,max-page-size=16384 -Wl,--build-id=sha1"
    if [ -n "$arch_flags" ]; then
        DEPS_CFLAGS="$DEPS_CFLAGS $arch_flags"
        DEPS_LDFLAGS="$DEPS_LDFLAGS $arch_flags"
    fi

    DEPS_CC="$toolchain/bin/${triple}${api}-clang"
    DEPS_CXX="$toolchain/bin/${triple}${api}-clang++"
    DEPS_AR="$toolchain/bin/llvm-ar"
    DEPS_RANLIB="$toolchain/bin/llvm-ranlib"
    DEPS_STRIP="$toolchain/bin/llvm-strip"
    DEPS_READELF="$toolchain/bin/llvm-readelf"
    DEPS_NM="$toolchain/bin/llvm-nm"
    # 打包脚本(后续任务)用 NDK 自带的 objcopy 处理产物。
    DEPS_ANDROID_OBJCOPY="$toolchain/bin/llvm-objcopy"

    local cross="$REPO/lux/.build/deps/$1/meson-cross.ini"
    mkdir -p "$(dirname "$cross")"
    local cflags_list ldflds_list
    # shellcheck disable=SC2086  # 需要按空白拆成 meson 的字符串数组
    cflags_list="$(deps_meson_list $DEPS_CFLAGS)"
    # shellcheck disable=SC2086
    ldflds_list="$(deps_meson_list $DEPS_LDFLAGS)"
    cat > "$cross" <<CROSS
[binaries]
c = '$DEPS_CC'
cpp = '$DEPS_CXX'
ar = '$DEPS_AR'
strip = '$DEPS_STRIP'
pkg-config = '$(command -v pkg-config)'
[host_machine]
system = 'android'
cpu_family = '$cpu_family'
cpu = '$cpu'
endian = 'little'
[properties]
# 交叉编译:Android 可执行文件不能在本机运行,禁止 meson 试跑。
needs_exe_wrapper = true
[built-in options]
c_args = $cflags_list
c_link_args = $ldflds_list
cpp_args = $cflags_list
cpp_link_args = $ldflds_list
CROSS
    DEPS_MESON_CROSS="--cross-file $cross"
    # NDK 的 CMake 工具链(uchardet / shaderc)。CMAKE_FIND_ROOT_PATH 加上依赖前缀,
    # 让 find_library/find_package 也能看到本目标已装好的库。
    DEPS_CMAKE_SYSTEM="-DCMAKE_TOOLCHAIN_FILE=$DEPS_ANDROID_CMAKE_TOOLCHAIN -DANDROID_ABI=$DEPS_ANDROID_ABI -DANDROID_PLATFORM=android-$DEPS_ANDROID_API -DANDROID_STL=c++_shared -DCMAKE_FIND_ROOT_PATH=$DEPS_PREFIX"
    echo "[deps-target] $1: NDK r${DEPS_ANDROID_NDK_VERSION:-?} $DEPS_ANDROID_ABI API $DEPS_ANDROID_API ($(basename "$DEPS_ANDROID_TOOLCHAIN"))"
}

# Windows x64 路径转换助手:
#   MSYS2 CLANG64 下的 cmake.exe / meson.exe / pkgconf.exe / clang.exe 均为原生 Win32 程序,
#   写入配置文件(meson-cross.ini / *.pc)或拼接在 -I/-L/-DCMAKE_*_COMPILER 内的路径
#   必须使用 Windows 混合路径(D:/...)且工具路径带 .exe 后缀。
deps_win_path() {
    if command -v cygpath >/dev/null 2>&1; then
        cygpath -m "$1"
    else
        printf '%s\n' "$1"
    fi
}

deps_win_exe_path() {
    local p="$1"
    if [ -n "$p" ] && command -v cygpath >/dev/null 2>&1; then
        case "$p" in
            *.exe|*.EXE|*.cmd|*.bat) ;;
            *)
                if [ -f "${p}.exe" ]; then
                    p="${p}.exe"
                fi
                ;;
        esac
        cygpath -m "$p"
    else
        printf '%s\n' "$p"
    fi
}

# Windows x64 目标(MSYS2 CLANG64 原生优先,亦兼容 llvm-mingw 交叉编译):
#   * 运行库:UCRT(Windows 10 21H2+ 原生内置 ucrtbase.dll)
#   * 编译器:Clang/LLD(x86_64-w64-windows-gnu)
#   * 最低系统:_WIN32_WINNT=0x0A00 (Windows 10)
deps_windows_target_setup() {
    DEPS_TARGET="$1"
    DEPS_IS_WINDOWS=yes
    DEPS_HOST="x86_64-w64-mingw32"
    DEPS_PREFIX="$REPO/lux/.build/deps/$1/install"
    DEPS_PREFIX_WIN="$(deps_win_path "$DEPS_PREFIX")"

    local uname_s
    uname_s="$(uname -s 2>/dev/null || echo unknown)"
    case "$uname_s" in
        MINGW*|MSYS*|CYGWIN*)
            DEPS_IS_CROSS=no
            DEPS_CC="${LUX_WIN_CC:-$(command -v clang || true)}"
            DEPS_CXX="${LUX_WIN_CXX:-$(command -v clang++ || true)}"
            DEPS_AR="${LUX_WIN_AR:-$(command -v llvm-ar || command -v ar || true)}"
            DEPS_RANLIB="${LUX_WIN_RANLIB:-$(command -v llvm-ranlib || command -v ranlib || true)}"
            DEPS_STRIP="${LUX_WIN_STRIP:-$(command -v llvm-strip || command -v strip || true)}"
            DEPS_NM="${LUX_WIN_NM:-$(command -v llvm-nm || command -v nm || true)}"
            DEPS_OBJDUMP="${LUX_WIN_OBJDUMP:-$(command -v llvm-objdump || command -v objdump || true)}"
            DEPS_OBJCOPY="${LUX_WIN_OBJCOPY:-$(command -v llvm-objcopy || command -v objcopy || true)}"
            DEPS_WINDRES="${LUX_WIN_WINDRES:-$(command -v llvm-windres || command -v windres || true)}"
            DEPS_PKG_CONFIG="${LUX_WIN_PKG_CONFIG:-$(command -v pkg-config || command -v pkgconf || true)}"
            ;;
        *)
            DEPS_IS_CROSS=yes
            local pfx="${LUX_WIN_CROSS_PREFIX:-x86_64-w64-mingw32-}"
            DEPS_CC="${LUX_WIN_CC:-$(command -v "${pfx}clang" || command -v "${pfx}gcc" || true)}"
            DEPS_CXX="${LUX_WIN_CXX:-$(command -v "${pfx}clang++" || command -v "${pfx}g++" || true)}"
            DEPS_AR="${LUX_WIN_AR:-$(command -v "${pfx}ar" || command -v llvm-ar || true)}"
            DEPS_RANLIB="${LUX_WIN_RANLIB:-$(command -v "${pfx}ranlib" || command -v llvm-ranlib || true)}"
            DEPS_STRIP="${LUX_WIN_STRIP:-$(command -v "${pfx}strip" || command -v llvm-strip || true)}"
            DEPS_NM="${LUX_WIN_NM:-$(command -v "${pfx}nm" || command -v llvm-nm || true)}"
            DEPS_OBJDUMP="${LUX_WIN_OBJDUMP:-$(command -v "${pfx}objdump" || command -v llvm-objdump || true)}"
            DEPS_OBJCOPY="${LUX_WIN_OBJCOPY:-$(command -v "${pfx}objcopy" || command -v llvm-objcopy || true)}"
            DEPS_WINDRES="${LUX_WIN_WINDRES:-$(command -v "${pfx}windres" || command -v llvm-windres || true)}"
            DEPS_PKG_CONFIG="${LUX_WIN_PKG_CONFIG:-$(command -v pkg-config || command -v pkgconf || true)}"
            ;;
    esac

    [ -n "$DEPS_CC" ] || { echo "deps-target: 找不到 Windows x64 C 编译器(需 MSYS2 CLANG64 clang 或 llvm-mingw)" >&2; return 1; }
    [ -n "$DEPS_CXX" ] || { echo "deps-target: 找不到 Windows x64 C++ 编译器" >&2; return 1; }

    local cc_win cxx_win ar_win strip_win windres_win pkgcfg_win
    cc_win="$(deps_win_exe_path "$DEPS_CC")"
    cxx_win="$(deps_win_exe_path "$DEPS_CXX")"
    ar_win="$(deps_win_exe_path "$DEPS_AR")"
    strip_win="$(deps_win_exe_path "$DEPS_STRIP")"
    windres_win="$(deps_win_exe_path "$DEPS_WINDRES")"
    pkgcfg_win="$(deps_win_exe_path "$DEPS_PKG_CONFIG")"

    DEPS_CFLAGS="-O2 -D_WIN32_WINNT=0x0A00 -DWINVER=0x0A00"
    DEPS_LDFLAGS="-Wl,--build-id=sha1"
    DEPS_RUST_TARGET="x86_64-pc-windows-gnullvm"

    local cross="$REPO/lux/.build/deps/$1/meson-cross.ini"
    mkdir -p "$(dirname "$cross")"
    local cflags_list ldflags_list
    # shellcheck disable=SC2086
    cflags_list="$(deps_meson_list $DEPS_CFLAGS)"
    # shellcheck disable=SC2086
    ldflags_list="$(deps_meson_list $DEPS_LDFLAGS)"
    cat > "$cross" <<CROSS
[binaries]
c = '$cc_win'
cpp = '$cxx_win'
ar = '$ar_win'
strip = '$strip_win'
windres = '$windres_win'
pkg-config = '$pkgcfg_win'
[host_machine]
system = 'windows'
cpu_family = 'x86_64'
cpu = 'x86_64'
endian = 'little'
[properties]
needs_exe_wrapper = $([ "$DEPS_IS_CROSS" = yes ] && echo true || echo false)
[built-in options]
c_args = $cflags_list
c_link_args = $ldflags_list
cpp_args = $cflags_list
cpp_link_args = $ldflags_list
CROSS
    if [ "$DEPS_IS_CROSS" = yes ]; then
        DEPS_MESON_CROSS="--cross-file $cross"
    else
        DEPS_MESON_CROSS="--native-file $(deps_win_path "$cross")"
    fi
    DEPS_CMAKE_SYSTEM="-DCMAKE_SYSTEM_NAME=Windows -DCMAKE_SYSTEM_PROCESSOR=AMD64 -DCMAKE_C_COMPILER=$cc_win -DCMAKE_CXX_COMPILER=$cxx_win -DCMAKE_RC_COMPILER=$windres_win -DCMAKE_FIND_ROOT_PATH=$DEPS_PREFIX_WIN"
    echo "[deps-target] $1: $([ "$DEPS_IS_CROSS" = yes ] && echo cross || echo native-msys2) CC=$(basename "$cc_win") RUST=$DEPS_RUST_TARGET"
}
