#!/bin/bash
set -Eeuo pipefail

DRY_RUN=0
APP_OVERRIDE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --app)
      shift
      [ $# -gt 0 ] || { echo "--app needs a path" >&2; exit 2; }
      APP_OVERRIDE="$1"
      ;;
    *) APP_OVERRIDE="$1" ;;
  esac
  shift
done

ROOT="$(cd "$(dirname "$0")" && pwd)"
PAYLOAD="$ROOT/Payload"
ENGINE=""
[ -d "$ROOT/Engine/ArcCore.framework" ] && ENGINE="$ROOT/Engine/ArcCore.framework"
SUPPORT="$HOME/Library/Application Support/Arc Alive"
PROFILE="$HOME/Library/Application Support/Arc"
DESTAPP="${ARC_ALIVE_DEST:-/Applications/Arc.app}"
DESTDIR="$(dirname "$DESTAPP")"
ROLLBACK="$SUPPORT/Arc-original.app"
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

validate_stock_app() {
  local app="$1"
  CHECK_REASON=""
  [ -d "$app/Contents" ] || { CHECK_REASON="that is not an Arc app bundle"; return 1; }
  local info="$app/Contents/Info.plist"
  [ -f "$info" ] || { CHECK_REASON="its Info.plist is missing"; return 1; }
  local id version build sum expected v b h
  id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$info" 2>/dev/null || true)"
  version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$info" 2>/dev/null || true)"
  build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$info" 2>/dev/null || true)"
  [ "$id" = "company.thebrowser.Browser" ] || { CHECK_REASON="that app is not Arc"; return 1; }
  expected=""
  while read -r v b h; do
    [ -n "$v" ] || continue
    if [ "$version" = "$v" ] && [ "$build" = "$b" ]; then expected="$h"; break; fi
  done < "$PAYLOAD/known-releases.txt"
  [ -n "$expected" ] || { CHECK_REASON="it is Arc $version build $build, which is not a supported official release"; return 1; }
  [ -f "$app/Contents/MacOS/Arc" ] || { CHECK_REASON="its Arc executable is missing"; return 1; }
  sum="$(shasum -a 256 "$app/Contents/MacOS/Arc" 2>/dev/null | awk '{print $1}')"
  [ "$sum" = "$expected" ] || { CHECK_REASON="its Arc executable has been changed or is not the untouched official build"; return 1; }
  codesign --verify --deep --strict -R='anchor apple generic and identifier "company.thebrowser.Browser" and certificate leaf[subject.OU] = S6N382Y83G' "$app" >/dev/null 2>&1 || { CHECK_REASON="its The Browser Company code signature is not intact"; return 1; }
  return 0
}

prompt_for_app() {
  printf '\nI could not find Arc in Applications.\n' >&2
  printf 'Drag Arc.app into this window, then press Return. Or just press Return to stop: ' >&2
  IFS= read -r input || input=""
  input="$(printf '%s' "$input" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
  if [ "${input#\'}" != "$input" ] && [ "${input%\'}" != "$input" ]; then
    input="${input#\'}"
    input="${input%\'}"
  else
    input="$(printf '%s' "$input" | sed 's/\\\(.\)/\1/g')"
  fi
  input="${input%/}"
  [ -n "$input" ] || return 1
  printf '%s\n' "$input"
}

wait_for_arc_quit() {
  local waited=0
  while pgrep -x Arc >/dev/null 2>&1; do
    if [ "$waited" = 0 ]; then
      say ''
      say 'Arc is open. Please choose Arc > Quit Arc. I will wait here.'
      waited=1
    fi
    sleep 2
  done
  [ "$waited" = 0 ] || say 'Arc is quit. Continuing.'
}

engine_version_of_app() {
  local marker="$1/Contents/Resources/keepalive-engine.txt"
  if [ -f "$marker" ]; then
    sed -n 's/^version: //p' "$marker" | head -n 1
  else
    /usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$1/Contents/Frameworks/ArcCore.framework/Versions/A/Resources/Info.plist" 2>/dev/null || true
  fi
}

version_lt() {
  [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -t. -k1,1n -k2,2n -k3,3n -k4,4n | head -n 1)" = "$1" ]
}

# An interrupted swap or move can leave a bundle under a hidden name in the
# Applications folder; the original must be found again before anything else.
recover_leftovers() {
  local left
  for left in "$DESTDIR"/.Arc\ Alive\ new.*.app "$DESTDIR"/.Arc\ Alive\ original\ restoring.*.app; do
    [ -d "$left" ] || continue
    if [ -f "$left/Contents/Resources/keepalive-install.txt" ]; then
      say "Removing a patched Arc left over from an interrupted run: $left"
      run rm -rf "$left"
    elif [ ! -e "$ROLLBACK" ] && validate_stock_app "$left"; then
      say "Recovering the original Arc left over from an interrupted run: $left"
      run mkdir -p "$SUPPORT"
      run mv "$left" "$ROLLBACK"
    else
      say "Note: $left was left over from an interrupted run. It was not changed."
    fi
  done
}

LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
lsregister() { [ -x "$LSREGISTER" ] && "$LSREGISTER" "$@" >/dev/null 2>&1 || true; }

say 'Arc Alive installer'
say '==================='
say 'This will keep your own copy of Arc working after Arc account services shut down.'
if [ "$DRY_RUN" = 1 ]; then say 'Dry run mode: checks run, but every change is only printed.'; fi
say ''

for required in \
  "$PAYLOAD/apply.sh" "$PAYLOAD/check-engine.sh" "$PAYLOAD/signing-identity.sh" \
  "$PAYLOAD/config.default.json" "$PAYLOAD/ArcKeepAlive.dylib" \
  "$PAYLOAD/bin/inject" "$PAYLOAD/bin/macho-scan" "$PAYLOAD/bin/keychain-grant" "$PAYLOAD/bin/app-swap"; do
  [ -e "$required" ] || fail "the installer folder is incomplete. Keep every file from the zip together."
done

if [ "$DRY_RUN" = 1 ]; then
  printf 'DRY RUN: %q %q %q %q\n' xattr -dr com.apple.quarantine "$ROOT"
else
  xattr -dr com.apple.quarantine "$ROOT" 2>/dev/null || true
fi

if [ -n "$ENGINE" ] && [ "$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" != 1 ]; then
  fail "this package includes a replacement engine for Apple Silicon Macs only."
fi

[ -d "$DESTDIR" ] || fail "$DESTDIR does not exist."
mkdir -p "$HOME/Library/Application Support"
if [ "$(stat -f %d "$DESTDIR")" != "$(stat -f %d "$HOME/Library/Application Support")" ]; then
  fail "$DESTDIR and your home folder are on different disks. This installer only supports the usual setup where both are on the same disk. Nothing was changed."
fi

recover_leftovers

MODE=""
SOURCE=""
PARKED=""
if [ -f "$DESTAPP/Contents/Resources/keepalive-install.txt" ]; then
  MODE="upgrade"
  [ -d "$ROLLBACK" ] || fail "Arc Alive is installed, but the saved original Arc is missing at $ROLLBACK."
  validate_stock_app "$ROLLBACK" || fail "the saved original Arc is damaged: $CHECK_REASON"
  SOURCE="$ROLLBACK"
  installed_engine="$(engine_version_of_app "$DESTAPP")"
  if [ -n "$ENGINE" ]; then
    new_engine="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ENGINE/Versions/A/Resources/Info.plist" 2>/dev/null || true)"
  else
    new_engine="$(engine_version_of_app "$SOURCE")"
  fi
  if [ -n "$installed_engine" ] && version_lt "$new_engine" "$installed_engine"; then
    fail "Arc Alive is installed with Chromium engine $installed_engine, and this package would replace it with the older engine $new_engine. An older engine can discard saved form data, addresses, cards and custom search engines from your profile. Use the newer Arc Alive package instead. Nothing was changed."
  fi
  say 'Found an existing Arc Alive installation. This run will update it in place.'
elif [ -e "$DESTAPP" ]; then
  validate_stock_app "$DESTAPP" || fail "Arc at $DESTAPP cannot be used because $CHECK_REASON. Install a supported official Arc first, or move that app away and rerun this installer."
  MODE="install"
  SOURCE="$DESTAPP"
  [ ! -e "$ROLLBACK" ] || PARKED="$SUPPORT/Arc-original saved $STAMP.app"
else
  if [ -z "$APP_OVERRIDE" ]; then
    APP_OVERRIDE="$(prompt_for_app)" || fail "no Arc app was provided. Nothing was changed."
  fi
  validate_stock_app "$APP_OVERRIDE" || fail "the dragged app cannot be used because $CHECK_REASON."
  MODE="install-copy"
  SOURCE="$APP_OVERRIDE"
  [ ! -e "$ROLLBACK" ] || PARKED="$SUPPORT/Arc-original saved $STAMP.app"
fi
say "Using Arc: $SOURCE"

if [ -n "$ENGINE" ]; then
  say 'Checking the replacement Chromium engine. No files are being changed yet.'
  ENGINE_CHECK="$("$PAYLOAD/check-engine.sh" "$ENGINE" "$SOURCE/Contents/MacOS/Arc" 2>&1)" || {
    ENGINE_CHECK_DETAIL="$(printf '%s\n' "$ENGINE_CHECK" | sed -n 's/^    FAIL  //p' | head -n 1)"
    [ -n "$ENGINE_CHECK_DETAIL" ] || ENGINE_CHECK_DETAIL="$(printf '%s\n' "$ENGINE_CHECK" | tail -n 1)"
    [ -n "$ENGINE_CHECK_DETAIL" ] || ENGINE_CHECK_DETAIL="no details were printed"
    fail "the bundled replacement engine failed its safety checks: $ENGINE_CHECK_DETAIL"
  }
  say 'Engine check passed.'
fi

wait_for_arc_quit

STATE="$PROFILE/StorableAuthState.json"
if [ ! -f "$STATE" ]; then
  fail "Arc has no saved sign-in on this Mac. Open Arc, make sure you are signed in, quit Arc, then rerun this installer. This must be done before December 22, 2026, while Arc can still sign in."
fi
say 'Found your saved Arc sign-in.'

[ -w "$DESTDIR" ] || fail "this user cannot write to $DESTDIR. Run this installer from an administrator account."

PROFILE_KB="$(du -sk "$PROFILE" 2>/dev/null | awk '{print $1}' || true)"
APP_KB="$(du -sk "$SOURCE" 2>/dev/null | awk '{print $1}' || true)"
FREE_KB="$(df -kP "$HOME" 2>/dev/null | awk 'NR==2 {print $4}' || true)"
PROFILE_KB="${PROFILE_KB:-0}"
APP_KB="${APP_KB:-0}"
FREE_KB="${FREE_KB:-0}"
EXTRA_APP=1
[ "$MODE" = "install-copy" ] && EXTRA_APP=2
NEED_KB=$((PROFILE_KB + APP_KB * EXTRA_APP + 1048576))
[ "$FREE_KB" -ge "$NEED_KB" ] || fail "not enough free disk space. About $((NEED_KB / 1024)) MB is needed for the safety backup and patched copy, but only $((FREE_KB / 1024)) MB is free."

BACKUP_ROOT="$SUPPORT/Profile Backups"
BACKUP="$BACKUP_ROOT/Arc profile backup $STAMP"
HIDDEN="$DESTDIR/.Arc Alive new.$$.app"

say ''
say 'Ready to install. Here is what will happen:'
say "  1. Your Arc data will be backed up to: $BACKUP"
say '  2. A patched copy will be built and checked away from Applications.'
say "  3. $DESTAPP will become the patched copy."
if [ "$MODE" = "upgrade" ]; then
  say '  4. Your saved original Arc will stay in place for uninstalling.'
elif [ "$MODE" = "install-copy" ]; then
  say "  4. A copy of the untouched official Arc will be saved at: $ROLLBACK"
else
  say "  4. The untouched official Arc will be moved to: $ROLLBACK"
fi
[ -z "$PARKED" ] || say "  An older saved copy of the original Arc will be renamed to: $PARKED"
say 'Nothing outside your home folder is written except Arc.app in Applications.'
printf '\nPress Return to continue, or close this window to stop: '
IFS= read -r _ || fail "stopped before any change was made."

say ''
say 'Step 1 of 4: backing up your Arc data.'
run mkdir -p "$BACKUP_ROOT"
run ditto "$PROFILE" "$BACKUP" || fail "the backup of your Arc data could not be completed, for example because the disk is full. Arc was not changed. The incomplete backup is at $BACKUP and can be deleted."
if [ "$DRY_RUN" = 1 ]; then say "Backup step printed for: $BACKUP"; else say "Backup complete: $BACKUP"; fi

say ''
say 'Step 2 of 4: building and checking the patched copy.'
if [ "$DRY_RUN" = 1 ]; then
  run mkdir -p "$SUPPORT"
  printf 'DRY RUN: copy the official Arc to a temporary folder\n'
  [ -z "$ENGINE" ] || printf 'DRY RUN: replace its engine with %q\n' "$ENGINE"
  printf 'DRY RUN: copy ArcKeepAlive.dylib into the copy and add its load command\n'
  printf 'DRY RUN: remove quarantine attributes and the obsolete provisioning profile\n'
  printf 'DRY RUN: create or reuse the local signing certificate; a password prompt can appear here\n'
  printf 'DRY RUN: sign all nested binaries, sign the app and verify the signature\n'
  printf 'DRY RUN: write the default Arc Alive configuration if none exists\n'
else
  mkdir -p "$SUPPORT"
  WORK="$(mktemp -d "$SUPPORT/build.XXXXXX")"
  ARCCORE="$ENGINE" KEEPALIVE_SKIP_KEYCHAIN_GRANT=1 "$PAYLOAD/apply.sh" "$SOURCE" "$WORK/Arc.app" ||
    fail "building the patched copy failed. Arc in Applications was not changed."
fi

wait_for_arc_quit

say ''
say 'Step 3 of 4: putting the patched copy in Applications.'
if [ "$DRY_RUN" = 1 ]; then
  [ -z "$PARKED" ] || run mv "$ROLLBACK" "$PARKED"
  if [ "$MODE" = "install-copy" ]; then
    run ditto "$SOURCE" '<temporary copy of the original Arc>'
    run mv '<temporary copy of the original Arc>' "$ROLLBACK"
  fi
  run mv "<temporary patched Arc.app>" "$HIDDEN"
  if [ -e "$DESTAPP" ]; then
    run "$PAYLOAD/bin/app-swap" "$DESTAPP" "$HIDDEN"
  else
    run mv "$HIDDEN" "$DESTAPP"
  fi
else
  if [ -n "$PARKED" ]; then
    mv "$ROLLBACK" "$PARKED" || fail "the older saved copy of the original Arc at $ROLLBACK could not be renamed. Arc was not changed."
    say "Older saved original renamed to: $PARKED"
  fi
  if [ "$MODE" = "install-copy" ]; then
    ditto "$SOURCE" "$WORK/original.app" || fail "the original Arc could not be copied, for example because the disk is full. Arc was not changed."
    mv "$WORK/original.app" "$ROLLBACK"
  fi
  mv "$WORK/Arc.app" "$HIDDEN"
  if [ -e "$DESTAPP" ]; then
    if ! "$PAYLOAD/bin/app-swap" "$DESTAPP" "$HIDDEN"; then
      mv "$HIDDEN" "$WORK/patched-not-installed.app" 2>/dev/null || true
      fail "macOS could not swap the patched Arc into place. Arc was left unchanged. If the message above says \"Operation not permitted\", allow Terminal under System Settings > Privacy & Security > App Management, then rerun this installer."
    fi
  else
    mv "$HIDDEN" "$DESTAPP"
  fi
fi

say ''
say 'Step 4 of 4: keeping the original Arc safe.'
if [ "$MODE" = "upgrade" ]; then
  if [ "$DRY_RUN" = 1 ]; then
    run mv "$HIDDEN" '<temporary old patched copy>'
  else
    mv "$HIDDEN" "$WORK/old-patched.app" 2>/dev/null || say "Note: the old patched copy is still at $HIDDEN and can be removed."
  fi
elif [ "$MODE" = "install-copy" ]; then
  say "Original Arc saved at: $ROLLBACK"
else
  if [ "$DRY_RUN" = 1 ]; then
    run mv "$HIDDEN" "$ROLLBACK"
  else
    if ! mv "$HIDDEN" "$ROLLBACK"; then
      say 'The original Arc could not be moved to its safe rollback folder. Restoring the unchanged Arc.'
      if "$PAYLOAD/bin/app-swap" "$DESTAPP" "$HIDDEN"; then
        mv "$HIDDEN" "$WORK/patched-not-installed.app" 2>/dev/null || true
        fail "installation was not completed because the original Arc could not be saved. The unchanged Arc was restored."
      fi
      fail "installation was not completed because the original Arc could not be saved. The patched Arc is in Applications and the original is at $HIDDEN. Rerunning this installer moves it to its safe folder."
    fi
  fi
fi
if [ "$DRY_RUN" != 1 ]; then
  lsregister -u "$ROLLBACK"
  [ -z "$PARKED" ] || lsregister -u "$PARKED"
  lsregister -f "$DESTAPP"
fi

say ''
if [ -z "${KEEPALIVE_SKIP_KEYCHAIN_GRANT:-}" ]; then
  say 'One password prompt may appear next. It lets the patched Arc use your existing saved Arc cookies and passwords.'
  if [ "$DRY_RUN" = 1 ]; then
    run "$PAYLOAD/bin/keychain-grant" "Arc Safe Storage" "Arc" "$DESTAPP"
  else
    set +e
    "$PAYLOAD/bin/keychain-grant" "Arc Safe Storage" "Arc" "$DESTAPP"
    grant_status=$?
    set -e
    case "$grant_status" in
      0) say 'Keychain access is ready.' ;;
      3) say 'No Arc Safe Storage keychain item exists yet. Arc will create one when it first opens.' ;;
      *) say 'Keychain access was not granted. If macOS asks when Arc opens, enter your login password and choose Always Allow.' ;;
    esac
  fi
else
  say 'Keychain grant skipped by environment setting.'
fi

say ''
if [ "$DRY_RUN" = 1 ]; then
  say 'Dry run finished. No files, keychain items or Arc data were changed.'
else
  say 'Arc Alive is installed.'
  say 'Open Arc exactly as before, from the Dock or Spotlight. It is still called Arc.'
  say "Original Arc saved at: $ROLLBACK"
  say "Arc data backup saved at: $BACKUP"
  if [ -n "$ENGINE" ]; then
    engine_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ENGINE/Versions/A/Resources/Info.plist" 2>/dev/null || echo unknown)"
    say "Replacement engine installed: Chromium $engine_version"
  fi
fi
