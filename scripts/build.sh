#!/bin/bash
# Build the native helpers: the accessibility bridge and the pointer fallback.
# Prints the path of the one named (default: axbridge); skips a compile when its
# source has not changed. No dependencies beyond the Swift toolchain.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
for name in axbridge pointer; do
  src="$root/open_computer_use/$name.swift"
  out="$root/open_computer_use/bin/$name"
  mkdir -p "$(dirname "$out")"
  if [[ ! -x "$out" || "$src" -nt "$out" ]]; then
    swiftc -O -o "$out" "$src" >&2
  fi
done
echo "$root/open_computer_use/bin/${1:-axbridge}"
