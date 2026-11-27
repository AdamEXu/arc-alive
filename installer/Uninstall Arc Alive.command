#!/bin/bash
set -Eeuo pipefail

OFFLINE=0
for arg in "$@"; do
  case "$arg" in
    --offline) OFFLINE=1 ;;
    *) echo "usage: Uninstall Arc Alive.command [--offline]" >&2; exit 2 ;;
  esac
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
start_log uninstall
trap finish EXIT

say "Arc Alive uninstaller"

for required in "$PAYLOAD/known-releases.txt" "$PAYLOAD/pinned-release.txt" "$PAYLOAD/bin/app-swap"; do
  [ -e "$required" ] || fail "The installer folder is incomplete. Unzip it again and keep all its files together."
done
read_pinned_release || fail "The installer folder is damaged. Download Arc Alive again."
xattr -dr com.apple.quarantine "$ROOT" 2>/dev/null || true
log "package $ROOT, pinned Arc $PIN_VERSION ($PIN_BUILD), destination $DESTAPP"

check_destination
recover_leftovers

remove_store() {
  local store="$1" allowed=0
  [ -n "$store" ] || return 0
  [ "$store" = "$(canonical_store_root 2>/dev/null || true)" ] && [ -n "$store" ] && allowed=1
  [ "$store" = "$SUPPORT/Store" ] && allowed=1
  [ -n "${KEEPALIVE_STORE_ROOT:-}" ] && [ "$store" = "${KEEPALIVE_STORE_ROOT%/}" ] && allowed=1
  if [ "$allowed" != 1 ]; then
    log "not removing unrecognized store path $store"
    return 0
  fi
  [ -e "$store" ] || return 0
  if [ -L "$store" ] || [ ! -d "$store" ] || [ "$(stat -f %u "$store" 2>/dev/null || echo 0)" != "$(id -u)" ]; then
    log "not removing unsafe store $store"
    return 0
  fi
  if [ -x "$PAYLOAD/bin/arc-alive-update" ] &&
     ! "$PAYLOAD/bin/arc-alive-update" status --store "$store" --json >/dev/null 2>&1; then
    log "not removing store $store because it did not validate"
    return 0
  fi
  rm -rf "$store"
  log "removed store $store"
}

remove_support_files() {
  remove_download
  rm -f "$SUPPORT/config.json" "$SUPPORT/config.json.before-sparse" "$SUPPORT/user-state.json" "$SUPPORT/user-state.json.lock" "$SUPPORT/user-state.json.unreadable"
  if [ -d "$BACKUP_ROOT" ] && [ ! -L "$BACKUP_ROOT" ] && rmdir "$BACKUP_ROOT" 2>/dev/null; then
    log "removed empty profile backup folder $BACKUP_ROOT"
  fi
  remove_store "$UNINSTALL_STORE"
  trash_old_copies
}

choose_store_root
UNINSTALL_STORE="$STORE_ROOT"
if ! is_arc_alive "$DESTAPP"; then
  remove_support_files
  say "Arc Alive is not installed."
  exit 0
fi
preflight_app_management
[ -z "$(marker_value "$DESTAPP" store)" ] || UNINSTALL_STORE="$(marker_value "$DESTAPP" store)"
HAD_ENGINE=0
[ "$(marker_value "$DESTAPP" engine)" != replacement ] || HAD_ENGINE=1
log "installed: $(cat "$DESTAPP/$MARKER_PATH" | tr '\n' ' ')"

say ""
ask_to_continue "Press Return to uninstall, or close this window to cancel."

OFFICIAL=""
LEGACY_ORIGINAL="$SUPPORT/Arc-original.app"
if [ -d "$LEGACY_ORIGINAL" ] && say "Uninstalling..." && validate_stock_app "$LEGACY_ORIGINAL"; then
  OFFICIAL="$LEGACY_ORIGINAL"
elif download_pinned_zip && { [ -d "$LEGACY_ORIGINAL" ] || say "Uninstalling..."; } && extract_pinned_app; then
  OFFICIAL="$PINNED_APP"
else
  log "official Arc unavailable: $PINNED_PROBLEM"
fi

wait_for_arc_quit
if [ -n "$OFFICIAL" ]; then
  place_app "$OFFICIAL" "$DESTDIR/.Arc Alive original restoring.$$.app" ||
    fail "macOS did not allow replacing Arc. Nothing was changed."
  if is_arc_alive "$DESTAPP" || { [ -z "${KEEPALIVE_TEST_SKIP_STOCK_SIGNATURE:-}" ] && ! codesign --verify -R="$TBC_REQUIREMENT" "$DESTAPP"; }; then
    undo_place_app || true
    fail "The official Arc did not check out after restoring it, so Arc Alive was put back."
  fi
  trash_app "$SWAPPED_OUT" "Arc Alive" || rm -rf "$SWAPPED_OUT"
  lsregister -f "$DESTAPP"
  remove_support_files
  say "Done. Arc is back to the official version."
else
  trash_app "$DESTAPP" "Arc Alive" || fail "Arc Alive could not be moved to the Trash."
  remove_support_files
  say "Could not download the official Arc, which stops working after December 22, 2026 anyway, so Arc was moved to the Trash."
  say "Your Arc data was kept."
fi
report_import_aside
