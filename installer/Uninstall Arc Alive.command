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
STAMP="$(date +%Y-%m-%d-%H%M%S)"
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

is_stock_binary() {
  local sum
  sum="$(shasum -a 256 "$1/Contents/MacOS/Arc" 2>/dev/null | awk '{print $1}')"
  [ -n "$sum" ] || return 1
  awk '{print $3}' "$PAYLOAD/known-releases.txt" 2>/dev/null | grep -qx "$sum"
}

unique_previous_path() {
  local version candidate n
  version="$(printf '%s' "$1" | tr '/' '-' | tr -d '\r\n')"
  [ -n "$version" ] || version=unknown
  candidate="$SUPPORT/Arc-previous $version.app"
  n=2
  while [ -e "$candidate" ]; do
    if [ "$n" = 2 ]; then
      candidate="$SUPPORT/Arc-previous $version $STAMP.app"
    else
      candidate="$SUPPORT/Arc-previous $version $STAMP-$n.app"
    fi
    n=$((n + 1))
  done
  printf '%s\n' "$candidate"
}

PIN_VERSION=""
PIN_BUILD=""
if [ -f "$PAYLOAD/pinned-release.txt" ]; then
  while read -r key value rest; do
    case "$key" in
      version) PIN_VERSION="$value" ;;
      build) PIN_BUILD="$value" ;;
    esac
  done < "$PAYLOAD/pinned-release.txt"
fi
PIN_ZIP=""
[ -n "$PIN_VERSION" ] && [ -n "$PIN_BUILD" ] && PIN_ZIP="$SUPPORT/Arc-$PIN_VERSION-$PIN_BUILD.zip"

collect_removable_extras() {
  REMOVABLE_EXTRAS=()
  local extra
  for extra in "$SUPPORT"/Arc-previous\ *.app "$SUPPORT"/Arc-original\ saved\ *.app; do
    if [ -e "$extra" ]; then REMOVABLE_EXTRAS+=("$extra"); fi
  done
  if [ -n "$PIN_ZIP" ] && [ -f "$PIN_ZIP" ]; then REMOVABLE_EXTRAS+=("$PIN_ZIP"); fi
}

trash_extra() {
  local base target n
  base="$(basename "$1")"
  target="$HOME/.Trash/$base"
  n=2
  while [ -e "$target" ]; do
    target="$HOME/.Trash/$base Arc Alive $STAMP-$n"
    n=$((n + 1))
  done
  if ! run mv "$1" "$target"; then
    say "Could not move $1 to the Trash. It was kept; you can delete it in Finder."
  fi
}

offer_removable_extras() {
  collect_removable_extras
  [ "${#REMOVABLE_EXTRAS[@]}" -gt 0 ] || return 0
  say ''
  say 'These installer files are no longer needed:'
  local extra answer
  for extra in "${REMOVABLE_EXTRAS[@]}"; do
    say "  $extra"
  done
  printf 'Move them to the Trash? [y/N] '
  IFS= read -r answer || answer=""
  case "$answer" in
    y|Y|yes|YES|Yes)
      run mkdir -p "$HOME/.Trash"
      for extra in "${REMOVABLE_EXTRAS[@]}"; do
        trash_extra "$extra"
      done
      if [ "$DRY_RUN" = 1 ]; then
        say 'Dry run: those files would be moved to the Trash.'
      else
        say 'Those files were moved to the Trash.'
      fi
      ;;
    *)
      say 'They were kept.'
      ;;
  esac
}

# An interrupted run can leave a bundle under a hidden name in the
# Applications folder; the original must be found again before anything else.
recover_leftovers() {
  local left version previous
  for left in "$DESTDIR"/.Arc\ Alive\ new.*.app "$DESTDIR"/.Arc\ Alive\ original\ restoring.*.app; do
    [ -d "$left" ] || continue
    if [ -f "$left/Contents/Resources/keepalive-install.txt" ]; then
      say "Removing a patched Arc left over from an interrupted run: $left"
      run rm -rf "$left"
    elif is_stock_binary "$left"; then
      if [ ! -e "$ROLLBACK" ]; then
        say "Recovering the original Arc left over from an interrupted run: $left"
        run mkdir -p "$SUPPORT"
        run mv "$left" "$ROLLBACK"
      else
        version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$left/Contents/Info.plist" 2>/dev/null || echo unknown)"
        previous="$(unique_previous_path "$version")"
        say "Keeping the previous Arc left over from an interrupted run: $left"
        run mkdir -p "$SUPPORT"
        run mv "$left" "$previous"
      fi
    elif [ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$left/Contents/Info.plist" 2>/dev/null || true)" = "company.thebrowser.Browser" ]; then
      version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$left/Contents/Info.plist" 2>/dev/null || echo unknown)"
      previous="$(unique_previous_path "$version")"
      say "Keeping the previous Arc left over from an interrupted run: $left"
      run mkdir -p "$SUPPORT"
      run mv "$left" "$previous"
    else
      say "Note: $left was left over from an interrupted run. It was not changed."
    fi
  done
}

LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
lsregister() { [ -x "$LSREGISTER" ] && "$LSREGISTER" "$@" >/dev/null 2>&1 || true; }

say 'Arc Alive uninstaller'
say '====================='
if [ "$DRY_RUN" = 1 ]; then say 'Dry run mode: checks run, but every change is only printed.'; fi
say ''

[ "$DRY_RUN" = 1 ] || xattr -d com.apple.quarantine "$PAYLOAD/bin/app-swap" 2>/dev/null || true
{ [ -x "$PAYLOAD/bin/app-swap" ] && [ -f "$PAYLOAD/pinned-release.txt" ]; } || fail "the installer folder is incomplete. Keep every file from the zip together."
[ -d "$DESTDIR" ] || fail "$DESTDIR does not exist."
if [ -d "$SUPPORT" ] && [ "$(stat -f %d "$DESTDIR")" != "$(stat -f %d "$SUPPORT")" ]; then
  fail "$DESTDIR and your home folder are on different disks. This uninstaller only supports the usual setup where both are on the same disk. Nothing was changed."
fi
recover_leftovers
if [ ! -d "$ROLLBACK" ] && [ -e "$DESTAPP" ] && [ ! -f "$DESTAPP/Contents/Resources/keepalive-install.txt" ] && is_stock_binary "$DESTAPP"; then
  say 'Arc already appears to be the untouched official copy. Nothing needs to be uninstalled.'
  exit 0
fi
[ -d "$ROLLBACK" ] || fail "no saved original Arc was found at $ROLLBACK."
[ -f "$ROLLBACK/Contents/MacOS/Arc" ] || fail "the saved original Arc is incomplete."
is_stock_binary "$ROLLBACK" || fail "the saved original Arc is damaged or is not a supported official build."

arc_running=0
while pgrep -x Arc >/dev/null 2>&1; do
  if [ "$arc_running" = 0 ]; then
    say 'Arc is open. Please choose Arc > Quit Arc. I will wait here.'
    arc_running=1
  fi
  sleep 2
done

if [ -e "$DESTAPP" ] && [ ! -f "$DESTAPP/Contents/Resources/keepalive-install.txt" ]; then
  if is_stock_binary "$DESTAPP"; then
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
IFS= read -r _ || fail "stopped before any change was made."

while pgrep -x Arc >/dev/null 2>&1; do
  say 'Arc was opened again. Please quit it. I will wait here.'
  sleep 5
done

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
        fail "macOS could not swap the original Arc into place. The patched Arc was left unchanged. If the message above says \"Operation not permitted\", allow Terminal under System Settings > Privacy & Security > App Management, then rerun this uninstaller."
      else
        fail "macOS could not swap the original Arc into place. The patched Arc is still installed, and the original is at $HIDDEN. Rerunning this uninstaller finds it there."
      fi
    fi
    mv "$HIDDEN" "$WORK/patched-removed.app" 2>/dev/null || say "Note: the removed patched copy is still at $HIDDEN and can be removed."
  fi
fi
[ "$DRY_RUN" = 1 ] || lsregister -f "$DESTAPP"

say ''
if [ "$DRY_RUN" = 1 ]; then
  say 'Dry run finished. No files or Arc data were changed.'
else
  say 'The untouched official Arc has been restored.'
  say 'Open Arc exactly as before, from the Dock or Spotlight.'
fi
offer_removable_extras

say ''
say 'About your Arc data:'
say "  Profile backups made by the installer are in: $SUPPORT/Profile Backups"
say '  Your current Arc profile was left in place.'
say '  If Arc Alive used a newer Chromium engine, going back to the official engine can lose Web Data: form autocomplete entries, saved addresses and cards, and custom search engines or site-search shortcuts beyond the built-in list.'
say '  The default search engine setting, extensions, cookies, saved passwords and history survive. Restore a profile backup before opening Arc if you need the Web Data exactly as it was.'
say '  Keychain access entries created for Arc Alive were not removed. The official Arc keeps its own access entries. If an older Arc Alive installer removed one, macOS can ask for the keychain password once; choose Always Allow there.'
