#!/bin/bash
# Checks that a replacement ArcCore.framework can stand in for the one in
# a supported Arc build. Read only; prints one line per check.
#   check-engine.sh /path/to/ArcCore.framework /path/to/official/Contents/MacOS/Arc
set -euo pipefail

FW="${1:?usage: check-engine.sh ArcCore.framework Arc-binary}"
FW="${FW%/}"
APP_BIN="${2:?usage: check-engine.sh ArcCore.framework Arc-binary}"
INSTALL_NAME="@executable_path/../Frameworks/ArcCore.framework/Versions/A/ArcCore"
BUNDLE_ID="company.thebrowser.browser.framework"
VERSION_RE="${ARCCORE_VERSION_RE:-^(15[6-9]|1[6-9][0-9])\.[0-9]+\.[0-9]+\.[0-9]+$}"
HERE="$(cd "$(dirname "$0")" && pwd)"
if [ -x "$HERE/bin/macho-scan" ]; then
  SCAN="$HERE/bin/macho-scan"
else
  SCAN="$HERE/build/macho-scan"
fi
[ -x "$SCAN" ] || { echo "error: macho-scan helper missing; run make or use a release package" >&2; exit 1; }

FAILED=0
ok() { echo "    ok    $*"; }
fail() { echo "    FAIL  $*" >&2; FAILED=1; }
check() { local msg="$1"; shift; if "$@"; then ok "$msg"; else fail "$msg"; fi; }

BIN="$FW/Versions/A/ArcCore"
INFO="$FW/Versions/A/Resources/Info.plist"
[ -d "$FW" ] || { fail "$FW is not a directory"; exit 1; }
[ -f "$BIN" ] || { fail "$BIN missing"; exit 1; }
[ -f "$INFO" ] || { fail "$INFO missing"; exit 1; }

check "Versions/Current -> A" test "$(readlink "$FW/Versions/Current" || true)" = A
for n in ArcCore Helpers Libraries Resources; do
  check "$n -> Versions/Current/$n" test "$(readlink "$FW/$n" || true)" = "Versions/Current/$n"
done

key() { /usr/libexec/PlistBuddy -c "Print :$1" "$INFO" 2>/dev/null || true; }
check "CFBundleIdentifier $BUNDLE_ID ($(key CFBundleIdentifier))" test "$(key CFBundleIdentifier)" = "$BUNDLE_ID"
check "CFBundleExecutable ArcCore ($(key CFBundleExecutable))" test "$(key CFBundleExecutable)" = ArcCore
check "CFBundleShortVersionString is Chromium 156 or newer ($(key CFBundleShortVersionString))" grep -qE -- "$VERSION_RE" <<<"$(key CFBundleShortVersionString)"

if [ "$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" = 1 ]; then
  ARCH=arm64
else
  ARCH=x86_64
fi

ID="$("$SCAN" install-name "$BIN" 2>/dev/null || true)"
check "install name $INSTALL_NAME ($ID)" test "$ID" = "$INSTALL_NAME"
COMPAT="$("$SCAN" compat-version "$BIN" "$ARCH" 2>/dev/null || true)"
REQ_COMPAT="$("$SCAN" required-compat "$APP_BIN" "$ARCH" "$INSTALL_NAME" 2>/dev/null || true)"
version_ge() { [ "$(printf '%s\n%s\n' "$2" "$1" | sort -t. -k1,1n -k2,2n -k3,3n | head -n 1)" = "$2" ]; }
if [ -z "$REQ_COMPAT" ]; then
  fail "ArcCore load command in the $ARCH slice of the Arc binary"
elif version_ge "${COMPAT:-0}" "$REQ_COMPAT"; then
  ok "compatibility version $COMPAT satisfies Arc requirement $REQ_COMPAT"
else
  fail "compatibility version too low: Arc requires $REQ_COMPAT, engine provides ${COMPAT:-none}"
fi

ARCHS="$("$SCAN" archs "$BIN" 2>/dev/null | tr '\n' ' ' || true)"
check "$ARCH slice for this Mac ($ARCHS)" grep -qw "$ARCH" <<<"$ARCHS"

IMPORTS="$("$SCAN" imports "$APP_BIN" "$ARCH" "$INSTALL_NAME" 2>/dev/null | sort -u || true)"
EXPORTS="$("$SCAN" exports "$BIN" "$ARCH" 2>/dev/null | sort -u || true)"
CLASSES="$(printf '%s\n' "$IMPORTS" | grep -c '^_OBJC_CLASS_[$]_Arc' || true)"
MISSING="$(comm -23 <(printf '%s\n' "$IMPORTS") <(printf '%s\n' "$EXPORTS") | sed '/^$/d')"
IMPORT_COUNT="$(printf '%s\n' "$IMPORTS" | sed '/^$/d' | wc -l | tr -d ' ')"
check "official app imports Arc* classes ($CLASSES)" test "$CLASSES" -gt 0
check "all $IMPORT_COUNT symbols the app imports from ArcCore exported${MISSING:+, missing: $(tr "\n" " " <<<"$MISSING")}" test -z "$MISSING"

exit "$FAILED"
