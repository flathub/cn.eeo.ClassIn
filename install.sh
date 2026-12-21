#!/usr/bin/env bash
set -euo pipefail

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
# along with this program.  If not, see <https://www.gnu.org/licenses/>.

EXTRA_DIR="/app/extra"
ORIG_LIB_DIR="/app/lib"
ORT_JSON="/app/share/ort/onnxruntime.json"

die() {
    echo "Error: $*" >&2
    exit 1
}

find_tool() {
    local name="$1" fallback="$2"
    if [[ -x "$fallback" ]]; then
        printf '%s\n' "$fallback"
    elif command -v "$name" >/dev/null 2>&1; then
        command -v "$name"
    fi
}

relative_origin_entry() {
    local from_dir="$1" to_dir="$2" rel
    rel="$(realpath --relative-to="$from_dir" "$to_dir")"
    if [[ "$rel" == "." ]]; then
        printf '$ORIGIN\n'
    else
        printf '$ORIGIN/%s\n' "$rel"
    fi
}

extract_deb() {
    local deb_file=""
    cd "$EXTRA_DIR"

    if [[ -f classin-amd64.deb ]]; then
        deb_file="classin-amd64.deb"
    elif [[ -f classin-arm64.deb ]]; then
        deb_file="classin-arm64.deb"
    else
        die "No .deb file found in ${EXTRA_DIR}!"
    fi

    echo "Extracting ${deb_file}..."
    ar x "$deb_file"
    rm -f "$deb_file"

    # Clean up old extraction to prevent conflict/bloat on updates.
    rm -rf "${EXTRA_DIR}/opt"

    if [[ -f data.tar.xz ]]; then
        tar -xf data.tar.xz
    elif [[ -f data.tar.zst ]]; then
        tar --zstd -xf data.tar.zst
    elif [[ -f data.tar.gz ]]; then
        tar -xf data.tar.gz
    fi

    rm -f control.tar.* data.tar.* debian-binary
}

patch_elf_rpaths() {
    local patchelf_bin od_bin tmp_dir="" file_list file magic existing file_dir entry new_rpath patched=0
    local -a entries old_entries

    patchelf_bin="$(find_tool patchelf /app/bin/patchelf)"
    od_bin="$(find_tool od /usr/bin/od)"

    if [[ -z "$patchelf_bin" || -z "$od_bin" ]]; then
        echo "Warning: patchelf='${patchelf_bin:-<missing>}' od='${od_bin:-<missing>}' PATH='$PATH'" >&2
        return 0
    fi

    tmp_dir="$(mktemp -d)"
    trap '[[ -n "${tmp_dir:-}" ]] && rm -rf -- "$tmp_dir"' RETURN

    # Write candidate paths to a temp file to avoid /dev/fd issues in restricted sandboxes.
    file_list="${tmp_dir}/elf_files.list"
    find "$EXTRA_DIR" -type f -print0 > "$file_list"

    echo "Updating ELF run paths in ${EXTRA_DIR}..."
    while IFS= read -r -d '' file; do
        magic="$("$od_bin" -An -tx1 -N4 "$file" 2>/dev/null | tr -d ' \n')"
        [[ "$magic" == "7f454c46" ]] || continue

        existing="$("$patchelf_bin" --print-rpath "$file" 2>/dev/null)" || continue
        file_dir="$(dirname "$file")"

        entries=('$ORIGIN' "$(relative_origin_entry "$file_dir" "$ORIG_LIB_DIR")")
        if [[ -d "${ORIG_LIB_DIR}/plugins" ]]; then
            entries+=("$(relative_origin_entry "$file_dir" "${ORIG_LIB_DIR}/plugins")")
        fi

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

        "$patchelf_bin" --force-rpath --set-rpath "$new_rpath" "$file"
        patched=$((patched + 1))
    done < "$file_list"

    echo "Updated run paths for ${patched} ELF files."
}

replace_onnx_runtime() {
    local classin_lib_dir="${EXTRA_DIR}/opt/apps/classin/lib"
    local decoder_lib="${classin_lib_dir}/libeeo_asr_decoder.so"
    local patchelf_bin
    local ort_version ort_min_version ort_bundled_soname
    local bundled_ort bundled_ort_name bundled_ort_version

    patchelf_bin="$(find_tool patchelf /app/bin/patchelf)"

    ort_version="$(jq -r '.version // empty' "$ORT_JSON")"
    ort_min_version="$(jq -r '.minimum_bundled_version // empty' "$ORT_JSON")"
    ort_bundled_soname="$(jq -r '.bundled_soname // empty' "$ORT_JSON")"

    if [[ -f "$decoder_lib" && -n "$patchelf_bin" ]]; then
        "$patchelf_bin" --force-rpath --set-rpath '$ORIGIN' "$decoder_lib"
    fi

    bundled_ort="$(find "$classin_lib_dir" -maxdepth 1 -type f -name 'libonnxruntime.so.[0-9]*' \
        -print 2>/dev/null | sort -V | tail -n 1 || true)"
    if [[ -z "$bundled_ort" ]]; then
        echo "No bundled ONNX Runtime found; nothing to replace."
        return 0
    fi

    bundled_ort_name="$(basename "$bundled_ort")"
    if [[ "$bundled_ort_name" != "$ort_bundled_soname" ]]; then
        die "Found bundled ONNX Runtime '${bundled_ort_name}', but '${ORT_JSON}' records '${ort_bundled_soname}'. Update bundled_soname in the ONNX Runtime manifest."
    fi

    bundled_ort_version="${bundled_ort_name#libonnxruntime.so.}"
    if printf '%s\n%s\n' "$ort_min_version" "$bundled_ort_version" | sort -V -C; then
        echo "Bundled ONNX Runtime ${bundled_ort_version} supports C API ${ort_min_version}, keeping it."
        return 0
    fi

    local rel_lib_dir target_ort
    rel_lib_dir="$(relative_origin_entry "$classin_lib_dir" "$ORIG_LIB_DIR")"
    rel_lib_dir="${rel_lib_dir#\$ORIGIN}"
    rel_lib_dir="${rel_lib_dir#/}"

    target_ort="${rel_lib_dir:+${rel_lib_dir}/}${bundled_ort_name}"
    echo "Replacing ONNX Runtime ${bundled_ort_version} with ${ort_version} for ASR compatibility..."
    ln -sfn "$target_ort" "${classin_lib_dir}/${bundled_ort_name}"
}

main() {
    extract_deb
    patch_elf_rpaths
    replace_onnx_runtime
}

main "$@"
