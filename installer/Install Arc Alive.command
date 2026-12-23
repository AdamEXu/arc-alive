#!/bin/bash
set -Eeuo pipefail

LAUNCH_ARGS=("$@")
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
if [ -f "$ROOT/.installer/common.sh" ]; then
  . "$ROOT/.installer/common.sh"
elif [ -f "$PAYLOAD/common.sh" ]; then
  . "$PAYLOAD/common.sh"
else
  echo "The installer folder is incomplete. Unzip it again and keep all its files together."
  exit 1
fi
if [ "${ARC_ALIVE_LAUNCHED_BY:-}" = curl ]; then
  RERUN_COMMAND="curl -fsSL https://arc.axu.dev/install | bash"
  [ ${#LAUNCH_ARGS[@]} = 0 ] || RERUN_COMMAND="$RERUN_COMMAND -s --$(printf ' %q' "${LAUNCH_ARGS[@]}")"
fi
start_log install
trap finish EXIT

say "Arc Alive installer"
log "launched by ${ARC_ALIVE_LAUNCHED_BY:-Finder}"

for required in \
  "$PAYLOAD/apply.sh" "$PAYLOAD/check-engine.sh" "$PAYLOAD/signing-identity.sh" \
  "$PAYLOAD/config.default.json" "$PAYLOAD/known-releases.txt" "$PAYLOAD/pinned-release.txt" \
  "$PAYLOAD/ArcKeepAlive.dylib" "$ROOT/.installer/seed-manifest.json" \
  "$PAYLOAD/bin/arc-alive-update" "$PAYLOAD/bin/inject" "$PAYLOAD/bin/macho-scan" "$PAYLOAD/bin/keychain-grant" "$PAYLOAD/bin/app-swap" \
  "$PAYLOAD/bin/arc-alive-import"; do
  [ -e "$required" ] || fail "$(rerun "The installer folder is incomplete. Unzip it again and keep all its files together." "The Arc Alive download is incomplete. Run the install command again:")"
done
read_pinned_release || fail "$(rerun "The installer folder is damaged. Download Arc Alive again." "The Arc Alive download is damaged. Run the install command again:")"
[ "$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" = 1 ] ||
  fail "This Arc Alive package works only on Macs with Apple silicon."
xattr -dr com.apple.quarantine "$ROOT" 2>/dev/null || true

[ -n "$(canonical_store_root 2>/dev/null || true)" ] || fail "$(rerun "The installer folder is damaged. Download Arc Alive again." "The Arc Alive download is damaged. Run the install command again:")"
choose_store_root
log "package $ROOT, pinned Arc $PIN_VERSION ($PIN_BUILD), store $STORE_ROOT, destination $DESTAPP"
if [ "${STORE_SHARED:-1}" != 1 ]; then
  say "/Users/Shared is missing, so this Arc will work only for this Mac account."
fi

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
    fail "Arc is in the Applications folder inside your home folder. Drag it to the main Applications folder, then $(rerun "open this installer again." "run the install command again:")"
  fi
fi
log "mode $MODE"

INSTALLED_BUILD=""
if [ "$MODE" != fresh ]; then
  [ "$(app_value "$DESTAPP" CFBundleIdentifier)" = "company.thebrowser.Browser" ] ||
    fail "$(pretty_path "$DESTAPP") is not Arc. Move it out of Applications, then $(rerun "open this installer again." "run the install command again:")"
  INSTALLED_BUILD="$(app_value "$DESTAPP" CFBundleVersion)"
  log "installed Arc $(app_value "$DESTAPP" CFBundleShortVersionString) ($INSTALLED_BUILD)"
  case "$INSTALLED_BUILD" in *[!0-9]*|"") fail "Arc in Applications could not be read. Reinstall Arc, then $(rerun "open this installer again." "run the install command again:")" ;; esac
fi

# A newer known-good untouched Arc is patched in place. A newer official Arc
# that Arc Alive does not know yet is replaced by the pinned release.
LOCAL_ONLY=0
KEEP_NEWER=0
if [ -n "$INSTALLED_BUILD" ] && [ "$INSTALLED_BUILD" -gt "$PIN_BUILD" ]; then
  INSTALLED_VERSION="$(app_value "$DESTAPP" CFBundleShortVersionString)"
  if [ "$MODE" = replace ] && validate_stock_app "$DESTAPP"; then
    LOCAL_ONLY=1
  elif [ "$MODE" = replace ] && validate_official_app "$DESTAPP"; then
    log "warning: installed Arc $INSTALLED_VERSION ($INSTALLED_BUILD) is official but not known-good ($UNKNOWN_REASON); installing the pinned Arc $PIN_VERSION ($PIN_BUILD) instead, which downgrades the Arc app"
    say "Arc Alive does not support Arc $INSTALLED_VERSION yet, so it installs Arc $PIN_VERSION instead."
  elif [ "$MODE" = replace ]; then
    log "installed build $INSTALLED_BUILD is newer than pinned $PIN_BUILD and not an untouched official Arc: $CHECK_REASON"
    fail "Arc in Applications has been changed, so Arc Alive cannot use it. Install Arc again from arc.net, then $(rerun "open this installer again." "run the install command again:")"
  elif [ "$(shell_format_of_app "$DESTAPP")" = 2 ] && [ "$(marker_value "$DESTAPP" store)" = "$STORE_ROOT" ]; then
    log "keeping the installed Arc Alive built from Arc $INSTALLED_VERSION ($INSTALLED_BUILD), newer than pinned $PIN_BUILD"
    KEEP_NEWER=1
  else
    log "installed Arc Alive is built from Arc $INSTALLED_VERSION ($INSTALLED_BUILD), newer than pinned $PIN_BUILD"
    fail "Arc Alive on this Mac was set up from Arc $INSTALLED_VERSION, which is newer than the Arc $PIN_VERSION this installer uses, so nothing was changed. Arc Alive keeps itself up to date through Check for Updates in Arc."
  fi
fi

AUTH_USER_ID="$(plutil -extract session.user.id raw -expect string -o - "$PROFILE/StorableAuthState.json" 2>/dev/null)" || AUTH_USER_ID=""
log "saved Arc session: ${AUTH_USER_ID:-none, Arc will start with a stable local user}"

build_id() {
  printf 'apply %s\ninject %s\ndylib %s\nengine %s\nsource %s %s\n' \
    "$(sha256_of "$PAYLOAD/apply.sh")" "$(sha256_of "$PAYLOAD/bin/inject")" \
    "$(sha256_of "$PAYLOAD/ArcKeepAlive.dylib")" "store" "$1" "$2" |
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

install_store() {
  local args=(install --store "$STORE_ROOT" --runtime "$PAYLOAD" --seed-manifest "$ROOT/.installer/seed-manifest.json" --arc-build "$1" \
    --check-engine-script "$PAYLOAD/check-engine.sh" --arc-binary "$2" --log-file "$LOG")
  [ "$OFFLINE" != 1 ] || args+=(--offline)
  if [ -n "${KEEPALIVE_UPDATE_TEST_ROOT_KEYS:-}" ]; then
    args+=(--allow-insecure-localhost --test-root-keys "$KEEPALIVE_UPDATE_TEST_ROOT_KEYS")
    [ -z "${KEEPALIVE_UPDATE_TEST_MANIFEST_URL:-}" ] || args+=(--manifest-url "$KEEPALIVE_UPDATE_TEST_MANIFEST_URL")
  fi
  if [ -n "${KEEPALIVE_UPDATE_TEST_SKIP_SIGNATURE:-}" ]; then
    args+=(--test-skip-signature-verification)
  fi
  if [ -n "${KEEPALIVE_UPDATE_TEST_SKIP_ENGINE_CHECKS:-}" ]; then
    args+=(--test-skip-engine-compatibility --test-skip-dlopen)
  fi
  log "seeding store with arc-alive-update ${args[*]}"
  if "$PAYLOAD/bin/arc-alive-update" "${args[@]}"; then return 0; fi
  if [ -L "$STORE_ROOT" ] || { [ -e "$STORE_ROOT" ] && [ "$(stat -f %u "$STORE_ROOT")" != "$(id -u)" ]; }; then
    fail "Another Mac account owns $(pretty_path "$STORE_ROOT"). Do not open Arc until an administrator deletes that folder, then $(rerun "open this installer again." "run the install command again:")"
  fi
  return 1
}

# Opening a profile with an older engine than last used can damage it.
check_engine_not_older() {
  [ "$MODE" = replace ] || [ "$(marker_value "$DESTAPP" engine)" = replacement ] || return 0
  local installed new
  installed="$(engine_version_of_app "$DESTAPP")"
  new="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$STORE_ROOT/Active/ArcCore.framework/Versions/A/Resources/Info.plist" 2>/dev/null || true)"
  log "installed engine ${installed:-unknown}, store engine ${new:-unknown}"
  [ -n "$installed" ] && [ -n "$new" ] && version_lt "$new" "$installed" || return 0
  if is_arc_alive "$DESTAPP"; then
    fail "Arc Alive on this Mac already has a newer engine ($installed) than this installer ($new), so Arc was not changed."
  fi
  fail "Your Arc uses a newer Chromium engine ($installed) than Arc Alive ($new), and opening your profile with an older engine can damage it. Arc was not changed. Try again after Arc Alive updates to Chromium ${installed%%.*}."
}

ask_dia_import

if [ "$MODE" = update ] && [ "$(shell_format_of_app "$DESTAPP")" = 2 ] &&
   [ "$(marker_value "$DESTAPP" store)" = "$STORE_ROOT" ]; then
  install_store "$INSTALLED_BUILD" "$DESTAPP/Contents/MacOS/Arc" ||
    fail "The Arc Alive update store could not be prepared. Arc was not changed."
  if verify_signature "$DESTAPP"; then
    log "installed shell is already present"
    run_dia_import
    grant_keychain
    remove_download
    trash_old_copies
    say "Arc Alive is already installed. Open Arc as usual."
    exit 0
  fi
  [ "$KEEP_NEWER" != 1 ] ||
    fail "Arc in Applications has been changed, so Arc Alive cannot use it. Install Arc again from arc.net, then $(rerun "open this installer again." "run the install command again:")"
fi

NEED_MB=3000
[ -f "$PIN_ZIP_CACHE" ] || NEED_MB=$((NEED_MB + ${PIN_ZIP_SIZE:-500000000} / 1048576))
FREE_MB=$(($(df -kP "$SUPPORT" | awk 'NR==2 {print $4}') / 1024))
log "free ${FREE_MB} MB, need ${NEED_MB} MB"
[ "$FREE_MB" -ge "$NEED_MB" ] ||
  fail "Not enough free disk space. Free up $(((NEED_MB - FREE_MB + 1023) / 1024)) GB more, then $(rerun "open this installer again." "run the install command again:")"

say ""
ask_to_continue "Press Return to install, or $(cancel_hint) to cancel."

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
      verify) fail "The Arc download could not be verified. $(rerun "Open this installer again to retry." "Run the install command again to retry:")" ;;
      disk) fail "Not enough free disk space. Free up some space, then $(rerun "open this installer again." "run the install command again:")" ;;
      *) fail "Could not download Arc. Check your internet connection, then $(rerun "open this installer again." "run the install command again:")" ;;
    esac
  fi
fi
SOURCE_VERSION="$(app_value "$SOURCE" CFBundleShortVersionString)"
SOURCE_BUILD="$(app_value "$SOURCE" CFBundleVersion)"
log "source $SOURCE, Arc $SOURCE_VERSION ($SOURCE_BUILD)"

install_store "$SOURCE_BUILD" "$SOURCE/Contents/MacOS/Arc" ||
  fail "The Arc Alive update store could not be prepared. Arc was not changed."
check_engine_not_older

ensure_work
BUILD_ID="$(build_id "$SOURCE_VERSION" "$SOURCE_BUILD")"
log "building $WORK/Arc.app, build id $BUILD_ID"
KEEPALIVE_SOURCE_VERIFIED=1 KEEPALIVE_SKIP_KEYCHAIN_GRANT=1 \
  KEEPALIVE_SKIP_VERIFY=1 KEEPALIVE_BUILD_ID="$BUILD_ID" KEEPALIVE_PASSWORD_PROMPT="$SIGN_PROMPT" \
  "$PAYLOAD/apply.sh" --shell --store "$STORE_ROOT" "$SOURCE" "$WORK/Arc.app" ||
  fail "Arc could not be patched. Arc was not changed."

NEW_CDHASH="$(cdhash_of_app "$WORK/Arc.app")"
OLD_CDHASH=""
[ ! -e "$DESTAPP" ] || OLD_CDHASH="$(cdhash_of_app "$DESTAPP")"
log "shell cdhash new ${NEW_CDHASH:-none}, installed ${OLD_CDHASH:-none}"
if [ "$MODE" = update ] && [ "$(shell_format_of_app "$DESTAPP")" = 2 ] &&
   [ "$(marker_value "$DESTAPP" store)" = "$STORE_ROOT" ] && [ -n "$NEW_CDHASH" ] &&
   [ "$NEW_CDHASH" = "$OLD_CDHASH" ] && verify_signature "$DESTAPP"; then
  log "installed shell is unchanged"
  rm -rf "$WORK/Arc.app"
else
  wait_for_arc_quit

  if [ -d "$BACKUP_ROOT" ]; then
    while IFS= read -r legacy_backup; do
      [ -n "$legacy_backup" ] && rm -rf "$legacy_backup"
    done < <(find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -name 'Arc profile backup [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]' -print 2>/dev/null)
  fi

  place_app "$WORK/Arc.app" "$DESTDIR/.Arc Alive new.$$.app" ||
    fail "macOS did not allow replacing Arc. Arc was not changed."
  if [ "$(marker_value "$DESTAPP" format)" != 2 ] ||
     [ "$(marker_value "$DESTAPP" store)" != "$STORE_ROOT" ] || ! verify_signature "$DESTAPP"; then
    undo_place_app || true
    fail "The patched Arc did not check out after installing, so the previous Arc was put back."
  fi
  if [ -n "$SWAPPED_OUT" ]; then
    trash_app "$SWAPPED_OUT" "Arc (replaced)" || rm -rf "$SWAPPED_OUT"
  fi
  lsregister -f "$DESTAPP"
fi

run_dia_import
grant_keychain
remove_download
trash_old_copies
if [ -n "$APP_OVERRIDE" ] && [ "$SOURCE" = "$APP_OVERRIDE" ] && [ -e "$APP_OVERRIDE" ]; then
  trash_app "$APP_OVERRIDE" "Arc (official)" ||
    say "Delete the official Arc at $(pretty_path "$APP_OVERRIDE"): it stops working after December 22, 2026."
fi
say "Done. Open Arc as usual."
