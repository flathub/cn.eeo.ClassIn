#!/usr/bin/env bash

# Copyright (C) 2026 imngkhang and laishulu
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

set -euxo pipefail

DEST_LIB_DIR=/app/lib
install -d "$DEST_LIB_DIR"

for cmd in ar tar find basename cp; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Error: Required command '$cmd' is not installed." >&2
    exit 1
  fi
done

shopt -s nullglob
deb_files=(*.deb)
if [[ ${#deb_files[@]} -eq 0 ]]; then
  echo "Error: No .deb files found in $(pwd)." >&2
  exit 1
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

idx=0
for deb_file in "${deb_files[@]}"; do
  idx=$((idx + 1))
  pkg_dir="${TMP_DIR}/pkg-${idx}"
  mkdir -p "$pkg_dir"

  (
    cd "$pkg_dir"
    ar x "$OLDPWD/$deb_file"
  )

  data_tar="$(find "$pkg_dir" -maxdepth 1 -name 'data.tar.*' -print -quit)"
  if [[ -z "$data_tar" ]]; then
    echo "Error: No data archive found in ${deb_file}." >&2
    exit 1
  fi

  case "$data_tar" in
    *.xz)  tar -xJf "$data_tar" -C "$pkg_dir" ;;
    *.zst) tar --zstd -xf "$data_tar" -C "$pkg_dir" ;;
    *.gz)  tar -xzf "$data_tar" -C "$pkg_dir" ;;
    *.bz2) tar -xjf "$data_tar" -C "$pkg_dir" ;;
    *)
      echo "Error: Unsupported data archive in ${deb_file}: ${data_tar}" >&2
      exit 1
      ;;
  esac

  while IFS= read -r -d '' src; do
    dst="${DEST_LIB_DIR}/$(basename "$src")"
    if [[ ! -e "$dst" && ! -L "$dst" ]]; then
      cp -a "$src" "$dst"
    fi
  done < <(find "$pkg_dir/lib" "$pkg_dir/usr/lib" -maxdepth 2 \
              \( -type f -o -type l \) -name '*.so*' -print0 2>/dev/null || true)
done
