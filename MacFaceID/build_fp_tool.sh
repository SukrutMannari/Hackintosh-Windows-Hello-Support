#!/bin/bash
# Builds fp_tool (libfprint front-end + out-of-tree drivers in fp_betterlife/).
# Usage: build_fp_tool.sh [output]   (default: MacFaceID/fp_tool)
# libfprint-2.2.dylib must sit next to the resulting binary at run time.
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="${1:-$DIR/fp_tool}"
V="$DIR/fp_vendor"
B="$DIR/fp_betterlife"
CC="${CC:-clang}"
TARGET_FLAGS="${TARGET_FLAGS:--arch x86_64 -mmacosx-version-min=15.0}"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/fp_tool.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

INC=(
    "-I$V/include/libfprint-2" "-I$V/include/gio-unix-2.0" "-I$V/include/gusb-1"
    "-I$V/include/json-glib-1.0" "-I$V/include" "-I$V/include/glib-2.0" "-I$V/lib/glib-2.0/include"
    "-I$B" -DG_INTL_STATIC_COMPILATION -DPCRE2_STATIC
)

# shellcheck disable=SC2086  # CC and TARGET_FLAGS are word lists
$CC $TARGET_FLAGS -O2 -Wall -Wextra -Werror "${INC[@]}" -c "$DIR/fp_tool.c" -o "$TMP/fp_tool.o"
for src in "$B"/*.c; do
    # shellcheck disable=SC2086
    $CC $TARGET_FLAGS -O2 -Wall -Wextra -Wno-unused-parameter "${INC[@]}" \
        "-I$B/internal" "-I$B/compat" -c "$src" -o "$TMP/$(basename "$src" .c).o"
done
# shellcheck disable=SC2086
$CC $TARGET_FLAGS "$TMP"/*.o "$V/lib/libfprint-2.2.dylib" -Wl,-rpath,@loader_path -o "$OUT"
