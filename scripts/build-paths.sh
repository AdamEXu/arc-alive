#!/bin/bash
arc_alive_build_root() {
  if [ -n "${ARC_ALIVE_BUILD_ROOT:-}" ]; then
    printf '%s\n' "$ARC_ALIVE_BUILD_ROOT"
  elif [ -d /Volumes/T9 ]; then
    printf '%s\n' /Volumes/T9/cache/arc-alive-build
  else
    printf '%s\n' "$HOME/.cache/arc-alive-build"
  fi
}

arc_alive_build_path() {
  printf '%s/%s\n' "$(arc_alive_build_root)" "$1"
}
