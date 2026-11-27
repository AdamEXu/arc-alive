#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VALUE="$(sed -n '1p' "$ROOT/store-root.txt")"
case "$VALUE" in
  /*) ;;
  *) echo "store-root.txt must contain one absolute path" >&2; exit 1 ;;
esac
case "$VALUE" in
  *'"'*|*"\\"*) echo "store root may not contain quotes or backslashes" >&2; exit 1 ;;
esac

write_if_changed() {
  local path="$1"
  local temporary="$path.tmp.$$"
  cat > "$temporary"
  if [ -f "$path" ] && cmp -s "$temporary" "$path"; then
    rm -f "$temporary"
  else
    mkdir -p "$(dirname "$path")"
    mv "$temporary" "$path"
  fi
}

write_if_changed "$ROOT/updater/Sources/ArcAliveUpdateCore/StoreRoot.swift" <<EOF
public enum StoreLocation {
    public static let root = "$VALUE"
}
EOF

mkdir -p "$ROOT/build"
write_if_changed "$ROOT/build/store_root.h" <<EOF
#define ARC_ALIVE_STORE_ROOT @"$VALUE"
EOF
