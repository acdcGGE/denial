# denial loongarch64 交叉编译

在 x86-64 主机上交叉编译 denial v0.6.12，产物包括：Flutter 引擎
（`acdcGGE/denial-flutter@loong64-cross-build`，loong64 目标 + x86-64 host 工具）、
Dart shell（AOT `libapp.so`）、Rust compositor、Settings/Welcome、Polkit agent、
`denial-plugins`、插件套件与 pacman 包。

所有路径由 `WORK` / `SYSROOT` / `FLUTTER` 推导，不含主机绝对路径。

## 准备

```bash
sudo pacman -S --needed clang lld llvm ninja gn pkgconf python curl unzip git rustup aria2
rustup target add loongarch64-unknown-linux-gnu
```

sysroot 需含 `libdrm gbm egl libinput libseat libudev xkbcommon gtk+-3.0 fontconfig`
的 pkg-config 与运行库：

```bash
rsync -a --delete root@<target>:/usr "$WORK/sysroot/"   # 从目标机导出
SYSROOT_URL=https://<mirror>/...rootfs.tar.zst ./contrib/loong64/build.sh env  # 或下载 rootfs
```

引擎源码缺失时脚本会 clone 并 `gclient sync -D`；host 需 `flatc`。
Dart 3.13.4 由脚本下载，仅供 `pub`。

## 使用

```bash
./contrib/loong64/build.sh all
./contrib/loong64/build.sh env engine tool shell rust settings kit payload
```

可覆盖 `WORK` `SYSROOT` `SYSROOT_URL` `FLUTTER` `FLUTTER_URL` `GN` `JOBS`；
默认 `WORK=${XDG_CACHE_HOME:-~/.cache}/denial-loong64`。

产物：`$WORK/payload`、`$WORK/denial-linux-loong64.tar.gz`；pacman 包由
`./contrib/loong64/package-pkg.sh` 生成到 `$WORK/pkgs`。

`settings` 阶段用同一交叉环境一次 `cargo build` 产出 `settings`、`polkit`、
`denial-plugins`（`$WORK/rust-settings/<triple>/release/`），随 `denial-gfx8`
安装到 `/usr/lib/denial-apps`、`/usr/bin` 与 systemd 用户单元。

`kit` 阶段生成设备端插件构建套件（`$WORK/apps/plugin-build-kit`）与 loong64 Dart SDK。

## 关键改动

- 引擎 patch：loong64 GN/CPU/Dart ABI/sysroot，以及 `--no-as-needed`
  （避免 ICU/expat 被 `--as-needed` 丢弃）；已提交到 `loong64-cross-build`，
  仅用于从上游重建。
- `denial-apps-loong64.patch`：插件套件平台接受 `linux-loong64`。
- `dart-dartdev-loong64.patch`、`dart-code-assets-loong64.patch`：修复设备端
  `pub` 与架构映射。
- Rust 链接需 `-Wl,--unresolved-symbols=ignore-in-object-files`
  （`__tls_get_addr` 来自目标 ld）。
- 套件 `bin/dart`：`pub` 走 `dartdev.dart.snapshot`，其余走 `dartvm`。

## 运行

```bash
cd payload && sha256sum -c SHA256SUMS
DENIAL_SHELL_PROFILE=mobile bin/deniald \
  --device /dev/dri/card0 --output-config outputs.conf \
  --wayland --flutter-bundle bundle
```

目标机需具备上述 sysroot 运行库。

## 限制

- payload 为免安装运行目录；pacman 包另行安装 Settings、Polkit、
  `denial-plugins` 与构建套件。
- sysroot ICU 头 80、库 78：`stage_engine` 用引擎内 ICU 80 源码编进
  `$WORK/icu80`，`libicu*.so.80` 随 `denial-flutter-engine` 安装并注册到
  `/etc/ld.so.conf.d`。
- 5 个内置插件编入 `libapp.so`；第三方插件由套件在设备端编译。
- 设备端 Dart SDK 为 3.13.1（`bin/dart` 为包装脚本，不含 `dds`）；
  `flutter_tools.snapshot` 以 kernel 生成，已在 qemu 下验证可产出 loong64
  `libapp.so`。
