#!/usr/bin/env bash

# Canonical architecture mapping shared by Denial's build tools. The build
# machine's architecture comes from uname(1). The target is the build machine
# unless DENIAL_TARGET_ARCH names another one: then the build is a cross build.
# The cross builds are x86_64 to aarch64 and x86_64 to loongarch64.

denial_arch_normalize() {
  case "${1:-}" in
    x86_64 | amd64 | x64)
      printf '%s\n' x86_64
      ;;
    aarch64 | arm64)
      printf '%s\n' aarch64
      ;;
    loongarch64 | loong64)
      printf '%s\n' loongarch64
      ;;
    *)
      printf 'unsupported build architecture: %s (expected x86_64, aarch64 or loongarch64)\n' \
        "${1:-<empty>}" >&2
      return 1
      ;;
  esac
}

denial_flutter_arch() {
  case "$1" in
    x86_64) printf '%s\n' x64 ;;
    aarch64) printf '%s\n' arm64 ;;
    loongarch64) printf '%s\n' loong64 ;;
  esac
}

# Debian names the architecture loong64; RPM and Pacman use loongarch64.
denial_deb_arch() {
  case "${1:-}" in
    x86_64) printf '%s\n' amd64 ;;
    aarch64) printf '%s\n' arm64 ;;
    loongarch64) printf '%s\n' loong64 ;;
    *)
      printf 'unsupported Debian architecture: %s\n' "${1:-<empty>}" >&2
      return 1
      ;;
  esac
}

denial_rpm_arch() {
  case "${1:-}" in
    x86_64) printf '%s\n' x86_64 ;;
    aarch64) printf '%s\n' aarch64 ;;
    loongarch64) printf '%s\n' loongarch64 ;;
    *)
      printf 'unsupported RPM architecture: %s\n' "${1:-<empty>}" >&2
      return 1
      ;;
  esac
}

# loongarch64's engine comes from its own fork, pinned by its own source lock.
denial_engine_source_lock() {
  case "${1:-}" in
    x86_64 | aarch64) printf '%s\n' SOURCE_LOCK.json ;;
    loongarch64) printf '%s\n' loong64-SOURCE_LOCK.json ;;
    *)
      printf 'unsupported engine architecture: %s\n' "${1:-<empty>}" >&2
      return 1
      ;;
  esac
}

# The root a cross build links against, from the architecture's variable.
denial_cross_sysroot() {
  case "${1:-}" in
    aarch64) printf '%s\n' "${DENIAL_ARM64_SYSROOT:-}" ;;
    loongarch64) printf '%s\n' "${DENIAL_LOONG64_SYSROOT:-}" ;;
  esac
}

# The package formats one branch-validation candidate carries.
denial_package_formats() {
  case "${2:-}:${1:-}" in
    dev:*)
      printf '%s\n' arch
      ;;
    main:x86_64)
      printf '%s\n' arch,deb,rpm,apk
      ;;
    main:aarch64 | main:loongarch64)
      printf '%s\n' arch,deb,rpm
      ;;
    *)
      printf 'unsupported candidate: %s on %s\n' \
        "${1:-<empty>}" "${2:-<empty>}" >&2
      return 1
      ;;
  esac
}

denial_arch_configure() {
  local detected="${1:-${DENIAL_TARGET_ARCH:-}}"
  local host="${2:-}"

  if [[ -z "$host" ]]; then
    host="$(uname -m)"
  fi
  DENIAL_HOST_ARCH="$(denial_arch_normalize "$host")" || return
  if [[ -z "$detected" ]]; then
    detected="$DENIAL_HOST_ARCH"
  fi
  DENIAL_ARCH="$(denial_arch_normalize "$detected")" || return

  DENIAL_CROSS=0
  DENIAL_RUST_TARGET=''
  if [[ "$DENIAL_ARCH" != "$DENIAL_HOST_ARCH" ]]; then
    case "$DENIAL_HOST_ARCH:$DENIAL_ARCH" in
      x86_64:aarch64)
        DENIAL_RUST_TARGET=aarch64-unknown-linux-gnu
        ;;
      x86_64:loongarch64)
        DENIAL_RUST_TARGET=loongarch64-unknown-linux-gnu
        ;;
      *)
        printf 'unsupported cross build: %s to %s (only x86_64 to aarch64 or loongarch64)\n' \
          "$DENIAL_HOST_ARCH" "$DENIAL_ARCH" >&2
        return 1
        ;;
    esac
    DENIAL_CROSS=1
  fi

  DENIAL_FLUTTER_ARCH="$(denial_flutter_arch "$DENIAL_ARCH")"
  DENIAL_HOST_FLUTTER_ARCH="$(denial_flutter_arch "$DENIAL_HOST_ARCH")"
  DENIAL_FLUTTER_PLATFORM="linux-$DENIAL_FLUTTER_ARCH"
  DENIAL_HOST_FLUTTER_PLATFORM="linux-$DENIAL_HOST_FLUTTER_ARCH"

  export \
    DENIAL_ARCH \
    DENIAL_CROSS \
    DENIAL_FLUTTER_ARCH \
    DENIAL_FLUTTER_PLATFORM \
    DENIAL_HOST_ARCH \
    DENIAL_HOST_FLUTTER_ARCH \
    DENIAL_HOST_FLUTTER_PLATFORM \
    DENIAL_RUST_TARGET
}

# Engine output directories. A cross build compiles the target engine in its
# own directory, beside the build machine's.
denial_flutter_engine_target() {
  local mode="${1:-}"

  case "$mode" in
    debug | profile | release | jit_release) ;;
    *)
      printf 'unsupported Flutter engine mode: %s\n' "${mode:-<empty>}" >&2
      return 1
      ;;
  esac
  [[ -n "${DENIAL_FLUTTER_ARCH:-}" ]] \
    || { printf 'build architecture is not configured\n' >&2; return 1; }

  if ((DENIAL_CROSS)); then
    printf 'denial_linux_%s_%s\n' "$DENIAL_FLUTTER_ARCH" "$mode"
  elif [[ "$DENIAL_FLUTTER_ARCH" == x64 ]]; then
    printf 'denial_host_%s\n' "$mode"
  else
    printf 'denial_host_%s_%s\n' "$mode" "$DENIAL_FLUTTER_ARCH"
  fi
}

# The build machine's engine output, which runs the Dart and asset compilers.
denial_flutter_host_engine_target() {
  local mode="${1:-}"

  if ((DENIAL_CROSS)); then
    printf 'denial_host_%s\n' "$mode"
  else
    denial_flutter_engine_target "$mode"
  fi
}

# Prints optional LLVM PGO rustflags controlled by DENIAL_PGO_GENERATE or
# DENIAL_PGO_USE. Fails if both are set simultaneously.
denial_rust_pgo_flags() {
  local pgo_gen="${DENIAL_PGO_GENERATE:-}"
  local pgo_use="${DENIAL_PGO_USE:-}"

  if [[ -n "$pgo_gen" && -n "$pgo_use" ]]; then
    printf 'DENIAL_PGO_GENERATE and DENIAL_PGO_USE cannot both be set\n' >&2
    return 1
  fi
  if [[ -n "$pgo_gen" ]]; then
    printf -- '-C profile-generate=%s\n' "$pgo_gen"
  elif [[ -n "$pgo_use" ]]; then
    printf -- '-C profile-use=%s\n' "$pgo_use"
  fi
}

# Appends one whitespace-separated flag group to a variable if not already present.
denial_append_rustflags_var() {
  local var_name="$1"
  local extra="$2"
  local current="${!var_name:-}"

  [[ -n "$extra" ]] || return 0
  case " $current " in
    *" $extra "*) return 0 ;;
  esac
  if [[ -n "$current" ]]; then
    printf -v "$var_name" '%s %s' "$current" "$extra"
  else
    printf -v "$var_name" '%s' "$extra"
  fi
  export "${var_name?}"
}

# Every build but a release candidate is a development build: it skips
# whole-program optimization, keeps Cargo's incremental state, and splits
# each crate in 8 codegen units. DENIAL_RUST_PROFILE=release, set by main's
# branch validation, keeps the release profile Cargo.toml defines (thin LTO,
# one unit) and builds from scratch.
denial_rust_profile_configure() {
  local pgo_flags

  case "${DENIAL_RUST_PROFILE:-development}" in
    development)
      export CARGO_PROFILE_RELEASE_LTO=false
      export CARGO_PROFILE_RELEASE_CODEGEN_UNITS=8
      export CARGO_PROFILE_RELEASE_INCREMENTAL=true
      ;;
    release)
      unset CARGO_PROFILE_RELEASE_LTO CARGO_PROFILE_RELEASE_CODEGEN_UNITS
      export CARGO_PROFILE_RELEASE_INCREMENTAL=false CARGO_INCREMENTAL=0
      ;;
    *)
      printf 'DENIAL_RUST_PROFILE must be development or release, got: %s\n' \
        "$DENIAL_RUST_PROFILE" >&2
      return 1
      ;;
  esac

  pgo_flags="$(denial_rust_pgo_flags)" || return
  if ! ((DENIAL_CROSS)); then
    if [[ "${DENIAL_ARCH:-}" == aarch64 ]]; then
      if [[ -n "${DENIAL_AARCH64_RUSTFLAGS:-}" ]]; then
        denial_append_rustflags_var RUSTFLAGS "$DENIAL_AARCH64_RUSTFLAGS"
      fi
    fi
    if [[ -n "$pgo_flags" ]]; then
      denial_append_rustflags_var RUSTFLAGS "$pgo_flags"
    fi
  fi
}

# Points Cargo, cc and pkg-config at the cross compiler and the target root
# in DENIAL_ARM64_SYSROOT (aarch64) or DENIAL_LOONG64_SYSROOT (loongarch64).
# A native build changes nothing.
denial_cross_configure_rust() {
  ((DENIAL_CROSS)) || return 0

  case "$DENIAL_ARCH" in
    aarch64) denial_cross_configure_rust_aarch64 ;;
    loongarch64) denial_cross_configure_rust_loongarch64 ;;
    *)
      printf 'unsupported cross target: %s\n' "$DENIAL_ARCH" >&2
      return 1
      ;;
  esac
}

denial_cross_configure_rust_aarch64() {
  local sysroot="${DENIAL_ARM64_SYSROOT:-}"
  local pgo_flags
  local rustflags

  [[ -n "$sysroot" && -d "$sysroot/usr/lib/pkgconfig" ]] || {
    printf 'DENIAL_ARM64_SYSROOT must name an Arch Linux ARM root: %s\n' \
      "${sysroot:-<unset>}" >&2
    return 1
  }
  command -v aarch64-linux-gnu-gcc >/dev/null 2>&1 || {
    printf 'missing cross compiler: aarch64-linux-gnu-gcc\n' >&2
    return 1
  }
  pgo_flags="$(denial_rust_pgo_flags)" || return
  export PKG_CONFIG_ALLOW_CROSS=1
  export PKG_CONFIG_SYSROOT_DIR="$sysroot"
  export PKG_CONFIG_LIBDIR="$sysroot/usr/lib/pkgconfig:$sysroot/usr/share/pkgconfig"
  export CC_aarch64_unknown_linux_gnu=aarch64-linux-gnu-gcc
  export CXX_aarch64_unknown_linux_gnu=aarch64-linux-gnu-g++
  export AR_aarch64_unknown_linux_gnu=aarch64-linux-gnu-ar
  export CFLAGS_aarch64_unknown_linux_gnu="--sysroot=$sysroot"
  export CXXFLAGS_aarch64_unknown_linux_gnu="--sysroot=$sysroot"
  export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_GNU_LINKER=aarch64-linux-gnu-gcc
  # The root's own library directory goes first: the cross compiler's built-in
  # one holds linker scripts that name the build machine's /lib. The link
  # uses LLVM's lld, as native x86_64 Rust links by default: GNU ld links
  # deniald on one thread. No target features: one package serves every phone,
  # ARMv8.0 ones (SM6225, SDM660) included, and Rust's atomics already pick
  # LSE at run time where the CPU has it.
  rustflags="-C link-arg=-fuse-ld=lld -C link-arg=--sysroot=$sysroot -C link-arg=-L$sysroot/usr/lib -C link-arg=-Wl,-rpath-link,$sysroot/usr/lib"
  if [[ -n "${DENIAL_AARCH64_RUSTFLAGS:-}" ]]; then
    rustflags+=" $DENIAL_AARCH64_RUSTFLAGS"
  fi
  if [[ -n "$pgo_flags" ]]; then
    rustflags+=" $pgo_flags"
  fi
  export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_GNU_RUSTFLAGS="$rustflags"
}

# loongarch64 has no GNU cross compiler in the distributions Denial builds
# on: clang and lld target it directly, with the root's libraries first.
denial_cross_configure_rust_loongarch64() {
  local sysroot="${DENIAL_LOONG64_SYSROOT:-}"
  local tool

  [[ -n "$sysroot" && -d "$sysroot/usr/lib/pkgconfig" ]] || {
    printf 'DENIAL_LOONG64_SYSROOT must name a loongarch64 root: %s\n' \
      "${sysroot:-<unset>}" >&2
    return 1
  }
  for tool in clang clang++ llvm-ar; do
    command -v "$tool" >/dev/null 2>&1 || {
      printf 'missing cross compiler: %s\n' "$tool" >&2
      return 1
    }
  done
  export PKG_CONFIG_ALLOW_CROSS=1
  export PKG_CONFIG_SYSROOT_DIR="$sysroot"
  export PKG_CONFIG_LIBDIR="$sysroot/usr/lib/pkgconfig:$sysroot/usr/lib/loongarch64-linux-gnu/pkgconfig:$sysroot/usr/share/pkgconfig"
  export CC_loongarch64_unknown_linux_gnu="clang --target=loongarch64-linux-gnu --sysroot=$sysroot"
  export CXX_loongarch64_unknown_linux_gnu="clang++ --target=loongarch64-linux-gnu --sysroot=$sysroot"
  export AR_loongarch64_unknown_linux_gnu=llvm-ar
  export CFLAGS_loongarch64_unknown_linux_gnu="--target=loongarch64-linux-gnu --sysroot=$sysroot"
  export CXXFLAGS_loongarch64_unknown_linux_gnu="--target=loongarch64-linux-gnu --sysroot=$sysroot"
  export CARGO_TARGET_LOONGARCH64_UNKNOWN_LINUX_GNU_LINKER=clang++
  # __tls_get_addr comes only from the target's dynamic loader, so unresolved
  # symbols in object files must not stop the link. The root's library
  # directories go first, as in the aarch64 build.
  export CARGO_TARGET_LOONGARCH64_UNKNOWN_LINUX_GNU_RUSTFLAGS="-C link-arg=--target=loongarch64-linux-gnu -C link-arg=--sysroot=$sysroot -C link-arg=-fuse-ld=lld -C link-arg=-L$sysroot/usr/lib -C link-arg=-L$sysroot/lib -C link-arg=-Wl,-rpath-link,$sysroot/usr/lib -C link-arg=-Wl,--unresolved-symbols=ignore-in-object-files"
}

# Prints the canonical architecture of an ELF file, from its e_machine field.
# Packaging reads the architecture from what it packages.
denial_elf_arch() {
  local machine

  machine="$(od -An -j18 -N2 -tu2 -- "$1" 2>/dev/null | tr -d '[:space:]')"
  case "$machine" in
    62) printf '%s\n' x86_64 ;;
    183) printf '%s\n' aarch64 ;;
    258) printf '%s\n' loongarch64 ;;
    *)
      printf 'not an x86_64, aarch64 or loongarch64 ELF file: %s\n' "$1" >&2
      return 1
      ;;
  esac
}
