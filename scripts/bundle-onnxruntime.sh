#!/usr/bin/env bash

# This file is part of the ClassIn Flatpak wrapper.
# Licensed under the GNU General Public License v3.0 only; see LICENSE.GPL3.
#
# Patch the ASR decoder rpath, check the bundled ONNX Runtime version, and
# install a versioned compatibility shim pointing to the target runtime.

set -euox pipefail

LIB_DIR="/app/lib"
SHARE_DIR="/app/share/ort"
ORT_JSON="./onnxruntime.json"

ORT_VERSION="$(jq -r '.version // empty' "$ORT_JSON")"
ORT_MIN_VERSION="$(jq -r '.minimum_bundled_version // empty' "$ORT_JSON")"
ORT_BUNDLED_SONAME="$(jq -r '.bundled_soname // empty' "$ORT_JSON")"
ORT_REPLACEMENT_SONAME="$(jq -r '.replacement_soname // empty' "$ORT_JSON")"

for cmd in cc patchelf sort; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Error: Required command '$cmd' is not installed." >&2
    exit 1
  fi
done

if [[ ! -f "$ORT_JSON" ]]; then
  echo "Error: ONNX Runtime manifest '$ORT_JSON' not found." >&2
  exit 1
fi

if [[ -z "$ORT_VERSION" || -z "$ORT_MIN_VERSION" || -z "$ORT_BUNDLED_SONAME" ||
      -z "$ORT_REPLACEMENT_SONAME" ]]; then
  echo "Error: No ONNX Runtime entry in '$ORT_JSON'." >&2
  exit 1
fi

if [[ "$ORT_REPLACEMENT_SONAME" != "libonnxruntime.so.${ORT_VERSION}" ]]; then
  echo "Error: replacement_soname '${ORT_REPLACEMENT_SONAME}' does not match version '${ORT_VERSION}' in '${ORT_JSON}'." >&2
  exit 1
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

bundled_ort_name="${ORT_BUNDLED_SONAME}"
bundled_ort_version="${bundled_ort_name#libonnxruntime.so.}"

real_ort_soname="${ORT_REPLACEMENT_SONAME}"

# Keep the soname and symbol version expected by the ASR decoder while
# forwarding calls to the newer runtime.
ort_map="./ort_compat.map"

if [[ ! -f "$ort_map" ]]; then
  echo "Error: ONNX Runtime compatibility version script '$ort_map' not found." >&2
  exit 1
fi
if ! grep -Fq "VERS_${bundled_ort_version} {" "$ort_map"; then
  echo "Error: $ort_map does not define VERS_${bundled_ort_version}, which is required by ${bundled_ort_name}." >&2
  echo "Error: Update ort/ort_compat.map for the bundled ONNX Runtime version." >&2
  exit 1
fi

ort_shim="${TMP_DIR}/ort_compat_shim.so"
cc -shared -fPIC -O2 \
  -DORT_REAL_SONAME="\"${real_ort_soname}\"" \
  -Wl,-soname,"${bundled_ort_name}" \
  -Wl,--version-script,"${ort_map}" \
  -o "$ort_shim" ort_compat_shim.c $CFLAGS -ldl

# Remove compiler-injected run paths and make the shim search its own
# directory first, regardless of LD_LIBRARY_PATH or nix-ld.
patchelf --remove-rpath "$ort_shim"
patchelf --force-rpath --set-rpath '$ORIGIN' "$ort_shim"
install -Dm 0755 "$ort_shim" "${LIB_DIR}/${bundled_ort_name}"
install -Dm 0755 "$ORT_JSON" "${SHARE_DIR}/onnxruntime.json"

for lib in "$bundled_ort_name" "$real_ort_soname"; do
  if [[ ! -e "${LIB_DIR}/${lib}" ]]; then
    echo "Error: ONNX Runtime compatibility library '${lib}' is missing from ${LIB_DIR}." >&2
    exit 1
  fi
done
