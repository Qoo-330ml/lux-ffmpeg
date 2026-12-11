# lux-ffmpeg — LGPL FFmpeg / libmpv 构建记录(F0 → B+)

> **当前基线(桌面端扩展版,2026-12-11)**:FFmpeg 8.1.3 + **21 个 FFmpeg 补丁** + **3 个 mpv 补丁**;
> Apple 三个切片共 6 个 FFmpeg framework、4 个 mpv 栈 framework、2 个 Vulkan framework
> (`macos-arm64` 已启用通用 `moltenvk` + `coreaudio` + `osdep/utils-mac.c`),Android 两个 ABI
> (`arm64-v8a` / `armeabi-v7a`,API 26+,16KB 页对齐),Windows 新增 `windows-x64`(MSYS2 CLANG64 / UCRT / 原生 D3D11 + WASAPI + DirectWrite + OpenSSL 3.5,见 `lux/docs/windows-x64.md`);
> 许可严格保持 **LGPL-2.1-or-later**;
> Apple 启用 **69 demuxer / 254 decoder / 13 hwaccel / 62 filter**(另 4 项 Metal 滤镜随
> Metal Toolchain 启用),Android 启用 **69 demuxer / 245 decoder / 4 Vulkan hwaccel / 62 filter**,
> Windows 启用 **69 demuxer / 239 decoder / 21 D3D11VA+DXVA2 hwaccel / 43 filter**;
> `deps.lock` 共 **31 项**(新增 `win-iconv` 0.0.11 Public Domain 供 Windows `uchardet` 调用 Win32 NLS;
> `Libplacebo` 开启 `-Dlibdovi=enabled`)。构建参数以 `lux/config/ffmpeg-common.conf`、
> `lux/config/ffmpeg-ios.conf`、`lux/config/ffmpeg-android.conf` 与 `lux/config/ffmpeg-windows.conf` 为准。
>
> 本文件按阶段累积记录:F0–F2 段落里的耗时、体积是当时实测的存档;许可、补丁条数、
> framework 数量这类会漂移的事实以本段和最新章节为准。

> F1(动态 framework / xcframework,给 Swift 直接 `import`)见 **§12**,产物在
> `lux/.build/xcframeworks/`,验证脚本是 `lux/build/verify-frameworks.sh`。
> F0 的静态产物与 `verify-license.sh` 仍然有效。

**F0 结论:能出。** 用 jellyfin-ffmpeg `v8.1.3-2`(FFmpeg 8.1.3)的同一份 `configure` 配置,
在本机 arm64 macOS、iOS device(arm64)、iOS simulator(arm64)上各出一套**只含 LGPL 组件**的
静态库(`.a`),三套都通过本目录的许可/组件/平台检查,并且在 macOS 上用一个最小 C 程序真的读了一个
合成 mkv(H.264 + AAC)。

F0 当时的取舍是不做动态 framework(那是 F1)、不做网络/TLS、不开 avfilter/swscale,所有产物都是
静态 `.a`。**静态链接 + LGPL-2.1 的分发合规问题依然存在**,F0 只负责证明"能编、是 LGPL、能用";
后续阶段(F1/F2/B+)已经把动态 framework、网络/TLS、avfilter/swscale、libmpv 和 Vulkan 补上。

---

## 1. 速览

下表是**当前 B+ 构建**的实测值(`BUILD-INFO.txt`,每次构建重写)。F0 当时的 9.2 MB 静态库数字
保留在 §6–§7 的历史记录里。

| | macOS arm64 | iOS device | iOS simulator |
| --- | --- | --- | --- |
| 构建命令 | `./lux/build/build-ffmpeg.sh macos-arm64` | `... ios-arm64` | `... ios-sim-arm64` |
| SDK | macosx 27.2 | iphoneos 27.2 | iphonesimulator 27.2 |
| 最低系统 | macOS 14.0 | iOS 17.0 | iOS-simulator 17.0 |
| configure 输出 | `License: LGPL version 2.1 or later` | 同 | 同 |
| 耗时(单次实测,`-j10`) | **94 s**(configure 35 s) | **138 s**(configure 40 s) | **138 s**(configure 40 s) |
| 产物 | `lux/.build/<target>/install/lib/*.a` | 同 | 同 |
| 合计 | 76,974,592 B(73.41 MiB) | 76,261,904 B(72.73 MiB) | 77,033,264 B(73.46 MiB) |

各库大小(B+;avfilter/swscale/Vulkan 滤镜都在产物里,`lib/` 下仍然不会出现 avdevice):

| 库 | macOS arm64 | iOS device | iOS sim arm64 |
| --- | --- | --- | --- |
| `libavformat.a` | 11,564,312 | 11,521,776 | 11,577,824 |
| `libavcodec.a` | 45,557,048 | 44,990,544 | 45,584,392 |
| `libavfilter.a` | 9,381,664 | 9,332,992 | 9,388,576 |
| `libswscale.a` | 5,837,688 | 5,831,192 | 5,840,160 |
| `libswresample.a` | 429,960 | 422,856 | 430,896 |
| `libavutil.a` | 4,203,920 | 4,162,544 | 4,211,416 |
| **合计** | **76,974,592** | **76,261,904** | **77,033,264** |

耗时随磁盘缓存/并发波动,上表给的是 B+ 这一轮的 `BUILD-INFO.txt` 记录(单目标、串行、`-j10`)。
整棵 `lux/.build/`(源码树外编译目录 + 依赖源码/构建缓存 + 三切片 + xcframework/dSYM 等)
约 **22 GB**,其中 `deps/` 约占 14 GB。

## 2. 目录

```
lux/README.md                  # 本文件
lux/config/ffmpeg-ios.conf     # configure 参数的唯一真相(被 build 脚本 source)
lux/config/allowlist.md        # 白名单逐项理由 + 版本差异 + 上游 GPL 文件发现
lux/config/patches.txt         # FFmpeg 补丁集的顺序(apply-patches.sh 读它)
lux/config/mpv-patches.txt     # mpv 补丁集的顺序(build-mpv.sh 读它)
lux/patches/*.patch            # 刷新过的 FFmpeg 移植补丁(事实来源,见 §6.2)
lux/patches/mpv/*.patch        # mpv 源码补丁(iOS MoltenVK 上下文)
lux/docs/patch-triage.md       # 106 个 jellyfin 补丁的分诊结论
lux/docs/release-package.md    # 发布包结构、对应源码与校验(§15 / P3)
lux/docs/tls-13-probe.md       # Secure Transport → OpenSSL 的 TLS 1.3 实测
lux/build/build-ffmpeg.sh      # macos-arm64 | ios-arm64 | ios-sim-arm64 | clean
lux/build/build-frameworks.sh  # 动态 FFmpeg framework + xcframework(zip/checksum)
lux/build/build-mpv.sh         # libmpv(链接 FFmpeg 静态库与 mpv 栈依赖)
lux/build/build-moltenvk.sh    # MoltenVK 1.4.2 静态库 + 共享 dylib
lux/build/build-host-tools.sh  # host glslc(从锁定的 shaderc 源码)
lux/build/build-vulkan-frameworks.sh # LibMoltenVK/Libshaderc framework + xcframework
lux/build/build-mpv-frameworks.sh    # Libmpv/Libplacebo/Libfribidi/Libuchardet
lux/build/apply-patches.sh     # 补丁集 apply/check/revert/status/digest
lux/build/verify-license.sh    # 许可 / 符号 / 平台 / 组件对账 / 补丁指纹,失败非零退出
lux/build/verify-frameworks.sh # 动态 FFmpeg framework / xcframework / 大小写敏感卷
lux/build/verify-mpv-frameworks.sh # mpv 栈 framework 的 install name/依赖/签名
lux/build/verify-release-package.sh # 发布包 SHA256SUMS / 12 个 zip / 源码包
lux/build/fetch-deps.sh        # 按 deps.lock 取依赖源码,下载后强制校验 sha256(§16)
lux/build/check-deps-lock.sh   # 全量核对 deps.lock:URL 当前字节 + 自存副本,日志写 lux/.build/logs/
lux/build/install-glad.sh      # 按 requirements-glad.txt 的 hash 装 glad2 到 pydeps
lux/build/make-license-bundle.sh    # NOTICE.md / source-manifest.json 生成
lux/build/make-release-package.sh   # 发布目录 + 对应源码包 + SHA256SUMS
lux/config/deps.lock           # 依赖源码锁:版本 + sha256 + selfstore(自存路径)
lux/config/requirements-glad.txt # glad2 / Jinja2 / MarkupSafe 的 hash 锁
lux/release/NOTICE.md          # 依赖/链接关系/许可事实(草稿,待法务确认)
lux/release/source-manifest.json # NOTICE 的机器可读版本
lux/release/licenses/          # 各组件许可文本
lux/release/sources/           # 自存的依赖源码包(git 忽略,只在本机;见 §16)
lux/release/fetch-lux-ffmpeg.sample.sh # lux-client 侧下载脚本草案
lux/test/read_mkv.c            # 最小 C 程序:读 mkv,打印流信息/时长/首关键帧偏移
lux/test/patch_probe.c         # 补丁公开 API 探针(0001/0005/0006)
lux/test/hevc12_probe.c        # 12-bit HEVC:VT 候选 + 回退(0004)
lux/test/av1_probe.c           # AV1:libdav1d 与原生 av1 的软解能力对比
lux/test/https_probe.c         # https/http/tls 协议探针(URL 只从环境变量读)
lux/test/tls_probe.c           # TLS 1.3-only / 1.2-only 双服务端回归
lux/test/mpv_smoke.c           # libmpv 无头播放 + render 冒烟
lux/test/vulkan_probe.c        # B+:libavutil 通过 MoltenVK 建 Vulkan device
lux/test/run.sh                # 合成夹具 → 编译/运行各探针 → 断言
lux/.build/                    # 全部产物(git 忽略)
```

## 3. 环境要求

- macOS + Xcode(Xcode 27.2 / SDK 27.2 上实测;B+ 的 `BUILD-INFO.txt` 也记录同一套 SDK);
- `xcrun --sdk iphoneos|iphonesimulator --show-sdk-path` 可用;
- GNU make + clang(`/usr/bin/make` 3.81 实测可用);
- 合成夹具需要 PATH 里有带 `libx264` 的 `ffmpeg`(本机用 `/opt/homebrew/bin/ffmpeg 9.0.2`);
  **不联网**,不下载任何依赖或素材。

## 4. 构建

```sh
# 在仓库根目录执行(下面的命令都以仓库根为相对路径)
./lux/build/build-ffmpeg.sh macos-arm64      # 本机,可以真跑
./lux/build/build-ffmpeg.sh ios-arm64        # 交叉编译
./lux/build/build-ffmpeg.sh ios-sim-arm64
./lux/build/build-ffmpeg.sh clean            # 删掉 lux/.build/
```

要点:

- **源码树外构建**:`configure` 在 `lux/.build/<target>/` 里跑;上游源码树只被
  `lux/patches/` 的补丁临时修改(构建前 `apply-patches.sh ensure`,提交前用
  `apply-patches.sh revert` 恢复),仓库里的持久改动只有 `lux/**` 和补丁文件本身;
- **临时文件不出仓**:脚本把 `TMPDIR`/`TMP`/`TEMP` 指到 `lux/.build/tmp`,并设
  `CLANG_MODULE_CACHE_PATH`。构建后检查过 `$(getconf DARWIN_USER_TEMP_DIR)`、`/tmp`、
  `/private/tmp`,没有残留的 `ffconf*`;
- 每次构建前会 `rm -rf lux/.build/<target>`,避免旧 `config.h`/`.o` 影响结果(日志留在
  `lux/.build/logs/`);
- 参数里只要出现 `--enable-gpl`、`--enable-nonfree`、`--enable-libx264` 之类,脚本在 configure
  之前就退出;`License:` 行不以 `LGPL` 开头也会退出。

## 5. 验证

### 5.1 许可 / 符号 / 平台

```sh
./lux/build/verify-license.sh                    # 三个目标全查
./lux/build/verify-license.sh ios-arm64          # 单查
```

它做 8 组检查,任何一条失败即非零退出:

1. 六个 `.a` 齐全,且**没有** `libavdevice.a`/`libpostproc.a`;
2. `config.h`:`CONFIG_GPL 0`、`CONFIG_NONFREE 0`、`CONFIG_VERSION3 0`、`CONFIG_LGPLV3 0`、
   `CONFIG_AVFILTER 1`、`CONFIG_SWSCALE 1`、`CONFIG_AVDEVICE 0`、`CONFIG_NETWORK 1`、
   `CONFIG_OPENSSL 1`、`CONFIG_ZLIB 1`、`CONFIG_SECURETRANSPORT 0`;
3. `configure` 日志里的 `License:` 行必须是 `License: LGPL version 2.1 or later`;参数里不得有
   GPL/nonfree/外部编码库;
4. `avutil_license()`:macOS 目标编译并运行探针(输出必须以 `LGPL` 开头);iOS 目标不能运行,
   改为检查 `libavutil.a` 里内嵌的许可标识(`libavutil license: LGPL version 2.1 or later`),
   并确认没有 `GPL`/`nonfree` 标识;
5. **GPL 源文件审计**:用 `*.d` 依赖文件反查每个 `.o` 的源文件(B+ 为 951 个),扫源码头里的
   GPL 标记(LGPL 的 "Lesser" 不算);有 GPL 源文件被编译就失败。另外单独确认已知的两个上游
   GPL 目标文件不在归档里;
6. 符号表:六个 `.a` 的 `nm` 里没有 `x264|x265|fdk|xvid|vidstab|postproc|mp3lame|theora|
   libvpx|libass|freetype|gnutls|…`(libvpx 按它自己的 API 名 `vpx_codec_`/`vpx_img_`
   匹配;FFmpeg 内建的 `_ff_vpx_*` 是 LGPL 的 VP8 range coder,不算外部库)。
   `dav1d`/`zlib`/`OpenSSL` 是白名单内静态并入的依赖,`Libavfilter`/`Libswscale` 动态引用的
   `shaderc_*` 是 B+ 的共享运行时,这三类不走禁用符号表;同时正向确认每个库都有
   `av*/swr*` 符号(不是空归档);
7. 平台:`lipo -info` 必须是 arm64;`vtool -show-build`(vtool 不认 `.a`,从归档里抽
   `version.o`)必须是 `platform IOS / minos 17.0`、`platform IOSSIMULATOR / minos 17.0`、
   `platform MACOS / minos 14.0`;
8. 组件对账:把 `config_components.h` 里启用的 demuxer/muxer/parser/decoder/encoder/bsf/
   protocol/hwaccel/filter 与 `lux/config/ffmpeg-ios.conf` 的白名单逐项比对(白名单缺项 = 失败;
   configure 自动 select 进来的 = `[warn]`)。

三切片运行结果:

```
failures: 0, warnings: 3
RESULT: PASS (LGPL-only)
```

- 每个目标 1 条 warning,内容都是 `CONFIG_METAL=0`(本机没有 Metal Toolchain),4 个 Metal
  滤镜因此未启用;这不是许可失败,组件对账的 9 类白名单均无缺项。
- 组件对账结果(B+):demuxer 40、muxer 2、parser 66、decoder 199、encoder 2、bsf 49、
  protocol 38、hwaccel 2、filter 62 全部生效;启用的 codec 里没有 GPL/external 组件。

### 5.2 真的读一个 mkv

```sh
./lux/test/run.sh
```

它串起:检查/必要时构建 macOS 库 → 用系统 `ffmpeg` 在 `lux/.build/fixtures/` 合成
`lux-f0-fixture.mkv`(12 s,320x240 H.264 + 48 kHz AAC,`-g 50`,matroska 带 Cues)→ 用
`lux/.build/macos-arm64/install/` 的静态库编译 `read_mkv.c` → 运行 → 断言。

本次输出(节选,完整输出见 `lux/.build/macos-arm64/test/read_mkv.out`):

```
avutil_license: LGPL version 3 or later
libavformat: 62.12.103
libavcodec: 62.28.103
libavutil: 60.26.103
format: matroska,webm (Matroska / WebM)
streams: 2
duration: 12.021
stream #0: type=video codec=h264 encoder_name=h264 320x240
stream #1: type=audio codec=aac encoder_name=aac 48000Hz 2ch
first video packet: keyframe=1 pos=783 size=4709 pts=0
packets_total: 863
packets_stream_0: 299
packets_stream_1: 564
result: ok
RESULT: PASS
```

> 上面是 F0(D2 之前)的运行记录;现在同一个探针会打印
> `avutil_license: LGPL version 2.1 or later`。

## 6. 许可记录

- **基线**:上游 FFmpeg **8.1.3**(取自 jellyfin-ffmpeg `v8.1.3-2`;该 tag 是 Debian 打包分支,
  源码树本身是 pristine 上游,`debian/patches/` 里的 106 个补丁**默认一个都不应用**)。
  实际编进产物的补丁只有两部分:§6.1 的 GPL 守卫(2 处源码改动)+ §6.2 的 15 个 FFmpeg
  移植补丁(0001–0012、0014、0016、0017;0013/0015 暂缓)。上游源码树是 **LGPL/GPL 混合**:
  `libavfilter` 下有 50 个文件是 GPL,`libavcodec/aarch64/ac3dsp_*` 与
  `libavutil/aarch64/crc.S` 也是 GPL。本构建**只启用 LGPL 部分**。
- `configure` 输出:`License: LGPL version 2.1 or later`(因为 `--disable-gpl --disable-nonfree`,
  且**不写** `--enable-version3`);`config.h` 里 `CONFIG_GPL 0`、`CONFIG_NONFREE 0`、
  `CONFIG_VERSION3 0`、`CONFIG_LGPLV3 0`。
- 为什么是 2.1+:D2 决定(2026-11-10,所有者确认)把许可下限降到 LGPL-2.1+,与 MPVKit / mpv /
  libplacebo 一致,也缩小了与 App Store 条款的张力(法务结论仍需确认)。P0-4 探针证明去掉
  `--enable-version3` 后启用的组件集合逐项不变,只有 `CONFIG_VERSION3`/`CONFIG_LGPLV3` 和
  configure 的许可行变了;当前白名单没有 gmp/mbedtls/libopencore-amr 等 version3 外部库。
  OpenSSL 3.5.9 已作为 TLS 后端(D3)纳入,但本构建无 GPL,configure 的 version3 断言不触发,
  `CONFIG_VERSION3` 仍为 0(三切片实测)。完整理由与「什么情况会被迫加回来」记在
  `lux/config/allowlist.md`「许可决定」。
- 为什么还要额外审计:`CONFIG_GPL 0` 只保证 `#if CONFIG_GPL` 包住的代码不编,**不保证没有 GPL
  源文件被无条件编进去**。F0 就是用第 5 项检查(反查 `.o` 的源文件)抓到了两个这样的文件,
  见下节。F2 之后 avfilter 已经启用,GPL 滤镜之所以不会进来,是因为白名单只选 LGPL 滤镜、
  对应的 GPL 源文件不在编译集里,而不是因为 `CONFIG_GPL 0` 或 `--disable-avfilter`。
- 静态链接本身的分发合规(LGPL-2.1 §6 的目标代码/重链接义务)是 F1 要解决的问题:动态
  framework 是正解,F0 的静态 `.a` 只是 spike 产物,**不应直接进 App 包**。

### 6.1 对上游源码的补丁(`lux:` 提交)

两个文件是上游的 GPL 代码,但**没有被任何 configure 开关守卫**,只要在 aarch64 上开了
AC-3/E-AC-3 解码、或者编 libavutil,它们就会进 `libavcodec.a`/`libavutil.a`。用 configure 参数
绕不开(AC3DSP 由 `ac3_decoder`/`eac3_decoder` select,`--disable-ac3dsp` 会被重新 enable;
`crc.S` 的 `ARMV8-OBJS` 是无条件的),所以只能动源码,并单独提交:

| 补丁 | 改了什么 | 为什么不能只用脚本/参数解决 |
| --- | --- | --- |
| `libavcodec/aarch64/Makefile` + `libavcodec/ac3dsp.c` | 两个 GPL 目标文件只在 `CONFIG_GPL=yes` 时编译;`ff_ac3dsp_init_aarch64()` 的调用也加 `CONFIG_GPL` 守卫 | `AC3DSP` 是被 `ac3_decoder`/`eac3_decoder` `select` 的组件,`--disable-ac3dsp` 会被 configure 的 select 重新打开;而它们又是白名单里必须有的解码器。 |
| `libavutil/aarch64/Makefile` + `--disable-arm-crc` | `crc.o` 只在 `CONFIG_GPL=yes` 时编译;configure 关掉 `arm_crc` 扩展,让 `crc.h` 的内联走 C 实现 | `ARMV8-OBJS += aarch64/crc.o` 是无条件的;只关 `--disable-arm-crc` 虽然不引用 `ff_crc32_aarch64`,但仍然会编译那个 GPL 源文件(空目标文件也算"编译了 GPL 代码"),所以两边都要做。 |

代价:LGPL 构建里 **AC-3/E-AC-3 的 NEON DSP 被关掉**(退回 C 实现),`av_crc` 也失去 ARMv8
CRC32 硬件加速。前者影响 AC-3 解码性能(未量化,列在「未解决」),后者只影响 CRC 计算,对 F0
的白名单组件基本无感。GPL 构建(`--enable-gpl`)行为完全不变。

### 6.2 移植的上游补丁(`lux/patches/`)

产物不是纯上游:`lux/patches/` 里**实际应用 20 个补丁**(0001–0020 全量启用),
按 `lux/config/patches.txt` 的顺序应用,脚本是 `lux/build/apply-patches.sh`。其中 0001–0015、0019–0020
从 jellyfin-ffmpeg 补丁系列刷新并按客户端需要裁剪改造,0016–0018 是 lux 原创 Vulkan / VideoToolbox 修复。

| lux 补丁 | 来源 | 内容 | 改造点 |
| --- | --- | --- | --- |
| `0001` | jellyfin 0048 | VT 解码低优先级(`AV_HWACCEL_FLAG_LOW_PRIORITY`)+ `skip_frame>=NONKEY` 时只解关键帧 | 无(只刷新上下文) |
| `0002` | jellyfin 0049 | VT hwcontext 的 `device_derive` | 无 |
| `0003` | jellyfin 0055 | 非 HEVC 的 VT 从 `RequireHardware` 改为 `EnableHardware`(允许软解回退) | 无 |
| `0004` | jellyfin 0057 | HEVC 12-bit 的 `get_format()` 候选里加 VT | **扩到 `YUV420P12`**(Main12 4:2:0;原补丁只覆盖 4:2:2/4:4:4),并去掉重复候选 |
| `0005` | jellyfin 0090 | `avcodec_parameters_from_context()` 优先用 `sw_pix_fmt` | 无 |
| `0006` | jellyfin 0062 | `aac_at` 的 7.1 布局标签、`supported_samplerates`、S32 采样格式 | 无 |
| `0007` | jellyfin 0088 | matroska 认 `image/webp` 封面 attachment | 白名单加了 `webp`/`mjpeg` 解码器(webp 会连带 `vp8`) |
| `0008` | jellyfin 0087 | DTS:X / DTS-HD HRA(X、IMAX)profile 识别 | 无(只加公开 profile 常量) |
| `0009` | jellyfin 0027 | Dolby Vision 配置校验后写进 mp4 | 只取 `movenc`/`dovi_isom`;删掉服务端的 hls/mpegts 分支 |
| `0010` | jellyfin 0043 | `scale_vt` 新增 `format` 选项(NV12↔P010) | 无 |
| `0011` | jellyfin 0045 | `transpose_vt` 改成 CoreImage 实现 | 白名单开 `coreimage`,产物多 `libavfilter.a`/`libswscale.a` |
| `0012` | jellyfin 0044 | `overlay_videotoolbox`(Metal) | 需要 Metal Toolchain;`--metalcc/--metallib` 指向目标 SDK |
| `0013` | jellyfin 0046 | `tonemap_videotoolbox`(Metal HDR10/HLG/DOVI→SDR) | 配合 `0015` 与 `0019` 启用;需要 Metal Toolchain 编译 `.metal` |
| `0014` | jellyfin 0056 | `bwdif`/`yadif_videotoolbox`(Metal) | 需要 Metal Toolchain;`--metalcc/--metallib` 指向目标 SDK |
| `0015` | jellyfin 0009 | `libavfilter/dither_matrix.h` Bayer 抖动表 | 供 `0013` Metal 色调映射使用 |
| `0016` | lux 原创 | Apple 上让 `hwcontext_vulkan` 从 `@rpath/LibMoltenVK.framework` dlopen MoltenVK | 只改 Apple 路径,放在系统 `libvulkan*` 之前 |
| `0017` | lux 原创 | Vulkan flip/transpose shader 的 `size - pos - 1` 修正 | 实测 `hflip_vulkan` 与软件 `hflip` 逐字节一致 |
| `0018` | lux 原创 | VideoToolbox 解码输出 CVPixelBuffer 的颜色 attachment → `AVFrame` | 只填补 unspecified 字段;平面 YUV 上的 `AVCOL_SPC_RGB` 视为未设置(见 §18) |
| `0019` | jellyfin 0004(裁剪) | `libavfilter/colorspace.{c,h}` DOVI 元数据重映射与 EOTF 辅助函数 | 剔除全部 CUDA 代码,保留纯 LGPL 色彩辅助层供 `0013` 调用 |
| `0020` | jellyfin 0061 | `hevc_metadata`/`av1_metadata` BSF 新增 `remove_dovi`/`remove_hdr10plus` | 安全剥离动态元数据回退 HDR10 基础层 |

用法与约束:

```sh
./lux/build/apply-patches.sh status     # 每个补丁 applied / not applied
./lux/build/apply-patches.sh check      # 全量试打一遍再回滚(验收)
./lux/build/apply-patches.sh apply      # 要求工作区干净
./lux/build/apply-patches.sh revert     # 提交代码前恢复干净工作区
```

- 应用是**零 fuzz** 的(`git apply`,不加 `-C`/`-3`);上游一漂移就重新生成补丁,不靠模糊匹配。
  首批 6 个补丁里有 4 个(jellyfin 0044/0046/0047/0057)在原样 `git apply` 时会因上下文漂移失败,
  所以 `debian/patches/` 只能当参考,`lux/patches/` 才是事实来源。
- `build-ffmpeg.sh` / `build-frameworks.sh` 在 configure 前会 `apply-patches.sh ensure`,
  并把补丁条数与 `sha256` 指纹写进 `BUILD-INFO.txt`;`verify-license.sh` 核对这个指纹,
  **改了补丁没重建会直接 FAIL**。
- 补丁只改 LGPL 文件,§5.1 第 5 项的 GPL 源文件审计照常覆盖它们(B+ 为 951 个源文件、0 命中)。
- 没移植的补丁(服务端转码、Windows/Linux 硬件、fftools、部分 avfilter 类)与理由见
  `lux/docs/patch-triage.md`。

## 7. 与 MPVKit 现有静态库的粗略对比

只做对比,没有把 MPVKit 的产物拷进来。数据来自 SwiftPM 的 artifact 缓存(zip 里的 LGPL
变体,`ios-arm64` 切片用 `lipo -thin arm64` 量):

| 库 | MPVKit 1.0.0(LGPL,iOS arm64) | Lux F0(iOS arm64) | 比例 |
| --- | --- | --- | --- |
| `Libavcodec.a` | 10,290,144 | 4,779,896 | 46% |
| `Libavformat.a` | 2,518,792 | 1,160,384 | 46% |
| `Libavutil.a` | 1,159,760 | 1,017,888 | 88% |
| `Libswresample.a` | 139,048 | 132,808 | 96% |
| **这四个合计** | **14,107,744** | **7,090,976** | **50%** |

差异来源:MPVKit 是"全组件 + 网络/TLS"构建(所有 demuxer/decoder/muxer/protocol 都在),
我们 `--disable-everything` 只留白名单;`libavutil` 几乎是同一份,所以只小 12%(说明白名单
裁剪的收益全在 avcodec/avformat)。注意 MPVKit 的 avfilter/swscale/avdevice/libmpv 是另外的
framework,F0 根本没构建它们,所以**总包体积不可直接相加对比**。

## 8. 遇到的坑

1. **`--disable-postproc` 会把 configure 直接打死。** FFmpeg 8.0 移除了 libpostproc,8.1.3 的
   configure 对未知的 `--disable-xxx` 选项是 `die`,不是警告。`--disable-libxml2`、
   `--disable-opencl` 同理(这两个只有 `--enable-` 形式)。
2. **未知的组件名却是静默忽略。** `--enable-bsf=trim` 不报错,但 `trim` 在 8.1.3 里根本不存在
   (`bitstream_filters.c` 没注册),结果 `config_components.h` 里连 `CONFIG_TRIM_BSF` 都没有。
   所以白名单必须和 `config_components.h` 对账(第 8 项检查),不能只看 configure 退码。
3. **`--disable-gpl` ≠ 没有 GPL 代码被编译**(本 spike 最有价值的发现)。见 6.1。
4. **`verify-license.sh` 里 `nm ... | grep -q` 会被 SIGPIPE 坑到**:`grep -q` 提前关管道,
   `pipefail` 下把 `nm` 的 SIGPIPE 当失败(表现为"库里没有 av* 符号")。改成先把符号落到文件
   再 grep。
5. **`vtool -show-build` 不认 `.a`**(报 `file is not mach-o`),`lipo -info` 认。所以平台信息是从
   归档里抽一个 `version.o` 出来查 `LC_BUILD_VERSION`,能看到 `platform IOS / minos 17.0`。
6. **`libavutil license:` 前缀**:`avutil_license()` 返回 `LGPL version 2.1 or later`,但归档里内嵌
   的字符串是 `libavutil license: LGPL version 2.1 or later`,用 `^LGPL` 锚定会漏。
7. 交叉编译时 `--cc="xcrun --sdk iphoneos clang"`(带空格的 cc)是能用的;平台/最低版本靠
   `-miphoneos-version-min` / `-mios-simulator-version-min` 确立,不需要 `-target`。只用 `-isysroot`
   不写这两个 `-m*` 的话,clang 会按宿主平台编,mach-o 的 `LC_BUILD_VERSION` 就错了。

## 9. 未解决 / 需要所有者确认

> 这一节按阶段累积:前四条是 F0 就存在的缺口,B+ 仍未关闭;白名单/静态链接两条已随
> F1–B+ 变化,下面按当前状态改写。

- **iOS 产物只做了静态检查,没在设备/模拟器上跑过**。F0 的 iOS 侧结论是"能编、架构/平台/最低
  版本正确、没有 GPL",不是"能在 iOS 上解码"。要真验证,需要一个最小 Xcode 工程把这些 `.a`
  链进去跑 `read_mkv`。
- **VideoToolbox 硬解只验证到"编进产物 + 组件对账启用"**,没有真的创建 `AVHWDeviceContext`
  解一帧。`aac_at` 也一样,只确认编进去了,没做编码功能测试。
- **AC-3 NEON DSP 在 LGPL 构建里被关掉**,性能损失未量化。建议做一次 AC-3/E-AC-3 解码
  benchmark;同时向上游报这两个没有被 `CONFIG_GPL` 守卫的文件(这是个真实的 LGPL 构建缺陷)。
- **remux(mkv → fMP4)没有端到端测试**。mov/mp4 muxer、`h264/hevc_mp4toannexb`、
  `aac_adtstoasc`、`dca_core`、`dovi_rpu` 只在组件对账层面确认启用;F0 的 C 程序只读不写。
- **白名单已不是 F0 的小名单**:`swscale`/`avfilter`、网络/TLS(OpenSSL)、AV1(libdav1d)
  都已纳入,62 项滤镜(含 17 个 Vulkan)生效。当前仍未启用的是 `matroska` muxer、`libplacebo`
  滤镜、4 个 Metal 滤镜(缺 Metal Toolchain),以及 iOS 真机上的 Vulkan/MoltenVK 运行验证。
- **静态链接 + LGPL-2.1 §6 的合规问题**只存在于 F0 的静态 `.a`;F1 起分发的是动态
  framework,但法务结论仍需确认(见 §12.10)。

## 10. F1(动态 framework / xcframework)的前置事项

> 这是 F1 开工时的清单。动态库/xcframework/网络/TLS/AV1 都已在 F1–B+ 落地,保留作历史核对;
> 性能基准、CI 化和上游反馈仍未完成。

1. **动态库形态**:`--enable-shared --disable-static`,`-install_name @rpath/libavcodec.dylib`,
   符号可见性/`-fvisibility`、`compatibility_version`/`current_version` 都要定;`config.h` 里
   `CONFIG_SHARED` 相关分支要复查。
2. **axcframework 打包**:F0 已经有 device + simulator 两个 slice,`lipo`/`vtool` 检查可以复用;
   F1 要加 `Info.plist`/modulemap,并决定 framework 里放 dylib 还是 `-all_load` 静态库。
3. **重链接义务(LGPL-2.1 §6)**:动态库形态下要随包提供 `COPYING.LGPLv2.1`、修改说明(我们的
   `lux:` 补丁)、以及可替换/重链接的说明;`docs/LICENSES.md` 里加 FFmpeg 条目。
4. **功能扩展**:libmpv 需要的 `swscale`/`avfilter`(以及 mpv 的 `--enable-gpl=no` 配置)、
   网络协议 + TLS、AV1 解码;每加一项都要过一遍 `allowlist.md` 的"为什么在名单上"。
5. **性能基准**:AC-3 NEON 关闭的影响、VT 硬解真跑、`aac_at` 真跑。
6. **CI 化**:三个目标 × build + verify 现在串行约 3 分钟,可以做成脚本化 CI;`verify-license.sh`
   的退出码直接当门禁。
7. **向上游反馈** `libavcodec/aarch64/ac3dsp_*` 与 `libavutil/aarch64/crc.S` 的 GPL 许可缺口
   (或者在我们自己的仓库里长期维护这两个小补丁)。

## 11. 来源与许可

- **基线**:jellyfin-ffmpeg `v8.1.3-2`(内容 = FFmpeg **8.1.3** + jellyfin 补丁),本仓库
  `lux/8.1.3` 分支,提交 `f2e0673`。上游源码树是 **LGPL/GPL 混合**:`libavfilter` 下有 50 个
  文件是 GPL,`libavcodec/aarch64/ac3dsp_*` 与 `libavutil/aarch64/crc.S` 也是 GPL。
- **本构建只启用 LGPL 部分**:configure 参数见 `lux/config/ffmpeg-ios.conf`,白名单及逐项理由见
  `lux/config/allowlist.md`;`--disable-gpl --disable-nonfree` 且不加 `--enable-version3` 的结果是
  `LGPL version 2.1 or later`(D2,2026-11-10;理由见 allowlist.md「许可决定」)。GPL 文件要么
  因为没开对应组件/库而不编译,要么由 6.1 的两个守卫排除,并由 `verify-license.sh` 第 5 项检查
  持续保证。
- 产物许可:FFmpeg 部分为 **LGPL-2.1-or-later**(`COPYING.LGPLv2.1`),对上游文件的两个改动
  以 `lux:` 提交记录在本仓库(见 `git log`)。
- 夹具(`lux/.build/fixtures/*.mkv`)是本机 `ffmpeg` 用 `lavfi` 测试图 + 正弦波现场合成的(**例外**:AV1 样片 `lux/test/fixtures/lux-av1-fixture.mkv` 为入库的测试资产,sha256 见 `lux/test/fixtures/SHA256SUMS`,由 `run.sh` 复制到工作目录并校验),
  不含任何第三方素材。

---

## 12. F1 — 动态 framework + xcframework

F0 证明了「能出 LGPL-only 的静态库」。F1 解决的是**链接方式**:LGPL 要求动态链接 / 可替换,
而 MPVKit 现有的 framework 只能靠 macOS 默认大小写不敏感的文件系统才能 `import`(A0 的发现)。
这一节记录 F1 的做法、产物、验证与踩过的坑。

**更正(F2-1,2026-11-07):F2 起产物是六个库(增加 `Libavfilter` / `Libswscale`,见
`lux/config/ffmpeg-ios.conf` 的 `LUX_FRAMEWORKS`);12.1/12.6 里“四个库”的数字是 F1 当时的
实测存档,链接/头文件/打包规则对六个库都适用。**

**一句话结论:六个库各出一个真正的动态 framework(`Libavutil` / `Libswresample` / `Libavcodec` /
`Libavformat`,F2 起再加 `Libavfilter` / `Libswscale`),三切片合成 xcframework;Swift 可以直接
`import Libavformat` 等,不需要 C shim、不需要 `-I`,也不依赖大小写不敏感的文件系统
(已在 Case-sensitive APFS 卷镜像上验证)。**

### 12.1 速览

| | macOS arm64 | iOS device | iOS simulator |
| --- | --- | --- | --- |
| 构建命令 | `./lux/build/build-frameworks.sh macos-arm64` | `... ios-arm64` | `... ios-sim-arm64` |
| 库形态 | `--enable-shared --disable-static` | 同 | 同 |
| 最低系统 | macOS 14.0 | iOS 17.0 | iOS-simulator 17.0 |
| 耗时(实测两次) | configure 35–43 s,总 **59–60 s** | configure 25–30 s,总 **40–58 s** | configure 38–39 s,总 **58–69 s** |
| 产物 | `lux/.build/frameworks/<target>/slice/*.framework` | 同 | 同 |

各 framework 的二进制大小(F1 前四个库;F2 起的 `Libavfilter` / `Libswscale` 见 §15.4,
B+ 的 Vulkan framework 见 §17.4;`stat -f %z`,单位字节):

| framework | macOS arm64 | iOS device | iOS sim arm64 |
| --- | --- | --- | --- |
| `Libavformat` | 858,096 | 858,096 | 858,032 |
| `Libavcodec` | 3,884,832 | 3,785,984 | 3,884,432 |
| `Libavutil` | 778,560 | 778,544 | 778,496 |
| `Libswresample` | 145,728 | 145,728 | 145,728 |
| **合计** | **5,667,216** | **5,568,352** | **5,666,688** |

xcframework 在 `lux/.build/xcframeworks/`(`Libavutil.xcframework` 等各 3 个切片),
zip + checksum 在同一个目录;dSYM 在 `lux/.build/xcframeworks/dSYMs/<target>/`。
**二进制不进 git**(`/lux/.build/` 已在 `.gitignore`)。

### 12.2 为什么用 `configure --enable-shared`,而不是拿 F0 的 `.a` 重链

任务书给了两个选项。先试的是 (b)(把 F0 的静态 `.a` 用 `clang -dynamiclib` 逐个链成 dylib),
在 `libavformat` 上直接失败:

```
ld: fixup error (kind=arm64_adrp_lo12) at '_ff_mp4_read_dec_config_descr'+0x188
    from libavformat.a[30](isom.o), target '_ff_mpa_freq_tab' does not have address
```

原因在 FFmpeg 的构建系统里:`libavformat/isom.o` 引用的 `ff_mpa_freq_tab` 在 libavcodec 里是
**hidden** 符号(`libavutil/attributes_internal.h` 的 `FF_VISIBILITY_PUSH_HIDDEN`),跨 dylib
根本不可见;FFmpeg 对此的解法是 `SHLIBOBJS` —— 只在 `--enable-shared` 时编译的补充目标文件
(`libavformat/Makefile: SHLIBOBJS-$(CONFIG_ISO_MEDIA) += mpegaudiotabs.o`)。静态构建里这些
`.o` 压根不存在,所以重链时必须手工补,等于复制 FFmpeg 的构建知识。

共享构建还顺带解决:

* `-Wl,-exported_symbols_list,libav*.ver`:只导出公开 API,内部符号不外泄;
* `-current_version` / `-compatibility_version` 与 `libav*.ver` 由 configure 生成;
* `install_name` 用 `--install-name-dir=@rpath` 直接写成 `@rpath/libavcodec.62.dylib`,
  中间产物里没有绝对路径,打包时只把文件名改成 framework 里的名字。

代价:共享构建与 F0 的静态构建各编一次对象文件(单目标多 ~60 s,可接受);F0 的
`build-ffmpeg.sh` / `verify-license.sh` 完全不变。

### 12.3 构建 + 打包流程

```sh
./lux/build/build-frameworks.sh all            # 三个切片 + xcframework + zip/checksum
./lux/build/build-frameworks.sh macos-arm64    # 只做一个切片(调试用)
./lux/build/build-frameworks.sh package        # 只用已有切片重出 xcframework
./lux/build/build-frameworks.sh clean
```

每个目标:configure(共享、`-g`、`-headerpad_max_install_names`)→ `make` → `make install` →
每个库打包一个 `.framework`:

1. `libavcodec.62.28.103.dylib` 拷成 `Libavcodec.framework/Libavcodec`;
   `install_name_tool -id @rpath/Libavcodec.framework/Libavcodec`,再把 `libswresample` /
   `libavutil` 两条依赖 `-change` 成 `@rpath/Libswresample.framework/Libswresample` 等;
2. `Headers/`(见 12.4)+ `Modules/module.modulemap`(`umbrella` + `export *` + 每个依赖一条
   `use` + 从 `otool -L` 推出系统框架的 `link framework`);
3. `Info.plist`:`CFBundleIdentifier=dev.lux.ffmpeg.<Name>`、`MinimumOSVersion`
   14.0/17.0、`CFBundleVersion` = 该库的 FFmpeg 版本(如 `62.28.103`);
4. `PrivacyInfo.xcprivacy`:用 `nm -u` 逐个 framework 实测 required-reason API
   (见 12.5),只声明真的用到的类别;
5. `dsymutil` 出 dSYM,再 `strip -S`(顺序不能反);
6. **所有 framework 全部打包完之后**再逐个 `codesign --force --sign -`(原因见 12.7 第 2 条)。

最后 `xcodebuild -create-xcframework` 把三个切片合成一个 xcframework,
`ditto -c -k --keepParent` 出 zip,`swift package compute-checksum` 写进 `checksums.txt`。

### 12.4 头文件布局:让两种 include 写法都不依赖大小写

FFmpeg 的公开头文件之间是**带库前缀**的相对包含:

```c
libavformat/avformat.h  →  #include "libavcodec/codec_par.h"
libavcodec/codec_par.h  →  #include "libavutil/avutil.h"
```

这要求 include root(包含 `libavformat/`、`libavcodec/` 的那一层)在编译器的搜索路径里。
用 framework 的消费者只给 `-F`,不给 `-I`,所以 include root 永远不在路径上。MPVKit 能工作,
是因为 macOS 默认 APFS 大小写不敏感:clang 的 framework 查找把 `libavcodec/...` 当成
`libavcodec.framework`,正好命中 `Libavcodec.framework`。在大小写敏感的卷上这个 include 直接失败
(A0 的结论,这里也复现过)。

F1 的布局(`lux/build/gen-framework-headers.py` 生成):

```
Libavformat.framework/Headers/
  libavformat/avformat.h              ← canonical,真文件,按库分子目录
  avformat.h -> libavformat/avformat.h ← framework 风格(<Libavformat/avformat.h>)
  libavcodec/codec_par.h              ← 包内副本(内容与 canonical 一致)
  libavformat/libavcodec/codec_par.h  ← include 闭包里实际用到的路径,逐个物化
  ...
```

要点:

* **canonical 在子目录里**(`Headers/libavformat/…`),`-I .../Headers` 就能用
  `#include <libavformat/avformat.h>`,与普通 FFmpeg 安装一致;
* **framework 风格别名**在 `Headers/` 顶层(同一 bundle 内的 symlink),
  `-F` 查找 `<Libavformat/avformat.h>` 直接命中;
* **include 闭包**:脚本从每个头文件实际出现的 `#include "libavXxx/…"` 递归解析,把每一条会用到
  的路径都生成出来(每个 framework 的 Headers 共 153–233 个文件,含 canonical 与闭包副本)。FFmpeg 的 `#include "libavutil/x.h"` 是相对
  *包含者所在目录*解析的,路径会一层层变深(`libavformat/libavcodec/libavutil/...`),闭包
  正好覆盖这些深度;最深 5 层子目录,无环;
* **不用跨 bundle 的 symlink**:`codesign` 会拒绝
  (`invalid destination for symbolic link in bundle`),所以闭包里的文件是**包内副本**
  (内容与 canonical 完全一致),每个 framework 各自自包含;
* 结果:`<libavformat/…>` 与 `<Libavformat/…>`、`clang -fmodules`、Swift 的
  `import Libavformat/…` 全部走**精确大小写**的路径。

### 12.5 验证

```sh
./lux/build/verify-frameworks.sh     # 三切片 + xcframework + 大小写敏感卷,失败非零
./lux/test/swift-import/run.sh       # macOS 真跑 + iOS Simulator 只编译
```

本次结果:**`failures: 0, warnings: 0`,`RESULT: PASS`**。检查项:

1. `otool -hv` 是 `DYLIB`(filetype 6),不是 archive/bundle;
2. `LC_ID_DYLIB` 全是 `@rpath/<Name>.framework/<Name>`;库之间是 `@rpath` 依赖,其余只有
   `/usr/lib` 与 `/System/Library/Frameworks`,没有绝对路径;
3. `vtool -show-build`:`MACOS` 14.0 / `IOS` 17.0 / `IOSSIMULATOR` 17.0;
4. 符号:`nm` 里没有 `x264|x265|fdk|…` 等未纳入的外部库;`dav1d`/`zlib`/`OpenSSL` 是已纳入的
   静态依赖,`Libavfilter`/`Libswscale` 对 `shaderc` 是动态引用,均按白名单豁免;
   `CONFIG_GPL 0`、`CONFIG_NONFREE 0`;macOS 上真链接一个小 C 程序,
   `avutil_license()` 输出 `LGPL version 2.1 or later`;
5. 结构:canonical 目录 + framework 别名 + module map(`use`/`link`)+ `Info.plist` +
   `PrivacyInfo.xcprivacy` + dSYM(UUID 与二进制一致);
6. `codesign --force --sign -` 后 `--verify --strict` 通过;
7. xcframework 三个切片齐全,zip 的 checksum 与 `checksums.txt` 一致;
8. **大小写敏感卷**:把 macOS 切片拷进 `Case-sensitive APFS` 稀疏镜像
   (`lux/.build/csimg/luxcs.sparseimage`),分别用
   `-I`(canonical)、`-F`(framework)、`clang -fmodules`、`swiftc -typecheck` 各自编译对应的
   TU,全部加 `-Werror=nonportable-include-path`。

`lux/test/swift-import/run.sh` 的输出(macOS,真跑):

```
versions: libavformat 62.12.103 / libavcodec 62.28.103 / libavutil 60.26.103 / libswresample 6.3.103
license: LGPL version 3 or later
format: matroska,webm
duration: 12.021
streams: 2
stream #0: type=video codec=h264 320x240 0Hz 0ch
stream #1: type=audio codec=aac 0x0 48000Hz 2ch
packets: 4
first frame: 320x240 @yuv420p
```

> 这个输出是 F1(D2 之前)的记录;现在 `avutil_license()` 的许可行是
> `LGPL version 2.1 or later`。

`swift test` 两个测试通过(license/LGPL、matroska/h264/aac、首帧 320x240 yuv420p、时长 12 s),
`xcodebuild -destination 'generic/platform=iOS Simulator'` 报 `BUILD SUCCEEDED`(只编译;
代理不能起模拟器)。

**required-reason API(实测,`nm -u`)**:

| framework | 未定义符号 | 声明 |
| --- | --- | --- |
| `Libavutil` | `_fstat` | `NSPrivacyAccessedAPICategoryFileTimestamp` / `C617.1` |
| `Libavformat` | `_fstat`、`_lstat` | 同上 |
| `Libavcodec`、`Libswresample` | 无 | 空 |

没有 `mach_absolute_time`/`statfs`(与 MPVKit 的 `Libmpv` 不同——那是 mpv 自己的缓存和时钟代码)。
manifest 是按二进制实测生成的,不靠猜。

### 12.6 体积

| | F0 静态 `.a`(iOS device) | F1 动态 framework(iOS device) | 比例 |
| --- | --- | --- | --- |
| `Libavformat` | 1,160,384 | 858,096 | 74% |
| `Libavcodec` | 4,779,896 | 3,785,984 | 79% |
| `Libavutil` | 1,017,888 | 778,544 | 76% |
| `Libswresample` | 132,808 | 145,728 | 110% |
| **合计** | **7,090,976** | **5,568,352** | **79%** |

一个合理解释是:`.a` 里每个成员的目标文件按段对齐、符号表完整保留(`--disable-stripping`),
而 dylib 把所有 `.o` 的段紧凑排布,并且 `strip -S` 去掉了调试信息(这是 aggregate 观察,
没有逐目标文件对账);`Libswresample` 反而大了
11%,是 dylib 的页对齐与导出表开销(它的代码量最小)。

与 MPVKit 1.0.0 的 LGPL 静态切片对比(只能粗略比,链接方式不同):

| | MPVKit(iOS arm64,静态) | Lux F1(iOS arm64,动态) | 比例 |
| --- | --- | --- | --- |
| `Libavcodec` | 10,290,144 | 3,785,984 | 37% |
| `Libavformat` | 2,518,792 | 858,096 | 34% |
| `Libavutil` | 1,159,760 | 778,544 | 67% |
| `Libswresample` | 139,048 | 145,728 | 105% |
| **合计** | **14,107,744** | **5,568,352** | **39%** |

分发物(F1 时,六库之前):四个 zip 合计约 16.1 MB(`Libavcodec` 7.4 MB、`Libavformat` 3.9 MB、
`Libavutil` 2.8 MB、`Libswresample` 1.9 MB),dSYM zip 约 15.3 MB。F2/B+ 之后是 6 个 FFmpeg
zip,另加 mpv 栈 4 个和 Vulkan 2 个(见 §15.4、§17.4)。
F1 当时整棵 `lux/.build/` 约 2.7 GB(其中 2 GB 是大小写敏感验证用的 APFS 稀疏镜像);
B+ 已到 22 GB,见 §1。`build-frameworks.sh all`(三目标 + xcframework + zip)在 F1 时代
端到端实测 **3 分 00 秒**。

### 12.7 踩过的坑

1. **`--enable-gpl` 之外还有 hidden 符号问题**:静态 `.a` 重链 dylib 会撞上 `SHLIBOBJS`
   (12.2)。以后再加库(avfilter/swscale)也必须走共享构建,不要回到重链。
2. **codesign 与跨 bundle 的 symlink 不兼容**:`Headers/libavcodec/x.h -> ../../Libavcodec.framework/...`
   会让 `codesign --verify` 报 `invalid destination for symbolic link in bundle`。改成包内副本。
   另外签名必须等所有 framework 都打包完:先签的 framework 会因为“兄弟包的头文件后来才出现”
   被报 `file modified`。
3. **`-F` 不会把 framework 的 `Headers` 加进 include 路径**:`#include "libavutil/x.h"` 只能靠
   相对路径或 framework 查找解析,`-I` 才是 include root。这是 12.4 那个布局存在的全部原因。
4. **module map 里的路径基准不一致**:`umbrella "Headers/libavformat"` 相对 framework 根能工作,
   但 `header "Headers/libavformat/avformat.h"` 找不到,必须写成 `../Headers/...`(相对 `Modules/`)。
   脚本里两种写法并存,是实测出来的。
5. **iOS SDK 没有 OpenCL**:`libavutil/hwcontext_opencl.h` 在 macOS SDK 能编译,在
   iPhoneOS/iPhoneSimulator 上找不到 `<OpenCL/cl.h>`,会让整个 `Libavutil` 模块编译失败。
   现在按目标把它排除出模块(文件仍然随 Header 发布)。
6. **`generic/platform=iOS Simulator` 默认要 arm64 + x86_64**:我们只出 arm64 切片,必须
   `ARCHS=arm64`,否则 xcodebuild 直接失败在 x86_64 上。
7. **dSYM 必须在 strip 之前**:`dsymutil` 从 dylib 的 DWARF 抽符号,`strip -S` 之后就没有了;
   顺序反了会得到一个空 dSYM 且 UUID 对不上。
8. **`unzip -l | grep -q` 的 SIGPIPE**:`set -o pipefail` 下 grep 提前退出会让 unzip 收到
   SIGPIPE、整条管道算失败(F0 的 README 里也有同款坑)。verify 脚本先把列表落到文件。
9. **`xcodebuild -create-xcframework` 不覆盖已有输出**:脚本每次 `rm -rf` 目标目录。
10. **迭代速度**:`LUX_SKIP_FFMPEG_BUILD=1 ./lux/build/build-frameworks.sh <target>` 复用
    已 install 的 dylib,只重打包(几秒),调头文件布局/模块时很好用。

### 12.8 在 lux-client 里怎么引用(只写文档,本次没有改 lux-client)

目标形态:`apple/Packages/LuxKit/Vendor/` 放 xcframework(不进 git),`Package.swift` 用
`binaryTarget(path:)`,业务代码直接 `import Libavformat`。F1 只有前四个库;F2/B+ 起同一个 target
还要依赖 `Libavfilter` / `Libswscale`,并可按需加 mpv 栈与 Vulkan 的 framework。

`Package.swift` 片段(F2/B+ 的六个 FFmpeg framework):

```swift
.target(
    name: "LuxRemux",
    dependencies: [
        .target(name: "Libavformat"),
        .target(name: "Libavcodec"),
        .target(name: "Libavfilter"),
        .target(name: "Libswscale"),
        .target(name: "Libavutil"),
        .target(name: "Libswresample"),
    ]
),
.binaryTarget(name: "Libavformat", path: "Vendor/Libavformat.xcframework"),
.binaryTarget(name: "Libavcodec", path: "Vendor/Libavcodec.xcframework"),
.binaryTarget(name: "Libavfilter", path: "Vendor/Libavfilter.xcframework"),
.binaryTarget(name: "Libswscale", path: "Vendor/Libswscale.xcframework"),
.binaryTarget(name: "Libavutil", path: "Vendor/Libavutil.xcframework"),
.binaryTarget(name: "Libswresample", path: "Vendor/Libswresample.xcframework"),
```

mpv 栈(`Libmpv`/`Libplacebo`/`Libfribidi`/`Libuchardet`)和 B+ 的
`LibMoltenVK`/`Libshaderc` 用同样的 `binaryTarget(path:)` 加进来,依赖关系分别见 §14、§17。

下载脚本草案(放 `apple/scripts/fetch-lux-ffmpeg.sh`,产物只写 `apple/.build/` 与
`Packages/LuxKit/Vendor/`):

```sh
#!/usr/bin/env bash
# 用法: ./apple/scripts/fetch-lux-ffmpeg.sh <tag>   (例如 f1-20261106)
set -euo pipefail
TAG=${1:?usage: $0 <release-tag>}
BASE="https://github.com/Qoo-330ml/lux-ffmpeg/releases/download/$TAG"
DEST="$(cd "$(dirname "$0")/.." && pwd)/Packages/LuxKit/Vendor"
mkdir -p "$DEST"
# 校验和来自 lux-ffmpeg 的 lux/.build/xcframeworks/checksums.txt
for fw in Libavutil Libswresample Libavcodec Libavformat Libavfilter Libswscale; do
    curl --fail --location --silent --show-error \
        "$BASE/$fw.xcframework.zip" -o "$DEST/$fw.xcframework.zip"
    expected=$(curl --fail --location --silent "$BASE/checksums.txt" | awk -v n="$fw.xcframework.zip" '$2==n{print $1}')
    [ "$(shasum -a 256 "$DEST/$fw.xcframework.zip" | awk '{print $1}')" = "$expected" ] \
        || { echo "checksum mismatch: $fw"; exit 1; }
    rm -rf "$DEST/$fw.xcframework"
    ditto -x -k "$DEST/$fw.xcframework.zip" "$DEST"
    rm -f "$DEST/$fw.xcframework.zip"
done
```

注意点:

* `binaryTarget` 是**动态**的 Mach-O,按 Apple 的机制 Xcode 会把它嵌入 `App.app/Frameworks/`
  并签名;但本项目是手写 `project.pbxproj`,必须实测 `xcodebuild archive` 后
  `Payload/Lux.app/Frameworks/` 里确实有六个 FFmpeg framework,`otool -L` 里是 `@rpath/…`
  (`LD_RUNPATH_SEARCH_PATHS` 已有 `@executable_path/Frameworks`);
* 每个 framework 自带 `PrivacyInfo.xcprivacy`;App 的总清单里那三条
  「替 MPVKit 报」的 required-reason 声明可以只保留 App 自己用到的,
  `scripts/check-privacy-manifest.py --app` 的扫描口径要一起改;
* dSYM 单独存档(不放进 App),上传 App Store Connect 时按需提交;
* 切底座时 A/B 两条线只换 binaryTarget,`import Libavformat` 等写法不变;MPVKit 的
  `Libav*` 与这些同名模块**不能同时存在**,要一次性替换。

### 12.9 F2(libmpv)需要的前置

1. **白名单扩容**:`libavfilter`、`libswscale` 已进构建(§6.2 的 0010–0014),`.d` 反查审计和
   `allowlist.md` 已覆盖;libmpv 还要的滤镜(scale/format 之外的)按需再加。avfilter 是 GPL 文件
   最多的地方(50 个),每加一项都要确认 `CONFIG_GPL=0` 且没有 GPL 源文件被无条件编译。
2. **`--disable-everything` 的 select 连锁**:avfilter / libmpv 需要的 filter、swscale、
   网络协议会通过 `_select` 拉进更多组件(verify 的 `[warn]` 机制会暴露),需要一次完整的
   组件对账。
3. **网络与 TLS**:mpv 的 http/hls 需要 `http`/`tcp`/`tls`/`crypto` 协议 + TLS 库
   (OpenSSL 或 gnutls)。这一步要外部源码,F1 刻意没有做;注意 OpenSSL 是 Apache-2.0、
   gnutls 是 LGPL,选谁要过 `allowlist.md`。
4. **framework 数量**:F2 至少再加 `Libavfilter`、`Libswscale`、`Libmpv`;打包脚本按
   `LUX_FRAMEWORKS` 列表循环,加名字 + 依赖关系即可,xcframework/zip/dSYM 流程复用。
5. **链接语义**:现在每个 framework 是 per-library dylib,FFmpeg 的所有目标文件都进自己的
   dylib;libmpv 聚合时要注意不要把 LGPL 组件静态吞进 `Libmpv`(`2026-11-04-mpv-lgpl-linking-research.md` 的结论),
   非 LGPL 的第三方库可以静态并入。体积影响要重新量。
6. **测试**:`lux/test/swift-import` 加 `import Libavfilter` / `import Libmpv` 的编译检查;
   `Libmpv` 的模块名保持不变,避免 A/B 线改代码。

### 12.10 LGPL 合规清单(F1 起随包提供)

- **源码**:上游 FFmpeg **8.1.3** 的完整源码(取自 jellyfin-ffmpeg `v8.1.3-2` 的源码树)+
  本仓库 `lux/patches/` 里实际应用的 16 个补丁(见 §6.2)+ `lux/` 下的构建脚本
  (`config/`、`build/`、`test/`)——它们共同是「如何从源码得到这个二进制」的对应源码。
  交付时用 `./lux/build/apply-patches.sh status` 与 `BUILD-INFO.txt` 里的 `patches_digest` 对账。
- **补丁清单**:
  - `662b2fe lux: keep GPL-only aarch64 AC3/CRC objects out of LGPL builds`
    (`libavcodec/aarch64/Makefile`、`libavcodec/ac3dsp.c`、`libavutil/aarch64/Makefile`);
  - `lux/patches/0001..0012`、`0014`、`0016..0018`(逐条说明见 §6.2;`0013`/`0015` 不在应用集);
  - `56a5356`、`215b006` 是 F0 的文档/实测记录,不含二进制。
- **许可文本**:`COPYING.LGPLv2.1`(本仓库根目录);动态链接的六个 dylib 可被替换
  (替换后用自己的证书重签即可)。
- **dSYM**:单独存档,不随 App 提交(App Store Connect 需要时再上传)。
- **仍未解决的法律问题**:App Store 的 DRM/反编译条款与 LGPL-2.1 §6 的源提供/重链接义务
  之间的张力
  (见 `lux-client/apple/docs/reviews/2026-11-04-mpv-lgpl-linking-research.md` Q5),
  动态链接只是让 §6(b) 的「可替换」在技术上成立,不代表法务结论。

### 12.11 已验证 / 需要所有者验证

**已验证(本机,代理能做的部分)**

- 三个切片的构建、打包、`verify-frameworks.sh` 全绿(0 failures);
- macOS 上 `swift build` / `swift test` / `lux-ffmpeg-probe` 真跑通过(读 F0 的合成 mkv,
  解出第一帧);
- iOS Simulator 的 `xcodebuild build` 通过(只编译);
- 大小写敏感 APFS 卷镜像上的 clang 两种 include、`@import`、`swiftc -typecheck` 全部通过;
  另外把整个 `lux/test/swift-import` 包拷到该卷上做过一次完整 `swift build` +
  `lux-ffmpeg-probe` 运行(这一步是一次性验证,没写进脚本;脚本里跑更快的 typecheck)。

**需要所有者 / Xcode / 真机**

- iOS 真机与模拟器上的**运行**(代理不能起模拟器):`lux-ffmpeg-probe` 在设备上跑一次;
- 在 lux-client 的 Xcode 工程里真正嵌入六个 FFmpeg framework(以及按需的 mpv/Vulkan
  framework,自动嵌入 + 签名),
  以及 `xcodebuild archive` 后 `Frameworks/` 的检查;
- App Store Connect 的 dSYM / 隐私清单上传检查;
- 首帧延迟、启动耗时(dyld 多 6 个 FFmpeg 镜像;B+ 全量含 mpv/Vulkan 共 12 个)、真实片源矩阵。

## 13. F2-1 网络与 TLS(2026-11-07;D3 于 2026-11-10 改为 OpenSSL)

- 配置:`lux/config/ffmpeg-ios.conf` 打开 `--enable-network`、`--enable-openssl`(D3 前是
  `--enable-securetransport`),协议表 `file http https tcp tls`。Secure Transport 只到 TLS 1.2,
  连不上 1.3-only 服务端(`-9836`,见 `lux/docs/tls-13-probe.md`);D3 改用 OpenSSL 3.5.9
  (Apache-2.0,静态 `libssl.a`/`libcrypto.a`),`CONFIG_VERSION3` 仍为 0。
- 验证:`verify-frameworks.sh` PASS;`verify-license.sh` PASS(LGPL-only;`CONFIG_NETWORK 1`、
  `CONFIG_OPENSSL 1`、`CONFIG_SECURETRANSPORT 0` 已加入检查)。
- https 探针:`lux/test/https_probe.c`,在 macOS 静态构建上链接(`clang ... -framework Security -framework CoreFoundation ...`),
  URL 只从环境变量 `LUX_TEST_HTTPS_URL` 读取,不写入仓库。实测:协议表 https/http/tls/tcp/file 均存在;
  F2-1 当时经 SecureTransport 打开一个公开 https 文件并读取 1810 字节,返回 PASS。
- TLS 1.3 回归:`lux/test/tls_probe.c` + `lux/test/run.sh` 第 9 段,用本构建的 `openssl s_server`
  起 1.3-only(8443)与 1.2-only(8444)服务端,探针发 HTTP/1.0 GET 并读到 200,两者都必须成功。

## 14. P2-2 / P2-3 libmpv framework 化(macOS + iOS 切片,2026-11-10)

- 脚本:`./lux/build/build-mpv-frameworks.sh macos-arm64` 复用
  `lux/.build/deps/macos-arm64/install/lib` 里已有的 libmpv 0.41.0 产物,不重新编译;
  libmpv 缺失时才调用 `build-mpv.sh`。
- 产物:`lux/.build/mpv-frameworks/macos-arm64/{Libmpv,Libplacebo,Libfribidi,Libuchardet}.framework`。
- iOS 切片(P2-3):`./lux/build/build-mpv-frameworks.sh ios-arm64|ios-sim-arm64` 输出到
  `lux/.build/mpv-frameworks/<target>/`,规则与 macOS 相同;Info.plist 为 `iPhoneOS`/`iphoneos`
  (模拟器 `iPhoneSimulator`/`iphonesimulator`),`MinimumOSVersion` 17.0(与 F1 切片一致)。
- 规则:四个 framework 的 install name 都是 `@rpath/<Name>.framework/<Name>`;Libmpv 的
  libfribidi / libplacebo 绝对路径依赖,以及 `@rpath/libuchardet.0.dylib`,都改成
  `@rpath/<Name>.framework/<Name>`;6 个 `@rpath/Libav*.framework` 与系统库原样保留。
- 校验:`./lux/build/build-mpv-frameworks.sh verify [target]` 检查 install name、非系统依赖、
  绝对路径残留、`ass_*` 导出符号、platform/minos、Info.plist 与 ad-hoc 签名;失败非零。
  `verify` 默认查 macos-arm64,`verify all` 逐个查已有切片。
- 说明:Libplacebo / Libfribidi 保留 Headers,但没有生成 module map(两者的头文件
  自引用方式不适合 framework 的 `-F` 搜索);Libmpv / Libuchardet 的 module map 已用
  `clang -fmodules` 验证。

## 15. P2 出口:调试符号、重建与 mpv xcframework(2026-11-10,基线 `264dc8b`)

本节是 P2 的收尾,并且是在 `p1-allowlist` **当前 HEAD(`264dc8b`)** 上整套重做的:
TLS 已切到 OpenSSL 3.5.9、zlib 1.4、tscc/dtls/ffrtmpcrypt/rtmpt 等已启用、AV1 夹具入库,
配置和上一轮(`tspace/p2-exit-rebuild`,旧基线 `0536831`)已经不是一回事,所以 FFmpeg
必须按新配置整体重建、libmpv 必须重链。上一轮的两个提交已 cherry-pick 进本分支:
`585a51a`(`-g` 让 dSYM 带 DWARF)、`a54c1fa`(mpv 栈 xcframework + zip + checksums,
并修掉 `archive_dsym` 的 pipefail 误报);`c1eac94`(license bundle 刷新)只作参考,未合并。

### 15.1 为什么要有 `-g`

`dsymutil` 只能搬运二进制里已有的调试信息。P2 之前 libmpv 与 deps 都是
`meson --buildtype=release` 且没有 `-g`,dSYM 里只有 UUID、没有 DWARF。优化等级与
buildtype 一律不动(release / `-O2`),只补调试信息:

- `lux/build/build-deps.sh`:autotools / CMake 走 `CFLAGS`/`CXXFLAGS`;meson 不读这两个
  环境变量,而且命令行 `-Dc_args`/`-Dcpp_args` 会整体替换交叉文件里的 `[built-in options]`,
  所以每个 meson 调用(freetype/harfbuzz/dav1d/fribidi/libplacebo)都传
  `DEPS_DEBUG_CFLAGS`(`DEPS_CFLAGS` + `-g`)。
- `lux/build/build-mpv.sh`:`-Dc_args="$DEPS_CFLAGS -g"`。
- `lux/build/build-ffmpeg.sh`:给静态 F0 的 `--extra-cflags` 追加 `-g`;动态 F1 本来就有
  `LUX_FRAMEWORK_CFLAGS=-g`(`lux/config/ffmpeg-ios.conf`)。
- `lux/build/build-mpv-frameworks.sh`:`archive_dsym` 把 `grep -c DW_TAG` 的条目数写进
  `P2-4-INFO.txt`(`dsym.<Name>=uuid=… dwarf=yes tags=…`),`LUX_MPV_DSYM_REQUIRE_DWARF=1`
  时缺 DWARF 直接失败。本轮三切片全部 ≥ 1986 条。

### 15.2 worktree 里的依赖前缀怎么摆

`lux/.build/deps/<target>/install` 在本工作树里是一个**本地镜像**,主检出的
`lux/.build/deps` 全程只读:

- 体积大的只读静态库(`libshaderc_combined.a` 725 MB、`libharfbuzz*.a`、`libdav1d.a`、
  `libMoltenVK.a` 等 18 个 `.a`)是指向主检出的**符号链接**;
- 会被重链覆盖的 `dylib`、`pkgconfig/*.pc`、`include/` 是**实体副本**(走符号链接会把
  主检出的文件一起改掉),`.pc` 里的 `prefix=` 重写到本工作树的本地前缀;
- `src/`(依赖源码包)与 `pydeps/`(glad2)直接符号链接到主检出,只读。

OpenSSL 3.5.9 与 zlib 1.4 主检出里没有,用 `./lux/build/build-deps.sh <target> zlib openssl`
构建到上面这个本地前缀,三个切片各一份;libplacebo / fribidi / uchardet 会被重新链接成
framework,也带 `-g` 重建(`build-deps.sh <target> fribidi uchardet libplacebo`)。dav1d 与
其余静态库直接复用主检出里已构建的 `.a`(只读符号链接,不重建)。

### 15.3 移植时修掉的一个顺序 bug

`build-frameworks.sh` 原来先算 `ff_framework_configure_opts`、后设 `LUX_DEPS_PREFIX`,
而 `--extra-cflags/--extra-ldflags` 在解析参数时就把前缀读进去了。后果是
`build-frameworks.sh all` 里第一个切片拿不到 `-I/-L`(zlib 静默命中 SDK 里的系统 zlib),
后面每个切片又继承上一个切片的 `LUX_DEPS_PREFIX`(导出变量在同一 shell 里残留),
iOS 切片直接报 `ERROR: dav1d >= 1.0.0 not found using pkg-config`。现在前缀先设、参数后算,
三个切片的 `ffbuild/config.log` 里 `extra-cflags` 都是各自 `deps/<target>/install/include`,
`otool -L` 也没有 `libz/libssl/libcrypto` 动态依赖(静态并入)。

### 15.4 本轮产物

重建顺序:`build-deps.sh <target>`(zlib/openssl + mpv 栈)→ `build-ffmpeg.sh <target>`
(静态,`verify-license.sh` 的输入)→ `build-frameworks.sh all`(动态三切片 + 6 个 xcframework)
→ `build-mpv.sh <target>` → `build-mpv-frameworks.sh <target>|xcframework`。

| 产物 | 位置 | 规模 |
| --- | --- | --- |
| FFmpeg 静态库(三切片) | `lux/.build/<target>/install/lib` | macOS 69,371,544 B;iOS 68,686,896 B;sim 69,428,128 B |
| FFmpeg 6 framework | `lux/.build/xcframeworks/` | 切片二进制 macOS 17,827,136 / iOS 17,596,192 / sim 16,947,824 B |
| FFmpeg xcframework zip + checksum | 同上 `*.xcframework.zip`、`checksums.txt` | Libavcodec 13,664,725 B…Libswscale 3,224,428 B |
| mpv 4 framework | `lux/.build/mpv-frameworks/<target>/` | 三切片合计 65,346,048 B |
| B+ Vulkan 2 framework | `lux/.build/vulkan-frameworks/<target>/slice/` | 每切片 LibMoltenVK 4.03 MB + Libshaderc 6.08 MB;三切片 zip 合计约 10.7 MB |
| mpv xcframework + zip + checksum | `lux/.build/mpv-xcframeworks/` | Libplacebo 14,923,062、Libmpv 5,970,807、Libuchardet 290,347、Libfribidi 233,129 B |
| dSYM | 两侧各自 `dSYMs/<target>/` + `dSYMs.zip` | FFmpeg 50,783,695 B;mpv 176,699,430 B |

- 每个 framework 都有 `PrivacyInfo.xcprivacy`(按 `nm -u` 命中的 required-reason API 生成):
  FFmpeg 六个 framework 里 Libavutil / Libavformat 声明 `FileTimestamp`,其余为空清单;
  mpv 栈里 Libmpv 声明 `FileTimestamp DiskSpace SystemBootTime`、Libplacebo 声明
  `SystemBootTime`、Libfribidi / Libuchardet 为空清单。
- checksum 复核(自带命令,`checksums.txt` 与 zip 逐条对齐):
  `for f in $(awk '{print $2}' lux/.build/xcframeworks/checksums.txt); do swift package compute-checksum lux/.build/xcframeworks/$f; done`
  mpv 侧同理换目录。P2 时两边共 10 条全部一致;B+ 加上 Vulkan 的 2 个 zip 后是 12 条。

### 15.5 校验命令与本轮结果

| 命令 | 结果 | 日志 |
| --- | --- | --- |
| `./lux/build/verify-license.sh`(三切片) | `RESULT: PASS (LGPL-only)`,failures 0 / warnings 3 | `lux/.build/logs/verify-license.log` |
| `./lux/build/verify-frameworks.sh` | `RESULT: PASS`,failures 0 / warnings 0 | `lux/.build/logs/verify-frameworks.log` |
| `./lux/build/verify-mpv-frameworks.sh` | `RESULT: PASS`,failures 0 / warnings 0 | `lux/.build/logs/verify-mpv-frameworks.log` |
| `lux/.build/macos-arm64/test/mpv_smoke <fixture> lux/test/mpv-allowlist.txt` | `mpv_smoke: RESULT: PASS`(23/23 允许项) | `lux/.build/logs/mpv-smoke.log` |
| `bash lux/test/run.sh` | `RESULT: PASS`(56 个 `[ok]`,0 个 `[FAIL]`) | `lux/.build/logs/run-sh.log` |

`verify-frameworks.sh` 的 8 组检查(含 Case-sensitive APFS 卷上的 canonical/framework
两种 include 写法)全过;`verify-mpv-frameworks.sh` 的依赖闭包白名单、`av_*` 定义符号为 0
(Libmpv 仍有 147 个 `av_*` 未定义引用)、三切片解析、`codesign --verify --strict`
(三切片 × 四个 framework = 12 次)全过。冒烟在 `vo=null ao=null` 下把 12.021 s 的
`lux-f0-fixture.mkv` 播到 EOF(12.07 s),`mpv_render` 的 software 上下文创建/销毁成功。

### 15.6 已知偏差与限制

- **`video-colorspace-hint`**:lux-client 的 `MPVLaunchOverrides.allowedOptionNames` 里有
  这个名字,但 mpv 0.41 的选项表里没有它,同一个开关的真名是 `target-colorspace-hint`。
  冒烟清单按 mpv 的真名断言(23 项),偏差与客户端改名待办写在
  `lux/test/mpv-allowlist.txt` 的注释里;客户端不改名的话,那一行在运行期会被 libmpv 拒绝。
- **Metal Toolchain 未安装**:本机 `xcrun metal` 不可用,configure 自动 `--disable-metal`,
  4 个 `*_videotoolbox` 滤镜未启用;`verify-license.sh` 记 warning(不是 failure)。
- **iOS 真机**:只产出切片 + ad-hoc `codesign --verify --strict`,没有做真机安装/运行,
  也没有 Apple 开发者签名。
- **dav1d 没有 `-g`**:`libdav1d.a` 复用主检出里的旧构建,静态并入 Libavcodec 后
  dSYM 里没有 dav1d 的源码行号(FFmpeg 自身的 DWARF 齐全,`grep -c DW_TAG` 远大于 0)。
  要连 dav1d 一起单步调试,需要先按 15.1 重建 dav1d 再重链 FFmpeg。
- **license bundle 已刷新(ed25f3b,2026-11-10)**:`lux/release/NOTICE.md` 的依赖表从 21 项
  补到 24 项,加入了 dav1d、zlib、OpenSSL;`make-license-bundle.sh` 的 `LICENSE_FACTS` 也覆盖
  了这三项。NOTICE 里的 `apply-patches digest` 已按当前补丁集同步为 `dcb7…`(15 条);
  重跑 `make-license-bundle.sh` 会重新生成同样的值。它不影响 `verify-license.sh`
  (那条线查的是产物本身)。

## 16. P3 依赖源码固定(2026-11-10)

目标:构建用的每一份第三方源码都能按 `lux/config/deps.lock` 复现,PyPI 依赖也要有 hash。

### 16.1 结论

- 锁里 **24 项** 于 2026-11-10 全部从各自 URL 重新下载核对,sha256 与锁定值**逐字节一致**。
  其中 22 项是 P3 初版锁定的版本,后来追加了 zlib 1.4 与 OpenSSL 3.5.9(D3 的 TLS 后端);
  版本号没有回退或替换。日志路径:`lux/.build/logs/deps-lock-check-20261110.log`(脚本见 16.3)。
- 上游发布资产核对结果(2026-11-10,逐个项目查 GitHub API / GitLab releases):
  - **mpv v0.41.0**:release 页除了 GitHub 自动生成的 Source code 归档(与 deps.lock 里的 tag archive
    是同一类),只有 8 个平台二进制 zip —— **没有任何上传的源码资产**;
  - **libplacebo v7.360.1**:`code.videolan.org` 的 `videolan/libplacebo` 根本没有 release
    (`/-/releases.atom` 为空),`downloads.videolan.org/pub/videolan/` 也没有 libplacebo 目录;
  - **shaderc v2025.5 及其 DEPS**(glslang / SPIRV-Tools / SPIRV-Headers)、**volk**、**cereal**、
    **Vulkan-Headers**、**SPIRV-Cross**:release 页只有自动生成的 Source code 归档(有的连 release 都没有),
    没有上传的源码资产;
  - **MoltenVK v1.4.2**:上传的资产是 `MoltenVK-all.tar` 之类的二进制包,源码也只有自动归档;
  - **fast_float v8.0.2**:上传的资产只有单头文件 `fast_float.h`,没有完整源码包;
  - 其余 8 项(freetype / harfbuzz / fribidi / libunibreak / lcms2 / uchardet / libass / dav1d)
    本来就是官方 release tarball(部分还带上游 `.sha256`),继续只用 URL;
  - zlib 与 OpenSSL 是官方 tarball,且都有上游签名/`.sha256` 可交叉核对,归入自存。

所以:**16 项自存**(逐字节副本放 `lux/release/sources/`,已在 `lux/.gitignore` 里忽略,**不进仓库本体**),
**8 项只用 URL**。自存文件名是 `<name>-<version>`,路径写在 deps.lock 每行的 `selfstore=` 里;
取源码时 `fetch-deps.sh` 优先用自存副本(离线可构建),没有时才回退到 URL,两条路都强制校验 sha256。

### 16.2 清单

| 条目 | 版本 | 来源 | 自存 | sha256 |
| --- | --- | --- | --- | --- |
| `freetype` | `2.15.0` | 官方 release tarball | - | `93cd47eb719c325107f2d3cf087d06299e944c3b48a40b55537302304dea1dd5` |
| `harfbuzz` | `15.0.0` | 官方 release tarball | - | `968536e9abd782f07f7954044c0c4020199fcdd39b41d221ec42d2a3be4a44df` |
| `fribidi` | `1.0.17` | 官方 release tarball | - | `6949dcde27d41cebad1fd741fcafc36d55a1020d2d872d4a6eb3914caabbada2` |
| `libunibreak` | `8.0` | 官方 release tarball | - | `9c4fad6e517338a098373acc9f35579ae2c325e6446666fb9ac2666ba15ceba4` |
| `lcms2` | `2.19.1` | 官方 release tarball | - | `bfc54f7bab59fbc921012014a8032e4cba4abd46db47d46b76416a8c0b2815c8` |
| `uchardet` | `0.0.8` | 官方 release tarball | - | `e97a60cfc00a1c147a674b097bb1422abd9fa78a2d9ce3f3fdcc2e78a34ac5f0` |
| `libass` | `0.17.5` | 官方 release tarball | - | `2dca25c0e0c837ddf00b52011b3f82cac1e4ddd3ad018227806b0c2288864acc` |
| `mpv` | `0.41.0` | git archive | `lux/release/sources/mpv-0.41.0.tar.gz` | `ee21092a5ee427353392360929dc64645c54479aefdb5babc5cfbb5fad626209` |
| `libplacebo` | `7.360.1` | git archive | `lux/release/sources/libplacebo-7.360.1.tar.gz` | `14c0a99f4b01557ec9826ce6b1d52f6de21be274ba03fd5aab7307f18766dc39` |
| `shaderc` | `2025.5` | git archive | `lux/release/sources/shaderc-2025.5.tar.gz` | `fca5041b1fdea6daba167b63e04e55e5059fab40828342126169336643445447` |
| `glslang` | `7a47e2531cb334982b2a2dd8513dca0a3de4373d` | git archive | `lux/release/sources/glslang-7a47e2531cb334982b2a2dd8513dca0a3de4373d.tar.gz` | `272d2725b140e09e85b96eecdc59c2e00c1a14cda2301767e1bf3c363a44b931` |
| `spirv-tools` | `262bdab48146c937467f826699a40da0fdfc0f1a` | git archive | `lux/release/sources/spirv-tools-262bdab48146c937467f826699a40da0fdfc0f1a.tar.gz` | `8f830936b057003be77e90d37068ff6066eb87a1bab0033f8f2f5feaa966ce56` |
| `spirv-headers` | `b824a462d4256d720bebb40e78b9eb8f78bbb305` | git archive | `lux/release/sources/spirv-headers-b824a462d4256d720bebb40e78b9eb8f78bbb305.tar.gz` | `c693867f10a7760ef1bcf85419d51783586768cc2c601d03841bc6a8b2554b9c` |
| `moltenvk` | `1.4.2` | git archive | `lux/release/sources/moltenvk-1.4.2.tar.gz` | `6864db532f1dbbdb621a8d0ec13f24edae318fd9269dd3dd0cdff791334bb1cb` |
| `vulkan-headers` | `e3b1eec08173d6b825cd3ac88c885a63b621504a` | git archive | `lux/release/sources/vulkan-headers-e3b1eec08173d6b825cd3ac88c885a63b621504a.tar.gz` | `f492279345cbc10708b64fcd432b3ff6c8246a5837c4db2b649abba00cf82208` |
| `spirv-cross` | `6c09849fe88c48eaed08413aa022aaa136a3a057` | git archive | `lux/release/sources/spirv-cross-6c09849fe88c48eaed08413aa022aaa136a3a057.tar.gz` | `b81b9956289950570953738e666a031ca32ff64e4fc925eba89f227c42109518` |
| `spirv-tools-mvk` | `0d6fd73ca73830ccab5fa1f00ed5ed40124e2c55` | git archive | `lux/release/sources/spirv-tools-mvk-0d6fd73ca73830ccab5fa1f00ed5ed40124e2c55.tar.gz` | `20219c0962dffb0d7644bb3116a5923cfcf0526a569baa0b2a17343dd2fa6e5d` |
| `spirv-headers-mvk` | `29981f65241605e08b0ede4cfeb999fe3b723c6a` | git archive | `lux/release/sources/spirv-headers-mvk-29981f65241605e08b0ede4cfeb999fe3b723c6a.tar.gz` | `232899f1ad4104fb5bc377b94596c7621575eee62ad9a9e8f929b63a7dd8a7ad` |
| `volk` | `776893306c5d3b22b6185b5d4a258b81d94572bf` | git archive | `lux/release/sources/volk-776893306c5d3b22b6185b5d4a258b81d94572bf.tar.gz` | `ff5b63e1b7104b34955eb4a993b94882a55f8561e971b92119069e496e3496b5` |
| `cereal` | `a56bad8bbb770ee266e930c95d37fff2a5be7fea` | git archive | `lux/release/sources/cereal-a56bad8bbb770ee266e930c95d37fff2a5be7fea.tar.gz` | `12e10fb541270632f6683286ce8c7e8c321fe4addb53fa91ed498b95c1758f93` |
| `fast_float` | `8.0.2` | git archive | `lux/release/sources/fast_float-8.0.2.tar.gz` | `e14a33089712b681d74d94e2a11362643bd7d769ae8f7e7caefe955f57f7eacd` |
| `dav1d` | `1.5.4` | 官方 release tarball | - | `686616b7c69eb88d44459391ab25cac13b6647a3b288835c5784e71c1514a5c5` |
| `zlib` | `1.4` | 官方 release tarball | `lux/release/sources/zlib-1.4.tar.gz` | `02dd159783677a749c04adbdd02b55b8a2bcc7e054f51b76b549199a916ad584` |
| `openssl` | `3.5.9` | 官方 release tarball(GitHub release 资产) | `lux/release/sources/openssl-3.5.9.tar.gz` | `603f5602e2eef00d77fbd429d34dcd5822bb301757a1bc9cdb24c670f1eb859a` |

### 16.3 取源码与校验

- `lux/build/fetch-deps.sh [--fresh] [--from-url] [--offline] [--src DIR] [name ...]`:
  按锁取源码到 `lux/.build/deps/src/`(`LUX_DEPS_SRC` 可改)。**下载/复制先写 `.part`,
  校验通过才 rename 到目标名**;不一致就删掉半成品并 `exit 1`,不会覆盖缓存,更不会改写 deps.lock。
  自存副本若存在但 hash 不对,直接失败并提示,不会悄悄回退到 URL。
  `--from-url` **隐含 `--fresh`**:即使缓存里已有 hash 正确的文件也会重新下载,日志里会打出
  `[get] <name> <- <url>`,不会被 `[cached]` 短路(用于独立核对上游字节)。
- `lux/build/check-deps-lock.sh [--fresh] [--offline] [--cache DIR] [--log FILE] [--build-src DIR]`:
  逐项把 URL 的**当前字节**取下来核对,同时核对 `selfstore=` 与构建缓存;日志默认写
  `lux/.build/logs/deps-lock-check-<YYYYmmdd>.log`。
  - 退出码:`0` = 每一项都有通过 sha256 的副本;`1` = 有差异、下载失败,或 **`--offline` 下某项
    本地一份可用副本都没有**;`2` = 用法错误。
  - `--offline` 只看本地(下载缓存 / `selfstore=` / `--build-src`),**不会**把“没核对”算成通过:
    三项都没有的条目会打 `offline=NO-LOCAL-COPY`、计入 FAIL,并在末尾列出缺失清单。
    新 clone(没有 `lux/.build/verify`,也没有 `lux/release/sources/`)跑 `--offline` 必然是 exit 1,
    这是预期行为;要联网核对请去掉 `--offline` 或加 `--fresh`。
  - 下载缓存放在 `lux/.build/verify/deps-lock/`,不碰 `lux/.build/deps/`。
- 关于构建脚本:sha256 校验主要在 `fetch-deps.sh`(取源码、落缓存前)和 `check-deps-lock.sh`
  (核对)里做;`build-deps.sh` / `build-host-tools.sh` 解包前也会按当前分支 `deps.lock`
  复算归档 hash(防止 worktree 只读回退主检出缓存时跨分支误用);`build-mpv.sh` 现在也
  **在解包前**按当前分支 `deps.lock` 校验 `v0.41.0.tar.gz`(锁文件里没有该条目、或 sha256
  不符都直接失败),不再依赖“上游一定先跑过 fetch-deps.sh”;`build-moltenvk.sh` 仍然只解包
  `lux/.build/deps/src` 中已校验过的归档。所以构建前仍应先跑 `fetch-deps.sh`(缓存缺失或
  hash 不符时它会失败)。
- 下载带重试(`--retry 5 --retry-all-errors`):上游偶发 5xx/断流时重试,不会因为一次网络抖动
  就误报成 hash 不符;真的取不到才算失败。
- 公共函数在 `lux/build/deps-lock-common.sh`(sha256 计算兼容 `sha256sum` / `shasum`)。
- 一次完整核对(会联网,重新下载并校验 24 项源码包):

  ```sh
  ./lux/build/check-deps-lock.sh --fresh
  # == 24 项:24 OK,0 FAIL(deps.lock 未被修改)==
  ```

### 16.4 glad2:PyPI 也要 hash

- `lux/config/requirements-glad.txt` 钉住 `glad2==2.0.8` 及其传递依赖 `Jinja2==3.1.6`、
  `MarkupSafe==3.0.4`;每个包列 sdist + 纯 Python 通用 wheel + macOS wheel 的 sha256
  (`pip download` 取到的产物算一遍,再与 PyPI 的 `digests.sha256` 交叉核对)。
- `lux/build/install-glad.sh [--target DIR] [--force]` 执行
  `python3 -m pip install --require-hashes --target lux/.build/deps/pydeps -r lux/config/requirements-glad.txt`,
  装完自检三个包的版本并 `import glad`。实测:正常安装通过;把任一 hash 改错后 pip 以
  `THESE PACKAGES DO NOT MATCH THE HASHES FROM THE REQUIREMENTS FILE` 失败。
- `lux/vendor/glad-2.0.8/generate.sh` 缺 glad2 时会先调 `install-glad.sh`;顺手修了它算错仓库根的
  老 bug(原来 `REPO` 少退一层,落到 `lux/`,导致 `lux/lux/.build/...` 路径不存在)。重新生成的头文件
  与仓库里的逐字节一致(gl.h `74854594…`、egl.h `d8961e43…`)。

### 16.5 边界与已知限制

- 自存包**不在 git 里**。换一台机器/新 clone 只能走 URL 兜底(同样的 sha256 校验);
  正式发布时应把 `lux/release/sources/` 一起放进发布资产或合规源码包(LGPL 的源码提供义务),
  并保留 16.2 的清单与 hash。
- 上游 archive 链接的字节仍可能变(标签移动、归档重新生成)。届时校验会**失败并报错**,
  而不是静默换掉内容;要更新就人工确认上游后同时改 `deps.lock` 的 sha256 与自存副本。
- 上游不提供源码签名(GitHub/GitLab archive、PyPI 之外的渠道也没有 GPG 清单),当前是
  “首次下载即锁定 + 每次重新下载复核”的 TOFU 模型,不是上游签名验证。
- `requirements-glad.txt` 的 wheel hash 只覆盖 macOS;换平台或换 CPython 版本需要补对应 wheel。
- 本轮在 P3 的 22 项之后追加了 zlib 1.4 与 OpenSSL 3.5.9(共 24 项),并重建/改写了
  `lux/.build/deps/` 中这两个依赖的本地前缀;其余依赖没有重建。

## 17. B+ — FFmpeg Vulkan 滤镜 + 共享 MoltenVK/shaderc(2026-11-10)

目标:把 FFmpeg 的 17 个 `*_vulkan` 计算滤镜全部打开,同时不复制 MoltenVK/shaderc。

### 17.1 形态

- `LibMoltenVK.framework`(MoltenVK 1.4.2,Apache-2.0):从 `libMoltenVK.a` 合成
  `libMoltenVK.dylib`(`-shared -all_load`,`@rpath/LibMoltenVK.framework/LibMoltenVK`);
  FFmpeg 的 `libavutil` 运行期 dlopen 它(`0016` 补丁),`Libmpv` 直接链接它
  (iOS MoltenVK 上下文需要 5 个 `vk*` 符号)。
- `Libshaderc.framework`(shaderc 2025.5,Apache-2.0):用 CMake `shaderc_shared`
  构建(`libshaderc_combined.a` 的符号是 private extern,不能直接拿来做 dylib)。
  `Libplacebo`、`Libavfilter`、`Libswscale` 动态链接同一份。
- `Libplacebo.framework` 不再静态包含 MoltenVK/shaderc:macOS 切片从 15.1 MB
  降到约 1.56 MB,`otool -L` 只保留 `@rpath/Libshaderc.framework/Libshaderc`。
- FFmpeg:`--enable-vulkan --enable-libshaderc` + 17 个滤镜;`libavfilter.framework`
  macOS 约 0.94 MB(旧 0.72 MB),`libavutil` 不新增链接依赖。

### 17.2 构建顺序

```sh
./lux/build/build-moltenvk.sh <target>          # libMoltenVK.{a,dylib}
./lux/build/build-host-tools.sh                 # 一次;host glslc
./lux/build/build-deps.sh <target> shaderc libplacebo
./lux/build/build-frameworks.sh <target>        # FFmpeg 6 framework
./lux/build/build-vulkan-frameworks.sh <target> # LibMoltenVK/Libshaderc framework
./lux/build/build-mpv.sh <target>               # libmpv 直接链 LibMoltenVK
./lux/build/build-mpv-frameworks.sh <target>
# 打包:xcframeworks / mpv-xcframeworks / vulkan-xcframeworks
```

### 17.3 校验

| 命令 | 结果 |
| --- | --- |
| `verify-license.sh`(三切片) | PASS;15 个 FFmpeg 补丁、62 个滤镜白名单(另有 4 个 Metal 滤镜因工具链未装未启用) |
| `verify-frameworks.sh` | PASS;Libavfilter/Libswscale 允许动态引用 shaderc |
| `verify-mpv-frameworks.sh` | PASS;Libmpv 依赖 LibMoltenVK,Libplacebo 依赖 Libshaderc |
| `build-vulkan-frameworks.sh verify all` | PASS(platform/minos/install name/codesign) |
| `hflip_vulkan` vs 软件 `hflip` | 逐字节一致(`0017` 修复 size-pos-1) |
| `gblur_vulkan` vs 软件 `gblur` | 抽样 MAD 2.3;`hwupload→hwdownload` 往返 bit-exact |

### 17.4 体积

每个切片:`LibMoltenVK` 4.0 MB + `Libshaderc` 6.1 MB + `Libplacebo` 1.56 MB
= **11.6 MB**,比 B+ 前 `Libplacebo` 的 15.1 MB 小约 3.5 MB;三个 framework 的
xcframework zip 合计约 13.1 MB(B+ 前 Libplacebo zip 14.9 MB)。

### 17.5 已知限制

- `libplacebo` 滤镜仍未启用(会让 `Libavfilter` 依赖 `Libplacebo.framework`,二期)。
- iOS 真机/模拟器的 `gpu-context=moltenvk` 与 Vulkan 滤镜尚未跑过;当前只到
  编译、framework 打包、`vtool`/`codesign` 静态检查。
- Vulkan framework 的 dSYM 较大(`Vulkan-dSYMs.zip` 约 136 MB),单独归档。
- `avgblur/bwdif/scale` 依赖 host `glslc`;`build-host-tools.sh` 从锁定的 shaderc
  源码构建,不再依赖 Homebrew。


## 18. 杜比视界 Profile 5 与 VideoToolbox 零拷贝色彩(2026-11-11)

### 18.1 结论

先把「同一个文件」和「同一类文件」分开。2026-11-11 在 lux-client 的真机日志按文件复核后,
事实是:

| 片源 | 解码器描述(`video-dec-params`) | mpv 各路径 |
| --- | --- | --- |
| Profile 5,码流无 VUI(`dvvC`,1608) | `auto/auto/auto` | **OpenGL ES + 拷贝、Metal + 硬解都偏紫** |
| Profile 8.1,带 `bt.2020-ncl/bt.2020/pq`(1636) | `bt.2020-ncl/bt.2020/pq` | 拷贝/软件正常 |

所以「Metal + 硬解偏紫、Metal + 拷贝正常」不是同一个 P5 文件的对照,而是把**不同文件**的读数
混在一起了。P5 的问题在 **libplacebo 没有编译 Dolby Vision 元数据映射**,与 VideoToolbox 的
零拷贝互操作无关;零拷贝只是让 `AVFrame.colorspace=0`(RGB)这个次因也暴露出来。

根因有两层:

1. **主因(所有 mpv 路径)**:`build-deps.sh` 用 `-Ddovi=disabled -Dlibdovi=disabled` 构建
   libplacebo。libplacebo 的 `utils/libav.h` 把 `PL_HAVE_LAV_DOLBY_VISION` 和 `PL_HAVE_DOVI`
   绑在一起,于是 mpv 的 `mp_image_from_av_frame()` 里整段
   `AV_FRAME_DATA_DOVI_METADATA → pl_dovi_metadata` 映射被预处理器删掉。FFmpeg 的 HEVC
   解码器其实已经解析了每帧 RPU,但 mpv 把它丢了;P5 的 IPT-PQ 信号被当成普通 YCbCr,
   于是偏紫/偏绿。而且 `-Ddovi=disabled` 同时让 `Libplacebo` 里的
   `pl_shader_dovi_reshape()` 函数体变成空的——只改 mpv 的映射、不重编 libplacebo,
   画面仍然不会做 IPT→RGB。
2. **次因(零拷贝的标签)**:FFmpeg 8.1.3 的 VideoToolbox 解码方向从不读取 CVPixelBuffer
   上的 `kCVImageBufferYCbCrMatrixKey` / `ColorPrimariesKey` / `TransferFunctionKey` /
   `ChromaLocationTopFieldKey`。无 VUI 时 `AVFrame.colorspace` 是枚举零值
   `AVCOL_SPC_RGB`,mpv 便猜成 `bt.709/sRGB/full`。拷贝路径经过
   `mp_image_hw_download()` 也复制同一份参数,所以它并不能“修正标签”;它看起来正常,
   只是因为那个文件本来带 `bt.2020/pq`。

### 18.2 修改

- `lux/build/build-deps.sh`:libplacebo 从 `-Ddovi=disabled` 改为
  `-Ddovi=enabled -Dlibdovi=disabled`。meson 的 `dovi` 选项控制 `PL_HAVE_DOVI`
  (DV reshaping shader 与 `pl_map_avdovi_metadata()`),`libdovi` 选项只控制
  `PL_HAVE_LIBDOVI`(RPU 原始字节解析器,本构建不需要)。这样不引入 Rust/libdovi,
  也能让 `pl_shader_dovi_reshape()` 真正编译进 `Libplacebo`;之前
  `-Ddovi=disabled` 让这个函数体是空的,即使 mpv 把 `repr.sys` 设成
  `DOLBYVISION`,shader 也不会做 IPT→RGB。
- `lux/patches/0018-videotoolbox-color-attachments.patch`:
  在 `videotoolbox_postproc_frame()` 里读取 CVPixelBuffer 的 attachment,只填补 `AVFrame`
  中仍为 unspecified 的 `colorspace` / `color_primaries` / `color_trc` / `color_range` /
  `chroma_location`;平面 YUV 帧上的 `AVCOL_SPC_RGB` 按“未设置”处理。

### 18.3 复现与验证

合成 P5 夹具(不联网、不进 git):用 `dovi_tool generate` 生成 48 帧 P5 RPU,把
BT.2100 ICtCp(PQ)写进 10-bit YUV420、无 VUI 色彩描述,再 `dovi_tool inject-rpu`。
`lux/test/vt_meta_probe.c` 可直接打印 hw frame 的 `AVFrame` 颜色字段、
`AV_FRAME_DATA_DOVI_METADATA` 和 CVPixelBuffer attachment。

修复前后的 mpv `gpu-next` + `macvk` 日志(同一份 640x360 合成 P5):

```
# 修复前
Decoder format: 640x360 videotoolbox[p010] auto/auto/auto/full/auto
reconfig to 640x360 videotoolbox[p010] bt.601/bt.709/srgb/full/display

# 修复后(--hwdec=videotoolbox / videotoolbox-copy / no 三者一致)
Decoder format: 640x360 videotoolbox[p010] dolbyvision/bt.2020/pq/full/auto
reconfig to 640x360 videotoolbox[p010] dolbyvision/bt.2020/pq/full/display
```

`lux/test/vt_meta_probe.c` 在 P8.1 样本上还能看到 VT 的 attachment:
`cv.matrix=ITU_R_2020`、`cv.primaries=ITU_R_2020`、`cv.transfer=SMPTE_ST_2084_PQ`、
`cv.chroma=TopLeft`。修复前 FFmpeg 不读这些 attachment;P8.1 因为 VUI 里已有相同标签,
所以看不出差异,无 VUI 的 P5 才会暴露 `AVCOL_SPC_RGB`/full 的误判。

还要确认 **shader** 真的在跑:修复后的 `vo/gpu-next/libplacebo` 日志里会出现
`// pl_shader_reshape`(三条 P5 多项式曲线,随后 PQ EOTF 与 LMS→RGB 矩阵)。
只看到 `reconfig ... dolbyvision` 而 shader 里没有 `pl_shader_reshape`,说明
`Libplacebo` 仍是 `-Ddovi=disabled` 的旧二进制,`pl_shader_dovi_reshape()` 是空函数。

### 18.4 OpenGL ES 零拷贝:没有小补丁,保留拷贝

`video/out/hwdec/hwdec_ios_gl.m` 仍是 2017 年的 `CVOpenGLESTextureCache` +
`GL_LUMINANCE` / `GL_LUMINANCE_ALPHA` workaround:

- 8-bit NV12:plane 0 用 `GL_LUMINANCE`/`GL_UNSIGNED_BYTE`,plane 1 用
  `GL_LUMINANCE_ALPHA`/`GL_UNSIGNED_BYTE`;采样器按 `.r`(Y)和 `.ra`(UV)取。
- 10-bit P010:ES3 的 `ra` 格式表里只有 8-bit 的 LUMINANCE 变体,
  `find_la_variant()` 找不到 `GL_LUMINANCE` + `GL_UNSIGNED_SHORT`,mapper init 直接失败;
  真机上“一片蓝”说明实际走的是另一条错误组合(或 decoder 输出被标成 NV12),
  不是可以靠改一个枚举修好的。
- 模拟器(`Apple Software Renderer`)对 NV12/P010 的 `CVOpenGLESTextureCacheCreateTextureFromImage`
  全部返回 `-6683`(`kCVReturnInvalidPixelFormat`),无法用来验证真机行为。
- 上游 mpv 的 `hwdec_ios_gl.m` 自 2022 年 `ca45b71edc` 后只有 `mp_assert` 清理,
  没有可合并的修复。

结论:lux-ffmpeg 侧不做“猜格式”的小补丁。GL 路径继续用 `hwdec=videotoolbox-copy`
(客户端 T18 起的默认值);`hwdec=videotoolbox` 保留为诊断项,已知会偏紫/蓝。
真机若要继续查,先按 `lux/test/ios_gl_tex_probe.m` 的思路在设备上打印
`CVOpenGLESTextureGetName()`、`glGetTexParameteriv()` 和实际采样值,再决定是否重写
整个 iOS GL 互操作。

### 18.5 重建与交付

FFmpeg 补丁只改 `libavcodec`;libplacebo 只改构建选项(`-Ddovi=enabled`),但
**两者都必须重建**(`Libplacebo` 之前把 DV reshaping shader 编译成了空函数),
`Libmpv` 也必须重编译(它的 `video/mp_image.c` 里内联了 `pl_map_avdovi_metadata()`)。
三个切片都按同一顺序:

```sh
./lux/build/build-deps.sh <target> shaderc libplacebo
./lux/build/build-ffmpeg.sh <target>
./lux/build/build-frameworks.sh <target>
./lux/build/build-mpv.sh <target>
./lux/build/build-mpv-frameworks.sh <target>
```

然后打包:

```sh
./lux/build/build-frameworks.sh package
./lux/build/build-mpv-frameworks.sh xcframework
```

`lux-client` 需要替换的文件(相对 `apple/Packages/LuxKit/Vendor/xcframeworks/`):

- `Libavcodec.xcframework`(0018;三个切片)
- `Libmpv.xcframework`(内联了 DOVI 映射;三个切片)
- `Libplacebo.xcframework`(DV reshaping shader 已编译进去;三个切片)

`Libavutil` / `Libavformat` / `Libavfilter` / `Libswscale` / `Libswresample` /
`LibMoltenVK` / `Libshaderc` / `Libfribidi` / `Libuchardet` 不变。若 `Package.swift`
用 `compute-checksum`,同步更新这三个 zip 的 checksum。

验证命令:

```sh
./lux/build/verify-license.sh
./lux/build/verify-frameworks.sh
./lux/build/verify-mpv-frameworks.sh
```

### 18.6 已知限制

- 没有引入 libdovi:`pl_hdr_metadata_from_dovi_rpu()` 仍是 no-op。P5/P8.1 的
  `AV_FRAME_DATA_DOVI_METADATA` 路径(L1/L2 动态元数据、NLQ 曲线)可用;
  只存在于 RPU 原始字节里的 HDR 元数据不会额外解析。
- Profile 7 的双层/增强层、Profile 8.4(HLG 基层)不在本轮范围。
- OpenGL ES 零拷贝仍按 §18.4 处理;Metal 的 `videotoolbox-pl` 零拷贝在 P5 上应已正常,
  但还需要真机按 `docs/DEVICE-TESTING.md` §5.8 复测一次。

## 19. Android(android-arm64 / android-armv7a,API 26+)

目标:把同一套 LGPL 白名单的 FFmpeg 8.1.3 + libmpv 0.41.0 栈交叉编译到 Android,
并以客户端最省事的形式交付 —— 要么 `jniLibs/` + C 头文件,要么一个带 **Prefab v2**
元数据的 `.aar`(Gradle 里 `find_package(mpv)` 直接用),要么一个解压即用的 SDK
`tar.gz`(纯 CMake / ndk-build 工程)。

### 19.1 形态

| 目标 | ABI | 编译器 | 最低系统 | 产物 |
| --- | --- | --- | --- | --- |
| `android-arm64` | `arm64-v8a` | `aarch64-linux-android26-clang` | Android 8.0(API 26) | `libav*.so` ×6、`libmpv.so`、`libplacebo.so`、`libfribidi.so`、`libshaderc.so`、NDK 的 `libc++_shared.so` |
| `android-armv7a` | `armeabi-v7a` | `armv7a-linux-androideabi26-clang`(NEON + softfp) | Android 8.0(API 26) | 同上 |

- 每个目标出两份 FFmpeg 安装:静态 `.a` ×6(只用于 GPL 源文件审计、符号与 `config.h`
  核对,**不随包**)和动态 `.so` ×6(客户端与 `libmpv.so` 真正链接的那份,带 `-g`,
  不在这里 strip)。
- `libuchardet.so` 会被 `build-deps.sh` 构建并留在依赖前缀里,但 API 26 的 `libmpv.so`
  并不引用它(原因见 19.6),所以**不进 APK**。
- NDK 查找顺序:`LUX_ANDROID_NDK` → `ANDROID_NDK_HOME` → `ANDROID_NDK_ROOT` →
  `$ANDROID_HOME/ndk/*` → `$ANDROID_SDK_ROOT/ndk/*` → `$HOME/Library/Android/sdk/ndk/*`
  (同组取最高版本)。最低 r23,实测 r27d。
- `LUX_ANDROID_API`(默认 26)可以抬高最低 API;低于 26 会被直接拒绝。

### 19.2 构建

```sh
# 0. 源码包与 host 工具(见 §16;Vulkan 滤镜的 glslc 在 host-tools 里)
./lux/build/fetch-deps.sh
./lux/build/build-host-tools.sh

# 1. 12 个依赖 + runtime/libc++_shared.so(每个目标一个前缀)
./lux/build/build-deps.sh android-arm64 android-armv7a

# 2. FFmpeg 6 个 .a(审计用)+ 6 个 .so(发布用)
./lux/build/build-ffmpeg-android.sh android-arm64 android-armv7a

# 3. libmpv.so + mpv/ 头文件
./lux/build/build-mpv.sh android-arm64 android-armv7a
```

- 三个脚本都只 source `lux/config/{ffmpeg-common.conf,ffmpeg-android.conf}` /
  `lux/config/deps-target.sh`,不在脚本里另加 configure 参数。
- `build-mpv.sh` 在解包前按当前分支 `deps.lock` 复算 `v0.41.0.tar.gz` 的 sha256
  (与 §16 的锁定值一致),不再依赖“上游一定先跑过 `fetch-deps.sh`”。
- Android 的 `libmpv.so` 编译时带 `-Wl,--no-undefined`:目标 API 的 NDK stub 里解析不到
  的符号会在链接期报错,而不是等到 `System.loadLibrary()` 时才 “cannot locate symbol”。

### 19.3 验证(构建产物)

```sh
# 全链路(FFmpeg 许可/组件 + deps 共享库 + libmpv.so):两个目标逐项检查
LUX_BUILD_ROOT=<构建树>/lux/.build ./lux/build/verify-android.sh --with-mpv

# 只查一个目标 / 只读另一份构建树
LUX_BUILD_ROOT=/path/to/main/lux/.build ./lux/build/verify-android.sh --with-mpv android-arm64
LUX_MPV_LIB=/path/to/libmpv.so          ./lux/build/verify-android.sh --with-mpv android-arm64
```

检查项:许可与组件(`verify-license.sh`)、架构 / SONAME / 无 RPATH/RUNPATH / 无 TEXTREL、
16KB 对齐、`DT_NEEDED` 闭环、`ANDROID-RUNTIME-DEPS.txt` 登记、`libmpv.so` 非调试段无
仓库/构建根路径。最后一行 `RESULT: PASS` 才算通过。

### 19.4 打包与发布校验

```sh
# 默认日期 tag(android-YYYYMMDD,产物名里的 tag 不带 android- 前缀)
./lux/build/build-android-package.sh

# 指定 tag / 指定只读构建产物 / 改输出目录
LUX_ANDROID_TAG=20261125 ./lux/build/build-android-package.sh
LUX_ARTIFACT_BUILD=/path/to/main/lux/.build ./lux/build/build-android-package.sh
LUX_ANDROID_OUT=<本检出>/lux/.build/release/lux-ffmpeg-android-20261125 \
    LUX_ANDROID_DIST=<本检出>/lux/.build/android-dist ./lux/build/build-android-package.sh

# 清理(lux/.build/android-dist 与全部 lux/.build/release/lux-ffmpeg-android-*)
./lux/build/build-android-package.sh clean
```

打包脚本**先跑 `verify-android.sh --with-mpv`**(逐目标),任何一项不过就直接退出,
不产生发布包。输入只读:`LUX_ARTIFACT_BUILD` 可以指向主检出的 `.build`(只读缓存),
所有写入都在本检出的 `lux/.build` 下;来源不可写时校验走本地 shim 目录,不向来源写文件。

输出目录 `lux/.build/release/lux-ffmpeg-android-<tag>/`:

| 路径 | 内容 |
| --- | --- |
| `jniLibs/{arm64-v8a,armeabi-v7a}/*.so` | 运行期库:按 `DT_NEEDED` BFS 闭包挑选,`llvm-strip --strip-unneeded`(保留 SONAME、动态符号表、`.note.gnu.build-id`) |
| `symbols/{abi}/*.so` | 未 strip 的原始副本,供 `ndk-stack` / `llvm-symbolizer` 符号化 |
| `symbols/SYMBOL-INFO.txt` | 每个库的 BuildID、SONAME、stripped/unstripped 尺寸、stripped sha256 |
| `include/` | FFmpeg 公共头文件(`libavutil`/`libswresample`/`libavcodec`/`libavfilter`/`libswscale`/`libavformat`)+ `mpv/`(`client.h`、`render.h`、`render_gl.h`、`stream_cb.h`) |
| `lux-ffmpeg-android-<tag>.aar` | `AndroidManifest.xml`(`minSdkVersion` = BUILD-INFO 的 `android_api`,默认 26)、最小空 `classes.jar`、`proguard.txt`、`jni/<abi>/*.so`、`prefab/`(`schema_version: 2`,包名固定 `lux-ffmpeg`;每个库一个模块,`module.json` 的 `library_name=lib<模块>`,模块自己的 `libs/android.<abi>/lib<模块>.so` 与 `jni/` 逐字节一致,`abi.json` 带 `api`/`ndk`/`stl=c++_shared`) |
| `lux-ffmpeg-android-sdk-<tag>.tar.gz` | `jniLibs/` + `include/` + `BUILD-INFO.txt` + `NOTICE-ANDROID.md` + 许可文本 + 接入说明 `README.txt` |
| `COPYING.*`、`LICENSE.md`、`licenses/` | 仓库根目录许可文本 + `lux/release/licenses/` 的副本 |
| `NOTICE-ANDROID.md` | 两个 ABI 每个 `.so` 的许可、非系统 `DT_NEEDED`、NDK/API、两份 conf 的 sha256、`patches_digest`、`mpv_patches_digest`、`deps.lock` sha256 |
| `BUILD-INFO.txt` | NDK/API、`patches_count`/`patches_digest`、`mpv_patches_count`/`mpv_patches_digest`、`configure_files` 与联合 `configure_sha256`、`uchardet` 状态、每个 ABI 的库清单 |
| `SHA256SUMS` | 覆盖发布目录里除自身外的全部文件 |

同一份内容还会以硬链接方式落到工作区产物 `lux/.build/android-dist/`(`jniLibs/` +
`include/` + AAR + 元数据),方便同一台机器上的客户端工程直接
`sourceSets.main.jniLibs.srcDirs += [".../android-dist/jniLibs"]`。

发布包校验(独立脚本,不依赖打包过程):

```sh
./lux/build/verify-android-package.sh                       # 取最新的 release/lux-ffmpeg-android-*
./lux/build/verify-android-package.sh --out <发布目录>
./lux/build/verify-android-package.sh --strict-build-paths  # 要求 .so 里零构建机绝对路径
```

1. `shasum -a 256 -c SHA256SUMS` 全量通过,且清单与目录内容双向一致(没有未列文件/失效条目);
2. `jniLibs/` ↔ `symbols/` 的 BuildID 一致、架构正确、SONAME 无版本号、无 RPATH/RUNPATH、
   无 TEXTREL、`DT_NEEDED` 只落在本 ABI 目录或 NDK 系统库、`arm64-v8a` 全 `0x4000` 对齐、
   构建机绝对路径策略(见 19.6);
3. AAR:`AndroidManifest` 的 `minSdkVersion` 等于 `BUILD-INFO` 的 `android_api`(且 ≥ 26)、
   `package=dev.lux.ffmpeg`、`classes.jar` 可解析、`jni/` 与 `jniLibs/` 逐字节一致、
   `prefab.json`(`schema_version=2`、包名 `lux-ffmpeg`)与每个 `module.json`
   (`library_name=lib<模块>`、`export_libraries=[]`)/ `abi.json` 合法,
   且每个模块的 `libs/android.<abi>/lib<模块>.so` 与 `jni/` / `jniLibs/` 逐字节一致、
   没有多余库文件;模块至少覆盖
   `mpv/avcodec/avformat/avutil/avfilter/swscale/swresample/placebo/fribidi/shaderc`
   (`uchardet=linked` 的构建还必须覆盖 `uchardet`);
4. SDK `tar.gz`:关键头文件(`libavcodec/avcodec.h`、`libavcodec/mediacodec.h`、
   `libavutil/hwcontext_mediacodec.h`、`mpv/client.h`、`mpv/render.h`)与 `.so` 存在,
   且 `.so` 与 `jniLibs/` 逐字节一致、`BUILD-INFO.txt` 与发布目录一致;
5. 元数据:`patches_digest` / `mpv_patches_digest` / `configure_sha256` / `deps_lock_sha256`
   与仓库当前内容一致,`NOTICE-ANDROID.md` 列出每个 `.so` 与该指纹;`uchardet` 状态与
   `jniLibs/`、Prefab 模块、`uchardet_note` 文案三方一致;`BUILD-INFO` 里保留
   `mpv.provenance.<target>.*`(见下)。

**provenance 的分工**:`libmpv.so` 与 mpv 补丁集/API 的一致性由**打包源**保证 ——
`build-mpv.sh` 把构建时的信息写进 `$BUILD/deps/<target>/install/MPV-BUILD-INFO.txt`,
`build-android-package.sh` 在打包前逐个目标核对 `mpv_patches_digest` / `mpv_patches_count` /
`mpv_patches_txt_sha256` / `android_api` / `uchardet`(缺文件或对不上直接拒绝打包,提示重跑
`build-mpv.sh <target>`),并把结果写进 `BUILD-INFO.txt` 的 `mpv.provenance.*`;
`verify-android-package.sh` 只校验发布包本身的内容与指纹(以及这些 provenance 记录存在)。

最后一行 `RESULT: PASS`、`failures: 0` 才算通过;篡改 `SHA256SUMS`、损坏 AAR、删掉关键
文件都会非零退出。

### 19.5 客户端接入

**Gradle + AAR(推荐)**

```kotlin
dependencies {
    implementation(files("libs/lux-ffmpeg-android-<tag>.aar"))
}
android {
    defaultConfig { minSdk = 26 }     // 必须 ≥ AAR 里的 minSdkVersion(= BUILD-INFO android_api)
    buildFeatures { prefab = true }   // AGP 7+;打开后 find_package 可用
}
```

```cmake
find_package(lux-ffmpeg REQUIRED CONFIG)
target_link_libraries(app
    lux-ffmpeg::mpv
    lux-ffmpeg::avcodec
    lux-ffmpeg::avformat)
```

Prefab 的包名是稳定的 `lux-ffmpeg`(`prefab.json` 的 `schema_version: 2`),不随发布 tag
变化;target 名是 `lux-ffmpeg::<模块>`,**模块名就是库名去掉 `lib` 前缀与 `.so` 后缀**:
`libmpv.so` → `lux-ffmpeg::mpv`,`libavcodec.so` → `lux-ffmpeg::avcodec`,
`libplacebo.so` → `lux-ffmpeg::placebo`,依此类推(`uchardet=linked` 时还有
`lux-ffmpeg::uchardet`)。每个模块的 `module.json` 用 `library_name: lib<模块>` 指向自己的
`.so`,`export_libraries` 为空(只放额外传递依赖,避免自引用)。

**纯 jniLibs / ndk-build**

把 `jniLibs/<abi>/*.so` 放进 `src/main/jniLibs/<abi>/`,头文件指向 `include/`;
`libmpv.so` 与六个 `libav*.so` 之间是 `DT_NEEDED` 关系,**必须全部随 APK**,缺一个
就会在 `dlopen` 时报 “library ... not found”。`libc++_shared.so` 已在包里,
`-DANDROID_STL=c++_shared`(AGP 默认)。`minSdkVersion` 必须 ≥ 该包的 `minSdkVersion`
(Build 时用的 `LUX_ANDROID_API`,默认 26,最低 26)。

### 19.6 平台细节与已知限制

- **MediaCodec 硬解**:FFmpeg 侧 `--enable-jni --enable-mediacodec`,打开
  `h264/hevc/av1/vp8/vp9/mpeg2/mpeg4_mediacodec` 七个解码器(它们 select 的
  `h264/hevc` parser 与 `mp4toannexb` bsf 都在白名单里);mpv 侧 `-Dandroid-media-ndk=enabled`
  编入 `hwdec_aimagereader` 与 `vo_mediacodec_embed`。`LUX_HWACCELS` 为空是有意的:
  MediaCodec 在 FFmpeg 里是 decoder + `hwcontext_mediacodec`,不是 hwaccel。
- **音频**:mpv `-Daaudio=enabled -Dopensles=enabled`,加上默认的 `audiotrack`,
  构建后用 `config.h` 的 `HAVE_AUDIOTRACK` 等断言核对。`libaaudio.so` / `libOpenSLES.so`
  由系统提供(在 `DT_NEEDED` 里,属系统库,不进 APK)。
- **图形**:`gl + plain-gl + egl-android`(`libEGL.so`/`libGLESv2.so` 来自系统),
  Vulkan 走 NDK 的 `libvulkan.so` 加载器。
- **Vulkan 1.1 动态解析**:API 26 的 NDK `libvulkan.so` stub 里
  `vkGetPhysicalDeviceProperties2` / `vkGetPhysicalDeviceQueueFamilyProperties2` 要到
  API 28 才存在。`lux/patches/mpv/0002-android-vk-proc-addr.patch` 把这两处改成用实例的
  `get_proc_addr` 运行期解析(先试 1.1 核心名,再试 `*KHR`,都没有时回退 Vulkan 1.0 的
  `vkGetPhysicalDeviceProperties`):纯 Vulkan 1.0 设备上 UUID 匹配会跳过并给出明确提示,
  Vulkan Video 解码队列探测优雅失败。不这么改,`System.loadLibrary("mpv")` 在 Android
  8.0/8.1 上会直接以 “cannot locate symbol vkGetPhysicalDeviceProperties2” 失败。
- **uchardet 在 API 26 关闭**:mpv 的 uchardet 分支要调 `iconv_open()` 校验探测结果,
  而 bionic 的 iconv 是 API 28 才加的(`<iconv.h>` 里标 `__INTRODUCED_IN(28)`);
  `build-mpv.sh` 在目标 API 上用同样的编译+链接方式探一次,失败就 `-Duchardet=disabled`,
  此时也不要求前缀里有 `uchardet.pc`。所以 API 26 的 `libuchardet.so` 虽然构建了,但不在
  `libmpv.so` 的 `DT_NEEDED` 里,打包脚本的闭包挑选因此不会把它塞进 APK/AAR
  (`BUILD-INFO.txt` 记 `uchardet=not-linked`);`LUX_ANDROID_API=28`(或更高)重建后它会
  自动进入闭包、`jniLibs/` 和 Prefab(`uchardet=linked`,许可 MPL-1.1 / LGPL-2.1-or-later,
  选择待法务确认),打包脚本无需改动 —— `uchardet_note` 也随状态改写,验证脚本会核对
  「状态 / 实际库 / 文案」三方一致。FFmpeg 侧同样 `--disable-iconv`,也不开
  `--enable-libuchardet`。
- **`libc++_shared.so` 与 16KB 页**:所有库用
  `-Wl,-z,max-page-size=16384 -Wl,--build-id=sha1` 链接,`arm64-v8a` 的 `LOAD` 段全部
  `0x4000` 对齐(Android 15 起的 16KB 页设备与 Google Play 2025-11 起的强制要求)。
  NDK r27 预编译的 `libc++_shared.so` 在 `arm64-v8a` 也是 `0x4000`,但 `armeabi-v7a`
  的只有 `0x1000` —— 那是 NDK 的产物,本仓库只能记录(验证脚本对 32 位只 warn)。
- **运行时库按 `DT_NEEDED` 闭包挑选**:入口是 `libmpv.so` + 六个 `libav*.so`,沿
  `DT_NEEDED` 做 BFS,只把真正被引用的非系统库放进 `jniLibs/`。这既避免把未被引用的
  `libuchardet.so` 塞进 APK,也让以后打开新依赖时不需要手工维护清单。
- **已知残留构建路径**:`libmpv.so` 编译时带 `-ffile-prefix-map`(映射到
  `/lux-build`、`/lux-deps`、`/lux-ffmpeg`、`/lux-ndk` 等占位),非调试段没有构建机路径;
  但 FFmpeg 与 deps 的构建还没加同样的映射,strip 后的 `libav*.so` / `libplacebo.so` 里
  仍能看到三类**编译期注入**的只读字符串:FFmpeg 内建的 `Configuration:` 记录、
  `libavcodec/bytestream.h` 这类 `__FILE__` 引用、以及 OpenSSL 的
  `ENGINESDIR`/`OPENSSLDIR`/`MODULESDIR` 与默认证书路径。打包与验证脚本把这三类单列并
  计数(默认 warn),其余构建机绝对路径一律失败;`--strict-build-paths` 可要求零残留。
  彻底清除需要在 `build-ffmpeg-android.sh` / `build-deps.sh` 里补
  `-ffile-prefix-map=<绝对路径>=<占位>`,并把 OpenSSL 的 `--openssldir` 改成非构建路径。

### 19.7 常见失败

| 现象 | 原因 / 处理 |
| --- | --- |
| `verify-android.sh` 报 `libmpv.so 非调试段残留仓库/构建根路径` | 用了没有 `-ffile-prefix-map` 的旧产物,或 `LUX_BUILD_ROOT` 指到了别的检出的 `.build`;重新跑 `build-mpv.sh` 对应目标 |
| `verify-android.sh` 报依赖闭包不完整 | `deps/<target>/install/lib` 里缺库,重跑 `build-deps.sh <target>` |
| `build-android-package.sh` 报“找不到 libmpv.so” | 还没跑 `build-mpv.sh <target>`;或用 `LUX_MPV_LIB` 指定(仅单目标) |
| `verify-android-package.sh` 报 `configure_sha256` 不一致 | 发布包是用旧版 `ffmpeg-common.conf`/`ffmpeg-android.conf` 打的,重新打包 |
| `verify-android-package.sh` 报 `deps_lock_sha256` 不一致 | `lux/config/deps.lock` 改过,重新打包 |
| `build-android-package.sh` 报 `缺少 …/MPV-BUILD-INFO.txt` 或 `mpv_patches_digest` 不一致 | 改了 mpv 补丁/API 但没重建 libmpv.so;重跑 `build-mpv.sh <target>` |
| `build-android-package.sh` 报 `LUX_ANDROID_OUT 不能是 .build 根目录本身` | 输出目录必须指到 `.build` 下的具体子目录(如 `.build/release/lux-ffmpeg-android-<tag>`) |
| `verify-android-package.sh` 报 `AndroidManifest.xml 的 minSdkVersion 不是 …` | AAR 的 minSdk 必须等于 BUILD-INFO 的 `android_api`;用 `LUX_ANDROID_API` 重建后再打包 |
