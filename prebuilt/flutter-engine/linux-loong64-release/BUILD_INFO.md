# Flutter Engine — Linux loong64 release

`libflutter_engine.so` is Denial's raw Flutter Embedder library for 64-bit
LoongArch Linux, cross-built on an x86-64 builder from Denial's LoongArch
Flutter fork. The library itself is ignored by Git; this directory tracks its
expected checksum and GN configuration. Its source lock is
[`../loong64-SOURCE_LOCK.json`](../loong64-SOURCE_LOCK.json), separate from the
x86-64 and arm64 lock.

The builder compiles it with clang, lld and a loongarch64 sysroot:

```sh
DENIAL_TARGET_ARCH=loongarch64 \
DENIAL_LOONG64_SYSROOT=/srv/denial-builder/sysroot/loongarch64 \
DENIAL_FLUTTER_SOURCE_ROOT=/srv/denial-builder/cache/flutter-loong64 \
DENIAL_SKIA_SOURCE_ROOT=/srv/denial-builder/cache/skia-loong64 \
  tools/denial-flutter-engine build
```

Its output directory is `out/denial_linux_loong64_release`. The host tools in
`out/denial_host_release` build the applications, and their
`clang_x64/gen_snapshot` compiles application AOT code for loong64 while
running on the x86-64 build machine.
