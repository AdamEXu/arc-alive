#!/bin/bash
# Build a keep-alive copy of a known-good Arc release from the user's own copy.
#   apply.sh [--shell] [--store PATH] /path/to/Arc.app [destination.app]
# The source is never modified. Binaries are expected in bin/ beside this
# script in a release package, or in build/ in a source checkout.
# KEEPALIVE_SIGNING_IDENTITY: a codesign identity to use instead, or "-" for ad hoc.
# KEEPALIVE_SKIP_KEYCHAIN_GRANT=1: sign and inject only; the caller grants later.
# ARCCORE: a replacement ArcCore.framework to install in the copy.
# ARCCORE_TREE_SHA256: its tree hash, when the caller already knows it.
# KEEPALIVE_SOURCE_VERIFIED=1: the caller has verified the source's executable hash.
# KEEPALIVE_BUILD_ID: recorded in the copy's keepalive-install.txt.
# KEEPALIVE_SKIP_VERIFY=1: the caller verifies the finished copy's signature.
set -euo pipefail

DYLIB_NAME="ArcKeepAlive.dylib"
INSTALL_NAME="@executable_path/../Frameworks/$DYLIB_NAME"
CONFIG_DIR="$HOME/Library/Application Support/Arc Alive"
LEGACY_CONFIG_DIR="$HOME/Library/Application Support/Arc Keep-Alive"
if [ ! -f "$CONFIG_DIR/config.json" ] && [ -d "$LEGACY_CONFIG_DIR" ]; then
  CONFIG_DIR="$LEGACY_CONFIG_DIR"
fi

HERE="$(cd "$(dirname "$0")" && pwd)"
KNOWN_RELEASES="$HERE/known-releases.txt"
if [ -x "$HERE/bin/inject" ]; then
  BINDIR="$HERE/bin"
  DYLIB="$HERE/$DYLIB_NAME"
else
  BINDIR="$HERE/build"
  DYLIB="$HERE/build/$DYLIB_NAME"
fi
INJECT="$BINDIR/inject"
GRANT="$BINDIR/keychain-grant"
[ -x "$INJECT" ] || { echo "error: inject helper missing; run make or use a release package" >&2; exit 1; }
[ -f "$DYLIB" ] || { echo "error: $DYLIB_NAME missing; run make or use a release package" >&2; exit 1; }

SHELL_FORMAT=1
STORE_ROOT="${KEEPALIVE_STORE_ROOT:-}"
ARGS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --shell)
      SHELL_FORMAT=2
      ;;
    --store)
      shift
      [ $# -gt 0 ] || { echo "error: --store requires a path" >&2; exit 2; }
      STORE_ROOT="$1"
      ;;
    *)
      ARGS+=("$1")
      ;;
  esac
  shift
done
STORE_ROOT="${STORE_ROOT%/}"
if [ -z "$STORE_ROOT" ]; then
  STORE_ROOT_FILE="$(cd "$(dirname "$0")" && pwd)/store-root.txt"
  [ -f "$STORE_ROOT_FILE" ] || { echo "error: store-root.txt missing beside apply.sh" >&2; exit 1; }
  STORE_ROOT="$(sed -n '1p' "$STORE_ROOT_FILE")"
  STORE_ROOT="${STORE_ROOT%/}"
fi
SRC="${ARGS[0]:?usage: apply.sh [--shell] [--store PATH] /path/to/Arc.app [destination.app]}"
SRC="${SRC%/}"
DEST="${ARGS[1]:-$HOME/Applications/Arc Alive.app}"
DEST="${DEST%/}"

die() { echo "error: $*" >&2; exit 1; }
sha256() { local out; out="$(/usr/bin/openssl dgst -sha256 "$1" 2>/dev/null)" && echo "${out##* }" || shasum -a 256 "$1" | awk '{print $1}'; }
plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$SRC/Contents/Info.plist" 2>/dev/null || true; }

[ -d "$SRC/Contents" ] || die "$SRC is not an app bundle"
[ "$(plist CFBundleIdentifier)" = "company.thebrowser.Browser" ] || die "not Arc"
[ -f "$KNOWN_RELEASES" ] || die "$KNOWN_RELEASES missing"
VERSION="$(plist CFBundleShortVersionString)"
BUILD="$(plist CFBundleVersion)"
EXPECTED_SHA256=""
while read -r v b h; do
  [ -n "$v" ] || continue
  if [ "$VERSION" = "$v" ] && [ "$BUILD" = "$b" ]; then
    EXPECTED_SHA256="$h"
    break
  fi
done < "$KNOWN_RELEASES"
[ -n "$EXPECTED_SHA256" ] || die "unsupported Arc $VERSION (build $BUILD); see $KNOWN_RELEASES"
if [ "${KEEPALIVE_SOURCE_VERIFIED:-}" != 1 ]; then
  SUM="$(sha256 "$SRC/Contents/MacOS/Arc")"
  [ "$SUM" = "$EXPECTED_SHA256" ] || die "Contents/MacOS/Arc SHA-256 mismatch for Arc $VERSION (build $BUILD): $SUM"
fi
[ "$(cd "$(dirname "$DEST")" 2>/dev/null && pwd)/$(basename "$DEST")" != "$(cd "$(dirname "$SRC")" && pwd)/$(basename "$SRC")" ] || die "destination must differ from source"
[ ! -e "$DEST" ] || die "$DEST exists; move it away first"

ENGINE="${ARCCORE:-}"
if [ "$SHELL_FORMAT" = 2 ] && [ -n "$ENGINE" ]; then
  die "ARCCORE cannot be used with --shell; install engines through the store"
fi
if [ -n "$ENGINE" ]; then
  ENGINE="$(cd "$ENGINE" 2>/dev/null && pwd -P)" || die "ARCCORE: $ARCCORE not found"
  echo "[*] Checking replacement engine $ENGINE"
  "$HERE/check-engine.sh" "$ENGINE" "$SRC/Contents/MacOS/Arc" || die "$ENGINE is not a drop-in ArcCore.framework for Arc $VERSION (build $BUILD)"
  ENGINE_VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$ENGINE/Versions/A/Resources/Info.plist")"
  ENGINE_TREE_SHA256="${ARCCORE_TREE_SHA256:-}"
  if [ -z "$ENGINE_TREE_SHA256" ]; then
    ENGINE_TREE_SHA256="$(cd "$ENGINE" && { find . -type l -print0 | LC_ALL=C sort -z | while IFS= read -r -d '' l; do echo "link $l -> $(readlink "$l")"; done
      find . -type f -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256; } | shasum -a 256 | awk '{print $1}')"
  fi
fi

echo "[*] Copying $SRC -> $DEST"
mkdir -p "$(dirname "$DEST")"
ditto --clone "$SRC" "$DEST"
LOCAL_NETWORK_DESCRIPTION='Arc opens websites and services on your local network when you enter their addresses.'
if ! /usr/libexec/PlistBuddy -c 'Print :NSLocalNetworkUsageDescription' "$DEST/Contents/Info.plist" >/dev/null 2>&1; then
  /usr/libexec/PlistBuddy -c "Add :NSLocalNetworkUsageDescription string $LOCAL_NETWORK_DESCRIPTION" "$DEST/Contents/Info.plist"
fi
if [ "$SHELL_FORMAT" = 2 ]; then
  echo "[*] Linking ArcCore.framework into $STORE_ROOT"
  rm -rf "$DEST/Contents/Frameworks/ArcCore.framework"
  ln -s "$STORE_ROOT/Active/ArcCore.framework" "$DEST/Contents/Frameworks/ArcCore.framework"
elif [ -n "$ENGINE" ]; then
  echo "[*] Replacing ArcCore.framework"
  rm -rf "$DEST/Contents/Frameworks/ArcCore.framework"
  ditto --clone "$ENGINE" "$DEST/Contents/Frameworks/ArcCore.framework"
  cat > "$DEST/Contents/Resources/keepalive-engine.txt" <<EOF2
source: $ENGINE
version: $ENGINE_VERSION
tree-sha256: $ENGINE_TREE_SHA256
EOF2
fi
if [ "$SHELL_FORMAT" = 2 ]; then
  cat > "$DEST/Contents/Resources/keepalive-install.txt" <<EOF2
format: 2
store: $STORE_ROOT
EOF2
else
  cat > "$DEST/Contents/Resources/keepalive-install.txt" <<EOF2
format: 1
engine: $([ -n "$ENGINE" ] && echo replacement || echo official)
source: $VERSION $BUILD
build-id: ${KEEPALIVE_BUILD_ID:-}
EOF2
fi
xattr -crs "$DEST" 2>/dev/null || true
icon_name="$(printf 'Icon\r')"
rm -f "$DEST/$icon_name"
rm -f "$DEST/Contents/embedded.provisionprofile"

echo "[*] Injecting $DYLIB_NAME"
if [ "$SHELL_FORMAT" = 2 ]; then
  rm -f "$DEST/Contents/Frameworks/$DYLIB_NAME"
  ln -s "$STORE_ROOT/Active/Runtime/ArcKeepAlive.dylib" "$DEST/Contents/Frameworks/$DYLIB_NAME"
else
  cp "$DYLIB" "$DEST/Contents/Frameworks/$DYLIB_NAME"
fi
codesign --remove-signature "$DEST/Contents/MacOS/Arc" >/dev/null 2>&1 || true
"$INJECT" "$DEST/Contents/MacOS/Arc" "$INSTALL_NAME" >/dev/null

# KEEPALIVE_DEBUG=1 lets a debugger attach; the test scripts rely on it.
DEBUGGABLE=false
[ -n "${KEEPALIVE_DEBUG:-}" ] && DEBUGGABLE=true
ENT="$(mktemp -d)"
trap 'rm -rf "$ENT"' EXIT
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
  echo "    If a password prompt appears next, type your Mac login password and press Return; nothing is shown while you type. It lets macOS use the local signing certificate."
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

sign() { codesign --force --sign "$IDENTITY" --timestamp=none ${SIGNOPTS[@]+"${SIGNOPTS[@]}"} --generate-entitlement-der "$@" 2>&1 | sed '/replacing existing signature/d' >&2; }

echo "[*] Re-signing ($([ "$IDENTITY" = "-" ] && echo "ad hoc" || echo "identity $IDENTITY"), no hardened runtime)"
while IFS= read -r f; do sign "$f"; done < <(find "$DEST/Contents" -type f -name "*.dylib")
SPARKLE="$DEST/Contents/Frameworks/Sparkle.framework/Versions/B"
for x in "$SPARKLE"/XPCServices/*.xpc "$SPARKLE/Updater.app" "$SPARKLE/Autoupdate"; do
  [ -e "$x" ] && sign --entitlements "$ENT/helper.plist" "$x"
done
# In a shell, ArcCore.framework is a link into the store: signing through it
# would rewrite the publisher-signed engine that every account shares.
if [ "$SHELL_FORMAT" != 2 ]; then
  HELPERS="$DEST/Contents/Frameworks/ArcCore.framework/Versions/A/Helpers"
  for a in "$HELPERS"/*.app "$HELPERS/app_mode_loader"; do
    [ -e "$a" ] && sign --entitlements "$ENT/helper.plist" "$a"
  done
fi
for fw in "$DEST"/Contents/Frameworks/*.framework; do
  [ ! -L "$fw" ] || continue
  sign "$fw"
done
for p in "$DEST"/Contents/PlugIns/*; do [ -e "$p" ] && sign "$p"; done
sign --entitlements "$ENT/app.plist" ${REQ[@]+"${REQ[@]}"} "$DEST"
if [ "${KEEPALIVE_SKIP_VERIFY:-}" != 1 ]; then
  if [ "$SHELL_FORMAT" = 2 ]; then
    codesign --verify --deep --strict=sideband "$DEST"
  else
    codesign --verify --deep --strict "$DEST"
  fi
fi
codesign -d -r- "$DEST" 2>/dev/null | sed -n 's/^[# ]*designated => /    Designated requirement: /p'

if [ -z "${KEEPALIVE_SKIP_KEYCHAIN_GRANT:-}" ]; then
  echo "[*] Allowing the copy to read \"Arc Safe Storage\" from the login keychain"
  echo "    If a password prompt appears next, type your Mac login password and press Return; nothing is shown while you type. It lets the patched Arc keep using your existing Arc data."
  set +e
  "$GRANT" "Arc Safe Storage" "Arc" "$DEST"
  GRANT_STATUS=$?
  set -e
  case "$GRANT_STATUS" in
    0) ;;
    3) echo "    No such item: Arc has never run as this user. The copy will create a new key." ;;
    *) echo "    Not granted. On first launch macOS will ask for the login keychain password; choose \"Always Allow\"." ;;
  esac
fi

# Only settings that differ from the built-in defaults belong in config.json:
# anything copied here would stop following the defaults of later runtimes.
if [ ! -f "$CONFIG_DIR/config.json" ]; then
  mkdir -p "$CONFIG_DIR"
  printf '{\n  "version": 2\n}\n' > "$CONFIG_DIR/config.json"
  echo "[*] Wrote $CONFIG_DIR/config.json"
fi

echo "[*] Done: $DEST"
echo "    Quit any running Arc before opening the keep-alive copy; both use the same profile."
