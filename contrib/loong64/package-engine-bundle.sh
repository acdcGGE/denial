#!/usr/bin/env bash
# 把已完成的 loongarch64 交叉构建打包成可复用的引擎产物。
#
# 产物布局与 build.sh 的 WORK 相同，便于 GitHub Actions 直接解包：
#   checkout/    Flutter 检出（含 bin/cache 与 .git）
#   checkout/engine/src/flutter/out/denial_linux_loong64_release/
#                目标端引擎、Dart SDK、编译器与目标产物（去掉 obj 等中间件）
#   host-build/out/denial_host_release/
#                宿主工具（dartvm、gen_snapshot、impellerc、patched SDK 等）
#   sysroot/     loongarch64 sysroot（可用 --without-sysroot 省略）
#   icu80/       ICU 80 运行库（sysroot 缺失时由 build.sh 自动装入）
#   meta.json    版本与校验信息
#
# 用法:
#   ./contrib/loong64/package-engine-bundle.sh [--without-sysroot] [--output PATH]
#
# 可覆盖:
#   WORK     构建根目录（默认 ~/loong64-build/denial-main-build）
#   FLUTTER  Flutter 检出（默认 $WORK/checkout）
#   SYSROOT  loongarch64 sysroot（默认 $WORK/sysroot）
set -euo pipefail

DENIAL_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
WORK=${WORK:-$HOME/loong64-build/denial-main-build}
FLUTTER=${FLUTTER:-$WORK/checkout}
SYSROOT=${SYSROOT:-$WORK/sysroot}
ENGINE_TARGET=denial_linux_loong64_release
HOST_TARGET=denial_host_release
TARGET_OUT=$FLUTTER/engine/src/flutter/out/$ENGINE_TARGET
HOST_OUT=$WORK/host-build/out/$HOST_TARGET
ICU80=$WORK/icu80
INCLUDE_SYSROOT=1
OUT=''
STAGE=''

log() { printf '\n=== %s ===\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
cleanup() { [ -z "$STAGE" ] || rm -rf --one-file-system -- "$STAGE"; }
trap cleanup EXIT

usage() {
  sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'
}

while (($#)); do
  case "$1" in
    --without-sysroot) INCLUDE_SYSROOT=0 ;;
    --output)
      (($# >= 2)) || die "--output 需要路径"
      OUT=$2
      shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "未知参数: $1" ;;
  esac
  shift
done

[ -d "$FLUTTER" ] || die "缺少 Flutter 检出: $FLUTTER"
[ -d "$TARGET_OUT" ] || die "缺少目标产物: $TARGET_OUT"
[ -d "$HOST_OUT" ] || die "缺少宿主产物: $HOST_OUT"
[ "$(cd "$FLUTTER" && pwd -P)" != "$(cd "$WORK" && pwd -P)" ] || \
  die "FLUTTER 与 WORK 不能相同"

for f in libflutter_engine.so libflutter_linux_gtk.so dartvm dartaotruntime \
         gen_snapshot font-subset impellerc icudtl.dat; do
  [ -e "$TARGET_OUT/$f" ] || die "缺少目标产物: $TARGET_OUT/$f"
done
[ -d "$TARGET_OUT/flutter_patched_sdk" ] || die "缺少 flutter_patched_sdk"
[ -d "$TARGET_OUT/flutter_linux" ] || die "缺少 flutter_linux 头文件"
[ -d "$TARGET_OUT/gen/dart-pkg/sky_engine" ] || die "缺少 gen/dart-pkg/sky_engine"
# Flutter 3.50 起 font-subset 不再依赖 const_finder 快照，缺失不再视为错误
[ -f "$TARGET_OUT/gen/const_finder.dart.snapshot" ] || \
  printf '注意: 检出中没有 gen/const_finder.dart.snapshot（3.50 起不再需要）\n'
[ -f "$TARGET_OUT/dart-sdk/lib/core/core.dart" ] || die "缺少目标 Dart SDK"
[ -x "$HOST_OUT/dartvm" ] || die "缺少宿主 dartvm"
[ -x "$HOST_OUT/gen_snapshot_product_linux_loong64" ] || \
  die "缺少宿主交叉 gen_snapshot"
[ -f "$HOST_OUT/libflutter_linux_gtk.so" ] || die "缺少宿主 libflutter_linux_gtk.so"
[ -f "$HOST_OUT/flutter_patched_sdk/platform_strong.dill" ] || \
  die "缺少宿主 platform_strong.dill"

ENGINE_REV=$(tr -d '[:space:]' < "$FLUTTER/bin/internal/engine.version")
[ -n "$ENGINE_REV" ] || die "无法读取引擎版本: $FLUTTER/bin/internal/engine.version"
FLUTTER_REV=$(git -C "$FLUTTER" rev-parse HEAD 2>/dev/null || true)
[ -n "$FLUTTER_REV" ] || FLUTTER_REV=unknown
ENGINE_SHA=$(sha256sum "$TARGET_OUT/libflutter_engine.so" | awk '{print $1}')
# 发布 tag/资产名以 lock 的 engine_revision 为准：它由 denial 仓库直接可读，
# 而 checkout 的 bin/internal/engine.version 是上游引擎修订，二者不是同一个值。
LOCK=$DENIAL_ROOT/prebuilt/flutter-engine/loong64-SOURCE_LOCK.json
LOCK_ENGINE_REV=''
if [ -f "$LOCK" ]; then
  LOCK_ENGINE_REV=$(python3 -c \
    'import json,sys; print(json.load(open(sys.argv[1]))["flutter"]["engine_revision"])' \
    "$LOCK")
  lock_flutter=$(python3 -c \
    'import json,sys; print(json.load(open(sys.argv[1]))["flutter"]["revision"])' \
    "$LOCK")
  [ "$FLUTTER_REV" = "$lock_flutter" ] || \
    die "Flutter 检出 $FLUTTER_REV 与 lock 中的 $lock_flutter 不一致"
  args_rev=$(sed -n 's/^engine_version = "\(.*\)"$/\1/p' "$TARGET_OUT/args.gn")
  [ -z "$args_rev" ] || [ "$args_rev" = "$LOCK_ENGINE_REV" ] || \
    die "args.gn 的 engine_version $args_rev 与 lock 中的 $LOCK_ENGINE_REV 不一致"
fi
BUNDLE_REV=${LOCK_ENGINE_REV:-$ENGINE_REV}
OUT=${OUT:-$WORK/denial-loong64-engine-$BUNDLE_REV.tar.zst}

STAGE=$(mktemp -d -- "$WORK/.engine-bundle.XXXXXX")
mkdir -p "$STAGE/checkout/engine/src/flutter/out/$ENGINE_TARGET" \
         "$STAGE/host-build/out/$HOST_TARGET" \
         "$STAGE/sysroot" "$STAGE/icu80/lib"

log "复制 Flutter 检出（去掉引擎构建树）"
# .git 保留：flutter 工具用 git rev-parse/describe 判断版本与工具快照。
tar -C "$FLUTTER" -cf - \
  --exclude=./engine/src/flutter/out \
  --exclude=./engine/src/flutter/third_party \
  --exclude=./dev \
  --exclude=./examples \
  --exclude=./docs \
  . | tar -C "$STAGE/checkout" -xf -

# build.sh 的 kit/payload 只用到 ICU 数据与 ICU 头文件，按需补回。
mkdir -p "$STAGE/checkout/engine/src/flutter/third_party/icu/flutter" \
         "$STAGE/checkout/engine/src/flutter/third_party/icu/source/common"
cp -a "$FLUTTER/engine/src/flutter/third_party/icu/flutter/icudtl.dat" \
  "$STAGE/checkout/engine/src/flutter/third_party/icu/flutter/"
cp -a "$FLUTTER/engine/src/flutter/third_party/icu/source/common/unicode" \
  "$STAGE/checkout/engine/src/flutter/third_party/icu/source/common/"

log "复制目标端引擎产物"
tar -C "$TARGET_OUT" -cf - \
  --exclude=./obj \
  --exclude=./clang_x64 \
  --exclude=./exe.unstripped \
  --exclude=./lib.unstripped \
  --exclude=./.ninja_deps \
  --exclude=./.ninja_log \
  --exclude=./build.ninja \
  --exclude=./build.ninja.d \
  --exclude=./toolchain.ninja \
  . | tar -C "$STAGE/checkout/engine/src/flutter/out/$ENGINE_TARGET" -xf -

log "复制宿主工具"
tar -C "$HOST_OUT" -cf - \
  --exclude=./obj \
  --exclude=./exe.unstripped \
  --exclude=./lib.unstripped \
  --exclude=./.ninja_deps \
  --exclude=./.ninja_log \
  --exclude=./build.ninja \
  --exclude=./build.ninja.d \
  --exclude=./toolchain.ninja \
  --exclude=./dart-sdk/bin/resources \
  --exclude=./dart-sdk/bin/utils \
  . | tar -C "$STAGE/host-build/out/$HOST_TARGET" -xf -

if [ "$INCLUDE_SYSROOT" = 1 ]; then
  [ -d "$SYSROOT/usr/lib" ] || die "sysroot 不存在: $SYSROOT（或使用 --without-sysroot）"
  log "复制 sysroot（去掉文档与翻译）"
  # 部分 rootfs 文件（如 setuid 的 dbus-daemon-launch-helper）对普通用户不可读；
  # 交叉构建用不到它们，跳过而不是中断打包。
  tar -C "$SYSROOT" -cf - --ignore-failed-read \
    --exclude=./usr/share/doc \
    --exclude=./usr/share/man \
    --exclude=./usr/share/locale \
    . | tar -C "$STAGE/sysroot" -xf -
else
  log "按请求省略 sysroot"
fi

# sysroot 里的绝对符号链接在换目录后可能指向构建机路径；能映射回包内的
# 改成相对链接，ICU 头文件的构建机路径改指向包内副本。
python3 - "$STAGE/sysroot" "$SYSROOT" "$STAGE" <<'PY'
import os
import sys

root, original, stage = map(os.path.realpath, sys.argv[1:4])
for directory, _, files in os.walk(root):
    for name in files + [d for d in os.listdir(directory)
                         if os.path.islink(os.path.join(directory, d))]:
        link = os.path.join(directory, name)
        if not os.path.islink(link):
            continue
        target = os.readlink(link)
        if not target.startswith('/'):
            continue
        mapped = original + target
        if os.path.exists(mapped) or os.path.islink(mapped):
            destination = os.path.join(root, os.path.relpath(mapped, original))
        elif target.endswith('/icu/source/common/unicode'):
            destination = os.path.join(
                stage, 'checkout/engine/src/flutter/third_party/icu/source/common/unicode')
        else:
            continue
        os.unlink(link)
        os.symlink(os.path.relpath(destination, os.path.dirname(link)), link)
PY

# ICU 80 运行库独立于 sysroot 保留一份，供 --without-sysroot 时使用。
for f in libicuuc.so.80.0.1 libicui18n.so.80.0.1 libicudata.so.80.0.1; do
  if [ -f "$ICU80/target/lib/$f" ]; then
    cp -a "$ICU80/target/lib/$f" "$STAGE/icu80/lib/"
  elif [ -f "$ICU80/target/stubdata/$f" ]; then
    cp -a "$ICU80/target/stubdata/$f" "$STAGE/icu80/lib/"
  elif [ -f "$SYSROOT/usr/lib/$f" ]; then
    cp -a "$SYSROOT/usr/lib/$f" "$STAGE/icu80/lib/"
  fi
done
[ -f "$STAGE/icu80/lib/libicuuc.so.80.0.1" ] || \
  die "缺少 ICU 80 库（先运行 build.sh engine）"

python3 - "$STAGE/meta.json" "$ENGINE_REV" "$FLUTTER_REV" "$ENGINE_SHA" \
  "$INCLUDE_SYSROOT" "$ENGINE_TARGET" "$HOST_TARGET" "$DENIAL_ROOT" \
  "$BUNDLE_REV" <<'PY'
import hashlib
import json
import os
import sys

(destination, engine_rev, flutter_rev, engine_sha, sysroot, target, host,
 root, bundle_rev) = sys.argv[1:10]
lock = os.path.join(root, 'prebuilt/flutter-engine/loong64-SOURCE_LOCK.json')
lock_sha = ''
if os.path.isfile(lock):
    with open(lock, 'rb') as stream:
        lock_sha = hashlib.file_digest(stream, 'sha256').hexdigest()
meta = {
    'schema': 1,
    'architecture': 'loongarch64',
    'bundle_revision': bundle_rev,
    'engine_revision': engine_rev,
    'flutter_revision': flutter_rev,
    'engine_sha256': engine_sha,
    'engine_target': target,
    'host_target': host,
    'sysroot': sysroot == '1',
    'source_lock_sha256': lock_sha,
}
with open(destination, 'w') as stream:
    json.dump(meta, stream, indent=2)
    stream.write('\n')
PY

log "打包引擎产物"
mkdir -p "$(dirname "$OUT")"
tar -C "$STAGE" --sort=name --owner=0 --group=0 --numeric-owner \
  -I 'zstd -T0 -10' -cf "$OUT" .
sha256sum "$OUT" | sed "s|$OUT|$(basename "$OUT")|" > "$OUT.sha256"

log "完成"
ls -lh "$OUT" "$OUT.sha256"
cat "$STAGE/meta.json"
