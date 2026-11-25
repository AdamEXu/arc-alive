#!/bin/bash
set -Eeuo pipefail

DRY_RUN=0
for arg in "$@"; do
  [ "$arg" = "--dry-run" ] || { echo "usage: Uninstall Arc Alive.command [--dry-run]" >&2; exit 2; }
  DRY_RUN=1
done

ROOT="$(cd "$(dirname "$0")" && pwd)"
PAYLOAD="$ROOT/Payload"
SUPPORT="$HOME/Library/Application Support/Arc Alive"
ROLLBACK="$SUPPORT/Arc-original.app"
DESTAPP="${ARC_ALIVE_DEST:-/Applications/Arc.app}"
DESTDIR="$(dirname "$DESTAPP")"
EXPECTED_SHA256="25af5f4eaaae5aca25021f2737e90cc4d41fdf195c4a5c4012ea31a1bba4b86a"
EXPLAINED=0
WORK=""

say() { printf '%s\n' "$*"; }
run() {
  if [ "$DRY_RUN" = 1 ]; then
    printf 'DRY RUN:'
    printf ' %q' "$@"
    printf '\n'
  else
    "$@"
  fi
}
fail() {
  printf '\nStop: %s\n' "$*" >&2
  EXPLAINED=1
  exit 1
}
cleanup_and_pause() {
  st=$?
  if [ -n "$WORK" ] && [ -d "$WORK" ] && [ "$DRY_RUN" != 1 ]; then rm -rf "$WORK"; fi
  if [ "$st" != 0 ] && [ "$EXPLAINED" != 1 ]; then
    printf '\nSomething unexpected went wrong. Nothing after the last printed step was finished.\n' >&2
  fi
  printf '\nPress Return to close this window.'
  IFS= read -r _ 2>/dev/null </dev/tty || true
  exit "$st"
}
trap cleanup_and_pause EXIT

say 'Arc Alive uninstaller'
say '====================='
if [ "$DRY_RUN" = 1 ]; then say 'Dry run mode: checks run, but every change is only printed.'; fi
say ''

[ -x "$PAYLOAD/bin/app-swap" ] || fail "the installer folder is incomplete. Keep every file from the zip together."
[ -d "$ROLLBACK" ] || fail "no saved original Arc was found at $ROLLBACK."
[ -f "$ROLLBACK/Contents/MacOS/Arc" ] || fail "the saved original Arc is incomplete."
ROLLBACK_SUM="$(shasum -a 256 "$ROLLBACK/Contents/MacOS/Arc" 2>/dev/null | awk '{print $1}')"
[ "$ROLLBACK_SUM" = "$EXPECTED_SHA256" ] || fail "the saved original Arc is damaged or is not the final official build."

arc_running=0
while pgrep -x Arc >/dev/null 2>&1; do
  if [ "$arc_running" = 0 ]; then
    say 'Arc is open. Please choose Arc > Quit Arc. I will wait here.'
    arc_running=1
  fi
  sleep 2
done

if [ -e "$DESTAPP" ] && [ ! -f "$DESTAPP/Contents/Resources/keepalive-install.txt" ]; then
  CURRENT_SUM="$(shasum -a 256 "$DESTAPP/Contents/MacOS/Arc" 2>/dev/null | awk '{print $1}')"
  if [ "$CURRENT_SUM" = "$EXPECTED_SHA256" ]; then
    say 'Arc already appears to be the untouched official copy. Nothing needs to be uninstalled.'
    say "The saved original remains at: $ROLLBACK"
    exit 0
  fi
  fail "Arc at $DESTAPP is neither an Arc Alive copy nor the untouched official copy. Move it away manually, then rerun this uninstaller."
fi

[ -w "$DESTDIR" ] || fail "this user cannot write to $DESTDIR. Run this uninstaller from an administrator account."

say 'This will restore the untouched official Arc as Arc.app.'
say 'Your Arc profile and its backups will not be deleted.'
printf '\nPress Return to uninstall, or close this window to stop: '
IFS= read -r _ || exit 1

HIDDEN="$DESTDIR/.Arc Alive original restoring.$$.app"
if [ ! -e "$DESTAPP" ]; then
  run mv "$ROLLBACK" "$DESTAPP"
else
  if [ "$DRY_RUN" = 1 ]; then
    run mv "$ROLLBACK" "$HIDDEN"
    run "$PAYLOAD/bin/app-swap" "$DESTAPP" "$HIDDEN"
    run mv "$HIDDEN" '<temporary removed patched copy>'
  else
    mkdir -p "$SUPPORT"
    WORK="$(mktemp -d "$SUPPORT/uninstall.XXXXXX")"
    mv "$ROLLBACK" "$HIDDEN"
    if ! "$PAYLOAD/bin/app-swap" "$DESTAPP" "$HIDDEN"; then
      if mv "$HIDDEN" "$ROLLBACK"; then
        fail "macOS could not swap the original Arc into place. The patched Arc was left unchanged."
      else
        fail "macOS could not swap the original Arc into place. The patched Arc is still installed, and the original is at $HIDDEN."
      fi
    fi
    mv "$HIDDEN" "$WORK/patched-removed.app" 2>/dev/null || say "Note: the removed patched copy is still at $HIDDEN and can be removed."
  fi
fi

say ''
if [ "$DRY_RUN" = 1 ]; then
  say 'Dry run finished. No files or Arc data were changed.'
else
  say 'The untouched official Arc has been restored.'
  say 'Open Arc exactly as before, from the Dock or Spotlight.'
fi
say ''
say 'About your Arc data:'
say "  Profile backups made by the installer are in: $SUPPORT/Profile Backups"
say '  Your current Arc profile was left in place.'
say '  If Arc Alive used a newer Chromium engine, going back to the official engine can lose Web Data: form autocomplete entries, saved addresses and cards, and custom search engines or site-search shortcuts beyond the built-in list.'
say '  The default search engine setting, extensions, cookies, saved passwords and history survive. Restore a profile backup before opening Arc if you need the Web Data exactly as it was.'
say '  Keychain access entries created for Arc Alive were not removed. They do not affect the official Arc.'
