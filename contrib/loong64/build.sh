#!/usr/bin/env bash
# denial v0.6.12 loongarch64 交叉编译脚本（在 x86-64 主机上编译出 loong64 产物）
#
# 用法:
#   ./contrib/loong64/build.sh <stage> [stage...]
#   stage: env | bundle | engine | tool | shell | rust | settings | kit | payload | all
#   设置 ENGINE_BUNDLE 后 all 会先解包引擎，再执行 tool..payload（不编译引擎）。
#
# 可覆盖的环境变量:
#   WORK           构建根目录            (默认 ${XDG_CACHE_HOME:-~/.cache}/denial-loong64)
#   SYSROOT        loongarch64 sysroot   (默认 $WORK/sysroot)
#   SYSROOT_URL    sysroot 压缩包地址     (SYSROOT 不存在时自动下载)
#   FLUTTER        denialwm/flutter 检出  (默认 $WORK/flutter，不存在时自动 clone)
#   FLUTTER_URL    flutter 仓库地址       (默认 https://github.com/acdcGGE/denial-flutter.git)
#   FLUTTER_REF    flutter 分支/tag      (默认 denial/loong64-3.50.3)
#   GN             gn 可执行文件         (默认 PATH 中的 gn)
#   JOBS           并行度                (默认 16)
#   ENGINE_BUNDLE  预构建引擎包          (目录、tar 包或 URL；设置后跳过引擎编译)
#   ENGINE_BUNDLE_ALLOW_MISMATCH
#                  设为 1 时不校验引擎包与 loong64-SOURCE_LOCK 的版本一致
#   TOOL_DART_URL  工具用 Dart SDK 下载地址 (默认 storage.flutter-io.cn)
set -euo pipefail

DENIAL_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
WORK=${WORK:-${XDG_CACHE_HOME:-$HOME/.cache}/denial-loong64}
SYSROOT=${SYSROOT:-$WORK/sysroot}
SYSROOT_URL=${SYSROOT_URL:-}
ENGINE_BUNDLE=${ENGINE_BUNDLE:-}
# 引擎包自带 Flutter 检出（checkout/），未显式指定 FLUTTER 时直接使用它。
if [ -n "$ENGINE_BUNDLE" ] && [ -z "${FLUTTER:-}" ]; then
  FLUTTER=$WORK/checkout
else
  FLUTTER=${FLUTTER:-$WORK/flutter}
fi
FLUTTER_URL=${FLUTTER_URL:-https://github.com/acdcGGE/denial-flutter.git}
FLUTTER_REF=${FLUTTER_REF:-denial/loong64-3.50.3}
GN=${GN:-gn}
JOBS=${JOBS:-16}

ENGINE_SRC=$FLUTTER/engine/src
TARGET_OUT=$FLUTTER/engine/src/flutter/out/denial_linux_loong64_release
HOST_OUT=$WORK/host-build/out/denial_host_release
VIEW=$WORK/engine-view
SHELL_OUT=$WORK/shell-assembly
APPS_OUT=$WORK/apps
PAYLOAD=$WORK/payload
RUST_TARGET_DIR=$WORK/rust
ICU80=$WORK/icu80
TARGET_TRIPLE=loongarch64-unknown-linux-gnu
KIT_OUT=$APPS_OUT/plugin-build-kit
DART_SDK_OUT=$WORK/dart-sdk-loong64

log() { printf '\n=== %s ===\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# rustup 默认源在部分网络下不可达，默认走国内镜像（可用环境变量覆盖）
ensure_rust_target() {
  export RUSTUP_DIST_SERVER=${RUSTUP_DIST_SERVER:-https://rsproxy.cn}
  export RUSTUP_UPDATE_ROOT=${RUSTUP_UPDATE_ROOT:-https://rsproxy.cn/rustup}
  if [ ! -d "$(rustc --print sysroot)/lib/rustlib/$TARGET_TRIPLE" ]; then
    rustup target add "$TARGET_TRIPLE"
  fi
}

stage_env() {
  log "检查构建环境"
  local missing=()
  for t in clang clang++ llvm-ar ninja pkg-config python3 curl unzip git rustup; do
    command -v "$t" >/dev/null || missing+=("$t")
  done
  if [ -z "$ENGINE_BUNDLE" ]; then
    command -v "$GN" >/dev/null || missing+=("gn")
  fi
  if [ ${#missing[@]} -gt 0 ]; then
    cat >&2 <<EOF
缺少命令: ${missing[*]}
请从系统仓库安装（包名以发行版为准）:
  Arch:          pacman -S --needed clang lld llvm ninja gn pkgconf python curl unzip git rustup
  Debian/Ubuntu: apt install clang lld llvm ninja-build gn pkg-config python3 curl unzip git
安装 Rust 目标:
  rustup target add loongarch64-unknown-linux-gnu
EOF
    exit 1
  fi

  if [ -n "$ENGINE_BUNDLE" ]; then
    # 预构建引擎包自带 sysroot 与 Flutter 检出；这里只准备 Rust 目标，
    # 其余校验在 bundle 阶段解包后完成。
    ensure_rust_target
    return
  fi

  if [ ! -d "$SYSROOT/usr/lib" ]; then
    [ -n "$SYSROOT_URL" ] || die "sysroot 不存在: $SYSROOT（用 SYSROOT 指定，或设置 SYSROOT_URL 自动下载）"
    mkdir -p "$WORK" "$SYSROOT"
    local archive=$WORK/sysroot.tar.zst
    if command -v aria2c >/dev/null; then
      aria2c -x8 -s8 -o "$(basename "$archive")" -d "$WORK" "$SYSROOT_URL"
    else
      curl -L --retry 3 -o "$archive" "$SYSROOT_URL"
    fi
    tar -xaf "$archive" -C "$SYSROOT"
  fi

  export PKG_CONFIG_ALLOW_CROSS=1
  export PKG_CONFIG_SYSROOT_DIR=$SYSROOT
  export PKG_CONFIG_LIBDIR=$SYSROOT/usr/lib/pkgconfig:$SYSROOT/usr/lib/loongarch64-linux-gnu/pkgconfig:$SYSROOT/usr/share/pkgconfig
  for p in libdrm gbm egl libinput libseat libudev xkbcommon gtk+-3.0 fontconfig; do
    pkg-config --exists "$p" || die "sysroot 缺少 pkg-config 依赖: $p"
  done

  ensure_rust_target

  if [ ! -d "$FLUTTER/engine/src" ]; then
    git clone --depth 1 -b "$FLUTTER_REF" "$FLUTTER_URL" "$FLUTTER"
    if command -v gclient >/dev/null; then
      # 生成 .gclient（仓库本身不含）：solution 为仓库根，依赖路径才与上游一致
      local rev
      rev=$(git -C "$FLUTTER" rev-parse HEAD)
      cat > "$FLUTTER/.gclient" <<EOF
solutions = [
  {
    "custom_deps": {},
    "deps_file": "DEPS",
    "managed": True,
    "name": ".",
    "url": "https://github.com/acdcGGE/denial-flutter.git@$rev",
  },
]
EOF
      ( cd "$FLUTTER" && gclient sync -D --no-history -j4 --nohooks )
    else
      die "需要 depot_tools 的 gclient 同步引擎依赖（见 README）"
    fi
  fi

  # dart 的 BUILD.gn 需要 gclient 生成的参数文件（不随仓库提交）
  local dart_args=$FLUTTER/engine/src/flutter/third_party/dart/build/config/gclient_args.gni
  if [ ! -f "$dart_args" ]; then
    printf '# Auto-generated minimal gclient args for manual sync\ncheckout_llvm = false\nbuild_devtools_from_sources = false\n' > "$dart_args"
  fi

  # flutter 源码按 third_party/icu/source 布局引用，上游仓库实际是 icu4c/source
  ln -sfn icu4c/source "$FLUTTER/engine/src/flutter/third_party/icu/source"

  # Flutter 的内部镜像仓库才带 third_party 构建脚本，GitHub 上游仓库没有，统一补齐
  local tp=$FLUTTER/engine/src/flutter/third_party
  local gn_src=$FLUTTER/engine/src/flutter/loong64/third_party_gn
  if [ -d "$gn_src" ]; then
    while IFS= read -r f; do
      mkdir -p "$tp/$(dirname "$f")"
      cp -f "$gn_src/$f" "$tp/$f"
    done < <(cd "$gn_src" && find . -name BUILD.gn)
    [ -f "$gn_src/flatbuffers/copy_flatc.py" ] && cp -f "$gn_src/flatbuffers/copy_flatc.py" "$tp/flatbuffers/"
  fi

  # 上游源码缺少 loongarch64 架构识别（如 boringssl target.h），按其源码目录布局覆盖
  local files_src=$FLUTTER/engine/src/flutter/loong64/third_party_files
  if [ -d "$files_src" ]; then
    while IFS= read -r f; do
      mkdir -p "$tp/$(dirname "$f")"
      cp -f "$files_src/$f" "$tp/$f"
    done < <(cd "$files_src" && find . -type f)
  fi

  # swiftshader 的真实仓库在 loong64 上会触发内置 LLVM 断言，仅测试需要，用 stub 顶替
  local stub=$FLUTTER/engine/src/flutter/loong64/third_party_stubs/swiftshader
  if [ -d "$stub" ]; then
    rm -rf "$tp/swiftshader"
    cp -a --no-preserve=timestamps "$stub" "$tp/swiftshader"
  fi

  # icudtl.dat 由 Flutter 的 icu 镜像提供（体积小，随 loom64 目录一起分发）
  mkdir -p "$tp/icu/flutter"
  [ -f "$tp/icu/flutter/icudtl.dat" ] || cp -f "$FLUTTER/engine/src/flutter/loong64/icu/flutter/icudtl.dat" "$tp/icu/flutter/icudtl.dat"

  # 宿主工具链需要该 sysroot 目录存在（实际使用宿主机库）
  local host_sysroot=$FLUTTER/engine/src/build/linux/debian_bullseye_amd64-sysroot
  if [ ! -d "$host_sysroot" ]; then
    mkdir -p "$host_sysroot"
    ln -sfn /usr "$host_sysroot/usr"
    ln -sfn /lib "$host_sysroot/lib"
    ln -sfn /lib64 "$host_sysroot/lib64"
  fi

  # 宿主 flatc 产物在输出根目录，impeller 规则期望 clang_x64/flatc
  mkdir -p "$TARGET_OUT/clang_x64"
  ln -sfn ../flatc "$TARGET_OUT/clang_x64/flatc"

  # CIPD 的 devtools 源（dart/third_party/flutter/devtools）不可达，
  # 而 dart 根 pubspec 以 path 依赖 third_party/devtools/devtools_shared，
  # 生成最小 stub 以保证 dart pub get 可执行。
  local dev=$FLUTTER/engine/src/flutter/third_party/dart/third_party/devtools/devtools_shared
  if [ ! -f "$dev/pubspec.yaml" ]; then
    mkdir -p "$dev/lib"
    cat > "$dev/pubspec.yaml" <<'YAML'
name: devtools_shared
version: 1.0.0
environment:
  sdk: '>=3.13.0 <4.0.0'
YAML
    printf '// Stub for devtools_shared\nlibrary devtools_shared;\n' > "$dev/lib/devtools_shared.dart"
  fi
  # dart_sdk 的 copy_prebuilt_devtools 会把 devtools/web 复制进 SDK，目录缺失时
  # copy_tree.py 直接失败（CIPD 钩子同样被跳过）。
  local devweb=$FLUTTER/engine/src/flutter/third_party/dart/third_party/devtools/web
  if [ ! -d "$devweb" ]; then
    mkdir -p "$devweb"
    : > "$devweb/.keep"
  fi
}

stage_engine() {
  log "编译 loongarch64 引擎与 host 引擎"
  case "$(command -v python3)" in
    *depot_tools*)
      die "PATH 中 depot_tools 排在系统路径之前，python3 会被解析为未初始化的包装脚本；请把 depot_tools 放到 PATH 末尾" ;;
  esac

  # 引擎构建需要 bootstrap Dart SDK；gclient 的 download_dart_sdk 钩子在 --nohooks 下不会执行
  ensure_tool_dart
  local boot_sdk=$FLUTTER/engine/src/flutter/third_party/dart/tools/sdks/dart-sdk
  if [ ! -x "$boot_sdk/bin/dart" ]; then
    mkdir -p "$(dirname "$boot_sdk")"
    ln -sfn "$WORK/tool-dart-sdk/dart-sdk" "$boot_sdk"
  fi

  # dart 源码需要 package_config.json（gclient 钩子同样被跳过）
  ( cd "$FLUTTER/engine/src/flutter/third_party/dart" && \
    "$WORK/tool-dart-sdk/dart-sdk/bin/dart" pub get >/dev/null )
  # loong64 支持（含 no-as-needed）已提交在 loong64-cross-build 分支里；这两个
  # 补丁只用于从上游原始检出重建，检出已带该提交时应用全量 diff 必然冲突。
  if ! grep -q "linux-loong64" "$FLUTTER/packages/flutter_tools/lib/src/build_info.dart"; then
    if ! git -C "$FLUTTER" apply --reverse --check \
        "$DENIAL_ROOT/contrib/loong64/flutter-denial-3.47.5-loongarch64.patch" >/dev/null 2>&1; then
      git -C "$FLUTTER" apply "$DENIAL_ROOT/contrib/loong64/flutter-denial-3.47.5-loongarch64.patch"
    fi
    if ! git -C "$FLUTTER" apply --reverse --check \
        "$DENIAL_ROOT/contrib/loong64/loong64-no-as-needed.patch" >/dev/null 2>&1; then
      git -C "$FLUTTER" apply "$DENIAL_ROOT/contrib/loong64/loong64-no-as-needed.patch"
    fi
  fi
  # Dart 的 loong64 支持在 dartdev 里引用了 hooks_runner 不存在的 linuxLoong64，
  # dartdev（dart pub）的快照因此编不出来，设备端插件构建需要它。
  local dart_repo=$FLUTTER/engine/src/flutter/third_party/dart
  # Dart 3.14.3（Flutter 3.50.3 钉住的版本）上游没有 LoongArch64 后端，
  # 补丁由 dart-loong64/sdk 的 loong64-3.13.4 后端变基而来，随 flutter 检出携带。
  local dart_loong_patch=$FLUTTER/patches/dart/0001-add-loongarch64-support.patch
  if [ -f "$dart_loong_patch" ] && \
     ! git -C "$dart_repo" apply --reverse --check "$dart_loong_patch" >/dev/null 2>&1; then
    git -C "$dart_repo" apply "$dart_loong_patch" || die "应用 dart loong64 补丁失败"
  fi
  # 3.13 时代的 dart 检出用下面两个小补丁；3.14 移植补丁已覆盖同样的修复，
  # 因此只在能干净应用时才打（否则视为已被覆盖）。
  if git -C "$dart_repo" rev-parse --git-dir >/dev/null 2>&1 && \
     ! git -C "$dart_repo" apply --reverse --check \
       "$DENIAL_ROOT/contrib/loong64/dart-dartdev-loong64.patch" >/dev/null 2>&1 && \
     git -C "$dart_repo" apply --check \
       "$DENIAL_ROOT/contrib/loong64/dart-dartdev-loong64.patch" >/dev/null 2>&1; then
    git -C "$dart_repo" apply "$DENIAL_ROOT/contrib/loong64/dart-dartdev-loong64.patch"
  fi
  # code_assets 不认识 loong64，dartdev 启动时 Architecture.current 会空指针
  local native_repo=$dart_repo/third_party/pkg/native
  if git -C "$native_repo" rev-parse --git-dir >/dev/null 2>&1 && \
     ! git -C "$native_repo" apply --reverse --check \
       "$DENIAL_ROOT/contrib/loong64/dart-code-assets-loong64.patch" >/dev/null 2>&1 && \
     git -C "$native_repo" apply --check \
       "$DENIAL_ROOT/contrib/loong64/dart-code-assets-loong64.patch" >/dev/null 2>&1; then
    git -C "$native_repo" apply "$DENIAL_ROOT/contrib/loong64/dart-code-assets-loong64.patch"
  fi
  # dartdev 依赖的 devtools_shared 正常由 gclient 的 CIPD 钩子提供；--nohooks 检出
  # 里只有占位文件，dartdev（pub）因此编不出来。按 Dart DEPS 钉住的修订补全。
  local devtools_shared=$dart_repo/third_party/devtools/devtools_shared
  if [ ! -f "$devtools_shared/lib/devtools_extensions_io.dart" ]; then
    local devtools_rev
    devtools_rev=$(sed -n 's/.*"devtools_rev": "\([0-9a-f]\{40\}\)".*/\1/p' \
      "$dart_repo/DEPS" | head -1)
    [ -n "$devtools_rev" ] || die "无法从 Dart DEPS 读取 devtools_rev"
    local devtools_src=$WORK/devtools-src
    rm -rf "$devtools_src"
    git clone --filter=blob:none --no-checkout \
      https://github.com/flutter/devtools.git "$devtools_src" >/dev/null 2>&1 || \
      die "克隆 flutter/devtools 失败"
    git -C "$devtools_src" sparse-checkout init --cone >/dev/null 2>&1 || true
    git -C "$devtools_src" sparse-checkout set packages/devtools_shared >/dev/null 2>&1 || true
    git -C "$devtools_src" checkout "$devtools_rev" >/dev/null 2>&1 || \
      die "devtools 检出 $devtools_rev 失败"
    rm -rf "$devtools_shared/lib"
    cp -r "$devtools_src/packages/devtools_shared/lib" "$devtools_shared/lib"
    cp "$devtools_src/packages/devtools_shared/pubspec.yaml" "$devtools_shared/pubspec.yaml"
  fi
  mkdir -p "$FLUTTER/packages/flutter_tools"
  cp "$DENIAL_ROOT/contrib/loong64/flutter_tools-pubspec_overrides.yaml" \
     "$FLUTTER/packages/flutter_tools/pubspec_overrides.yaml"

  # host 编译所需的 Vulkan 头文件来自 sysroot。ICU 统一用检出内的 ICU 80 头文件：
  # 引擎源码里有 `#include "third_party/icu/source/common/unicode/udata.h"` 这类写法，
  # 其内部的 `"unicode/utypes.h"` 会退化到系统 ICU（78，旧头文件），缺少
  # U_LIFETIME_BOUND 等宏而编译失败；ensure_icu80 装进 sysroot 的也是 ICU 80 库，
  # 头文件与库必须同版本。
  mkdir -p "$WORK/host-deps/include"
  ln -sfn "$SYSROOT/usr/include/vulkan"   "$WORK/host-deps/include/vulkan"
  ln -sfn "$SYSROOT/usr/include/vk_video" "$WORK/host-deps/include/vk_video"
  rm -rf "$WORK/host-deps/include/unicode"
  ln -sfn "$ENGINE_SRC/flutter/third_party/icu/source/common/unicode" \
          "$WORK/host-deps/include/unicode"
  export CPATH=$WORK/host-deps/include

  # 引擎默认从 CIPD 下载 clang；离线/受限网络下回退到系统仓库的 clang
  local bt=$ENGINE_SRC/flutter/buildtools/linux-x64/clang/bin
  if [ ! -x "$bt/clang" ]; then
    mkdir -p "$bt"
    for t in clang clang++ llvm-ar llvm-nm llvm-objcopy llvm-readelf; do
      ln -sfn "$(command -v "$t")" "$bt/$t"
    done
  fi

  mkdir -p "$TARGET_OUT" "$HOST_OUT"
  ensure_icu80

  # GN 的修订参数（engine_version/content_hash/skia_version/dart_version）由
  # flutter/tools/gn 从各仓库 HEAD 现算；这里绕过了 tools/gn，同样从检出取值，
  # 免得模板里的版本号与引擎包锁文件（loong64-SOURCE_LOCK.json）漂移。
  local engine_ver content_hash skia_ver dart_ver
  engine_ver=$(tr -d '[:space:]' < "$FLUTTER/bin/internal/engine.version")
  content_hash=$( cd "$FLUTTER" && bin/internal/content_aware_hash.sh )
  skia_ver=$(git -C "$ENGINE_SRC/flutter/third_party/skia" rev-parse HEAD)
  dart_ver=$(git -C "$ENGINE_SRC/flutter/third_party/dart" rev-parse HEAD)
  [ -n "$engine_ver" ] && [ -n "$content_hash" ] && \
    [ -n "$skia_ver" ] && [ -n "$dart_ver" ] || \
    die "无法从检出计算 GN 修订参数（engine=$engine_ver hash=$content_hash skia=$skia_ver dart=$dart_ver）"

  render_args() {
    sed -e "s|@SYSROOT@|$SYSROOT|g" \
        -e "s|@ENGINE_VERSION@|$engine_ver|g" \
        -e "s|@CONTENT_HASH@|$content_hash|g" \
        -e "s|@SKIA_VERSION@|$skia_ver|g" \
        -e "s|@DART_VERSION@|$dart_ver|g" \
        -e "s|@DART_VERIFICATION_HASH@|${dart_ver:0:10}|g" "$1"
  }
  render_args "$DENIAL_ROOT/contrib/loong64/args/denial_linux_loong64_release.args.gn" \
    > "$TARGET_OUT/args.gn"
  render_args "$DENIAL_ROOT/contrib/loong64/args/denial_host_release.args.gn" \
    > "$HOST_OUT/args.gn"

  ( cd "$ENGINE_SRC"
    "$GN" gen "$TARGET_OUT" --root=. --script-executable="$(command -v python3)"
    "$GN" gen "$HOST_OUT"   --root=. --script-executable="$(command -v python3)" )

  # 引擎补丁用 /tmp/flatc 作为宿主 flatc（只为生成代码，不执行目标端二进制）
  if [ ! -x /tmp/flatc ]; then
    if command -v flatc >/dev/null 2>&1; then
      cp -f "$(command -v flatc)" /tmp/flatc
    else
      die "需要宿主 x86 flatc：请安装 flatbuffers，或把 flatc 复制到 /tmp/flatc"
    fi
  fi

  ( cd "$ENGINE_SRC" && ninja -C "$TARGET_OUT" -j"$JOBS" \
      libflutter_engine.so libflutter_linux_gtk.so impellerc flatc \
      gen_snapshot dartaotruntime flutter_patched_sdk \
      flutter/shell/platform/linux:publish_headers_linux )

  # 设备端插件构建需要目标架构的 Dart SDK、dartvm 与 font-subset；插件发现
  # 用的 analyzer 还需要 sky_engine 包的源码，否则 dart:core 会解析成缺失。
  # 其余个别目标（如 dds）偶发失败时用 -k 0 保留其余产物。
  ninja -C "$TARGET_OUT" -k 0 -j"$JOBS" dart_sdk dartvm font-subset \
      flutter/sky/packages/sky_engine:sky_engine || true
  [ -x "$TARGET_OUT/dartvm" ] && [ -f "$TARGET_OUT/dart-sdk/lib/core/core.dart" ] || \
    die "目标 Dart SDK 构建失败: $TARGET_OUT/dart-sdk"

  # dds/dartdev 的 AOT snapshot 与 SDK API 不匹配，属于已知无害失败
  # 宿主工具链接的是宿主 sysroot 里的系统 ICU（78），头文件必须同版本；
  # 检出内的 ICU 80 头文件只用于 loong64 引擎。这层 shim 让 `unicode/utypes.h`
  # 落回系统头，并补上 ICU 80 头文件里才有的 U_LIFETIME_BOUND 宏。
  rm -rf "$WORK/host-deps/include/unicode"
  mkdir -p "$WORK/host-deps/include/unicode"
  cat > "$WORK/host-deps/include/unicode/utypes.h" <<'ICU_SHIM'
#include "/usr/include/unicode/utypes.h"
#ifndef U_LIFETIME_BOUND
#define U_LIFETIME_BOUND
#endif
ICU_SHIM
  CPATH=$WORK/host-deps/include ninja -C "$HOST_OUT" -k 0 -j"$JOBS" \
      dart_sdk flutter/sky/packages/sky_engine:sky_engine \
      flutter_patched_sdk/platform_strong.dill gen_snapshot \
      gen_snapshot_product_linux_loong64 impellerc \
      flutter/shell/platform/linux:publish_headers_linux || true
  # 恢复 loong64 引擎用的 ICU 80 头文件（重复执行 stage 时保持一致）
  rm -rf "$WORK/host-deps/include/unicode"
  ln -sfn "$ENGINE_SRC/flutter/third_party/icu/source/common/unicode" \
          "$WORK/host-deps/include/unicode"
  [ -x "$HOST_OUT/dartvm" ] || die "host 引擎构建失败"

  prepare_engine_view
}

# 由 target/host 输出目录重建 flutter_tools 的 local-engine 视图。
# ENGINE_BUNDLE 模式下产物的其余部分来自预构建引擎包，但视图必须按当前 WORK
# 重新生成（其中的符号链接指向本机路径）。
prepare_engine_view() {
  rm -rf "$VIEW"; mkdir -p "$VIEW/out/denial_linux_loong64_release"
  ln -sfn "$ENGINE_SRC/flutter" "$VIEW/flutter"
  ln -sfn "$HOST_OUT" "$VIEW/out/denial_host_release"
  for p in "$TARGET_OUT"/*; do
    n=${p##*/}; [ "$n" = gen_snapshot ] && continue
    ln -sfn "$p" "$VIEW/out/denial_linux_loong64_release/$n"
  done
  # flutter_tools 在 target out 的 clang_x64/ 下查找能在宿主机运行的 gen_snapshot，
  # 交叉构建使用 host 上按 loongarch64 目标生成的 product 版
  local cross_snap=$HOST_OUT/gen_snapshot_product_linux_loong64
  [ -x "$cross_snap" ] || die "缺少 host 交叉 gen_snapshot: $cross_snap"
  mkdir -p "$TARGET_OUT/clang_x64"
  ln -sfn "$cross_snap" "$TARGET_OUT/clang_x64/gen_snapshot"
  ln -sfn "$cross_snap" "$TARGET_OUT/clang_x64/gen_snapshot_product"
  # 引擎包不带 clang_x64/，视图里补上；已有该链接时覆盖为同一目标。
  ln -sfn "$TARGET_OUT/clang_x64" "$VIEW/out/denial_linux_loong64_release/clang_x64"
  ln -sfn "$TARGET_OUT/clang_x64/gen_snapshot" "$VIEW/out/denial_linux_loong64_release/gen_snapshot"
  ln -sfn "$TARGET_OUT/clang_x64/gen_snapshot" "$VIEW/out/denial_linux_loong64_release/gen_snapshot_loong64"

  # assemble 需要 icudtl.dat 与 host 版 libflutter_linux_gtk.so（后者仅被复制，不参与运行）
  ICU_DATA=$ENGINE_SRC/flutter/third_party/icu/flutter/icudtl.dat
  [ -f "$ICU_DATA" ] || die "缺少 icudtl.dat: $ICU_DATA"
  cp -f "$ICU_DATA" "$TARGET_OUT/icudtl.dat"
  ln -sfn "$TARGET_OUT/icudtl.dat" "$VIEW/out/denial_linux_loong64_release/icudtl.dat"
  cp -f "$ICU_DATA" "$HOST_OUT/icudtl.dat"
  [ -e "$HOST_OUT/libflutter_linux_gtk.so" ] || \
    cp -f "$TARGET_OUT/libflutter_linux_gtk.so" "$HOST_OUT/libflutter_linux_gtk.so"
}

# 解包预构建引擎（package-engine-bundle.sh 的产物），并重建 local-engine 视图。
# 包内布局与 WORK 相同：checkout/、host-build/、sysroot/、icu80/、meta.json。
stage_bundle() {
  log "准备预构建引擎包"
  [ -n "$ENGINE_BUNDLE" ] || die "bundle 阶段需要 ENGINE_BUNDLE（目录、tar 包或 URL）"
  mkdir -p "$WORK"
  local bundle=$ENGINE_BUNDLE
  if [[ $bundle =~ ^https?:// ]]; then
    local archive=$WORK/engine-bundle.download
    curl -L --retry 3 -o "$archive" "$bundle"
    bundle=$archive
  fi

  if [ -d "$bundle" ]; then
    local src dst
    src=$(cd "$bundle" && pwd -P)
    dst=$(cd "$WORK" && pwd -P)
    if [ "$src" != "$dst" ]; then
      cp -a --no-preserve=timestamps "$bundle/." "$WORK/"
    fi
  elif [ -f "$bundle" ]; then
    case "$bundle" in
      *.tar.zst|*.tzst) tar -I zstd --touch -xf "$bundle" -C "$WORK" ;;
      *.tar.gz|*.tgz) tar --touch -xzf "$bundle" -C "$WORK" ;;
      *.tar) tar --touch -xf "$bundle" -C "$WORK" ;;
      *) die "无法识别的引擎包格式: $bundle（支持目录、.tar、.tar.gz、.tar.zst）" ;;
    esac
  else
    die "ENGINE_BUNDLE 不存在: $bundle"
  fi

  [ -f "$TARGET_OUT/libflutter_engine.so" ] || \
    die "引擎包缺少 $TARGET_OUT/libflutter_engine.so"
  [ -x "$HOST_OUT/dartvm" ] || die "引擎包缺少 $HOST_OUT/dartvm"
  [ -x "$HOST_OUT/gen_snapshot_product_linux_loong64" ] || \
    die "引擎包缺少 $HOST_OUT/gen_snapshot_product_linux_loong64"
  [ -f "$TARGET_OUT/dart-sdk/lib/core/core.dart" ] || \
    die "引擎包缺少目标 Dart SDK: $TARGET_OUT/dart-sdk"
  [ -d "$SYSROOT/usr/lib" ] || \
    die "引擎包缺少 sysroot（$SYSROOT）；可改用 SYSROOT_URL 或在打包时包含 sysroot"
  [ -d "$SYSROOT/usr/lib/pkgconfig" ] || \
    die "引擎包 sysroot 缺少 pkg-config 元数据: $SYSROOT/usr/lib/pkgconfig"

  # 引擎包也可能不带 sysroot；把自带的 ICU 80 装进去，供链接与打包使用。
  if [ -d "$WORK/icu80/lib" ]; then
    local lib=$SYSROOT/usr/lib f
    for f in libicuuc.so.80.0.1 libicui18n.so.80.0.1 libicudata.so.80.0.1; do
      [ -f "$lib/$f" ] || install -m755 "$WORK/icu80/lib/$f" "$lib/"
    done
    ( cd "$lib" && \
      ln -sfn libicuuc.so.80.0.1 libicuuc.so.80 && ln -sfn libicuuc.so.80 libicuuc.so && \
      ln -sfn libicui18n.so.80.0.1 libicui18n.so.80 && ln -sfn libicui18n.so.80 libicui18n.so && \
      ln -sfn libicudata.so.80.0.1 libicudata.so.80 && ln -sfn libicudata.so.80 libicudata.so )
  fi

  local version_file=$FLUTTER/bin/internal/engine.version
  [ -f "$version_file" ] || die "引擎包缺少 Flutter 元数据: $version_file"
  local actual_engine
  actual_engine=$(tr -d '[:space:]' < "$version_file")
  local lock=$DENIAL_ROOT/prebuilt/flutter-engine/loong64-SOURCE_LOCK.json
  if [ "${ENGINE_BUNDLE_ALLOW_MISMATCH:-0}" != 1 ]; then
    # lock 的 flutter.engine_revision 是 GN 参数里的 engine_version，与框架
    # bin/internal/engine.version（上游引擎修订）不是同一个值；分别校验。
    if [ -f "$lock" ]; then
      local lock_engine lock_flutter
      lock_engine=$(python3 -c \
        'import json,sys; print(json.load(open(sys.argv[1]))["flutter"]["engine_revision"])' \
        "$lock")
      lock_flutter=$(python3 -c \
        'import json,sys; print(json.load(open(sys.argv[1]))["flutter"]["revision"])' \
        "$lock")
      local args_gn=$TARGET_OUT/args.gn
      if [ -f "$args_gn" ]; then
        [ "$(sed -n 's/^engine_version = "\(.*\)"$/\1/p' "$args_gn")" = "$lock_engine" ] || \
          die "引擎包 args.gn 的 engine_version 与 lock 中的 $lock_engine 不一致（设 ENGINE_BUNDLE_ALLOW_MISMATCH=1 可跳过）"
      fi
      if [ -f "$WORK/meta.json" ]; then
        local meta_flutter
        meta_flutter=$(python3 -c \
          'import json,sys; print(json.load(open(sys.argv[1])).get("flutter_revision",""))' \
          "$WORK/meta.json")
        [ -z "$meta_flutter" ] || [ "$meta_flutter" = "$lock_flutter" ] || \
          die "引擎包的 Flutter 修订 $meta_flutter 与 lock 中的 $lock_flutter 不一致"
      fi
    fi
    if [ -f "$WORK/meta.json" ]; then
      local meta_engine
      meta_engine=$(python3 -c \
        'import json,sys; print(json.load(open(sys.argv[1])).get("engine_revision",""))' \
        "$WORK/meta.json")
      [ -z "$meta_engine" ] || [ "$meta_engine" = "$actual_engine" ] || \
        die "引擎包的 engine_revision $meta_engine 与 checkout 中的 $actual_engine 不一致"
    fi
  fi
  if [ -f "$WORK/meta.json" ]; then
    printf '引擎包元数据:\n'; cat "$WORK/meta.json"
  fi

  # 引擎阶段会为 flutter_tools 放一个 pubspec 覆盖文件；旧包可能没有。
  mkdir -p "$FLUTTER/packages/flutter_tools"
  [ -f "$FLUTTER/packages/flutter_tools/pubspec_overrides.yaml" ] || \
    cp "$DENIAL_ROOT/contrib/loong64/flutter_tools-pubspec_overrides.yaml" \
      "$FLUTTER/packages/flutter_tools/pubspec_overrides.yaml"

  prepare_engine_view
}

ensure_tool_dart() {
  local dartsdk=$WORK/tool-dart-sdk/dart-sdk
  if [ ! -x "$dartsdk/bin/dart" ]; then
    mkdir -p "$WORK/tool-dart-sdk"
    local zip=$WORK/tool-dart.zip
    local url=${TOOL_DART_URL:-https://storage.flutter-io.cn/dart-archive/channels/stable/release/3.14.3/sdk/dartsdk-linux-x64-release.zip}
    if command -v aria2c >/dev/null; then
      aria2c -x4 -s4 -o tool-dart.zip -d "$WORK" "$url"
    else
      curl -L --retry 3 -o "$zip" "$url"
    fi
    unzip -q -o "$zip" -d "$WORK/tool-dart-sdk"
  fi
}

# 引擎源码使用 ICU 80 头文件（third_party/icu），而 loong64 sysroot 只有 ICU 78
# （导出符号为 icu_78）。直接用 sysroot 库链接会留下无法解析的 icu_80 符号，
# 运行时报 undefined symbol。这里用 Flutter 自带的 ICU 80 源码交叉编译出
# loong64 共享库并安装进 sysroot；ICU 数据由 Dart/Flutter 在启动时通过
# udata_setCommonData 注入 icudtl.dat，因此使用 ICU 的 stubdata 即可。
ensure_icu80() {
  local lib=$SYSROOT/usr/lib
  if [ -f "$lib/libicuuc.so.80.0.1" ] && [ -f "$lib/libicudata.so.80.0.1" ]; then
    return
  fi
  log "交叉编译 ICU 80 (loong64)"
  local src=$FLUTTER/engine/src/flutter/third_party/icu/icu4c/source
  local cl=$FLUTTER/engine/src/flutter/buildtools/linux-x64/clang/bin/clang
  [ -d "$src" ] || die "缺少 ICU 源码: $src"
  [ -x "$cl" ] || die "缺少 clang: $cl"
  rm -rf "$ICU80"
  mkdir -p "$ICU80"
  cp -a --no-preserve=timestamps "$src" "$ICU80/host"
  ( cd "$ICU80/host" && ./configure --enable-static --disable-shared \
      --disable-samples --disable-tests --disable-extras > configure.log 2>&1 && \
    make -j"$JOBS" > build.log 2>&1 ) || die "ICU 80 host 构建失败: $ICU80/host/build.log"
  cp -a --no-preserve=timestamps "$src" "$ICU80/target"
  ( cd "$ICU80/target" && ./configure --host=loongarch64-linux-gnu \
      CC="$cl --target=loongarch64-linux-gnu --sysroot=$SYSROOT -fPIC" \
      CXX="$cl++ --target=loongarch64-linux-gnu --sysroot=$SYSROOT -fPIC" \
      AR="$cl-ar" RANLIB="$cl-ranlib" \
      LDFLAGS="--target=loongarch64-linux-gnu --sysroot=$SYSROOT -fuse-ld=lld" \
      LIBS="-L$SYSROOT/usr/lib -L$SYSROOT/lib -lgcc_s" \
      --with-cross-build="$ICU80/host" --enable-shared --disable-static \
      --disable-samples --disable-tests --disable-extras > configure.log 2>&1 && \
    make -j"$JOBS" > build.log 2>&1 || true )
  [ -f "$ICU80/target/lib/libicuuc.so.80.0.1" ] || die "ICU 80 交叉构建失败: $ICU80/target/build.log"
  # 只需要库；tools 是 loong64 可执行文件，交叉环境不能运行，失败无碍
  install -m755 "$ICU80/target/lib/libicuuc.so.80.0.1" "$lib/"
  install -m755 "$ICU80/target/lib/libicui18n.so.80.0.1" "$lib/"
  install -m755 "$ICU80/target/stubdata/libicudata.so.80.0.1" "$lib/"
  ( cd "$lib" && \
    ln -sfn libicuuc.so.80.0.1 libicuuc.so.80 && ln -sfn libicuuc.so.80 libicuuc.so && \
    ln -sfn libicui18n.so.80.0.1 libicui18n.so.80 && ln -sfn libicui18n.so.80 libicui18n.so && \
    ln -sfn libicudata.so.80.0.1 libicudata.so.80 && ln -sfn libicudata.so.80 libicudata.so )
}

# 应用 pubspec 固定 Flutter 3.50.3；检出提交在 tag 之后时 SDK 会自报 dev 版本，
# 需要把 version 与缓存元数据钉回 3.50.3，否则 pub 版本求解直接失败
ensure_flutter_version() {
  echo 3.50.3 > "$FLUTTER/version"
  git -C "$FLUTTER" tag -f 3.50.3 >/dev/null 2>&1 || true
  local json=$FLUTTER/bin/cache/flutter.version.json
  if [ -f "$json" ]; then
    python3 - "$json" <<'PY'
import json, sys
path = sys.argv[1]
with open(path) as handle:
    data = json.load(handle)
data["frameworkVersion"] = "3.50.3"
data["flutterVersion"] = "3.50.3"
with open(path, "w") as handle:
    json.dump(data, handle, indent=2)
    handle.write("\n")
PY
  fi
}

stage_tool() {
  log "准备 flutter 工具链（Dart 3.14.3 + 引擎自建 dartvm）"
  ensure_tool_dart
  local dartsdk=$WORK/tool-dart-sdk/dart-sdk

  # 引擎自建 dart-sdk 缺少 dartdev（pub），用官方 dart 处理 pub，其余交给 dartvm
  mkdir -p "$HOST_OUT/dart-sdk/bin/resources"
  cp -a --no-preserve=timestamps "$dartsdk/bin/resources/devtools" "$HOST_OUT/dart-sdk/bin/resources/" 2>/dev/null || true
  cat > "$HOST_OUT/dart-sdk/bin/dart" <<EOF
#!/bin/bash
case "\$1" in
  pub) exec $dartsdk/bin/dart "\$@";;
esac
exec $HOST_OUT/dartvm "\$@"
EOF
  chmod +x "$HOST_OUT/dart-sdk/bin/dart"

  cd "$FLUTTER"
  # Some filesystems reject utimensat on files restored from an archive. These
  # timestamps are only cache freshness hints, so make the touch calls best-effort.
  sed -i \
    -e 's#touch "$FLUTTER_ROOT/bin/cache/.dartignore"#touch "$FLUTTER_ROOT/bin/cache/.dartignore" 2>/dev/null || true#' \
    -e 's#touch "$FLUTTER_TOOLS_DIR/pubspec.lock" >&2#touch "$FLUTTER_TOOLS_DIR/pubspec.lock" >/dev/null 2>\&1 || true#' \
    bin/internal/shared.sh
  ensure_flutter_version
  mkdir -p bin/cache
  rm -f bin/cache/flutter.version.json
  rm -rf bin/cache/dart-sdk
  ln -sfn "$HOST_OUT/dart-sdk" bin/cache/dart-sdk
  cp bin/internal/engine.version bin/cache/engine-dart-sdk.stamp
  rm -f bin/cache/flutter_tools.snapshot bin/cache/flutter_tools.stamp

  ( cd packages/flutter_tools && "$dartsdk/bin/dart" pub get )
  bin/cache/dart-sdk/bin/dart --verbosity=error \
    --snapshot=bin/cache/flutter_tools.snapshot --snapshot-kind=app-jit \
    --packages=packages/flutter_tools/.dart_tool/package_config.json \
    --no-enable-mirrors packages/flutter_tools/bin/flutter_tools.dart || true
  echo "$(git rev-parse HEAD):" > bin/cache/flutter_tools.stamp
  ./bin/flutter --version >/dev/null
}

stage_shell() {
  log "编译 Dart shell (libapp.so)"
  cd "$DENIAL_ROOT/dart_shell"
  "$FLUTTER/bin/flutter" pub get
  "$FLUTTER/bin/flutter" assemble \
    --local-engine-src-path="$VIEW" \
    --local-engine=denial_linux_loong64_release \
    --local-engine-host=denial_host_release \
    --suppress-analytics --resource-pool-size=10 \
    --output="$SHELL_OUT" \
    -dTargetFile=lib/main.dart -dBuildMode=release \
    -dTargetPlatform=linux-loong64 -dDartObfuscation=false \
    -dTrackWidgetCreation=true -dTreeShakeIcons=false \
    release_bundle_linux-loong64_assets
}

rust_cross_env() {
  # 单独运行 rust/apps 阶段时也要有交叉 pkg-config（不依赖先跑 env）
  export PKG_CONFIG_ALLOW_CROSS=1
  export PKG_CONFIG_SYSROOT_DIR=$SYSROOT
  export PKG_CONFIG_LIBDIR=$SYSROOT/usr/lib/pkgconfig:$SYSROOT/usr/lib/loongarch64-linux-gnu/pkgconfig:$SYSROOT/usr/share/pkgconfig
  export CC_loongarch64_unknown_linux_gnu="clang --target=loongarch64-linux-gnu --sysroot=$SYSROOT"
  export CXX_loongarch64_unknown_linux_gnu="clang++ --target=loongarch64-linux-gnu --sysroot=$SYSROOT"
  export AR_loongarch64_unknown_linux_gnu=llvm-ar
  export CFLAGS_loongarch64_unknown_linux_gnu="--target=loongarch64-linux-gnu --sysroot=$SYSROOT"
  export CXXFLAGS_loongarch64_unknown_linux_gnu="--target=loongarch64-linux-gnu --sysroot=$SYSROOT"
  export CARGO_TARGET_LOONGARCH64_UNKNOWN_LINUX_GNU_LINKER=clang++
  # __tls_get_addr 仅由 ld-linux 提供，必须忽略目标文件中的未定义符号
  # sysroot 不一定带 GCC 运行时（crtbeginS.o / libgcc.a）；缺了 clang 就只能在
  # 宿主上碰运气找交叉 GCC。打包的引擎 bundle 会自带该目录，这里显式 -B 指过去。
  local gcc_dir=''
  gcc_dir=$(ls -d "$SYSROOT"/usr/lib/gcc/loongarch64-linux-gnu/*/ 2>/dev/null | tail -1 || true)
  export CARGO_TARGET_LOONGARCH64_UNKNOWN_LINUX_GNU_RUSTFLAGS="-C link-arg=--target=loongarch64-linux-gnu -C link-arg=--sysroot=$SYSROOT -C link-arg=-fuse-ld=lld ${gcc_dir:+-C link-arg=-B$gcc_dir} -C link-arg=-L$SYSROOT/usr/lib -C link-arg=-L$SYSROOT/lib -C link-arg=-Wl,-rpath-link,$SYSROOT/usr/lib -C link-arg=-Wl,--unresolved-symbols=ignore-in-object-files"
  export CARGO_TARGET_DIR=$RUST_TARGET_DIR
}

stage_rust() {
  log "交叉编译 Rust compositor"
  rust_cross_env
  cd "$DENIAL_ROOT/compositor"
  cargo build --release --target "$TARGET_TRIPLE" --features flutter \
    --bin deniald --bin denialctl
  cargo build --release --target "$TARGET_TRIPLE" -p denial-portal
}

# 设置/Welcome（GPUI）、Polkit agent 与插件管理器命令是 denial-apps 中
# Settings 的同一个 Cargo 工作区，不属于 compositor 工作区，需要单独拉取
# 源码并用同一套交叉环境、一次 cargo 编译出三个程序。
stage_settings() {
  log "交叉编译 Settings / Polkit / 插件管理器（denial-apps GPUI）"
  rust_cross_env
  local src toolchain rel
  src=$("$DENIAL_ROOT/tools/denial-settings" source)
  # 上游插件管理器只认 linux-x64/linux-arm64 套件平台，loong64 构建时套用本地补丁
  if ! git -C "$src/denial-apps" apply --reverse --check \
      "$DENIAL_ROOT/contrib/loong64/denial-apps-loong64.patch" >/dev/null 2>&1; then
    git -C "$src/denial-apps" apply "$DENIAL_ROOT/contrib/loong64/denial-apps-loong64.patch"
  fi
  toolchain=$(sed -n 's/^channel = "\(.*\)"$/\1/p' "$DENIAL_ROOT/rust-toolchain.toml")
  [ -n "$toolchain" ] || die "rust-toolchain.toml 未指定 channel"
  ( cd "$src/denial-apps/apps/settings" && \
    RUSTUP_TOOLCHAIN="$toolchain" CARGO_TARGET_DIR="$WORK/rust-settings" \
      cargo build --release --locked --target "$TARGET_TRIPLE" -j"$JOBS" \
        -p settings -p polkit -p denial-plugins )
  rel=$WORK/rust-settings/$TARGET_TRIPLE/release
  for b in settings polkit denial-plugins; do
    [ -x "$rel/$b" ] || die "denial-apps 构建缺少 $rel/$b"
  done
}


# 组装设备端插件构建套件：目标架构的 Flutter SDK、引擎编译器与 Dart SDK。
# 安装后 denial-plugins 可在设备上编译并应用第三方插件。
stage_kit() {
  log "组装插件构建套件 (plugin-build-kit)"
  local t=$TARGET_OUT
  local host_dartvm=$HOST_OUT/dartvm
  local host_dart=$FLUTTER/bin/cache/dart-sdk/bin/dart
  [ -x "$host_dartvm" ] || die "缺少宿主 dartvm: $host_dartvm（先运行 tool）"
  [ -x "$host_dart" ] || die "缺少宿主 dart: $host_dart（先运行 tool）"
  for f in gen_snapshot font-subset impellerc icudtl.dat; do
    [ -e "$t/$f" ] || die "缺少 $t/$f（先运行 engine）"
  done
  [ -d "$t/dart-sdk/lib/core" ] || die "缺少目标 dart-sdk（先运行 engine）"

  # 交叉构建出的 bin/dart 启动器不可用（undefined symbol: main），设备端
  # 用 dartvm + 包装脚本代替；只保留运行插件构建所需的文件。
  [ ! -e "$DART_SDK_OUT" ] || mv -- "$DART_SDK_OUT" "$DART_SDK_OUT.old.$$"
  mkdir -p "$DART_SDK_OUT/bin/snapshots"
  cp -a --no-preserve=timestamps "$t/dart-sdk/lib" "$DART_SDK_OUT/lib"
  install -m755 "$t/dart-sdk/bin/dartvm" "$DART_SDK_OUT/bin/dartvm"
  install -m755 "$t/dart-sdk/bin/dartaotruntime" "$DART_SDK_OUT/bin/dartaotruntime"
  install -m755 "$t/dart-sdk/bin/snapshots/frontend_server_aot.dart.snapshot" \
    "$DART_SDK_OUT/bin/snapshots/"
  # dartdev 提供 pub 等子命令；插件构建在设备上要 `pub get`
  [ -f "$t/dart-sdk/bin/snapshots/dartdev_aot.dart.snapshot" ] || \
    die "缺少 dartdev 快照: $t/dart-sdk/bin/snapshots/dartdev_aot.dart.snapshot（先运行 engine）"
  install -m755 "$t/dart-sdk/bin/snapshots/dartdev_aot.dart.snapshot" \
    "$DART_SDK_OUT/bin/snapshots/"
  install -m644 "$t/dart-sdk/version" "$DART_SDK_OUT/version"
  # PATH 上的 dart 是指向本脚本的符号链接；子命令交给 dartdev，脚本/选项交给 dartvm
  cat > "$DART_SDK_OUT/bin/dart" <<'SH'
#!/bin/sh
root=$(dirname "$(dirname "$(readlink -f "$0")")")
case "$1" in
  pub|create|compile|doc|fix|format|analyze|run|test|build|serve|devtools|install|upgrade|downgrade)
    exec "$root/bin/dartaotruntime" "$root/bin/snapshots/dartdev_aot.dart.snapshot" "$@" ;;
esac
exec "$root/bin/dartvm" "$@"
SH
  chmod 755 "$DART_SDK_OUT/bin/dart"

  [ ! -e "$KIT_OUT" ] || mv -- "$KIT_OUT" "$KIT_OUT.old.$$"
  python3 "$DENIAL_ROOT/contrib/loong64/prepare-plugin-kit" \
    --denial-root "$DENIAL_ROOT" \
    --flutter-root "$FLUTTER" \
    --engine-root "$ENGINE_SRC/flutter" \
    --engine-target denial_linux_loong64_release \
    --host-dartvm "$host_dartvm" \
    --dart "$host_dart" \
    --output "$KIT_OUT"
}

stage_payload() {
  log "组装 payload"
  local rel=$RUST_TARGET_DIR/$TARGET_TRIPLE/release
  [ ! -e "$PAYLOAD" ] || mv -- "$PAYLOAD" "$PAYLOAD.old.$$"
  mkdir -p "$PAYLOAD/bin" "$PAYLOAD/bundle/lib" "$PAYLOAD/bundle/data/flutter_assets"
  install -m755 "$rel/deniald" "$rel/denialctl" "$rel/denial-portal" "$PAYLOAD/bin/"
  install -m755 "$TARGET_OUT/libflutter_engine.so" "$PAYLOAD/bundle/lib/"
  [ -f "$SHELL_OUT/lib/libapp.so" ] && install -m755 "$SHELL_OUT/lib/libapp.so" "$PAYLOAD/bundle/lib/"
  install -m644 "$ENGINE_SRC/flutter/third_party/icu/flutter/icudtl.dat" "$PAYLOAD/bundle/data/"
  cp -a --no-preserve=timestamps "$SHELL_OUT/flutter_assets/." "$PAYLOAD/bundle/data/flutter_assets/"
  install -m644 "$DENIAL_ROOT/packaging/arch/outputs.conf" "$PAYLOAD/outputs.conf"
  [ -x "$TARGET_OUT/dartaotruntime" ] && \
    install -m755 "$TARGET_OUT/dartaotruntime" "$PAYLOAD/bin/"
  # ICU 运行库必须自带：dartaotruntime 依赖 sysroot 里的 ICU 80，而引擎 .so 依赖
  # 它构建时链接的 ICU 版本（sysroot 可为 76/78/80），宿主/目标系统都不保证有。
  for f in libicuuc.so.80.0.1 libicui18n.so.80.0.1 libicudata.so.80.0.1; do
    [ -f "$SYSROOT/usr/lib/$f" ] && install -m755 "$SYSROOT/usr/lib/$f" "$PAYLOAD/bundle/lib/"
  done
  local engine_so=$PAYLOAD/bundle/lib/libflutter_engine.so
  local needed
  needed=$(readelf -d "$engine_so" \
    | sed -n 's/.*(NEEDED).*\[\(libicu[^]]*\)\]/\1/p')
  for f in $needed; do
    [ -f "$SYSROOT/usr/lib/$f" ] || die "sysroot 缺少引擎所需的 $f"
    install -m755 "$SYSROOT/usr/lib/$f" "$PAYLOAD/bundle/lib/"
  done

  # Settings / Welcome、Polkit agent 与插件管理器命令：denial-apps 中
  # Settings 的同一 Cargo 工作区（先运行 settings 阶段）
  local apps=$WORK/rust-settings/$TARGET_TRIPLE/release
  for b in settings polkit denial-plugins; do
    [ -x "$apps/$b" ] || die "缺少 $apps/$b（先运行 settings 阶段）"
  done
  install -Dm755 "$apps/settings" "$PAYLOAD/lib/denial-apps/settings"
  ln -sfn ../lib/denial-apps/settings "$PAYLOAD/bin/denial-settings"
  install -Dm755 "$apps/polkit" "$PAYLOAD/lib/denial-apps/polkit"
  ln -sfn ../lib/denial-apps/polkit "$PAYLOAD/bin/denial-polkit-agent"
  install -Dm644 "$DENIAL_ROOT/packaging/denial-polkit-agent.service" \
    "$PAYLOAD/lib/systemd/user/denial-polkit-agent.service"
  for entry in org.denialwm.Settings org.denialwm.Welcome; do
    install -Dm644 "$DENIAL_ROOT/settings/$entry.desktop" \
      "$PAYLOAD/share/applications/$entry.desktop"
  done
  install -Dm755 "$apps/denial-plugins" "$PAYLOAD/bin/denial-plugins"
  printf '%s\n' '{"schema":1,"buildKit":"../lib/denial/plugin-build-kit","denialctl":"denialctl"}' \
    > "$PAYLOAD/bin/denial-plugins.installation.json"
  chmod 644 "$PAYLOAD/bin/denial-plugins.installation.json"

  # 插件构建套件与设备端 Dart SDK（apply 时由插件管理器使用）
  if [ -d "$KIT_OUT" ]; then
    install -d "$PAYLOAD/lib/denial"
    cp -a --no-preserve=timestamps "$KIT_OUT" "$PAYLOAD/lib/denial/plugin-build-kit"
    chmod -R u=rwX,go=rX "$PAYLOAD/lib/denial/plugin-build-kit"
    install -Dm644 "$KIT_OUT/runtime/.denial-ui-source.json" \
      "$PAYLOAD/lib/denial/flutter/.denial-ui-source.json"
  fi
  if [ -d "$DART_SDK_OUT" ]; then
    cp -a --no-preserve=timestamps "$DART_SDK_OUT" "$PAYLOAD/lib/denial/flutter/dart-sdk"
    chmod -R u=rwX,go=rX "$PAYLOAD/lib/denial/flutter/dart-sdk"
    ln -sfn ../lib/denial/flutter/dart-sdk/bin/dart "$PAYLOAD/bin/dart"
  fi
  ( cd "$PAYLOAD" && find bin bundle lib -type f -print0 2>/dev/null \
      | sort -z | xargs -0 sha256sum > SHA256SUMS )
  tar -C "$WORK" -czf "$WORK/denial-linux-loong64.tar.gz" payload
  file "$PAYLOAD"/bin/* "$PAYLOAD"/bundle/lib/*
  echo "归档: $WORK/denial-linux-loong64.tar.gz"
}

for s in "$@"; do
  case "$s" in
    env) stage_env ;;
    bundle) stage_bundle ;;
    engine)
      [ -z "$ENGINE_BUNDLE" ] || \
        die "ENGINE_BUNDLE 已设置，跳过引擎编译；如需重建请先 unset ENGINE_BUNDLE"
      stage_engine ;;
    tool) stage_tool ;;
    shell) stage_shell ;;
    rust) stage_rust ;;
    settings) stage_settings ;;
    kit) stage_kit ;;
    payload) stage_payload ;;
    all)
      if [ -n "$ENGINE_BUNDLE" ]; then
        stage_env; stage_bundle; stage_tool; stage_shell; stage_rust; \
          stage_settings; stage_kit; stage_payload
      else
        stage_env; stage_engine; stage_tool; stage_shell; stage_rust; \
          stage_settings; stage_kit; stage_payload
      fi ;;
    *) die "未知 stage: $s" ;;
  esac
done
