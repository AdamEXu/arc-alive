#!/bin/bash
# Build a keep-alive copy of Arc 1.170.0 from the user's own copy.
#   apply.sh /path/to/Arc.app [destination.app]
# The source is never modified. The copy gets the keep-alive dylib, is
# re-signed with a local self-signed identity (ad hoc if that is unavailable),
# and a default config is written if none exists.
# KEEPALIVE_SIGNING_IDENTITY: a codesign identity to use instead, or "-" for ad hoc.
# ARCCORE: a replacement ArcCore.framework to install in the copy.
set -euo pipefail

EXPECTED_VERSION="1.170.0"
EXPECTED_BUILD="89123"
EXPECTED_SHA256="25af5f4eaaae5aca25021f2737e90cc4d41fdf195c4a5c4012ea31a1bba4b86a"
DYLIB_NAME="ArcKeepAlive.dylib"
INSTALL_NAME="@executable_path/../Frameworks/$DYLIB_NAME"
CONFIG_DIR="$HOME/Library/Application Support/Arc Keep-Alive"

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="${1:?usage: apply.sh /path/to/Arc.app [destination.app]}"
SRC="${SRC%/}"
DEST="${2:-$HOME/Applications/Arc Keep-Alive.app}"
DEST="${DEST%/}"

die() { echo "error: $*" >&2; exit 1; }
plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$SRC/Contents/Info.plist" 2>/dev/null || true; }

[ -d "$SRC/Contents" ] || die "$SRC is not an app bundle"
[ "$(plist CFBundleIdentifier)" = "company.thebrowser.Browser" ] || die "not Arc"
[ "$(plist CFBundleShortVersionString)" = "$EXPECTED_VERSION" ] || die "Arc $EXPECTED_VERSION required, found $(plist CFBundleShortVersionString)"
[ "$(plist CFBundleVersion)" = "$EXPECTED_BUILD" ] || die "build $EXPECTED_BUILD required, found $(plist CFBundleVersion)"
SUM="$(shasum -a 256 "$SRC/Contents/MacOS/Arc" | awk '{print $1}')"
[ "$SUM" = "$EXPECTED_SHA256" ] || die "Contents/MacOS/Arc SHA-256 mismatch ($SUM)"
[ "$(cd "$(dirname "$DEST")" 2>/dev/null && pwd)/$(basename "$DEST")" != "$(cd "$(dirname "$SRC")" && pwd)/$(basename "$SRC")" ] || die "destination must differ from source"
[ ! -e "$DEST" ] || die "$DEST exists; move it away first"

ENGINE="${ARCCORE:-}"
if [ -n "$ENGINE" ]; then
  ENGINE="$(cd "$ENGINE" 2>/dev/null && pwd -P)" || die "ARCCORE: $ARCCORE not found"
  echo "[*] Checking replacement engine $ENGINE"
  "$HERE/check-engine.sh" "$ENGINE" "$SRC/Contents/MacOS/Arc" || die "$ENGINE is not a drop-in ArcCore.framework for Arc $EXPECTED_VERSION"
  ENGINE_VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$ENGINE/Versions/A/Resources/Info.plist")"
  ENGINE_SHA256="$(shasum -a 256 "$ENGINE/Versions/A/ArcCore" | awk '{print $1}')"
  ENGINE_TREE_SHA256="$(cd "$ENGINE" && { find . -type l -print0 | LC_ALL=C sort -z | while IFS= read -r -d '' l; do echo "link $l -> $(readlink "$l")"; done
    find . -type f -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256; } | shasum -a 256 | awk '{print $1}')"
fi

echo "[*] Building"
make -C "$HERE" >/dev/null

echo "[*] Copying $SRC -> $DEST"
mkdir -p "$(dirname "$DEST")"
ditto "$SRC" "$DEST"
if [ -n "$ENGINE" ]; then
  echo "[*] Replacing ArcCore.framework with $ENGINE"
  rm -rf "$DEST/Contents/Frameworks/ArcCore.framework"
  ditto "$ENGINE" "$DEST/Contents/Frameworks/ArcCore.framework"
  cat > "$DEST/Contents/Resources/keepalive-engine.txt" <<EOF
source: $ENGINE
version: $ENGINE_VERSION
arccore-sha256: $ENGINE_SHA256
tree-sha256: $ENGINE_TREE_SHA256
EOF
fi
xattr -cr "$DEST"
# Team-bound provisioning; meaningless once the bundle is signed ad hoc.
mv "$DEST/Contents/embedded.provisionprofile" "$(mktemp -d)/" 2>/dev/null || true

echo "[*] Injecting $DYLIB_NAME"
cp "$HERE/build/$DYLIB_NAME" "$DEST/Contents/Frameworks/$DYLIB_NAME"
codesign --remove-signature "$DEST/Contents/MacOS/Arc"
python3 "$HERE/inject.py" "$DEST/Contents/MacOS/Arc" "$INSTALL_NAME"

# KEEPALIVE_DEBUG=1 lets a debugger attach; the test scripts rely on it.
DEBUGGABLE=false
[ -n "${KEEPALIVE_DEBUG:-}" ] && DEBUGGABLE=true
ENT="$(mktemp -d)"
cat > "$ENT/app.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>com.apple.security.cs.disable-library-validation</key><true/>
  <key>com.apple.security.cs.allow-jit</key><true/>
  <key>com.apple.security.get-task-allow</key><$DEBUGGABLE/>
  <key>com.apple.security.device.audio-input</key><true/>
  <key>com.apple.security.device.camera</key><true/>
  <key>com.apple.security.personal-information.location</key><true/>
</dict>
</plist>
PLIST
cat > "$ENT/helper.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>com.apple.security.cs.disable-library-validation</key><true/>
  <key>com.apple.security.cs.allow-jit</key><true/>
</dict>
</plist>
PLIST

IDENTITY="${KEEPALIVE_SIGNING_IDENTITY:-}"
SIGNOPTS=()
REQ=()
if [ -z "$IDENTITY" ]; then
  if IDENTITY="$("$HERE/signing-identity.sh" --create)"; then
    IDENTITY="$(echo "$IDENTITY" | tr A-F a-f)"
    # A signing time would make every signature, and so every cdhash, unique;
    # identical rebuilds would then need a new Keychain grant.
    SIGNOPTS=(--signing-time=none)
    # Pinned to the certificate rather than the default, so 1Password and the
    # Keychain see the same requirement after every rebuild.
    REQ=(-r="designated => identifier \"company.thebrowser.Browser\" and certificate leaf = H\"$IDENTITY\"")
  else
    IDENTITY="-"
    echo "    No local signing identity; signing ad hoc. Keychain and 1Password will ask again after every rebuild."
  fi
fi

sign() { codesign --force --sign "$IDENTITY" --timestamp=none ${SIGNOPTS[@]+"${SIGNOPTS[@]}"} --generate-entitlement-der "$@" 2>&1 | { grep -v "replacing existing signature" || true; } >&2; }

echo "[*] Re-signing ($([ "$IDENTITY" = "-" ] && echo "ad hoc" || echo "identity $IDENTITY"), no hardened runtime)"
while IFS= read -r f; do sign "$f"; done < <(find "$DEST/Contents" -type f -name "*.dylib")
SPARKLE="$DEST/Contents/Frameworks/Sparkle.framework/Versions/B"
for x in "$SPARKLE"/XPCServices/*.xpc "$SPARKLE/Updater.app" "$SPARKLE/Autoupdate"; do
  [ -e "$x" ] && sign --entitlements "$ENT/helper.plist" "$x"
done
HELPERS="$DEST/Contents/Frameworks/ArcCore.framework/Versions/A/Helpers"
for a in "$HELPERS"/*.app "$HELPERS/app_mode_loader"; do
  [ -e "$a" ] && sign --entitlements "$ENT/helper.plist" "$a"
done
for fw in "$DEST"/Contents/Frameworks/*.framework; do sign "$fw"; done
for p in "$DEST"/Contents/PlugIns/*; do [ -e "$p" ] && sign "$p"; done
sign --entitlements "$ENT/app.plist" ${REQ[@]+"${REQ[@]}"} "$DEST"
codesign --verify --deep --strict "$DEST"
codesign -d -r- "$DEST" 2>/dev/null | sed -n 's/^[# ]*designated => /    Designated requirement: /p'

# Chromium's cookie, password and tracked-preference protection is keyed by
# this item. Its ACL trusts only the vendor-signed Arc, so the copy is added to
# it; otherwise macOS asks at every launch, and a refusal would make Chromium
# reset protected settings.
echo "[*] Allowing the copy to read \"Arc Safe Storage\" from the login keychain"
set +e
"$HERE/build/keychain-grant" "Arc Safe Storage" "Arc" "$DEST"
GRANT=$?
set -e
case "$GRANT" in
  0) ;;
  3) echo "    No such item: Arc has never run as this user. The copy will create a new key." ;;
  *) echo "    Not granted. On first launch macOS will ask for the login keychain password; choose \"Always Allow\"." ;;
esac

if [ ! -f "$CONFIG_DIR/config.json" ]; then
  mkdir -p "$CONFIG_DIR"
  cp "$HERE/config.default.json" "$CONFIG_DIR/config.json"
  echo "[*] Wrote $CONFIG_DIR/config.json"
fi

echo "[*] Done: $DEST"
echo "    Quit any running Arc before opening the keep-alive copy; both use the same profile."
