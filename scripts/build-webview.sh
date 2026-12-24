#!/usr/bin/env bash
# Build libcl-stack-webview and cl-stack-webview-helper into lib/<os>-<arch>/.
#
# Linux: WebKitGTK 4.1 and GTK 3 (libwebkit2gtk-4.1-dev, libgtk-3-dev, pkg-config).
# macOS: WKWebView (the system WebKit framework).
# Windows: use build-webview.ps1.
#
# One input is downloaded, the webview/webview 0.12.0 source. It is checked by
# size and SHA-256 before use and compiled; nothing downloaded is executed and
# nothing is installed.
#
# Usage: ./scripts/build-webview.sh
# Env: DEST_DIR (optional output directory), CXX (default c++),
#      TARGET_ARCH (amd64|arm64, default: host; macOS cross-builds either way)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

WEBVIEW_VERSION="0.12.0"
WEBVIEW_URL="https://github.com/webview/webview/archive/refs/tags/0.12.0.tar.gz"
WEBVIEW_SIZE=165487
WEBVIEW_SHA256="e2c8d0bed3fcd13e624074448b7d3b1d0b0d03546a15839f17ee0013f2cba1db"

uname_s="$(uname -s)"
uname_m="$(uname -m)"
case "$uname_s" in
  Linux) os=linux ;;
  Darwin) os=darwin ;;
  *) echo "unsupported OS: $uname_s (Windows: use build-webview.ps1)" >&2; exit 1 ;;
esac
case "$uname_m" in
  x86_64|amd64) arch=amd64 ;;
  aarch64|arm64) arch=arm64 ;;
  *) echo "unsupported arch: $uname_m" >&2; exit 1 ;;
esac
arch_flags=()
if [[ -n "${TARGET_ARCH:-}" && "$TARGET_ARCH" != "$arch" ]]; then
  [[ "$TARGET_ARCH" == amd64 || "$TARGET_ARCH" == arm64 ]] || { echo "TARGET_ARCH must be amd64 or arm64" >&2; exit 1; }
  [[ "$os" == "darwin" ]] || { echo "TARGET_ARCH=$TARGET_ARCH: cross build only on macOS" >&2; exit 1; }
  arch="$TARGET_ARCH"
fi
if [[ "$os" == "darwin" ]]; then
  case "$arch" in amd64) arch_flags=(-arch x86_64) ;; arm64) arch_flags=(-arch arm64) ;; esac
fi

CXX="${CXX:-c++}"
OUT="${DEST_DIR:-$ROOT/lib/${os}-${arch}}"
BUILD_ROOT="$ROOT/build"
OBJ="$BUILD_ROOT/obj-${os}-${arch}"

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

# True when FILE has the pinned size and SHA-256.
pinned() {
  local file="$1" size="$2" sha="$3"
  [[ -f "$file" ]] || return 1
  [[ "$(wc -c < "$file" | tr -d '[:space:]')" == "$size" ]] || return 1
  [[ "$(sha256_of "$file")" == "$sha" ]]
}

# 1. webview/webview source, into its own directory
WEBVIEW_DIR="$BUILD_ROOT/webview-${WEBVIEW_VERSION}"
WEBVIEW_TGZ="$WEBVIEW_DIR/webview-${WEBVIEW_VERSION}.tar.gz"
if pinned "$WEBVIEW_TGZ" "$WEBVIEW_SIZE" "$WEBVIEW_SHA256"; then
  echo "==> verified (already present): $(basename "$WEBVIEW_TGZ")"
else
  rm -rf "$WEBVIEW_DIR"
  mkdir -p "$WEBVIEW_DIR"
  echo "==> download $WEBVIEW_URL"
  curl -fsSL "$WEBVIEW_URL" -o "$WEBVIEW_TGZ"
  if ! pinned "$WEBVIEW_TGZ" "$WEBVIEW_SIZE" "$WEBVIEW_SHA256"; then
    got_size="$(wc -c < "$WEBVIEW_TGZ" | tr -d '[:space:]')"
    got_sha="$(sha256_of "$WEBVIEW_TGZ")"
    rm -f "$WEBVIEW_TGZ"
    echo "pin mismatch for webview ${WEBVIEW_VERSION}: got ${got_size} bytes, sha256 ${got_sha};" \
         "expected ${WEBVIEW_SIZE} bytes, sha256 ${WEBVIEW_SHA256}" >&2
    exit 1
  fi
  echo "==> verified: $(basename "$WEBVIEW_TGZ") (${WEBVIEW_SIZE} bytes, sha256 ${WEBVIEW_SHA256})"
fi
WEBVIEW_SRC="$WEBVIEW_DIR/src"
rm -rf "$WEBVIEW_SRC"
mkdir -p "$WEBVIEW_SRC"
tar -xzf "$WEBVIEW_TGZ" -C "$WEBVIEW_SRC" --strip-components=1

# 2. Compile and link
rm -rf "$OBJ"
mkdir -p "$OBJ" "$OUT"

common=(-std=c++17 -O2 -Wall -fPIC -fvisibility=hidden -fvisibility-inlines-hidden)
shim_flags=(-DWEBVIEW_STATIC -DCLSW_BUILD -I "$WEBVIEW_SRC/core/include" -I "$ROOT/c")
helper_flags=(-DCLSW_PLATFORM="\"${os}-${arch}\"" -I "$ROOT/c")

if [[ "$os" == "linux" ]]; then
  command -v pkg-config >/dev/null 2>&1 || { echo "pkg-config not found" >&2; exit 1; }
  pkg-config --exists gtk+-3.0 webkit2gtk-4.1 || {
    echo "GTK 3 and WebKitGTK 4.1 development files not found (libgtk-3-dev libwebkit2gtk-4.1-dev)" >&2
    exit 1
  }
  read -r -a engine_cflags <<< "$(pkg-config --cflags gtk+-3.0 webkit2gtk-4.1)"
  read -r -a engine_libs <<< "$(pkg-config --libs gtk+-3.0 webkit2gtk-4.1)"
  LIB="$OUT/libcl-stack-webview.so"
  # Only the clsw_ functions of the header are exported.
  printf '{ global: clsw_*; local: *; };\n' > "$OBJ/exports.map"
  echo "==> compile and link $LIB"
  "$CXX" "${common[@]}" "${shim_flags[@]}" "${engine_cflags[@]}" -shared \
    -Wl,--version-script="$OBJ/exports.map" -Wl,-soname,libcl-stack-webview.so \
    -o "$LIB" "$ROOT/c/cl_stack_webview.cc" "${engine_libs[@]}" -ldl -pthread
  echo "==> compile and link the helper"
  "$CXX" "${common[@]}" "${helper_flags[@]}" \
    -o "$OUT/cl-stack-webview-helper" "$ROOT/c/cl_stack_webview_helper.cc" \
    -L"$OUT" -lcl-stack-webview -pthread -Wl,-rpath,'$ORIGIN'
  exported="$(nm -D --defined-only "$LIB" | awk '$2 ~ /^[TDBRW]$/ {print $3}')"
else
  LIB="$OUT/libcl-stack-webview.dylib"
  printf '_clsw_*\n' > "$OBJ/exports.list"
  echo "==> compile and link $LIB"
  "$CXX" "${common[@]}" "${arch_flags[@]}" "${shim_flags[@]}" -dynamiclib \
    -install_name "@rpath/libcl-stack-webview.dylib" \
    -Wl,-exported_symbols_list,"$OBJ/exports.list" \
    -o "$LIB" "$ROOT/c/cl_stack_webview.cc" \
    -framework WebKit -framework CoreGraphics -framework CoreFoundation -ldl
  echo "==> compile and link the helper"
  "$CXX" "${common[@]}" "${arch_flags[@]}" "${helper_flags[@]}" \
    -o "$OUT/cl-stack-webview-helper" "$ROOT/c/cl_stack_webview_helper.cc" \
    -L"$OUT" -lcl-stack-webview -Wl,-rpath,@loader_path
  exported="$(nm -gU "$LIB" | awk '{print $NF}' | sed 's/^_//')"
fi

# 3. The library exports the clsw_ functions of the header and nothing else.
declared="$(grep -oE 'clsw_[a-z0-9_]+[[:space:]]*\(' "$ROOT/c/cl_stack_webview.h" | sed -E 's/[[:space:]]*\($//' | sort -u)"
extra="$(comm -13 <(echo "$declared") <(echo "$exported" | sort -u))"
absent="$(comm -23 <(echo "$declared") <(echo "$exported" | sort -u))"
if [[ -n "$extra" ]]; then
  echo "the library exports names that are not in the header:" $extra >&2
  exit 1
fi
if [[ -n "$absent" ]]; then
  echo "the library does not export:" $absent >&2
  exit 1
fi
echo "==> exports: $(echo "$declared" | wc -l | tr -d '[:space:]') clsw_ functions, nothing else"

echo "==> staged:"
ls -la "$OUT"
echo "OK: webview ${WEBVIEW_VERSION} -> ${os}/${arch}"
