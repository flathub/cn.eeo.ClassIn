#!/usr/bin/env bash

# Copyright (C) 2026 imngkhang
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, version 3 of the License.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program.  If not, see <https://www.fsf.org/licenses/>.

# Here we will extract the ClassIn .deb package.
cd /app/extra
DEB_FILE=""
if [ -f classin-amd64.deb ]; then
    DEB_FILE="classin-amd64.deb"
elif [ -f classin-arm64.deb ]; then
    DEB_FILE="classin-arm64.deb"
fi

if [ -n "$DEB_FILE" ]; then
    echo "Extracting $DEB_FILE..."
    ar x "$DEB_FILE"
    rm -f "$DEB_FILE"
else
    echo "Error: No .deb file found in /app/extra!" >&2
    exit 1
fi

# Clean up old extraction to prevent conflict/bloat on updates
rm -rf /app/extra/opt

if [ -f data.tar.xz ]; then
    tar -xf data.tar.xz 
elif [ -f data.tar.zst ]; then
    tar --zstd -xf data.tar.zst 
elif [ -f data.tar.gz ]; then
    tar -xf data.tar.gz 
fi
# Remove temp files
rm -f control.tar.* data.tar.* debian-binary

# Rewrite the run path of every dynamic ELF under /app/extra so libraries in
# /app/lib take precedence over host paths. DT_RPATH is forced instead of
# DT_RUNPATH so bundled libraries are searched before LD_LIBRARY_PATH.
LIB_DIR="/app/lib"
TARGET_DIR="/app/extra"

PATCHELF_BIN=""
if [[ -x /app/bin/patchelf ]]; then
    PATCHELF_BIN="/app/bin/patchelf"
elif command -v patchelf >/dev/null 2>&1; then
    PATCHELF_BIN="$(command -v patchelf)"
fi

OD_BIN=""
if command -v od >/dev/null 2>&1; then
    OD_BIN="$(command -v od)"
elif [[ -x /usr/bin/od ]]; then
    OD_BIN="/usr/bin/od"
fi

if [[ -n "$PATCHELF_BIN" && -n "$OD_BIN" ]]; then
    TMP_DIR="$(mktemp -d)"
    trap 'rm -rf "$TMP_DIR"' EXIT

    # Write candidate paths to a temporary file instead of using process
    # substitution, avoiding /dev/fd errors in restricted sandboxes.
    file_list="${TMP_DIR}/elf_files.list"
    find "$TARGET_DIR" -type f -print0 > "$file_list"

    echo "Updating ELF run paths in ${TARGET_DIR}..."
    patched=0
    while IFS= read -r -d '' file; do
        # Skip non-ELF files.
        magic="$("$OD_BIN" -An -tx1 -N4 "$file" 2>/dev/null | tr -d ' \n')"
        [[ "$magic" == "7f454c46" ]] || continue

        # Static executables have no dynamic section and need no run path.
        if ! existing="$("$PATCHELF_BIN" --print-rpath "$file" 2>/dev/null)"; then
            continue
        fi

        file_dir="$(dirname "$file")"
        rel_lib="$(realpath --relative-to="$file_dir" "$LIB_DIR")"
        if [[ "$rel_lib" == "." ]]; then
            lib_entry='$ORIGIN'
        else
            lib_entry="\$ORIGIN/${rel_lib}"
        fi

        entries=('$ORIGIN' "$lib_entry")
        if [[ -d "${LIB_DIR}/plugins" ]]; then
            rel_plugins="$(realpath --relative-to="$file_dir" "${LIB_DIR}/plugins")"
            if [[ "$rel_plugins" == "." ]]; then
                entries+=('$ORIGIN')
            else
                entries+=("\$ORIGIN/${rel_plugins}")
            fi
        fi

        # Preserve existing rpath entries while avoiding duplicates.
        if [[ -n "$existing" ]]; then
            IFS=':' read -r -a old_entries <<< "$existing"
            entries+=("${old_entries[@]}")
        fi

        new_rpath=""
        for entry in "${entries[@]}"; do
            [[ -n "$entry" ]] || continue
            case ":${new_rpath}:" in
                *":${entry}:"*) ;;
                *) new_rpath="${new_rpath:+${new_rpath}:}${entry}" ;;
            esac
        done

        "$PATCHELF_BIN" --force-rpath --set-rpath "$new_rpath" "$file"
        patched=$((patched + 1))
    done < "$file_list"

    echo "Updated run paths for ${patched} ELF files."
else
    echo "Warning: patchelf='${PATCHELF_BIN:-<missing>}' od='${OD_BIN:-<missing>}' PATH='$PATH'" >&2
fi

# Replace an outdated bundled ONNX Runtime with a pinned newer commit from the
# Git repo that supports the C API requested by
# ClassIn's ASR decoder, and keep the original soname through a versioned
# compatibility shim.

LIB_DIR="/app/extra/opt/apps/classin/lib"
ORIG_LIB_DIR="/app/lib"
ORT_VERSION="1.14.1"
ORT_MIN_VERSION="1.14.0"

# The ASR decoder's run path contains a hard-coded path from the ClassIn build
# machine. Point it at its own directory so it finds the bundled runtime.
DECODER_LIB="${LIB_DIR}/libeeo_asr_decoder.so"
if [[ -f "$DECODER_LIB" ]]; then
  patchelf --force-rpath --set-rpath '$ORIGIN' "$DECODER_LIB"
fi

bundled_ort="$(find "$LIB_DIR" -maxdepth 1 -type f -name 'libonnxruntime.so.[0-9]*' \
  -print 2>/dev/null | sort -V | tail -n 1 || true)"
if [[ -z "$bundled_ort" ]]; then
  echo "No bundled ONNX Runtime found; nothing to replace."
  exit 0
fi

bundled_ort_name="$(basename "$bundled_ort")"
bundled_ort_version="${bundled_ort_name#libonnxruntime.so.}"
if printf '%s\n%s\n' "$ORT_MIN_VERSION" "$bundled_ort_version" | sort -V -C; then
  echo "Bundled ONNX Runtime ${bundled_ort_version} supports C API ${ORT_MIN_VERSION}, keeping it."
  exit 0
fi

echo "Replacing ONNX Runtime ${bundled_ort_version} with ${ORT_VERSION} for ASR compatibility..."
ln -sf "${ORIG_LIB_DIR}/${bundled_ort_name}" "${LIB_DIR}/${bundled_ort_name}"
