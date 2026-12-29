#!/usr/bin/env bash
set -euo pipefail

# Cross-compile Concord (`bins/ohos` -> `libconcord.so`) for HarmonyOS 7 ARM64
# (`aarch64-unknown-linux-ohos`) with musl sysroot, symbol hygiene checks, and
# HarmonyOS seccomp (`epoll_wait`) verification.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"

CONCORD_DIR="${CONCORD_DIR:-$ROOT_DIR/concord}"
OUT_DIR="${OUT_DIR:-$ROOT_DIR/ohos/core/libs/arm64-v8a}"
PATCH_FILE="${PATCH_FILE:-$ROOT_DIR/.github/concord-ohos.patch}"
RUST_TOOLCHAIN="${RUSTUP_TOOLCHAIN:-1.100.0}"
TRIPLE="aarch64-unknown-linux-ohos"
PROFILE="release"
APPLY_PATCH="false"
NO_STRIP="false"
STAGE_DIR=""

usage() {
  cat <<'EOF'
Usage: build_concord.sh [options]

Options:
  --concord-dir <path>   Path to concord workspace (default: <repo>/concord)
  --out-dir <path>       Output directory for libconcord.so (default: ohos/core/libs/arm64-v8a)
  --patch <path>         Patch file to apply when --apply-patch is set
  --apply-patch          Apply .github/concord-ohos.patch if not yet applied
  --stage-dir <path>     Build in an isolated copy of concord instead of in-place
  --debug                Build debug profile instead of release
  --no-strip             Keep debug symbols in output libconcord.so
  -h, --help             Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --concord-dir) CONCORD_DIR="$2"; shift 2 ;;
    --out-dir) OUT_DIR="$2"; shift 2 ;;
    --patch) PATCH_FILE="$2"; shift 2 ;;
    --apply-patch) APPLY_PATCH="true"; shift ;;
    --stage-dir) STAGE_DIR="$2"; shift 2 ;;
    --debug) PROFILE="debug"; shift ;;
    --no-strip) NO_STRIP="true"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

# Locate OHOS NDK native directory (contains llvm/bin/clang and sysroot/).
resolve_ndk() {
  local candidates=(
    "${NDK:-}"
    "${OHOS_NDK_HOME:-}"
    "${OHOS_NDK_HOME:+$OHOS_NDK_HOME/native}"
    "${DEVECO_SDK_HOME:+$DEVECO_SDK_HOME/default/openharmony/native}"
    "${OHOS_SDK_HOME:+$OHOS_SDK_HOME/native}"
  )
  local cand
  for cand in "${candidates[@]}"; do
    if [[ -n "$cand" && -x "$cand/llvm/bin/clang" && -d "$cand/sysroot" ]]; then
      (cd "$cand" && pwd -P)
      return 0
    fi
  done
  return 1
}

NDK="$(resolve_ndk)" || {
  echo "ERROR: OHOS NDK native directory not found. Set OHOS_NDK_HOME or NDK." >&2
  exit 1
}

if [[ ! -f "$CONCORD_DIR/Cargo.toml" ]]; then
  echo "ERROR: concord workspace not found at $CONCORD_DIR" >&2
  exit 1
fi

# Verify HarmonyOS seccomp epoll_wait protection is intact in vendored mio.
EPOLL_RS="$CONCORD_DIR/vendor/mio/src/sys/unix/selector/epoll.rs"
if [[ ! -f "$EPOLL_RS" ]]; then
  echo "ERROR: Missing vendored mio selector at $EPOLL_RS" >&2
  exit 1
fi
EPOLL_GUARDS="$(grep -Fc 'cfg(all(target_os = "linux", not(target_env = "ohos")))' "$EPOLL_RS" || true)"
if [[ "$EPOLL_GUARDS" -lt 2 ]]; then
  echo "ERROR: OHOS epoll_wait guard missing in $EPOLL_RS (found $EPOLL_GUARDS, expected >= 2)" >&2
  exit 1
fi

BUILD_DIR="$CONCORD_DIR"
if [[ -n "$STAGE_DIR" ]]; then
  mkdir -p "$STAGE_DIR"
  STAGE_DIR="$(cd "$STAGE_DIR" && pwd -P)"
  rsync -a --delete --exclude '/target' --exclude '/.git' "$CONCORD_DIR/" "$STAGE_DIR/"
  BUILD_DIR="$STAGE_DIR"
fi

if [[ "$APPLY_PATCH" == "true" ]]; then
  if [[ ! -f "$PATCH_FILE" ]]; then
    echo "ERROR: Patch file not found: $PATCH_FILE" >&2
    exit 1
  fi
  if (cd "$BUILD_DIR" && git apply --reverse --check "$PATCH_FILE" >/dev/null 2>&1); then
    echo "Info: concord OHOS patch already applied in $BUILD_DIR"
  else
    echo "Info: Applying $PATCH_FILE to $BUILD_DIR"
    (cd "$BUILD_DIR" && git apply --whitespace=nowarn "$PATCH_FILE")
  fi
fi

# Create clean clang/clang++ wrappers ensuring --sysroot and -D__MUSL__ are
# always passed to C/C++ build scripts (boring-sys, aws-lc-sys, rquickjs-sys).
WRAPPER_DIR="$(mktemp -d)"
cleanup() {
  rm -rf "$WRAPPER_DIR"
}
trap cleanup EXIT

LIB_OHOS_ARGS=""
if [[ -d "$NDK/llvm/lib/aarch64-linux-ohos" ]]; then
  LIB_OHOS_ARGS="-L$NDK/llvm/lib/aarch64-linux-ohos"
fi

cat >"$WRAPPER_DIR/${TRIPLE}-clang" <<EOF
#!/bin/sh
exec "$NDK/llvm/bin/clang" \\
  --target=aarch64-linux-ohos \\
  --sysroot="$NDK/sysroot" \\
  $LIB_OHOS_ARGS \\
  -D__MUSL__ "\$@"
EOF
cat >"$WRAPPER_DIR/${TRIPLE}-clang++" <<EOF
#!/bin/sh
exec "$NDK/llvm/bin/clang++" \\
  --target=aarch64-linux-ohos \\
  --sysroot="$NDK/sysroot" \\
  $LIB_OHOS_ARGS \\
  -D__MUSL__ "\$@"
EOF
chmod +x "$WRAPPER_DIR/${TRIPLE}-clang" "$WRAPPER_DIR/${TRIPLE}-clang++"

export PATH="$NDK/build-tools/cmake/bin:$NDK/llvm/bin:$PATH"
export RUSTUP_TOOLCHAIN="$RUST_TOOLCHAIN"
export CC_aarch64_unknown_linux_ohos="$WRAPPER_DIR/${TRIPLE}-clang"
export CXX_aarch64_unknown_linux_ohos="$WRAPPER_DIR/${TRIPLE}-clang++"
export AR_aarch64_unknown_linux_ohos="$NDK/llvm/bin/llvm-ar"
export RANLIB_aarch64_unknown_linux_ohos="$NDK/llvm/bin/llvm-ranlib"
export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_OHOS_LINKER="$CC_aarch64_unknown_linux_ohos"
export CMAKE_TOOLCHAIN_FILE_aarch64_unknown_linux_ohos="$NDK/build/cmake/ohos.toolchain.cmake"
export CMAKE_GENERATOR_aarch64_unknown_linux_ohos="Ninja"
export BINDGEN_EXTRA_CLANG_ARGS_aarch64_unknown_linux_ohos="--target=aarch64-linux-ohos --sysroot=$NDK/sysroot -D__MUSL__"
# HarmonyOS NDK provides LLVM libc++ (libc++_static + libc++abi), not GNU libstdc++.
# concord/bins/ohos/build.rs already links c++abi and hides static archives via --exclude-libs,ALL.
export BORING_BSSL_RUST_CPPLIB="c++_static"
export CXXSTDLIB_aarch64_unknown_linux_ohos="c++_static"
export CONCORD_PRODUCT_NAME="${CONCORD_PRODUCT_NAME:-FlClash}"

# Locate host libclang for bindgen (rquickjs-sys) if not already set.
if [[ -z "${LIBCLANG_PATH:-}" ]]; then
  if [[ "$(uname -s)" == "Darwin" ]]; then
    export LIBCLANG_PATH="$(xcode-select -p)/usr/lib"
  else
    for dir in /usr/lib/llvm-*/lib /usr/lib/x86_64-linux-gnu /usr/lib64 "$NDK/llvm/lib"; do
      if compgen -G "$dir/libclang.so*" >/dev/null 2>&1; then
        export LIBCLANG_PATH="$dir"
        break
      fi
    done
  fi
fi

# Scrub build-host filesystem paths and disable C assert()s in release binaries
# (see concord/.agents/embedding.md: BoringSSL/AWS-LC/quickjs-ng require -DNDEBUG).
if [[ "$PROFILE" == "release" ]]; then
  CARGO_HOME_EFF="${CARGO_HOME:-$HOME/.cargo}"
  export RUSTFLAGS="${RUSTFLAGS:-} --remap-path-prefix=$CARGO_HOME_EFF=/src/cargo --remap-path-prefix=$BUILD_DIR=/src/concord"
  export CFLAGS_aarch64_unknown_linux_ohos="${CFLAGS_aarch64_unknown_linux_ohos:-} -DNDEBUG -ffile-prefix-map=$CARGO_HOME_EFF=/src/cargo -ffile-prefix-map=$BUILD_DIR=/src/concord"
  export CXXFLAGS_aarch64_unknown_linux_ohos="${CXXFLAGS_aarch64_unknown_linux_ohos:-} -DNDEBUG -ffile-prefix-map=$CARGO_HOME_EFF=/src/cargo -ffile-prefix-map=$BUILD_DIR=/src/concord"
fi

CARGO_ARGS=(build -p concord-ohos --locked --target "$TRIPLE")
if [[ "$PROFILE" == "release" ]]; then
  CARGO_ARGS+=(--release)
fi

echo "Info: Building concord-ohos ($PROFILE) for $TRIPLE using NDK $NDK"
(cd "$BUILD_DIR" && cargo "${CARGO_ARGS[@]}")

BUILT_SO="$BUILD_DIR/target/$TRIPLE/$PROFILE/libconcord_ohos.so"
if [[ ! -s "$BUILT_SO" ]]; then
  echo "ERROR: Expected build artifact not found: $BUILT_SO" >&2
  exit 1
fi

mkdir -p "$OUT_DIR"
OUT_SO="$OUT_DIR/libconcord.so"
cp -f "$BUILT_SO" "$OUT_SO"

if [[ "$PROFILE" == "release" && "$NO_STRIP" == "false" && -x "$NDK/llvm/bin/llvm-strip" ]]; then
  "$NDK/llvm/bin/llvm-strip" --strip-unneeded "$OUT_SO"
fi

# Verify SONAME and exported dynamic symbol hygiene.
READELF_BIN=""
if [[ -x "$NDK/llvm/bin/llvm-readelf" ]]; then
  READELF_BIN="$NDK/llvm/bin/llvm-readelf"
elif command -v readelf >/dev/null 2>&1; then
  READELF_BIN="$(command -v readelf)"
fi

if [[ -n "$READELF_BIN" ]]; then
  DYNAMIC_OUT="$("$READELF_BIN" -d "$OUT_SO")"
  SONAME_LINE="$(grep -F 'SONAME' <<<"$DYNAMIC_OUT" || true)"
  if [[ "$SONAME_LINE" != *"[libconcord.so]"* ]]; then
    echo "ERROR: Unexpected SONAME in $OUT_SO: $SONAME_LINE" >&2
    exit 1
  fi
  NEEDED_LINES="$(grep -F '(NEEDED)' <<<"$DYNAMIC_OUT" || true)"
  echo "Info: Dynamic NEEDED entries in $OUT_SO:"
  echo "$NEEDED_LINES"
  if grep -Eq 'libstdc\+\+\.so' <<<"$NEEDED_LINES"; then
    echo "ERROR: Forbidden libstdc++.so dynamic dependency found in $OUT_SO" >&2
    exit 1
  fi
fi

NM_BIN=""
if [[ -x "$NDK/llvm/bin/llvm-nm" ]]; then
  NM_BIN="$NDK/llvm/bin/llvm-nm"
elif command -v llvm-nm >/dev/null 2>&1; then
  NM_BIN="$(command -v llvm-nm)"
elif command -v nm >/dev/null 2>&1; then
  NM_BIN="$(command -v nm)"
fi

if [[ -z "$NM_BIN" ]]; then
  echo "ERROR: Neither llvm-nm nor nm is available for symbol verification." >&2
  exit 1
fi

EXPORTED_SYMS="$("$NM_BIN" -D --defined-only "$OUT_SO" | awk '{print $NF}')"

REQUIRED_SYMS=(
  concord_start
  concord_set_platform_host
  concord_listen
  concord_listen_stop
  concord_adopt_fd
  concord_open_callback
  concord_send
  concord_close
)

for sym in "${REQUIRED_SYMS[@]}"; do
  if ! grep -Fxq "$sym" <<<"$EXPORTED_SYMS"; then
    echo "ERROR: Required Concord ABI symbol missing from $OUT_SO: $sym" >&2
    exit 1
  fi
done

FORBIDDEN_REGEX='^(EVP_|SSL_|OPENSSL_|BORINGSSL_|aws_lc_|CRYPTO_|JS_NewRuntime|ring_core_|je_malloc)'
LEAKED_SYMS="$(grep -E "$FORBIDDEN_REGEX" <<<"$EXPORTED_SYMS" || true)"
if [[ -n "$LEAKED_SYMS" ]]; then
  echo "ERROR: Forbidden internal C symbols leaked into $OUT_SO dynamic table:" >&2
  echo "$LEAKED_SYMS" | head -n 30 >&2
  exit 1
fi

echo "OK: Built and verified $OUT_SO ($(wc -c < "$OUT_SO") bytes)"
