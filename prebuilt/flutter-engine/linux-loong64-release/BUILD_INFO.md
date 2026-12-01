# Flutter Engine — Linux loong64 release

`libflutter_engine.so` is Denial's Flutter embedder for 64-bit LoongArch Linux,
cross-built on x86-64 from the fork pinned by
[`../loong64-SOURCE_LOCK.json`](../loong64-SOURCE_LOCK.json). The library is
Git-ignored; only its checksum and GN arguments live here.

```sh
DENIAL_TARGET_ARCH=loongarch64 \
DENIAL_LOONG64_SYSROOT=/srv/denial-builder/sysroot/loongarch64 \
DENIAL_FLUTTER_SOURCE_ROOT=/srv/denial-builder/cache/flutter-loong64 \
DENIAL_SKIA_SOURCE_ROOT=/srv/denial-builder/cache/skia-loong64 \
  tools/denial-flutter-engine build
```

The engine lands in `out/denial_linux_loong64_release`; the host tools in
`out/denial_host_release` build the app, and their `clang_x64/gen_snapshot`
compiles loong64 AOT code on the x86-64 builder.
