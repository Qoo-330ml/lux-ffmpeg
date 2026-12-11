# Windows x64 (`windows-x64`) LGPL FFmpeg + libmpv 构建与发布说明

本文记录 `lux-ffmpeg` 面向 Lux 桌面端（Windows 10 21H2+ / Windows 11 x64）的构建链、特性开关、LGPL 动态库边界与校验门禁。

## 1. 目标规格与许可边界

- **目标三元组**：`x86_64-w64-windows-gnu`（MSYS2 `CLANG64` / UCRT + Clang/LLD + Rust `x86_64-pc-windows-gnullvm`）
- **最低系统版本**：Windows 10 21H2（Build 19044）+
- **许可边界**：严格 **LGPL-2.1-or-later**（FFmpeg `--disable-gpl --disable-nonfree`，不开 `--enable-version3`；mpv `-Dgpl=false -Ddefault_library=shared`）
- **工具链隔离**：MSYS2 仅提供编译工具链，全部第三方依赖按 [deps.lock](../config/deps.lock) 源码树校验 sha256 后自编译，**不混用 pacman 预编译多媒体库**。

## 2. 核心能力矩阵

| 维度 | 配置与依赖 | 说明 |
| --- | --- | --- |
| **视频渲染** | 原生 D3D11（`-Dd3d11=enabled -Dshaderc=enabled -Dspirv-cross=enabled`，零 ANGLE）+ OpenGL 兜底 | Free（`vo=gpu`）与 Pro（`vo=gpu-next` + `libplacebo` + `libdovi`）共用同一条原生 D3D11 管线 |
| **硬件解码** | `d3d11va2` + `d3d11va` + `dxva2`（H.264 / HEVC / VP9 / AV1 / VC1 / WMV3 / MPEG2） | 零专有 SDK 依赖，原生覆盖 NVIDIA / AMD / Intel 三家显卡 |
| **HDR / 杜比视界** | `libplacebo 7.360.1`（`-Dd3d11=enabled -Ddovi=enabled -Dlibdovi=enabled`） | 支撑 `target-colorspace-hint=auto` 真 HDR 与 DoVi P5/P7/P8 RPU 动态亮度映射 |
| **音频输出** | `ao=wasapi`（`-Dwasapi=enabled`） | 共享 PCM + Pro 独占源码直通（`ac3/eac3/dts/dts-hd/truehd`） |
| **字幕与编码探测** | `libass 0.17.5`（DirectWrite，禁用 Fontconfig）+ `libaribcaption`（DirectWrite）+ `uchardet` + `win-iconv`（Public Domain） | 零 Fontconfig 冷启动卡顿；原生支持 GBK / GB18030 / Shift-JIS / UTF-16 外挂字幕自动探测 |
| **网络与 TLS** | `OpenSSL 3.5.9 LTS`（禁用 Schannel） | 与 Apple / Android 保持同一锁定 TLS 1.3 版本与自签证书行为 |

## 3. 构建与校验命令（MSYS2 CLANG64）

```bash
# 1. 拉取并校验全部 deps.lock 依赖源码
./lux/build/fetch-deps.sh

# 2. 从源码构建 Windows x64 第三方依赖
./lux/build/build-deps-windows.sh windows-x64

# 3. 构建 LGPL FFmpeg 8.1.3 (static 审计版 + shared 动态 DLL 版)
./lux/build/build-ffmpeg-windows.sh windows-x64 both

# 4. 构建 LGPL libmpv 0.41.0 (libmpv-2.dll)
./lux/build/build-mpv-windows.sh windows-x64

# 5. 打包主包 / symbols / 对应源码 / SHA256SUMS
LUX_RELEASE_TAG=20261211 ./lux/build/make-windows-package.sh windows-x64

# 6. 校验 SHA256SUMS、PE Import Table 零缺 DLL 闭包、LGPL 边界与现场 LoadLibrary 冒烟
./lux/build/verify-windows-package.sh lux/.build/release/lux-ffmpeg-windows-x64-20261211
```

## 4. 交付包结构与 CI 工作流

- **CI 工作流**：[lux-windows-x64.yml](../../.github/workflows/lux-windows-x64.yml)（`windows-latest` + `MSYS2 CLANG64`，支持 `workflow_dispatch` 手动指定 `release_tag`）。
- **交付 4 文件**：
  1. `lux-ffmpeg-windows-x64-<tag>.zip`：`bin/*.dll`（含完整 LGPL 动态库与运行时闭包）、`include/mpv/*.h`、`lib/*.dll.a`、`BUILD-INFO.txt`、`COPYING.*`、`NOTICE.md`、`licenses/`、`source-manifest.json`
  2. `lux-ffmpeg-windows-x64-symbols-<tag>.zip`：未裁剪符号副本（供崩溃栈还原，不进客户端安装包）
  3. `lux-ffmpeg-source-<tag>.tar.gz`：LGPL 对应源码包
  4. `SHA256SUMS`：全部分发文件哈希（供客户端 `fetch-lux-mpv-desktop` 原子验签）
