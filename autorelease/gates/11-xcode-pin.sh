#!/bin/bash
set -euo pipefail
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
gate_init "$@"

main() {
  local plist xcode_version sdk previous_binary previous_sdk
  [ -n "${ARC_DEVELOPER_DIR:-}" ] || die "ARC_DEVELOPER_DIR is not set"
  require_dir "$ARC_DEVELOPER_DIR" "ARC_DEVELOPER_DIR does not exist: $ARC_DEVELOPER_DIR"
  plist="$(cd "$ARC_DEVELOPER_DIR/.." 2>/dev/null && pwd)/Info.plist"
  require_file "$plist" "Xcode Info.plist not found beside ARC_DEVELOPER_DIR"
  xcode_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist" 2>/dev/null)" || die "could not read Xcode version from $plist"
  [ "$xcode_version" = 26.3 ] || die "DEVELOPER_DIR is Xcode $xcode_version, not 26.3"
  sdk="$(DEVELOPER_DIR="$ARC_DEVELOPER_DIR" xcrun --show-sdk-version 2>/dev/null)" || die "xcrun --show-sdk-version failed for $ARC_DEVELOPER_DIR"
  [ -n "$sdk" ] || die "xcrun --show-sdk-version returned an empty SDK version"
  previous_binary="$ARC_CHROMIUM_SRC/out/OfficialPGO/ArcCore.framework/Versions/A/ArcCore"
  require_file "$previous_binary" "previous official engine missing: $previous_binary"
  previous_sdk="$(otool -l "$previous_binary" | awk '/LC_BUILD_VERSION/{found=1} found && /    sdk /{print $2; exit}')" || die "could not read SDK version from $previous_binary"
  [ -n "$previous_sdk" ] || die "no LC_BUILD_VERSION sdk entry in previous official engine"
  [ "$sdk" = "$previous_sdk" ] || die "SDK pin mismatch: Xcode reports $sdk, previous release was built with $previous_sdk"
  echo "Xcode $xcode_version, SDK $sdk"
}

gate_finish main pre
