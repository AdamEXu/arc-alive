#!/bin/bash
set -Eeuo pipefail

OFFLINE=0
APP_OVERRIDE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --offline) OFFLINE=1 ;;
    --app)
      shift
      [ $# -gt 0 ] || { echo "--app needs a path" >&2; exit 2; }
      APP_OVERRIDE="${1%/}"
      ;;
    *) echo "usage: Install Arc Alive.command [--offline] [--app /path/to/Arc.app]" >&2; exit 2 ;;
  esac
  shift
done

ROOT="$(cd "$(dirname "$0")" && pwd)"
PAYLOAD="$ROOT/Payload"
if [ ! -f "$PAYLOAD/common.sh" ]; then
  echo "The installer folder is incomplete. Unzip it again and keep all its files together."
  exit 1
fi
. "$PAYLOAD/common.sh"
start_log install
trap finish EXIT

say "Arc Alive installer"

for required in \
  "$PAYLOAD/apply.sh" "$PAYLOAD/check-engine.sh" "$PAYLOAD/signing-identity.sh" \
  "$PAYLOAD/config.default.json" "$PAYLOAD/known-releases.txt" "$PAYLOAD/pinned-release.txt" \
  "$PAYLOAD/ArcKeepAlive.dylib" \
  "$PAYLOAD/bin/inject" "$PAYLOAD/bin/macho-scan" "$PAYLOAD/bin/keychain-grant" "$PAYLOAD/bin/app-swap"; do
  [ -e "$required" ] || fail "The installer folder is incomplete. Unzip it again and keep all its files together."
done
read_pinned_release || fail "The installer folder is damaged. Download Arc Alive again."
xattr -dr com.apple.quarantine "$ROOT" 2>/dev/null || true

ENGINE=""
[ -d "$ROOT/Engine/ArcCore.framework" ] && ENGINE="$ROOT/Engine/ArcCore.framework"
if [ -n "$ENGINE" ] && [ "$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" != 1 ]; then
  fail "This Arc Alive package works only on Macs with Apple silicon."
fi
log "package $ROOT, pinned Arc $PIN_VERSION ($PIN_BUILD), engine ${ENGINE:-official}, destination $DESTAPP"

check_destination
preflight_app_management
recover_leftovers

if is_arc_alive "$DESTAPP"; then
  MODE=update
elif [ -e "$DESTAPP" ]; then
  MODE=replace
else
  MODE=fresh
  if [ "$(app_value "$HOME/Applications/Arc.app" CFBundleIdentifier)" = "company.thebrowser.Browser" ]; then
    fail "Arc is in the Applications folder inside your home folder. Drag it to the main Applications folder, then open this installer again."
  fi
fi
log "mode $MODE"

INSTALLED_BUILD=""
if [ "$MODE" != fresh ]; then
  [ "$(app_value "$DESTAPP" CFBundleIdentifier)" = "company.thebrowser.Browser" ] ||
    fail "$(pretty_path "$DESTAPP") is not Arc. Move it out of Applications, then open this installer again."
  INSTALLED_BUILD="$(app_value "$DESTAPP" CFBundleVersion)"
  log "installed Arc $(app_value "$DESTAPP" CFBundleShortVersionString) ($INSTALLED_BUILD)"
  case "$INSTALLED_BUILD" in *[!0-9]*|"") fail "Arc in Applications could not be read. Reinstall Arc, then open this installer again." ;; esac
fi

# Never replace Arc with an older build: a newer Arc is usable only if it is
# itself a known-good untouched release.
LOCAL_ONLY=0
if [ -n "$INSTALLED_BUILD" ] && [ "$INSTALLED_BUILD" -gt "$PIN_BUILD" ]; then
  if [ "$MODE" = replace ] && validate_stock_app "$DESTAPP"; then
    LOCAL_ONLY=1
  else
    log "installed build $INSTALLED_BUILD is newer than pinned $PIN_BUILD: ${CHECK_REASON:-patched copy}"
    fail "Your Arc is newer than this installer supports. Get the latest Arc Alive installer."
  fi
fi

if ! AUTH_USER_ID="$(plutil -extract session.user.id raw -expect string -o - "$PROFILE/StorableAuthState.json" 2>/dev/null)" || [ -z "$AUTH_USER_ID" ]; then
  fail "Sign in to Arc first: open Arc, make sure you are signed in, quit Arc, then open this installer again."
fi

INSTALLED_ENGINE=""
INSTALLED_TREE=""
if [ "$MODE" = update ]; then
  INSTALLED_ENGINE="$(engine_version_of_app "$DESTAPP")"
  INSTALLED_TREE="$(engine_tree_of_app "$DESTAPP")"
fi
NEW_ENGINE=""
NEW_TREE=""
if [ -n "$ENGINE" ]; then
  NEW_ENGINE="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ENGINE/Versions/A/Resources/Info.plist" 2>/dev/null || true)"
  NEW_TREE="$(cat "$ROOT/Engine/tree-sha256.txt" 2>/dev/null || true)"
  [ -n "$NEW_TREE" ] || NEW_TREE="$(framework_tree_hash "$ENGINE")"
fi
log "installed engine ${INSTALLED_ENGINE:-none} ${INSTALLED_TREE:-official}, package engine ${NEW_ENGINE:-official} ${NEW_TREE}"
engine_downgrade() {
  fail "Arc Alive is installed with a newer engine than this installer has. Get the latest Arc Alive installer."
}
if [ -n "$INSTALLED_TREE" ] && [ -z "$ENGINE" ]; then engine_downgrade; fi
if [ -n "$INSTALLED_ENGINE" ] && [ -n "$NEW_ENGINE" ] && version_lt "$NEW_ENGINE" "$INSTALLED_ENGINE"; then engine_downgrade; fi

build_id() {
  printf 'apply %s\ninject %s\ndylib %s\nengine %s\nsource %s %s\n' \
    "$(sha256_of "$PAYLOAD/apply.sh")" "$(sha256_of "$PAYLOAD/bin/inject")" \
    "$(sha256_of "$PAYLOAD/ArcKeepAlive.dylib")" "${NEW_TREE:-official}" "$1" "$2" |
    /usr/bin/openssl dgst -sha256 | awk '{print $NF}'
}

SIGN_PROMPT=$'Enter your Mac password to finish setting up Arc Alive. Typing is hidden.\nPassword: '
GRANT_PROMPT=$'Enter your Mac password so Arc keeps your saved logins. Typing is hidden.\nPassword: '
grant_keychain() {
  if [ -n "${KEEPALIVE_SKIP_KEYCHAIN_GRANT:-}" ]; then
    log "keychain grant skipped"
    return 0
  fi
  local st=0
  KEEPALIVE_PASSWORD_PROMPT="$GRANT_PROMPT" "$PAYLOAD/bin/keychain-grant" "Arc Safe Storage" "Arc" "$DESTAPP" || st=$?
  log "keychain-grant exit status $st"
  case "$st" in
    0|3) ;;
    *) say "When Arc first opens, macOS asks for your Mac password once. Enter it and choose Always Allow." ;;
  esac
}

if [ "$MODE" = update ] && [ "$(marker_value "$DESTAPP" build-id)" = "$(build_id "$PIN_VERSION" "$PIN_BUILD")" ] &&
   codesign --verify "$DESTAPP"; then
  log "installed copy is this build"
  grant_keychain
  remove_download
  trash_old_copies
  say "Arc Alive is already installed. Open Arc as usual."
  exit 0
fi

NEED_MB=3000
[ -f "$PIN_ZIP_CACHE" ] || NEED_MB=$((NEED_MB + ${PIN_ZIP_SIZE:-500000000} / 1048576))
FREE_MB=$(($(df -kP "$SUPPORT" | awk 'NR==2 {print $4}') / 1024))
log "free ${FREE_MB} MB, need ${NEED_MB} MB"
[ "$FREE_MB" -ge "$NEED_MB" ] ||
  fail "Not enough free disk space. Free up $(((NEED_MB - FREE_MB + 1023) / 1024)) GB more, then open this installer again."

say ""
ask_to_continue "Press Return to install, or close this window to cancel."

SOURCE=""
LEGACY_ORIGINAL="$SUPPORT/Arc-original.app"
if [ "$LOCAL_ONLY" = 1 ]; then
  say "Installing..."
  SOURCE="$DESTAPP"
elif [ -d "$LEGACY_ORIGINAL" ] && say "Installing..." && validate_pinned_app "$LEGACY_ORIGINAL"; then
  SOURCE="$LEGACY_ORIGINAL"
elif download_pinned_zip && { [ -d "$LEGACY_ORIGINAL" ] || say "Installing..."; } && extract_pinned_app; then
  SOURCE="$PINNED_APP"
else
  log "pinned Arc unavailable: $PINNED_PROBLEM"
  FALLBACK="$APP_OVERRIDE"
  [ -n "$FALLBACK" ] || [ "$MODE" != replace ] || FALLBACK="$DESTAPP"
  if [ -n "$FALLBACK" ] && validate_stock_app "$FALLBACK"; then
    SOURCE="$FALLBACK"
    say "Could not download Arc, so the Arc already on this Mac is used instead."
    say "Installing..."
  else
    [ -z "$FALLBACK" ] || log "fallback $FALLBACK unusable: $CHECK_REASON"
    case "$PINNED_PROBLEM" in
      verify) fail "The Arc download could not be verified. Open this installer again to retry." ;;
      disk) fail "Not enough free disk space. Free up some space, then open this installer again." ;;
      *) fail "Could not download Arc. Check your internet connection, then open this installer again." ;;
    esac
  fi
fi
SOURCE_VERSION="$(app_value "$SOURCE" CFBundleShortVersionString)"
SOURCE_BUILD="$(app_value "$SOURCE" CFBundleVersion)"
log "source $SOURCE, Arc $SOURCE_VERSION ($SOURCE_BUILD)"

if [ -z "$ENGINE" ] && [ -n "$INSTALLED_ENGINE" ]; then
  SOURCE_ENGINE="$(engine_version_of_app "$SOURCE")"
  if [ -n "$SOURCE_ENGINE" ] && version_lt "$SOURCE_ENGINE" "$INSTALLED_ENGINE"; then engine_downgrade; fi
fi

ensure_work
BUILD_ID="$(build_id "$SOURCE_VERSION" "$SOURCE_BUILD")"
log "building $WORK/Arc.app, build id $BUILD_ID"
ARCCORE="$ENGINE" ARCCORE_TREE_SHA256="$NEW_TREE" KEEPALIVE_SOURCE_VERIFIED=1 KEEPALIVE_SKIP_KEYCHAIN_GRANT=1 \
  KEEPALIVE_SKIP_VERIFY=1 KEEPALIVE_BUILD_ID="$BUILD_ID" KEEPALIVE_PASSWORD_PROMPT="$SIGN_PROMPT" \
  "$PAYLOAD/apply.sh" "$SOURCE" "$WORK/Arc.app" ||
  fail "Arc could not be patched. Arc was not changed."

wait_for_arc_quit

# A new engine migrates the profile on first launch, and the official engine
# cannot read it afterwards, so one backup is kept from before the first change.
if [ -n "$ENGINE" ] && [ "$NEW_TREE" != "$INSTALLED_TREE" ]; then
  if has_profile_backup; then
    log "keeping the existing profile backup $PROFILE_BACKUP"
  else
    backup_profile || fail "Could not back up your Arc data. Arc was not changed."
  fi
fi

place_app "$WORK/Arc.app" "$DESTDIR/.Arc Alive new.$$.app" ||
  fail "macOS did not allow replacing Arc. Arc was not changed."
if [ "$(marker_value "$DESTAPP" build-id)" != "$BUILD_ID" ] || ! verify_signature "$DESTAPP"; then
  undo_place_app || true
  fail "The patched Arc did not check out after installing, so the previous Arc was put back."
fi
if [ -n "$SWAPPED_OUT" ]; then
  trash_app "$SWAPPED_OUT" "Arc (replaced)" || rm -rf "$SWAPPED_OUT"
fi
lsregister -f "$DESTAPP"

grant_keychain
remove_download
trash_old_copies
if [ -n "$APP_OVERRIDE" ] && [ "$SOURCE" = "$APP_OVERRIDE" ] && [ -e "$APP_OVERRIDE" ]; then
  trash_app "$APP_OVERRIDE" "Arc (official)" ||
    say "Delete the official Arc at $(pretty_path "$APP_OVERRIDE"): it stops working after December 22, 2026."
fi
say "Done. Open Arc as usual."
