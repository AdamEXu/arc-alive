#!/bin/bash
set -euo pipefail
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
gate_init "$@"

main() {
  local developer contents xcode_version xcode_build sdk sdk_path pin pin_build pin_sdk previous_binary previous_sdk references=0
  require_dir "$ARC_DEVELOPER_DIR" "ARC_DEVELOPER_DIR does not exist: $ARC_DEVELOPER_DIR"
  developer="$(real_path "$ARC_DEVELOPER_DIR")"
  contents="$(dirname "$developer")"
  require_file "$contents/Info.plist" "Xcode Info.plist not found beside ARC_DEVELOPER_DIR ($contents)"
  xcode_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$contents/Info.plist" 2>/dev/null)" || die "could not read the Xcode version from $contents/Info.plist"
  [ "$xcode_version" = 26.3 ] || die "ARC_DEVELOPER_DIR is Xcode $xcode_version, not 26.3"
  xcode_build="$(/usr/libexec/PlistBuddy -c 'Print :ProductBuildVersion' "$contents/version.plist" 2>/dev/null)" || die "could not read the Xcode build from $contents/version.plist"
  sdk="$(DEVELOPER_DIR="$developer" xcrun --sdk macosx --show-sdk-version 2>/dev/null)" || die "xcrun --show-sdk-version failed for $developer"
  sdk_path="$(DEVELOPER_DIR="$developer" xcrun --sdk macosx --show-sdk-path 2>/dev/null)" || die "xcrun --show-sdk-path failed for $developer"
  [ -n "$sdk" ] || die "xcrun returned an empty SDK version"
  case "$(real_path "$sdk_path")/" in
    "$developer"/*) ;;
    *) die "xcrun resolved the macOS SDK outside ARC_DEVELOPER_DIR: $sdk_path" ;;
  esac
  pin="$(dirname "$ARC_CHROMIUM_SRC")/XCODE_PIN"
  if [ -f "$pin" ]; then
    pin_build="$(sed -n 's/^Build version //p' "$pin" | head -n 1)"
    pin_sdk="$(awk '/^xcrun --show-sdk-version:/{getline; print; exit}' "$pin")"
    [ -n "$pin_build" ] && [ -n "$pin_sdk" ] || die "could not parse $pin"
    [ "$xcode_build" = "$pin_build" ] || die "Xcode build $xcode_build does not match $pin ($pin_build)"
    [ "$sdk" = "$pin_sdk" ] || die "SDK $sdk does not match $pin ($pin_sdk)"
    references=$((references + 1))
  fi
  previous_binary="$ARC_CHROMIUM_SRC/out/OfficialPGO/ArcCore.framework/Versions/A/ArcCore"
  if [ -f "$previous_binary" ]; then
    previous_sdk="$(macho_sdk_version "$previous_binary")" || die "could not read the SDK version from $previous_binary"
    [ "$sdk" = "$previous_sdk" ] || die "SDK pin mismatch: Xcode reports $sdk, the previous official build used $previous_sdk"
    references=$((references + 1))
  fi
  [ "$references" -gt 0 ] || die "no SDK reference: neither $pin nor $previous_binary exists"
  echo "Xcode $xcode_version ($xcode_build), SDK $sdk at $developer, checked against $references reference(s)"
}

gate_finish main pre
