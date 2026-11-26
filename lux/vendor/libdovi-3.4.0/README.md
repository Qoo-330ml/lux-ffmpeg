# libdovi 3.4.0 生成的 C 头文件(vendor)

- 用途:`libplacebo` 7.360.1 的杜比视界 RPU 解析后端(`src/utils/dolbyvision.c` 包含 `<libdovi/rpu_parser.h>`,对应 `-Dlibdovi=enabled`)。
- 来源:`quietvoid/dovi_tool` tag `libdovi-3.4.0` 内的 `dolby_vision` crate(锁定于 `lux/config/deps.lock`),按其随包 `dolby_vision/cbindgen.toml` 由 `cbindgen 0.29.4` 生成 `include/libdovi/rpu_parser.h`。
- 离线构建:构建期不再运行 `cargo-c`,而是由 `lux/build/build-deps.sh` 直接编译 `dolby_vision`(`--features capi --crate-type staticlib -C panic=abort`)产出 `libdovi.a`,并安装本目录下的 `include/libdovi/rpu_parser.h` 与 `dovi.pc`。Rust 传递依赖按上游 `Cargo.lock` 离线缓存于 `lux/release/sources/libdovi-3.4.0-crates-vendor.tar.gz`。
- 许可:`MIT`(见同目录 `LICENSE`,取自 `dolby_vision/LICENSE`)。
