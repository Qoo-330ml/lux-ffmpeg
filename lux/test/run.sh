#!/usr/bin/env bash
#
# lux/test/run.sh — F0 的端到端验证(只在 macOS arm64 上跑)
#
#   1. 确认 macos-arm64 静态库存在(没有就先构建);
#   2. 在 lux/.build/fixtures/ 里合成一个 12s 的 H.264+AAC mkv(优先用系统 ffmpeg);
#   3. 用 lux/.build/macos-arm64/install/ 里的静态库编译并运行 lux/test/read_mkv.c;
#   4. 断言输出里出现 H.264/AAC 流信息、时长、关键帧偏移、包计数,失败返回非零。
#
# 后续追加的段:
#   6. 补丁集公开 API 探针(patch_probe)
#   7. 12-bit HEVC:VT 候选 + 硬解失败回退(hevc12_probe)
#   8. AV1 解码实测:libdav1d vs 原生 av1(av1_probe,dav1d 小节的实测证据)
#   9. TLS 后端:OpenSSL 对 1.3-only 与 1.2-only 服务端的握手 + HTTP 读取(tls_probe)
#  10. libmpv 冒烟:无头播放夹具到 EOF、software render 上下文、LUX_MPV 允许项(mpv_smoke)
#
# 产物全部写在 lux/.build/ 内。
#
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
LUX=$(cd "$HERE/.." && pwd)
REPO=$(cd "$LUX/.." && pwd)
BUILD_ROOT="$LUX/.build"
TARGET=macos-arm64
BUILD="$BUILD_ROOT/$TARGET"
INSTALL="$BUILD/install"
FIXDIR="$BUILD_ROOT/fixtures"
FIXTURE="$FIXDIR/lux-f0-fixture.mkv"
# libavcodec.a 里的 libdav1d 解码器引用 dav1d_* 符号;dav1d 是静态库(D4),
# 链接时显式列在 libavcodec.a 之后。所有链接 FFmpeg 静态库的探针都要带上它。
DAV1D_LIB="$REPO/lux/.build/deps/$TARGET/install/lib/libdav1d.a"
# D3 起 TLS 后端是 OpenSSL 3.5(静态 libssl.a/libcrypto.a),tscc 用静态 libz.a。
# 链接约定:所有 FFmpeg 静态库之后、-framework 之前追加 -L<deps>/lib -lssl -lcrypto -lz。
# libavutil.a 的 random_seed(OpenSSL RAND_bytes)、libavformat.a 的 tls_openssl、
# libavcodec.a 的 tscc(inflate)都靠这三个库解析。
DEPS_LIB_DIR="$REPO/lux/.build/deps/$TARGET/install/lib"
# P0–P3 静态外部库:libxml2(dash)、libvpx(WebM Alpha)、uavs3d(AVS3)、xevd(EVC)、
# libaribcaption(Apple CoreText ARIB 字幕)、OpenSSL(TLS)与 zlib。
STATIC_EXT_LIBS="-L$DEPS_LIB_DIR -lxml2 -lvpx -luavs3d -lxevd -laribcaption -lssl -lcrypto -lz"
STATIC_APPLE_FWS="-framework CoreFoundation -framework CoreVideo -framework CoreMedia -framework VideoToolbox -framework AudioToolbox -framework Security -framework CoreImage -framework CoreText -framework CoreGraphics"
# B+:libavfilter.a / libswscale.a 的 Vulkan 后端动态引用 shaderc;
# 所有链接这两个归档的探针都要带上它(以及运行时 @rpath)。
SHADERC_LINK="-L$DEPS_LIB_DIR -lshaderc -lc++ -Wl,-rpath,$DEPS_LIB_DIR"
mkdir -p "$DEPS_LIB_DIR/Libshaderc.framework" "$DEPS_LIB_DIR/LibMoltenVK.framework"
ln -sfn ../libshaderc.dylib "$DEPS_LIB_DIR/Libshaderc.framework/Libshaderc"
ln -sfn ../libMoltenVK.dylib "$DEPS_LIB_DIR/LibMoltenVK.framework/LibMoltenVK"
# 旧 OpenSSL 前缀里的 openssl.cnf 可能指向已删除的 worktree;优先用系统配置。
export OPENSSL_CONF="${OPENSSL_CONF:-/etc/ssl/openssl.cnf}"
WORK="$BUILD/test"

export TMPDIR="$BUILD_ROOT/tmp"
mkdir -p "$TMPDIR" "$FIXDIR" "$WORK"

FAILS=0
pass() { printf '[ok]   %s\n' "$*"; }
fail() { printf '[FAIL] %s\n' "$*"; FAILS=$((FAILS + 1)); }

# ---------------------------------------------------------------------------
# 1. 库
# ---------------------------------------------------------------------------
if [ ! -f "$INSTALL/lib/libavformat.a" ]; then
    printf '[run] %s 还没有构建,先构建\n' "$TARGET"
    bash "$LUX/build/build-ffmpeg.sh" "$TARGET" || { echo "build failed"; exit 1; }
fi
for lib in libavformat.a libavcodec.a libavfilter.a libswscale.a libswresample.a libavutil.a; do
    [ -f "$INSTALL/lib/$lib" ] || { echo "missing $INSTALL/lib/$lib"; exit 1; }
done
pass "静态库: $INSTALL/lib/"

# ---------------------------------------------------------------------------
# 2. 夹具
# ---------------------------------------------------------------------------
# 需要 H.264 + AAC,关键帧每 2s(25fps -> -g 50),matroska 容器带 Cues。
gen_fixture() {
    local ffmpeg_bin=$1
    "$ffmpeg_bin" -hide_banner -loglevel error -y \
        -f lavfi -i "testsrc2=size=320x240:rate=25:duration=12" \
        -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=12" \
        -c:v libx264 -preset veryfast -profile:v high -pix_fmt yuv420p \
        -g 50 -keyint_min 50 -sc_threshold 0 -bf 2 \
        -c:a aac -b:a 128k -ac 2 \
        -metadata title="lux f0 fixture" \
        -metadata:s:v:0 encoder="fixture" \
        -f matroska "$FIXTURE"
}

if [ -s "$FIXTURE" ]; then
    pass "夹具已存在: $FIXTURE ($(stat -f %z "$FIXTURE") bytes)"
else
    SYS_FFMPEG=$(command -v ffmpeg || true)
    if [ -z "$SYS_FFMPEG" ]; then
        cat >&2 <<'EOF'
[FAIL] 找不到系统 ffmpeg,PATH 里没有可用的 ffmpeg。
       F0 需要它来合成夹具。两条路:
         a) 安装/暴露一个带 libx264 + AAC 的 ffmpeg 到 PATH;
         b) 在 lux/.build/ 里另外用 --enable-programs 构建一个 LGPL 的 macOS 工具集
            (同样不得 --enable-gpl),然后把它加进 PATH 再跑本脚本。
EOF
        exit 1
    fi
    printf '[run] 用 %s 合成夹具 -> %s\n' "$SYS_FFMPEG" "$FIXTURE"
    if ! gen_fixture "$SYS_FFMPEG"; then
        echo "[FAIL] 合成夹具失败(系统 ffmpeg 可能没有 libx264)"; exit 1
    fi
    pass "夹具已生成: $FIXTURE ($(stat -f %z "$FIXTURE") bytes)"
fi

# ---------------------------------------------------------------------------
# 3. 编译 read_mkv
# ---------------------------------------------------------------------------
BIN="$WORK/read_mkv"
SDK=$(xcrun --sdk macosx --show-sdk-path)
printf '[run] 编译 read_mkv.c\n'
if ! xcrun --sdk macosx clang -arch arm64 -mmacosx-version-min=14.0 -isysroot "$SDK" \
        -Wall -Wextra -Wno-unused-parameter -O1 \
        -I"$INSTALL/include" \
        -o "$BIN" "$LUX/test/read_mkv.c" \
        "$INSTALL/lib/libavformat.a" "$INSTALL/lib/libavcodec.a" \
        "$DAV1D_LIB" \
        "$INSTALL/lib/libavfilter.a" "$INSTALL/lib/libswscale.a" \
        "$INSTALL/lib/libswresample.a" "$INSTALL/lib/libavutil.a" \
        $STATIC_EXT_LIBS $SHADERC_LINK \
        $STATIC_APPLE_FWS \
        > "$WORK/compile.log" 2>&1; then
    cat "$WORK/compile.log" >&2
    echo "[FAIL] read_mkv 编译/链接失败"; exit 1
fi
pass "read_mkv 编译链接成功: $BIN"

if ! xcrun --sdk macosx vtool -show-build "$BIN" 2>/dev/null | grep -q "platform MACOS"; then
    fail "read_mkv 不是 macOS 可执行文件"
fi
grep -q "LGPL version 2.1 or later" <(strings "$INSTALL/lib/libavutil.a") \
    && pass "链接进二进制的 libavutil 是 LGPL 版本" || fail "二进制里没有 LGPL 许可字符串"

# ---------------------------------------------------------------------------
# 4. 运行
# ---------------------------------------------------------------------------
printf '[run] 运行 read_mkv %s\n' "$FIXTURE"
OUT="$WORK/read_mkv.out"
if ! "$BIN" "$FIXTURE" > "$OUT" 2>"$WORK/read_mkv.err"; then
    cat "$WORK/read_mkv.err" >&2
    cat "$OUT" >&2
    echo "[FAIL] read_mkv 退出码非零"; exit 1
fi
cat "$OUT"
[ -s "$WORK/read_mkv.err" ] && { echo "--- stderr:"; cat "$WORK/read_mkv.err"; }

# ---------------------------------------------------------------------------
# 5. 断言
# ---------------------------------------------------------------------------
grep -q "^avutil_license: LGPL" "$OUT" && pass "avutil_license 以 LGPL 开头" \
    || fail "avutil_license 不是 LGPL"
grep -q "^streams: 2$" "$OUT" && pass "2 路流(video+audio)" || fail "流数量不是 2"
grep -q "type=video codec=h264" "$OUT" && pass "视频流 = H.264" || fail "没找到 H.264 视频流"
grep -q "type=audio codec=aac" "$OUT" && pass "音频流 = AAC" || fail "没找到 AAC 音频流"
grep -q "^format: matroska" "$OUT" && pass "容器 = matroska" || fail "容器不是 matroska"

dur=$(awk '/^duration: /{print $2}' "$OUT")
if awk -v d="$dur" 'BEGIN{exit !(d>=10 && d<=20)}'; then
    pass "时长 $dur s (10–20s 区间)"
else
    fail "时长 '$dur' 不在 10–20s 之间"
fi

grep -q "^first video packet: keyframe=1" "$OUT" && pass "第一个视频包是关键帧" \
    || fail "第一个视频包不是关键帧"
pos=$(sed -n 's/^first video packet: .* pos=\(-\{0,1\}[0-9]*\).*/\1/p' "$OUT")
if [ -n "$pos" ] && [ "$pos" -gt 0 ] 2>/dev/null; then
    pass "第一个视频包在文件内偏移 pos=$pos"
else
    fail "第一个视频包的 pos 非法: '$pos'"
fi

total=$(awk '/^packets_total: /{print $2}' "$OUT")
if [ -n "$total" ] && [ "$total" -gt 100 ] 2>/dev/null; then
    pass "读到 EOF 共 $total 个包(> 100)"
else
    fail "包计数异常: '$total'"
fi
grep -q "^packets_stream_0: " "$OUT" && grep -q "^packets_stream_1: " "$OUT" \
    && pass "两路流都有包计数" || fail "缺少按流的包计数"

# ---------------------------------------------------------------------------
# 6. 补丁集:公开 API 探针
# ---------------------------------------------------------------------------
PROBE="$WORK/patch_probe"
printf '[run] 编译 patch_probe.c\n'
if ! xcrun --sdk macosx clang -arch arm64 -mmacosx-version-min=14.0 -isysroot "$SDK" \
        -Wall -Wextra -Wno-unused-parameter -O1 \
        -I"$INSTALL/include" \
        -o "$PROBE" "$LUX/test/patch_probe.c" \
        "$INSTALL/lib/libavformat.a" "$INSTALL/lib/libavcodec.a" \
        "$DAV1D_LIB" \
        "$INSTALL/lib/libavfilter.a" "$INSTALL/lib/libswscale.a" \
        "$INSTALL/lib/libswresample.a" "$INSTALL/lib/libavutil.a" \
        $STATIC_EXT_LIBS $SHADERC_LINK \
        $STATIC_APPLE_FWS \
        > "$WORK/patch_probe-compile.log" 2>&1; then
    cat "$WORK/patch_probe-compile.log" >&2
    fail "patch_probe 编译/链接失败"
else
    POUT="$WORK/patch_probe.out"
    if "$PROBE" > "$POUT" 2>&1; then
        pass "patch_probe 全过(0001/0005/0006)"
    else
        fail "patch_probe 有失败项"
    fi
    sed 's/^/       /' "$POUT"
fi

# ---------------------------------------------------------------------------
# 7. 12-bit HEVC:VT 候选 + 硬解失败回退(补丁 0004)
# ---------------------------------------------------------------------------
FIX12="$FIXDIR/lux-12bit-hevc.mkv"
SYS_FFMPEG=$(command -v ffmpeg || true)
HAVE_X265_12=no
if [ -n "$SYS_FFMPEG" ] && "$SYS_FFMPEG" -hide_banner -h encoder=libx265 2>/dev/null | grep -q yuv420p12le; then
    HAVE_X265_12=yes
fi

if [ "$HAVE_X265_12" = no ]; then
    printf '[skip] 系统 ffmpeg 没有 12-bit libx265,跳过 12-bit HEVC 解验证\n'
else
    if [ ! -s "$FIX12" ]; then
        printf '[run] 合成 12-bit HEVC 夹具 -> %s\n' "$FIX12"
        if "$SYS_FFMPEG" -hide_banner -loglevel error -y \
                -f lavfi -i "testsrc2=size=320x240:rate=10:duration=2" \
                -c:v libx265 -pix_fmt yuv420p12le \
                -x265-params log-level=error -f matroska "$FIX12" 2>"$WORK/fixture12.log"; then
            pass "12-bit 夹具已生成: $FIX12"
        else
            cat "$WORK/fixture12.log" >&2
            fail "12-bit 夹具生成失败"
        fi
    else
        pass "12-bit 夹具已存在: $FIX12"
    fi

    P12="$WORK/hevc12_probe"
    printf '[run] 编译 hevc12_probe.c\n'
    if ! xcrun --sdk macosx clang -arch arm64 -mmacosx-version-min=14.0 -isysroot "$SDK" \
            -Wall -Wextra -Wno-unused-parameter -O1 \
            -I"$INSTALL/include" \
            -o "$P12" "$LUX/test/hevc12_probe.c" \
            "$INSTALL/lib/libavformat.a" "$INSTALL/lib/libavcodec.a" \
            "$DAV1D_LIB" \
            "$INSTALL/lib/libavfilter.a" "$INSTALL/lib/libswscale.a" \
            "$INSTALL/lib/libswresample.a" "$INSTALL/lib/libavutil.a" \
            $STATIC_EXT_LIBS $SHADERC_LINK \
            $STATIC_APPLE_FWS \
            > "$WORK/hevc12-compile.log" 2>&1; then
        cat "$WORK/hevc12-compile.log" >&2
        fail "hevc12_probe 编译/链接失败"
    else
        O12="$WORK/hevc12_probe.out"
        if "$P12" "$FIX12" > "$O12" 2>"$WORK/hevc12_probe.err"; then
            pass "12-bit HEVC 解码通过(VT 候选 + 回退)"
        else
            cat "$WORK/hevc12_probe.err" >&2
            fail "12-bit HEVC 解码失败"
        fi
        grep -q '^vt_candidate: yes$' "$O12" && pass "0004:12-bit 的 get_format 候选里有 VideoToolbox" \
            || fail "0004 未生效:候选里没有 VideoToolbox"
        n12=$(awk '/^frames_decoded: /{print $2}' "$O12")
        if [ -n "$n12" ] && [ "$n12" -ge 1 ] 2>/dev/null; then
            pass "12-bit 解出 $n12 帧(回退路径正常)"
        else
            fail "12-bit 一帧都没解出来"
        fi
        sed 's/^/       /' "$O12"
    fi
fi

# ---------------------------------------------------------------------------
# 8. AV1 解码实测:libdav1d vs 原生 av1(dav1d 小节的实测证据)
# ---------------------------------------------------------------------------
# 样片是**入库的测试资产** lux/test/fixtures/lux-av1-fixture.mkv
# (320x240 / 25fps / 100 帧 / yuv420p / mkv,由 libsvtav1 生成,细节见同目录 README.md)。
# 运行时不下载、不调用宿主 ffmpeg:没有 libsvtav1 的机器也照样能跑。
# 每次运行都按 SHA256SUMS 校验来源;工作副本先写 .part、校验通过后才改名,
# 任何一步失败都删掉 .part,不留下半截文件。
# 原生 `av1` 解码器在 FFmpeg 8.1.3 里是 hwaccel-only(av1dec.c 在 !hwaccel 时返回
# ENOSYS),本构建 LUX_HWACCELS 只有 h264/hevc 的 VT,所以它解不出帧属于预期;
# 探针会把它记成 av1_result: unsupported_sw_decode,而不是把整段测试判失败。
FIXAV1_SRC="$LUX/test/fixtures/lux-av1-fixture.mkv"
FIXAV1_SUMS="$LUX/test/fixtures/SHA256SUMS"
FIXAV1="$FIXDIR/lux-av1-fixture.mkv"
AV1_READY=1

sha256_of() { shasum -a 256 "$1" 2>/dev/null | awk '{print $1}'; }

AV1_SHA=$(awk '$2 == "lux-av1-fixture.mkv" {print $1}' "$FIXAV1_SUMS" 2>/dev/null)

if [ ! -s "$FIXAV1_SRC" ]; then
    AV1_READY=0
    fail "缺少入库 AV1 夹具: $FIXAV1_SRC(见 lux/test/fixtures/README.md)"
elif [ -z "$AV1_SHA" ]; then
    AV1_READY=0
    fail "lux/test/fixtures/SHA256SUMS 里没有 lux-av1-fixture.mkv 的记录"
elif [ "$(sha256_of "$FIXAV1_SRC")" != "$AV1_SHA" ]; then
    AV1_READY=0
    fail "入库 AV1 夹具 sha256 不符(期望 $AV1_SHA): $FIXAV1_SRC"
else
    pass "入库 AV1 夹具校验通过: lux-av1-fixture.mkv (sha256 ${AV1_SHA:0:12}...)"
    if ! cp "$FIXAV1_SRC" "$FIXAV1.part" 2>"$WORK/fixture-av1.log"; then
        cat "$WORK/fixture-av1.log" >&2
        rm -f "$FIXAV1.part"
        AV1_READY=0
        fail "复制 AV1 夹具到 $FIXAV1.part 失败"
    elif [ "$(sha256_of "$FIXAV1.part")" != "$AV1_SHA" ]; then
        rm -f "$FIXAV1.part"
        AV1_READY=0
        fail "AV1 夹具工作副本(.part)的 sha256 不符"
    elif ! mv "$FIXAV1.part" "$FIXAV1"; then
        rm -f "$FIXAV1.part"
        AV1_READY=0
        fail "AV1 夹具 .part 改名失败"
    else
        pass "AV1 工作副本就绪: $FIXAV1 ($(stat -f %z "$FIXAV1") bytes)"
    fi
fi

if [ "$AV1_READY" = 1 ]; then
    AV1BIN="$WORK/av1_probe"
    printf '[run] 编译 av1_probe.c\n'
    if ! xcrun --sdk macosx clang -arch arm64 -mmacosx-version-min=14.0 -isysroot "$SDK" \
            -Wall -Wextra -Wno-unused-parameter -O1 \
            -I"$INSTALL/include" \
            -o "$AV1BIN" "$LUX/test/av1_probe.c" \
            "$INSTALL/lib/libavformat.a" "$INSTALL/lib/libavcodec.a" \
            "$DAV1D_LIB" \
            "$INSTALL/lib/libavfilter.a" "$INSTALL/lib/libswscale.a" \
            "$INSTALL/lib/libswresample.a" "$INSTALL/lib/libavutil.a" \
            $STATIC_EXT_LIBS $SHADERC_LINK \
            $STATIC_APPLE_FWS \
            > "$WORK/av1_probe-compile.log" 2>&1; then
        cat "$WORK/av1_probe-compile.log" >&2
        fail "av1_probe 编译/链接失败"
    else
        pass "av1_probe 编译链接成功: $AV1BIN"

        AOUT="$WORK/av1_probe.out"
        if "$AV1BIN" "$FIXAV1" 60 > "$AOUT" 2>"$WORK/av1_probe.err"; then
            pass "AV1 解码探针通过(libdav1d 完整解出探针上限帧数)"
        else
            cat "$WORK/av1_probe.err" >&2
            fail "AV1 解码探针失败"
        fi
        sed 's/^/       /' "$AOUT"

        grep -q '^stream: .*codec=av1 width=320 height=240 pix_fmt=yuv420p' "$AOUT" \
            && pass "样片是 320x240 yuv420p 的 AV1" || fail "样片流信息不符合预期"
        grep -q '^decoder libdav1d: avail=1 open=1' "$AOUT" \
            && pass "libdav1d 解码器已注册且能打开" || fail "libdav1d 解码器不可用"

        # 宽高必须在同一条 grep 里同时断言:320 和 240 都不能丢。
        grep -q '^libdav1d: frames=[0-9]* width=320 height=240 expect=320x240 ' "$AOUT" \
            && pass "dav1d 解出的帧是 320x240(与 codecpar 一致)" \
            || fail "dav1d 解码宽高不是 320x240(或与 codecpar 不一致)"
        grep -q '^libdav1d: .*pix_fmt=yuv420p consistent=1' "$AOUT" \
            && pass "dav1d 输出 yuv420p 且逐帧一致" || fail "dav1d 输出格式不符合预期"

        # 帧数必须等于样片总帧数(100)或探针上限(60),并用 stop= 证明不是中途截断。
        n_av1=$(sed -n 's/^libdav1d: frames=\([0-9]*\).*/\1/p' "$AOUT")
        stop_av1=$(sed -n 's/^libdav1d: .*stop=\([a-z]*\).*/\1/p' "$AOUT")
        if [ "$n_av1" = 60 ] && [ "$stop_av1" = limit ]; then
            pass "dav1d 解出 $n_av1 帧 = 探针上限 60,stop=limit(没有中途截断)"
        elif [ "$n_av1" = 100 ] && [ "$stop_av1" = eof ]; then
            pass "dav1d 解完样片全部 100 帧,stop=eof"
        else
            fail "dav1d 帧数/终止原因不符: frames='$n_av1' stop='$stop_av1'(期望 60/limit 或 100/eof)"
        fi

        lum_av1=$(sed -n 's/^libdav1d: .*luma_avg=\([0-9.]*\).*/\1/p' "$AOUT")
        if [ -n "$lum_av1" ] && awk -v v="$lum_av1" 'BEGIN{exit !(v>1)}'; then
            pass "dav1d 第一帧 Y 均值 $lum_av1(确实解出了像素,不是空帧)"
        else
            fail "dav1d 第一帧 Y 均值异常: '$lum_av1'"
        fi

        grep -q '^decoder av1: avail=1 open=1' "$AOUT" \
            && pass "原生 av1 解码器已注册" || fail "原生 av1 解码器不可用"
        if grep -q '^av1_result: decoded$' "$AOUT"; then
            pass "原生 av1 也完整解出 >= 30 帧(对照路径可用)"
            grep -q '^compare: frames_match=1 dims_match=1 pixfmt_match=1$' "$AOUT" \
                && pass "两种解码器帧数/分辨率/像素格式全部一致" \
                || fail "两种解码器的 compare 结果不是全 1"
        elif grep -q '^av1_result: unsupported_sw_decode$' "$AOUT"; then
            pass "原生 av1 = hwaccel-only,本构建无 AV1 hwaccel(对照结论已记录)"
        else
            fail "原生 av1 状态异常"
        fi
    fi
fi

# ---------------------------------------------------------------------------
# 9. TLS 后端(D3):本构建的 openssl s_server 起 1.3-only 与 1.2-only 两个服务端
# ---------------------------------------------------------------------------
# 旧的 Secure Transport 连不上只支持 TLS 1.3 的服务端(-9836,见 lux/docs/tls-13-probe.md)。
# D3 换成 OpenSSL 后,这里用同一份 s_server(来自 deps 安装的 openssl)分别验证:
#   - 1.3-only(8443):探针必须握手成功并读到 HTTP 200;
#   - 1.2-only(8444):同上(证明后端没有把 1.2 服务端排除)。
# 探针不再"握手后阻塞在 read":它发 HTTP/1.0 GET,读到 EOF,并要求状态行 200;
# 读超时/EAGAIN 都算失败。外层再用 timeout(没有 coreutils 时用 perl alarm)兜底。
# 每个服务端都用 -naccept 1,并断言 s_server 日志里的 Protocol 是 TLSv1.3 / TLSv1.2。
TLS_DIR="$WORK/tls"
mkdir -p "$TLS_DIR"
OSSL_BIN="$REPO/lux/.build/deps/$TARGET/install/bin/openssl"
run_timeout() { # $1 秒;其余为命令
    local secs=$1; shift
    if command -v timeout >/dev/null 2>&1; then
        timeout "$secs" "$@"
    else
        perl -e 'alarm shift; exec @ARGV' "$secs" "$@"
    fi
}

if [ ! -x "$OSSL_BIN" ]; then
    fail "找不到本构建的 openssl: $OSSL_BIN(先跑 build-deps.sh $TARGET openssl)"
else
    pass "openssl: $("$OSSL_BIN" version)"

    if [ ! -s "$TLS_DIR/cert.pem" ] || [ ! -s "$TLS_DIR/key.pem" ]; then
        if "$OSSL_BIN" req -x509 -newkey rsa:2048 -sha256 -nodes -days 2 \
                -subj "/CN=localhost" -keyout "$TLS_DIR/key.pem" \
                -out "$TLS_DIR/cert.pem" > "$TLS_DIR/certgen.log" 2>&1; then
            pass "TLS 测试证书已生成(自签,仅本机回环)"
        else
            fail "TLS 测试证书生成失败"
            cat "$TLS_DIR/certgen.log" >&2
        fi
    else
        pass "TLS 测试证书已存在: $TLS_DIR/cert.pem"
    fi

    TLSPROBE="$WORK/tls_probe"
    printf '[run] 编译 tls_probe.c\n'
    if ! xcrun --sdk macosx clang -arch arm64 -mmacosx-version-min=14.0 -isysroot "$SDK" \
            -Wall -Wextra -Wno-unused-parameter -O1 \
            -I"$INSTALL/include" \
            -o "$TLSPROBE" "$LUX/test/tls_probe.c" \
            "$INSTALL/lib/libavformat.a" "$INSTALL/lib/libavcodec.a" \
            "$DAV1D_LIB" \
            "$INSTALL/lib/libavfilter.a" "$INSTALL/lib/libswscale.a" \
            "$INSTALL/lib/libswresample.a" "$INSTALL/lib/libavutil.a" \
            $STATIC_EXT_LIBS $SHADERC_LINK \
            $STATIC_APPLE_FWS \
            > "$TLS_DIR/tls_probe-compile.log" 2>&1; then
        cat "$TLS_DIR/tls_probe-compile.log" >&2
        fail "tls_probe 编译/链接失败"
    else
        pass "tls_probe 编译链接成功: $TLSPROBE"

        tls_case() { # $1 标签 $2 端口 $3 s_server 版本参数 $4 控制组用的"错误版本"参数
            local label=$1 port=$2 flags=$3 control=$4
            local log="$TLS_DIR/$label.log" pid i ready=0

            # -naccept 2:第 1 次连接给控制组(错误版本,必须被拒),第 2 次给探针。
            "$OSSL_BIN" s_server -www -accept "127.0.0.1:$port" \
                -cert "$TLS_DIR/cert.pem" -key "$TLS_DIR/key.pem" \
                -naccept 2 $flags > "$log" 2>&1 &
            pid=$!

            i=0
            while [ "$i" -lt 100 ]; do
                grep -q "^ACCEPT" "$log" 2>/dev/null && { ready=1; break; }
                kill -0 "$pid" 2>/dev/null || break
                sleep 0.1
                i=$((i + 1))
            done
            if [ "$ready" -ne 1 ]; then
                fail "$label: s_server 没起来($flags)"
                sed 's/^/       /' "$log" >&2
                kill "$pid" 2>/dev/null || true
                wait "$pid" 2>/dev/null || true
                return
            fi

            # 控制组:用被该服务端禁用的版本连接,必须失败。这证明 -tls1_X 真的在生效,
            # 于是下面探针一旦成功,就只能是用服务端允许的那个版本(1.3-only / 1.2-only)。
            if run_timeout 15 "$OSSL_BIN" s_client -connect "127.0.0.1:$port" $control \
                    < /dev/null > "$TLS_DIR/$label.control.out" 2>&1; then
                fail "$label: 控制组 $control 竟然连上了(服务端版本限制没生效)"
            else
                pass "$label: 控制组 $control 被拒绝(服务端版本限制生效)"
            fi
            grep -m1 -i "alert protocol version" "$TLS_DIR/$label.control.out" \
                | sed 's/^/       /' || true

            if run_timeout 20 "$TLSPROBE" "tls://127.0.0.1:$port/" 8000 \
                    > "$TLS_DIR/$label.probe.out" 2>&1; then
                pass "$label: 探针握手 + HTTP 200 成功"
            else
                fail "$label: 探针失败(超时或响应非法)"
            fi
            sed 's/^/       /' "$TLS_DIR/$label.probe.out"

            # s_server 处理完 -naccept 1 会退出;最多再等 5s,然后收尸。
            i=0
            while [ "$i" -lt 50 ] && kill -0 "$pid" 2>/dev/null; do
                sleep 0.1
                i=$((i + 1))
            done
            kill "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true

        }

        # 1.3-only 服务端:控制组用 -tls1_2;1.2-only 服务端:控制组用 -tls1_3。
        tls_case tls13-only 8443 "-tls1_3" "-tls1_2"
        tls_case tls12-only 8444 "-tls1_2" "-tls1_3"
    fi
fi

# ---------------------------------------------------------------------------
# 10. libmpv 冒烟(P2-6):无头播放夹具到 EOF、render API 创建/销毁、LUX_MPV 允许项
# ---------------------------------------------------------------------------
# 链接的是主检出里由 libmpv.2.dylib 封出来的 Libmpv.framework,不是 dylib 本身:
# dylib 的 LC_ID_DYLIB 是占位前缀 /lux-install/lib/libmpv.2.dylib(e8c0961 把安装路径
# 中性化了),直接链接出来的可执行文件在 dyld 阶段找不到库;framework 的 install name
# 是 @rpath/Libmpv.framework/Libmpv,正是 App 会嵌入的那份产物。
MPV_FW_ROOT="$BUILD_ROOT/mpv-frameworks/$TARGET"
XCF_ROOT="$BUILD_ROOT/xcframeworks"
# mpv 的头文件在 libmpv 的安装前缀里,不在 FFmpeg 的 $INSTALL 里。
MPV_INC="$BUILD_ROOT/deps/$TARGET/install/include"
MPV_ALLOW="$LUX/test/mpv-allowlist.txt"
SMOKE="$WORK/mpv_smoke"

printf '[run] 编译 mpv_smoke.c\n'
if [ ! -d "$MPV_FW_ROOT/Libmpv.framework" ] || [ ! -f "$MPV_ALLOW" ] \
        || [ ! -f "$MPV_INC/mpv/client.h" ]; then
    fail "缺少 libmpv 框架、头文件或允许清单(先跑 lux/build/build-mpv-frameworks.sh $TARGET)"
elif [ ! -d "$XCF_ROOT/Libavcodec.xcframework/$TARGET/Libavcodec.framework" ]; then
    fail "缺少 Libav* xcframework 的 $TARGET 切片(先跑 lux/build/build-frameworks.sh)"
else
    # 把冒烟要用的 framework 集中到一个目录:链接期 -F、运行期一条 rpath,
    # 与 App 把 framework 都放进 Frameworks/ 的布局一致。
    MPV_STAGE="$WORK/mpv-frameworks"
    rm -rf "$MPV_STAGE"
    mkdir -p "$MPV_STAGE"
    for fw in Libmpv Libplacebo Libfribidi Libuchardet; do
        ln -sfn "$MPV_FW_ROOT/$fw.framework" "$MPV_STAGE/$fw.framework"
    done
    for fw in Libavcodec Libavfilter Libavformat Libavutil Libswresample Libswscale; do
        ln -sfn "$XCF_ROOT/$fw.xcframework/$TARGET/$fw.framework" "$MPV_STAGE/$fw.framework"
    done
    for fw in LibMoltenVK Libshaderc; do
        ln -sfn "$BUILD_ROOT/vulkan-frameworks/$TARGET/slice/$fw.framework" "$MPV_STAGE/$fw.framework"
    done

    if ! xcrun --sdk macosx clang -arch arm64 -mmacosx-version-min=14.0 -isysroot "$SDK" \
            -Wall -Wextra -Wno-unused-parameter -O1 \
            -I"$MPV_INC" -F"$MPV_STAGE" \
            -o "$SMOKE" "$LUX/test/mpv_smoke.c" \
            -framework Libmpv -Wl,-rpath,"$MPV_STAGE" \
            > "$WORK/mpv_smoke-compile.log" 2>&1; then
        cat "$WORK/mpv_smoke-compile.log" >&2
        fail "mpv_smoke 编译/链接失败"
    else
        pass "mpv_smoke 编译链接成功: $SMOKE"
        SOUT="$WORK/mpv_smoke.out"
        if "$SMOKE" "$FIXTURE" "$MPV_ALLOW" 60 > "$SOUT" 2>"$WORK/mpv_smoke.err"; then
            pass "mpv_smoke 全过(播放 / render / 允许项)"
        else
            [ -s "$WORK/mpv_smoke.err" ] && { echo "--- stderr:"; cat "$WORK/mpv_smoke.err"; }
            fail "mpv_smoke 有失败项"
        fi
        sed 's/^/       /' "$SOUT"

        grep -q '^playback: eof' "$SOUT" \
            && pass "无头播放到 EOF(vo=null, ao=null)" || fail "无头播放没有走到 EOF"
        grep -q '^render: sw create=ok$' "$SOUT" && grep -q '^render: sw free=ok$' "$SOUT" \
            && pass "render API: software 上下文创建/销毁成功" || fail "render API 创建/销毁失败"
        grep -q '^options_rejected: none' "$SOUT" \
            && pass "LUX_MPV 允许项全部被 libmpv 接受" \
            || fail "有允许项被 libmpv 拒绝(见上面 option 行)"
    fi

    # 10b. macOS 通用 MoltenVK(CAMetalLayer* wid) + CoreAudio 端到端探针
    MVKPROBE="$WORK/macos_moltenvk_probe"
    printf '[run] 编译 macos_moltenvk_probe.m\n'
    if ! xcrun --sdk macosx clang -arch arm64 -mmacosx-version-min=14.0 -isysroot "$SDK" \
            -fobjc-arc -Wall -Wextra -Wno-unused-parameter -O1 \
            -I"$MPV_INC" -F"$MPV_STAGE" \
            -o "$MVKPROBE" "$LUX/test/macos_moltenvk_probe.m" \
            -framework Libmpv -framework Foundation -framework QuartzCore -framework Metal -framework CoreGraphics \
            -Wl,-rpath,"$MPV_STAGE" \
            > "$WORK/macos_moltenvk_probe-compile.log" 2>&1; then
        cat "$WORK/macos_moltenvk_probe-compile.log" >&2
        fail "macos_moltenvk_probe 编译/链接失败"
    else
        pass "macos_moltenvk_probe 编译链接成功: $MVKPROBE"
        MVKOUT="$WORK/macos_moltenvk_probe.out"
        if "$MVKPROBE" "$FIXTURE" > "$MVKOUT" 2>"$WORK/macos_moltenvk_probe.err"; then
            pass "macOS MoltenVK (CAMetalLayer wid + gpu-next) + CoreAudio 端到端实测通过"
        else
            [ -s "$WORK/macos_moltenvk_probe.err" ] && { echo "--- stderr:"; cat "$WORK/macos_moltenvk_probe.err"; }
            fail "macos_moltenvk_probe 运行失败"
        fi
        sed 's/^/       /' "$MVKOUT"
    fi
fi

# ---------------------------------------------------------------------------
# 11. B+ Vulkan 设备冒烟:libavutil 通过 @rpath/LibMoltenVK.framework dlopen
# ---------------------------------------------------------------------------
if [ -f "$DEPS_LIB_DIR/libMoltenVK.dylib" ]; then
    printf '[run] 编译 vulkan_probe.c\n'
    mkdir -p "$DEPS_LIB_DIR/LibMoltenVK.framework"
    ln -sfn ../libMoltenVK.dylib "$DEPS_LIB_DIR/LibMoltenVK.framework/LibMoltenVK"
    VKPROBE="$WORK/vulkan_probe"
    if xcrun --sdk macosx clang -arch arm64 -mmacosx-version-min=14.0 -isysroot "$SDK" \
            -Wall -Wextra -Wno-unused-parameter -O1 \
            -I"$INSTALL/include" -I"$DEPS_LIB_DIR/../include" \
            -o "$VKPROBE" "$LUX/test/vulkan_probe.c" \
            "$INSTALL/lib/libavutil.a" \
            -L"$DEPS_LIB_DIR" -lssl -lcrypto -lz $SHADERC_LINK \
            -Wl,-rpath,"$DEPS_LIB_DIR" \
            -framework CoreFoundation -framework CoreVideo -framework CoreMedia \
            -framework VideoToolbox -framework AudioToolbox -framework Security \
            > "$WORK/vulkan_probe-compile.log" 2>&1; then
        pass "vulkan_probe 编译链接成功: $VKPROBE"
        VKOUT="$WORK/vulkan_probe.out"
        if "$VKPROBE" > "$VKOUT" 2>&1; then
            pass "Vulkan 设备创建成功"
            sed 's/^/       /' "$VKOUT"
        else
            rc=$?
            if [ "$rc" -eq 77 ]; then
                pass "Vulkan 不可用,跳过(本机没有可用的 MoltenVK 设备)"
                sed 's/^/       /' "$VKOUT"
            else
                fail "vulkan_probe 创建设备失败(rc=$rc)"
                sed 's/^/       /' "$VKOUT"
            fi
        fi
    else
        cat "$WORK/vulkan_probe-compile.log" >&2
        fail "vulkan_probe 编译/链接失败"
    fi
else
    pass "跳过 Vulkan 冒烟(deps 前缀没有 libMoltenVK.dylib)"
fi

# ---------------------------------------------------------------------------
# 12. P0–P4 多格式解码、硬解/BSF 注册与 Dolby Vision RPU 动态元数据实测
# ---------------------------------------------------------------------------
FMTPROBE="$WORK/format_probe"
printf '[run] 编译 format_probe.c\n'
if ! xcrun --sdk macosx clang -arch arm64 -mmacosx-version-min=14.0 -isysroot "$SDK" \
        -Wall -Wextra -Wno-unused-parameter -O1 \
        -I"$INSTALL/include" \
        -o "$FMTPROBE" "$LUX/test/format_probe.c" \
        "$INSTALL/lib/libavformat.a" "$INSTALL/lib/libavcodec.a" \
        "$DAV1D_LIB" \
        "$INSTALL/lib/libavfilter.a" "$INSTALL/lib/libswscale.a" \
        "$INSTALL/lib/libswresample.a" "$INSTALL/lib/libavutil.a" \
        $STATIC_EXT_LIBS $SHADERC_LINK \
        $STATIC_APPLE_FWS \
        > "$WORK/format_probe-compile.log" 2>&1; then
    cat "$WORK/format_probe-compile.log" >&2
    fail "format_probe 编译/链接失败"
else
    pass "format_probe 编译链接成功: $FMTPROBE"
    FMTOUT="$WORK/format_probe-registry.out"
    if "$FMTPROBE" --check-registry > "$FMTOUT" 2>&1; then
        pass "P0–P4 注册表检查全过(解码器 / 硬解 / 容器 / 0020 BSF)"
    else
        fail "P0–P4 注册表检查失败"
    fi
    sed 's/^/       /' "$FMTOUT"

    SYS_FFMPEG=$(command -v ffmpeg || true)
    if [ -n "$SYS_FFMPEG" ]; then
        # 12a. WebM VP9 Alpha(yuva420p) -> libvpx-vp9 还原透明通道
        FIX_VP9A="$FIXDIR/lux-vp9-alpha.webm"
        if [ ! -s "$FIX_VP9A" ]; then
            "$SYS_FFMPEG" -hide_banner -loglevel error -y \
                -f lavfi -i "testsrc2=size=160x120:rate=15:duration=1:alpha=160" \
                -c:v libvpx-vp9 -pix_fmt yuva420p -auto-alt-ref 0 "$FIX_VP9A" || true
        fi
        if [ -s "$FIX_VP9A" ]; then
            OUT_VP9A="$WORK/decode-vp9a.out"
            if "$FMTPROBE" --decode vp9_alpha "$FIX_VP9A" libvpx-vp9 > "$OUT_VP9A" 2>&1 &&
               grep -q 'pix_fmt=yuva420p' "$OUT_VP9A"; then
                pass "WebM VP9 Alpha 解码实测通过(libvpx-vp9 -> yuva420p)"
            else
                fail "WebM VP9 Alpha 解码未输出 yuva420p"
            fi
            sed 's/^/       /' "$OUT_VP9A"
        fi

        # 12b. UtVideo 无损(utvideo, gbrp) + APNG 动图(apng, rgba) -> 原生 LGPL 解码
        FIX_UTV="$FIXDIR/lux-utvideo.mkv"
        if [ ! -s "$FIX_UTV" ]; then
            "$SYS_FFMPEG" -hide_banner -loglevel error -y \
                -f lavfi -i "testsrc2=size=160x120:rate=15:duration=1" \
                -c:v utvideo -pix_fmt gbrp "$FIX_UTV" || true
        fi
        if [ -s "$FIX_UTV" ]; then
            OUT_UTV="$WORK/decode-utvideo.out"
            if "$FMTPROBE" --decode mkv_utvideo "$FIX_UTV" > "$OUT_UTV" 2>&1 &&
               grep -q 'decoder=utvideo.*pix_fmt=gbrp' "$OUT_UTV"; then
                pass "UtVideo 无损(utvideo gbrp) 原生 LGPL 解码实测通过"
            else
                fail "UtVideo 解码失败"
            fi
            sed 's/^/       /' "$OUT_UTV"
        fi

        FIX_APNG="$FIXDIR/lux-anim.apng"
        if [ ! -s "$FIX_APNG" ]; then
            "$SYS_FFMPEG" -hide_banner -loglevel error -y \
                -f lavfi -i "testsrc2=size=160x120:rate=10:duration=1" \
                -f apng -plays 0 "$FIX_APNG" || true
        fi
        if [ -s "$FIX_APNG" ]; then
            OUT_APNG="$WORK/decode-apng.out"
            if "$FMTPROBE" --decode apng_anim "$FIX_APNG" > "$OUT_APNG" 2>&1 &&
               grep -q 'demuxer=apng decoder=apng' "$OUT_APNG"; then
                pass "APNG 动图(apng demuxer + decoder) 解码实测通过"
            else
                fail "APNG 动图解码失败"
            fi
            sed 's/^/       /' "$OUT_APNG"
        fi

        # 12c. QuickTime Animation(qtrle, argb) -> 专业带 Alpha 无损动画软解
        FIX_QTRLE="$FIXDIR/lux-qtrle.mov"
        if [ ! -s "$FIX_QTRLE" ]; then
            "$SYS_FFMPEG" -hide_banner -loglevel error -y \
                -f lavfi -i "testsrc2=size=160x120:rate=15:duration=1" \
                -c:v qtrle -pix_fmt argb "$FIX_QTRLE" || true
        fi
        if [ -s "$FIX_QTRLE" ]; then
            OUT_QT="$WORK/decode-qtrle.out"
            if "$FMTPROBE" --decode mov_qtrle "$FIX_QTRLE" > "$OUT_QT" 2>&1 &&
               grep -q 'decoder=qtrle.*pix_fmt=argb' "$OUT_QT"; then
                pass "QuickTime Animation(qtrle argb) 解码实测通过"
            else
                fail "QuickTime Animation(qtrle) 解码失败"
            fi
            sed 's/^/       /' "$OUT_QT"
        fi

        # 12d. IVF 裸封装 + MPEG-DASH(.mpd, libxml2) 解封装与解码
        FIX_IVF="$FIXDIR/lux-vp9.ivf"
        if [ ! -s "$FIX_IVF" ]; then
            "$SYS_FFMPEG" -hide_banner -loglevel error -y \
                -f lavfi -i "testsrc2=size=160x120:rate=15:duration=1" \
                -c:v libvpx-vp9 -f ivf "$FIX_IVF" || true
        fi
        if [ -s "$FIX_IVF" ]; then
            OUT_IVF="$WORK/decode-ivf.out"
            if "$FMTPROBE" --decode ivf_vp9 "$FIX_IVF" > "$OUT_IVF" 2>&1 &&
               grep -q 'demuxer=ivf' "$OUT_IVF"; then
                pass "IVF 容器解封装与解码实测通过"
            else
                fail "IVF 容器解码失败"
            fi
            sed 's/^/       /' "$OUT_IVF"
        fi

        FIX_DASH_DIR="$FIXDIR/dash"
        FIX_MPD="$FIX_DASH_DIR/manifest.mpd"
        if [ ! -s "$FIX_MPD" ]; then
            mkdir -p "$FIX_DASH_DIR"
            ( cd "$FIX_DASH_DIR" && "$SYS_FFMPEG" -hide_banner -loglevel error -y \
                -f lavfi -i "testsrc2=size=160x120:rate=15:duration=2" \
                -c:v libx264 -pix_fmt yuv420p -g 15 -f dash manifest.mpd ) || true
        fi
        if [ -s "$FIX_MPD" ]; then
            OUT_DASH="$WORK/decode-dash.out"
            if "$FMTPROBE" --decode dash_mpd "$FIX_MPD" > "$OUT_DASH" 2>&1 &&
               grep -q 'demuxer=dash' "$OUT_DASH"; then
                pass "MPEG-DASH(.mpd, libxml2) 解封装与解码实测通过"
            else
                fail "MPEG-DASH(.mpd) 解码失败"
            fi
            sed 's/^/       /' "$OUT_DASH"
        fi
    fi
fi

# 12e. Libplacebo + libdovi 原始 RPU 动态亮度元数据解析
DOVIPROBE="$WORK/dovi_probe"
if [ -d "${MPV_STAGE:-$WORK/mpv-frameworks}/Libplacebo.framework" ]; then
    printf '[run] 编译 dovi_probe.c\n'
    if xcrun --sdk macosx clang -arch arm64 -mmacosx-version-min=14.0 -isysroot "$SDK" \
            -Wall -Wextra -O1 \
            -I"$MPV_INC" -F"$MPV_STAGE" \
            -o "$DOVIPROBE" "$LUX/test/dovi_probe.c" \
            -framework Libplacebo -Wl,-rpath,"$MPV_STAGE" \
            > "$WORK/dovi_probe-compile.log" 2>&1; then
        DOVIOUT="$WORK/dovi_probe.out"
        if "$DOVIPROBE" > "$DOVIOUT" 2>&1; then
            pass "Libplacebo + libdovi RPU 动态亮度元数据解析实测通过"
        else
            fail "Libplacebo + libdovi RPU 解析失败"
        fi
        sed 's/^/       /' "$DOVIOUT"
    else
        cat "$WORK/dovi_probe-compile.log" >&2
        fail "dovi_probe 编译/链接失败"
    fi
fi

# 12f. 0022 补丁回归: HTTP multiple_requests=1 远距离 seek 防无符号下溢 + 跨源 302 重定向防复连旧 socket
HTTP_SEEK_PROBE="$WORK/http_seek_probe"
printf '[run] 编译 http_seek_probe.c\n'
if xcrun --sdk macosx clang -arch arm64 -mmacosx-version-min=14.0 -isysroot "$SDK" \
        -Wall -Wextra -Wno-unused-parameter -O1 \
        -I"$INSTALL/include" \
        -o "$HTTP_SEEK_PROBE" "$LUX/test/http_seek_probe.c" \
        "$INSTALL/lib/libavformat.a" "$INSTALL/lib/libavcodec.a" \
        "$DAV1D_LIB" \
        "$INSTALL/lib/libavfilter.a" "$INSTALL/lib/libswscale.a" \
        "$INSTALL/lib/libswresample.a" "$INSTALL/lib/libavutil.a" \
        $STATIC_EXT_LIBS $SHADERC_LINK \
        $STATIC_APPLE_FWS \
        > "$WORK/http_seek_probe-compile.log" 2>&1; then
    HTTP_SEEK_OUT="$WORK/http_seek_probe.out"
    if python3 - "$HTTP_SEEK_PROBE" > "$HTTP_SEEK_OUT" 2>&1 <<'PY'
import http.server
import socketserver
import subprocess
import sys
import threading

probe_bin = sys.argv[1]
LARGE_SIZE = 32 * 1024 * 1024  # 32 MiB
SMALL_SIZE = 64 * 1024         # 64 KiB (< short_seek_size=1MiB, forces soft-seek attempt on redirect)

def make_chunk(start, length):
    return bytes(((start + i) * 31 + 7) & 0xFF for i in range(length))

class ReusableTCPServer(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True
    def handle_error(self, request, client_address):
        pass

stats = {
    "origin_bytes": 0,
    "cdn_bytes": 0,
    "cdn_bad_path_hits": 0,
    "origin_requests": 0,
    "cdn_requests": 0,
}
lock = threading.Lock()

class CDNHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, fmt, *args):
        pass
    def do_GET(self):
        with lock:
            stats["cdn_requests"] += 1
        if self.path != "/cdn-small":
            with lock:
                stats["cdn_bad_path_hits"] += 1
            body = b"wrong host/path reused on CDN"
            self.send_response(500)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(body)
            return
        self._serve_range("cdn_bytes", SMALL_SIZE)

    def _serve_range(self, stat_key, file_size):
        rng = self.headers.get("Range", "")
        start = 0
        end = file_size - 1
        if rng.startswith("bytes="):
            spec = rng[6:].split(",")[0]
            s, e = spec.split("-", 1)
            if s:
                start = int(s)
            if e:
                end = min(int(e), file_size - 1)
            self.send_response(206)
            self.send_header("Content-Range", f"bytes {start}-{end}/{file_size}")
        else:
            self.send_response(200)
        total = end - start + 1
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Length", str(total))
        self.send_header("Connection", "keep-alive")
        self.end_headers()
        pos = start
        try:
            while pos <= end:
                n = min(16384, end - pos + 1)
                self.wfile.write(make_chunk(pos, n))
                self.wfile.flush()
                with lock:
                    stats[stat_key] += n
                pos += n
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass

cdn_srv = ReusableTCPServer(("127.0.0.1", 0), CDNHandler)
cdn_port = cdn_srv.server_address[1]

class OriginHandler(CDNHandler):
    def do_GET(self):
        with lock:
            stats["origin_requests"] += 1
        if self.path == "/direct":
            self._serve_range("origin_bytes", LARGE_SIZE)
            return
        if self.path == "/redirect":
            self.send_response(302)
            self.send_header("Location", f"http://127.0.0.1:{cdn_port}/cdn-small")
            self.send_header("Content-Length", "0")
            self.send_header("Connection", "keep-alive")
            self.end_headers()
            return
        self.send_response(404)
        self.send_header("Content-Length", "0")
        self.end_headers()

origin_srv = ReusableTCPServer(("127.0.0.1", 0), OriginHandler)
origin_port = origin_srv.server_address[1]

threading.Thread(target=cdn_srv.serve_forever, daemon=True).start()
threading.Thread(target=origin_srv.serve_forever, daemon=True).start()

try:
    # Case 1: multiple_requests=1 + default short_seek_size=0, seek 0 -> 32MiB-64
    r1 = subprocess.run(
        [probe_bin, f"http://127.0.0.1:{origin_port}/direct", str(LARGE_SIZE - 64), "64"],
        capture_output=True, text=True, timeout=15
    )
    print("case1:", r1.stdout.strip(), r1.stderr.strip(), f"origin_bytes={stats['origin_bytes']}")
    if r1.returncode != 0:
        sys.exit(1)
    if stats["origin_bytes"] > 8 * 1024 * 1024:
        print(f"FAIL: soft-seek drained too many bytes ({stats['origin_bytes']})")
        sys.exit(1)

    # Case 2: cross-port 302 redirect to 64KiB file + multiple_requests=1 + short_seek_size=1MiB
    r2 = subprocess.run(
        [probe_bin, f"http://127.0.0.1:{origin_port}/redirect", "1024", "64", "1048576"],
        capture_output=True, text=True, timeout=15
    )
    print("case2:", r2.stdout.strip(), r2.stderr.strip(),
          f"cdn_bad_path_hits={stats['cdn_bad_path_hits']}")
    if r2.returncode != 0 or stats["cdn_bad_path_hits"] != 0:
        sys.exit(1)

    print("PASS: 0022 http_seek_internal soft-seek underflow & redirect reuse verified")
finally:
    origin_srv.shutdown()
    cdn_srv.shutdown()
    origin_srv.server_close()
    cdn_srv.server_close()
PY
    then
        pass "0022 补丁回归: HTTP multiple_requests=1 防下溢与跨源 302 防复连实测通过"
    else
        fail "0022 补丁回归失败"
    fi
    sed 's/^/       /' "$HTTP_SEEK_OUT"
else
    cat "$WORK/http_seek_probe-compile.log" >&2
    fail "http_seek_probe 编译/链接失败"
fi

# 12g. libmpv MKV zlib 压缩字幕轨实机解压回归（HAVE_ZLIB=1）
ZLIB_SUB_PROBE="$WORK/mpv_zlib_sub_probe"
if [ -d "${MPV_STAGE:-$WORK/mpv-frameworks}/Libmpv.framework" ]; then
    ZLIB_MKS="$FIXDIR/lux-zlib-sub.mks"
    python3 - "$ZLIB_MKS" <<'PY'
import struct, sys, zlib

def vint_size(n):
    if n < 0x7F:
        return bytes([0x80 | n])
    if n < 0x3FFF:
        return bytes([0x40 | (n >> 8), n & 0xFF])
    raise ValueError(n)

def elem(eid, data):
    return eid + vint_size(len(data)) + data

def uint_elem(eid, val):
    if val == 0:
        b = b"\x00"
    else:
        b = val.to_bytes((val.bit_length() + 7) // 8, "big")
    return elem(eid, b)

ebml = elem(b"\x1A\x45\xDF\xA3",
    elem(b"\x42\x82", b"matroska") +
    uint_elem(b"\x42\x87", 4) +
    uint_elem(b"\x42\x85", 2)
)
info = elem(b"\x15\x49\xA9\x66",
    uint_elem(b"\x2A\xD7\xB1", 1000000) +
    elem(b"\x44\x89", struct.pack(">d", 3000.0))
)
comp = elem(b"\x50\x34", uint_elem(b"\x42\x54", 0))
enc = elem(b"\x62\x40",
    uint_elem(b"\x50\x31", 0) +
    uint_elem(b"\x50\x32", 1) +
    uint_elem(b"\x50\x33", 0) +
    comp
)
tracks = elem(b"\x16\x54\xAE\x6B",
    elem(b"\xAE",
        uint_elem(b"\xD7", 1) +
        uint_elem(b"\x73\xC5", 1) +
        uint_elem(b"\x83", 17) +
        elem(b"\x86", b"S_TEXT/UTF8") +
        elem(b"\x6D\x80", enc)
    )
)
payload = zlib.compress(b"Lux zlib subtitle OK")
block_data = b"\x81" + struct.pack(">h", 0) + b"\x00" + payload
block_group = elem(b"\xA0",
    elem(b"\xA1", block_data) +
    uint_elem(b"\x9B", 3000)
)
cluster = elem(b"\x1F\x43\xB6\x75", uint_elem(b"\xE7", 0) + block_group)
segment = elem(b"\x18\x53\x80\x67", info + tracks + cluster)
with open(sys.argv[1], "wb") as f:
    f.write(ebml + segment)
PY
    printf '[run] 编译 mpv_zlib_sub_probe.c\n'
    if xcrun --sdk macosx clang -arch arm64 -mmacosx-version-min=14.0 -isysroot "$SDK" \
            -Wall -Wextra -O1 \
            -I"$MPV_INC" -F"$MPV_STAGE" \
            -o "$ZLIB_SUB_PROBE" "$LUX/test/mpv_zlib_sub_probe.c" \
            -framework Libmpv -Wl,-rpath,"$MPV_STAGE" \
            > "$WORK/mpv_zlib_sub_probe-compile.log" 2>&1; then
        ZLIB_SUB_OUT="$WORK/mpv_zlib_sub_probe.out"
        if "$ZLIB_SUB_PROBE" "$FIXTURE" "$ZLIB_MKS" "Lux zlib subtitle OK" > "$ZLIB_SUB_OUT" 2>&1; then
            pass "libmpv MKV zlib 压缩字幕实机解压通过(HAVE_ZLIB=1)"
        else
            fail "libmpv MKV zlib 压缩字幕解压失败"
        fi
        sed 's/^/       /' "$ZLIB_SUB_OUT"
    else
        cat "$WORK/mpv_zlib_sub_probe-compile.log" >&2
        fail "mpv_zlib_sub_probe 编译/链接失败"
    fi
fi

# ---------------------------------------------------------------------------
printf '\n'
if [ "$FAILS" -gt 0 ]; then
    printf 'RESULT: FAIL (%d 项)\n' "$FAILS"
    exit 1
fi
printf 'RESULT: PASS\n'
