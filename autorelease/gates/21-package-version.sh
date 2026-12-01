#!/bin/bash
set -euo pipefail
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
gate_init "$@"

main() {
  local plist version package_version bundle_version
  gate_unpack_engine
  plist="$FRAMEWORK_DIR/Versions/A/Resources/Info.plist"
  require_file "$plist" "framework Info.plist missing"
  version="$(target_version)"
  package_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist" 2>/dev/null)" || die "could not read CFBundleShortVersionString"
  [ "$package_version" = "$version" ] || die "framework version $package_version does not match target $version"
  bundle_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist" 2>/dev/null)" || die "could not read CFBundleVersion"
  [ "$bundle_version" = "$(printf '%s' "$version" | cut -d. -f3-4)" ] || die "framework bundle version $bundle_version does not match target $version"
  [ "$(/usr/libexec/PlistBuddy -c 'Print :ArcAliveExternalFramework' "$plist" 2>/dev/null)" = true ] || die "ArcAliveExternalFramework is not true"
  echo "framework version $package_version ($bundle_version)"
}

gate_finish main build
