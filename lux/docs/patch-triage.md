# jellyfin-ffmpeg 补丁分诊(106 个)

`debian/patches/` 是 jellyfin-ffmpeg `v8.1.3-2` 的 Debian 补丁系列(服务端构建用,`--target-os=linux`)。
本仓库的产物是 **iOS/macOS 客户端库**,所以这些补丁要按"会不会被编译、iOS 上能不能用、会不会破坏
LGPL 边界"三条标准重新分诊。本文记录结论;已经落地的部分见 `lux/README.md` §6.2。

## 判定标准

1. **会被编译吗**:补丁改的组件在 `lux/config/ffmpeg-ios.conf` 白名单里吗?平台开关(`cuda`/`qsv`/
   `vaapi`/`d3d11`/`metal`/`coreimage`…)打开了吗?`--disable-programs` 下 `fftools/` 一律不算。
2. **iOS 上可用吗**:依赖的框架(iOS 没有 VAAPI/QSV/D3D11/OpenCL 桌面版)和 API 是否存在。
3. **许可/ABI 风险**:是否引入 GPL 代码、是否改公开头文件/结构体、是否只动内部实现。

## 总量

| 类别 | 数量 | 处置 |
| --- | --- | --- |
| 硬件转码(CUDA/QSV/VAAPI/D3D11/OpenCL/Vulkan/AMF/RK3588/MF) | 59 | 不移植 |
| Apple VideoToolbox | 15 | 移植 9 个(4 个解码 + 5 个滤镜/抖动矩阵,含 0013/0015/0019) |
| fftools(CLI) | 11 | 不移植(`--disable-programs`) |
| 容器/BSF/流媒体(segment/id3v2/dovi→HLS/ass/trim/remove_dovi) | 7 | 移植 2 个(0009 movenc DOVI + 0020 `hevc_metadata`/`av1_metadata` `remove_dovi`/`remove_hdr10plus`),其余暂不移植 |
| 音频(AC-4/DTS:X/libopus) | 3 | 暂不移植 |
| 杂项/通用修复 | 11 | 移植 3 个(0090、0088、0087) |

> 另有 2 个 **lux 原创** 的 Vulkan 补丁(0016/0017),不属于 jellyfin 106 个的统计。

## 第一档:已移植(`lux/patches/`)

jellyfin 0048、0049、0055、0057(解码)、0090(通用)、0062(AudioToolbox)。逐条说明见
`lux/README.md` §6.2。验证:`lux/test/run.sh` 里的 `patch_probe`(0001/0005/0006)和
`hevc12_probe`(0004,断言 12-bit 4:2:0 的 `get_format` 候选里出现 VideoToolbox)。

其中 0057 做了实质改造:原补丁只给 `YUV422P12`/`YUV444P12` 加 VT 候选,漏掉了最常见的
Main12 4:2:0(`YUV420P12`)。lux 版把它并进 `YUV444P10`/`YUV420P12`/`YUV444P12` 共用的 case 块,
并去掉重复候选;在本机 macOS 上实测 12-bit 4:2:0 已经走 `videotoolbox_vld` 硬解。

## 第二档:已移植

| lux 补丁 | 来源 | 内容 | 改造点 |
| --- | --- | --- | --- |
| `0007` | jellyfin 0088 | matroska 认 `image/webp` 封面 | 白名单加 `webp` + `mjpeg` 解码器;pkg 里连带 `vp8`(`webp_decoder_select`) |
| `0008` | jellyfin 0087 | DTS:X / DTS-HD HRA(X、IMAX)profile | 无(只加公开 profile 常量 51/52) |
| `0009` | jellyfin 0027 | Dolby Vision 配置校验后写进 mp4 | 只取 `movenc` + `dovi_isom`;删掉 `hlsenc`/`mpegtsenc` 的服务端分支 |

注意:0007 会让 `libavcodec.a` 里出现 FFmpeg 内建的 `_ff_vpx_*` 符号(VP8 range coder),
`verify-license.sh` 的外部库检查因此改成按 libvpx 自己的 API 名(`vpx_codec_`/`vpx_img_`)匹配。

## 第三档:已移植(F2 滤镜与 P4 HDR/DOVI 补齐)

| lux 补丁 | 来源 | 内容 | 前置条件 |
| --- | --- | --- | --- |
| `0010` | jellyfin 0043 | `scale_vt` 的 `format`(NV12↔P010) | avfilter + videotoolbox |
| `0011` | jellyfin 0045 | `transpose_vt` 改 CoreImage | avfilter + coreimage |
| `0012` | jellyfin 0044 | `overlay_videotoolbox` | Metal |
| `0015` | jellyfin 0009 | Bayer 有序抖动矩阵公开头(`libavfilter/dither_matrix.h`) | 供 `tonemap_videotoolbox` 使用 |
| `0019` | jellyfin 0004(裁剪) | `libavfilter/colorspace.{c,h}` 的 DOVI 重映射与 EOTF 辅助函数(剔除全部 CUDA 代码) | 纯 LGPL 辅助层,供 `0013` 使用 |
| `0013` | jellyfin 0046 | `tonemap_videotoolbox`(HDR10 / HLG / Dolby Vision → SDR Metal 色调映射) | Metal + `0015` + `0019` |
| `0014` | jellyfin 0056 | `bwdif`/`yadif_videotoolbox` | Metal |
| `0020` | jellyfin 0061 | `hevc_metadata` 与 `av1_metadata` BSF 新增 `remove_dovi` / `remove_hdr10plus` 选项 | 纯 LGPL BSF,用于不兼容显示设备安全剥离动态层回退 HDR10 |

落地时改了构建形态:

- `--enable-avfilter --enable-swscale --enable-coreimage`,产物从 4 个 `.a` 变成 6 个(总计 7.44 MB → 9.20 MB,avfilter +306 KB、swscale +1.45 MB);
- `LUX_FILTERS` 当时是 7 项必过项;到 B+ 已扩到 **62 项**(含 17 个 Vulkan);
  `LUX_FILTERS_METAL`(4 项)只有在 `CONFIG_METAL=1` 时才是硬性检查;
- Metal 编译器按目标 SDK 传:`--metalcc="xcrun -sdk <sdk> metal"`、`--metallib="xcrun -sdk <sdk> metallib"`,
  默认的 `xcrun -sdk macosx metal` 不能给 iOS 用;
- F1 的 framework 从 4 个变成 6 个(`Libavfilter`、`Libswscale`),`verify-frameworks.sh` 的依赖白名单
  与头文件检查同步扩了。

## 第四档:已移植(B+ 的 Vulkan 路径)

| lux 补丁 | 来源 | 内容 | 改造点 |
| --- | --- | --- | --- |
| `0016` | lux 原创 | Apple 上从 `@rpath/LibMoltenVK.framework` dlopen MoltenVK | 只改 Apple 的候选路径,放在系统 `libvulkan*` 之前 |
| `0017` | lux 原创 | Vulkan flip/transpose shader 的 `size - pos - 1` 修正 | 实测 `hflip_vulkan` 与软件 `hflip` 逐字节一致 |

这两条不属于 jellyfin 补丁系列,是为共享 MoltenVK/shaderc 新增的;17 个 `*_vulkan` 滤镜的
白名单理由见 `lux/config/allowlist.md` 的 B+ 更新。

**未完成**:0013 暂缓(见上表);0012/0014 的补丁已应用,但本机没有 Metal Toolchain
(`xcrun metal` 不可用),configure 自动 `--disable-metal`,所以 4 个 Metal 滤镜仍未启用。
装上 toolchain 后 `ff_target_setup` 会自动检测到,重新构建即可让滤镜生效,
`verify-license.sh` 也会从 `[warn]` 变成硬性检查。

## 不移植:看起来能用但实际有害的三个

| 补丁 | 不移植的理由 |
| --- | --- |
| 0073 | 把"没有解码出帧"的 `AVERROR_EXTERNAL` 改成 `return 0`,frame 已被 unref → 客户端会拿到"成功但空"的帧,比报错更难查。服务端为了让流不断才这么做。 |
| 0104 | 本质是 **DXVA2** 帧线程竞争修复;`videotoolbox.c` 那处只是把回调改名成 `hwaccel_priv_post_process`。对 iOS 零收益,还要动内部结构体 `FrameDecodeData`。 |
| 0063 | 删掉 `kCVPixelBufferOpenGLESCompatibilityKey`,走 GLES 零拷贝的渲染路径可能拿不到 IOSurface-backed texture。等 lux-client 的渲染后端确定后再谈。 |

其余:59 个硬件转码补丁所依赖的 configure 开关在 darwin 上恒为 0,打上也是死代码;11 个
fftools 补丁在 `--disable-programs` 下不编译;segment/id3v2/ass/trim/HLS-dovi 属于服务端封装链;
AC-4、libopus 编码器不在白名单(AC-4 还涉及专利)。

## 附着新补丁的步骤

```sh
# 1. 从 debian/patches 取出原补丁,允许它一次性漂移(-C1),之后重生成
git apply -C1 debian/patches/00XX-*.patch
# 2. 按需要改造(扩格式、剪掉未编译平台的分支),只动该补丁涉及的文件
# 3. 生成到 lux/patches/,头部写清来源/改造点/许可判断
git diff -- <files> > lux/patches/00NN-<name>.patch
git checkout -- <files>
# 4. 登记 + 全量校验 + 重建
$EDITOR lux/config/patches.txt
./lux/build/apply-patches.sh check
./lux/build/build-ffmpeg.sh macos-arm64 && ./lux/build/verify-license.sh
```

补丁头部的固定格式:

```
# lux patch — 由 debian/patches/<原补丁> 刷新而来(上游 FFmpeg 8.1.3 树,上下文已重生成)
# 改造点:...
# 许可:只改 LGPL 组件,不引入 GPL/nonfree 代码。
```
