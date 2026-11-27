#!/bin/bash
set -Eeuo pipefail

DRY_RUN=0
OFFLINE=0
APP_OVERRIDE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --offline) OFFLINE=1 ;;
    --app)
      shift
      [ $# -gt 0 ] || { echo "--app needs a path" >&2; exit 2; }
      APP_OVERRIDE="$1"
      ;;
    *)
      [ -z "$APP_OVERRIDE" ] || { echo "usage: Install Arc Alive.command [--dry-run] [--offline] [--app /path/to/Arc.app]" >&2; exit 2; }
      APP_OVERRIDE="$1"
      ;;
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

for required in \
  "$PAYLOAD/apply.sh" "$PAYLOAD/check-engine.sh" "$PAYLOAD/signing-identity.sh" \
  "$PAYLOAD/config.default.json" "$PAYLOAD/known-releases.txt" "$PAYLOAD/pinned-release.txt" \
  "$PAYLOAD/ArcKeepAlive.dylib" \
  "$PAYLOAD/bin/inject" "$PAYLOAD/bin/macho-scan" "$PAYLOAD/bin/keychain-grant" "$PAYLOAD/bin/app-swap"; do
  [ -e "$required" ] || fail "the installer folder is incomplete. Keep every file from the zip together."
done

PIN_VERSION=""
PIN_BUILD=""
PIN_ZIP_SHA256=""
PIN_EXECUTABLE_SHA256=""
PIN_URL=""
while read -r key value rest; do
  [ -n "$key" ] || continue
  case "$key" in
    version) PIN_VERSION="$value" ;;
    build) PIN_BUILD="$value" ;;
    zip-sha256) PIN_ZIP_SHA256="$value" ;;
    executable-sha256) PIN_EXECUTABLE_SHA256="$value" ;;
    url) PIN_URL="$value" ;;
  esac
done < "$PAYLOAD/pinned-release.txt"
[ -n "$PIN_VERSION" ] && [ -n "$PIN_BUILD" ] && [ -n "$PIN_ZIP_SHA256" ] && [ -n "$PIN_EXECUTABLE_SHA256" ] && [ -n "$PIN_URL" ] ||
  fail "the pinned release data in the installer is incomplete."
case "$PIN_BUILD" in *[!0-9]*) fail "the pinned release data has a bad build number." ;; esac
PIN_ZIP_NAME="Arc-$PIN_VERSION-$PIN_BUILD.zip"
PIN_ZIP_CACHE="$SUPPORT/$PIN_ZIP_NAME"
PIN_DOWNLOAD_DIR="$SUPPORT/download.tmp"
PIN_ZIP_PART="$PIN_DOWNLOAD_DIR/$PIN_ZIP_NAME.part"

app_meta() {
  META_ID=""
  META_VERSION=""
  META_BUILD=""
  local info="$1/Contents/Info.plist"
  [ -f "$info" ] || return 1
  META_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$info" 2>/dev/null || true)"
  META_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$info" 2>/dev/null || true)"
  META_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$info" 2>/dev/null || true)"
  [ -n "$META_ID" ] && [ -n "$META_VERSION" ] && [ -n "$META_BUILD" ]
}

validate_stock_app() {
  local app="$1"
  CHECK_REASON=""
  CHECK_VERSION=""
  CHECK_BUILD=""
  [ -d "$app/Contents" ] || { CHECK_REASON="that is not an Arc app bundle"; return 1; }
  local info="$app/Contents/Info.plist"
  [ -f "$info" ] || { CHECK_REASON="its Info.plist is missing"; return 1; }
  local id version build sum expected v b h
  id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$info" 2>/dev/null || true)"
  version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$info" 2>/dev/null || true)"
  build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$info" 2>/dev/null || true)"
  CHECK_VERSION="$version"
  CHECK_BUILD="$build"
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
  local requirement='anchor apple generic and identifier "company.thebrowser.Browser" and certificate leaf[subject.OU] = S6N382Y83G'
  if codesign --verify --deep --strict -R="$requirement" "$app" >/dev/null 2>&1; then
    return 0
  fi

  # Applying Arc's custom app icon adds an unsealed Icon\r file and sets only
  # the custom-icon flag in the bundle folder's FinderInfo; that xattr is what
  # --strict rejects. Exactly those two are tolerated, on a temporary copy.
  local icon_name check_tmp root_info custom_icon_only
  icon_name="$(printf 'Icon\r')"
  custom_icon_only="0000000000000000040000000000000000000000000000000000000000000000"
  root_info="$(xattr -px com.apple.FinderInfo "$app" 2>/dev/null | tr -d ' \n' || true)"
  if [ -f "$app/$icon_name" ] && [ ! -L "$app/$icon_name" ] && { [ -z "$root_info" ] || [ "$root_info" = "$custom_icon_only" ]; }; then
    check_tmp="$(mktemp -d "${TMPDIR:-/tmp}/arc-alive-stock-check.XXXXXX")" || { CHECK_REASON="there was not enough temporary space to verify its signature"; return 1; }
    if ditto "$app" "$check_tmp/Arc.app" >/dev/null 2>&1; then
      rm -f "$check_tmp/Arc.app/$icon_name"
      [ -z "$root_info" ] || xattr -d com.apple.FinderInfo "$check_tmp/Arc.app" 2>/dev/null || true
      if codesign --verify --deep --strict -R="$requirement" "$check_tmp/Arc.app" >/dev/null 2>&1; then
        rm -rf "$check_tmp"
        return 0
      fi
    else
      rm -rf "$check_tmp"
      CHECK_REASON="a temporary copy for checking its signature could not be made"
      return 1
    fi
    rm -rf "$check_tmp"
  fi
  CHECK_REASON="its The Browser Company code signature is not intact"
  return 1
}

validate_pinned_app() {
  local app="$1" sum
  validate_stock_app "$app" || return 1
  if [ "$CHECK_VERSION" != "$PIN_VERSION" ] || [ "$CHECK_BUILD" != "$PIN_BUILD" ]; then
    CHECK_REASON="it is Arc $CHECK_VERSION build $CHECK_BUILD, not the pinned Arc $PIN_VERSION build $PIN_BUILD"
    return 1
  fi
  sum="$(shasum -a 256 "$app/Contents/MacOS/Arc" 2>/dev/null | awk '{print $1}')"
  if [ "$sum" != "$PIN_EXECUTABLE_SHA256" ]; then
    CHECK_REASON="the extracted Arc executable does not match the pinned release"
    return 1
  fi
  return 0
}

prompt_for_app() {
  printf '\nI could not use the pinned Arc download.\n' >&2
  printf 'Drag an untouched Arc.app into this window, then press Return. Or just press Return to stop: ' >&2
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

engine_tree_hash_of_app() {
  local marker="$1/Contents/Resources/keepalive-engine.txt"
  [ -f "$marker" ] || return 0
  sed -n 's/^tree-sha256: //p' "$marker" 2>/dev/null | head -n 1 || true
}

framework_tree_hash() {
  (cd "$1" && { find . -type l -print0 | LC_ALL=C sort -z | while IFS= read -r -d '' l; do echo "link $l -> $(readlink "$l")"; done
    find . -type f -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256; } | shasum -a 256 | awk '{print $1}')
}

version_lt() {
  [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -t. -k1,1n -k2,2n -k3,3n -k4,4n | head -n 1)" = "$1" ]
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

unique_parked_path() {
  local candidate n
  candidate="$SUPPORT/Arc-original saved $STAMP.app"
  n=2
  while [ -e "$candidate" ]; do
    candidate="$SUPPORT/Arc-original saved $STAMP-$n.app"
    n=$((n + 1))
  done
  printf '%s\n' "$candidate"
}

profile_stats() {
  PROFILE_STAT_KB=0
  PROFILE_STAT_FILES=0
  [ -d "$PROFILE" ] || return 0
  PROFILE_STAT_KB="$(du -sk "$PROFILE" 2>/dev/null | awk '{print $1}' || true)"
  PROFILE_STAT_KB="${PROFILE_STAT_KB:-0}"
  PROFILE_STAT_FILES="$(find "$PROFILE" -type f -print 2>/dev/null | wc -l | tr -d ' ')"
  PROFILE_STAT_FILES="${PROFILE_STAT_FILES:-0}"
}

backup_state_value() {
  sed -n "s/^$1=//p" "$BACKUP_STATE" 2>/dev/null | head -n 1
}

recent_backup_is_close() {
  BACKUP_CANDIDATE=""
  [ -f "$BACKUP_STATE" ] || return 1
  local state_backup completed state_kb state_files now age
  state_backup="$(backup_state_value backup)"
  completed="$(backup_state_value completed)"
  state_kb="$(backup_state_value profile-kb)"
  state_files="$(backup_state_value profile-files)"
  [ -n "$state_backup" ] && [ -d "$state_backup" ] || return 1
  case "$completed" in *[!0-9]*|"") return 1 ;; esac
  case "$state_kb" in *[!0-9]*|"") return 1 ;; esac
  case "$state_files" in *[!0-9]*|"") return 1 ;; esac
  now="$(date +%s)"
  age=$((now - completed))
  [ "$age" -ge 0 ] && [ "$age" -lt 86400 ] || return 1

  local stats changed_files changed_bytes
  stats="$(find "$PROFILE" -type f -newer "$BACKUP_STATE" -print0 2>/dev/null | xargs -0 stat -f %z 2>/dev/null | awk '{n++; s += $1} END {print n + 0, s + 0}')"
  changed_files="${stats%% *}"
  changed_bytes="${stats#* }"
  case "$changed_files" in *[!0-9]*|"") changed_files=999999 ;; esac
  case "$changed_bytes" in *[!0-9]*|"") changed_bytes=999999999999 ;; esac

  local size_delta file_delta size_tolerance file_tolerance changed_kb
  size_delta=$((PROFILE_STAT_KB > state_kb ? PROFILE_STAT_KB - state_kb : state_kb - PROFILE_STAT_KB))
  file_delta=$((PROFILE_STAT_FILES > state_files ? PROFILE_STAT_FILES - state_files : state_files - PROFILE_STAT_FILES))
  size_tolerance=$((PROFILE_STAT_KB / 20))
  [ "$size_tolerance" -lt 65536 ] && size_tolerance=65536
  file_tolerance=$((PROFILE_STAT_FILES / 50))
  [ "$file_tolerance" -lt 100 ] && file_tolerance=100
  changed_kb=$(((changed_bytes + 1023) / 1024))

  if [ "$size_delta" -le "$size_tolerance" ] && [ "$file_delta" -le "$file_tolerance" ] &&
     [ "$changed_kb" -le "$size_tolerance" ] && [ "$changed_files" -le "$file_tolerance" ]; then
    BACKUP_CANDIDATE="$state_backup"
    return 0
  fi
  return 1
}

write_backup_state() {
  [ "$DRY_RUN" != 1 ] || return 0
  cat > "$BACKUP_STATE" <<EOF_STATE
backup=$BACKUP
completed=$(date +%s)
profile-kb=$PROFILE_STAT_KB
profile-files=$PROFILE_STAT_FILES
EOF_STATE
}

# The oldest backup is the only one taken before Arc Alive first ran on this
# profile, and so the only one the official engine can still read after an
# engine upgrade; it is kept together with the newest.
prune_profile_backups() {
  [ -d "$BACKUP_ROOT" ] || return 0
  local backups oldest old_backup
  backups="$(find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -name 'Arc profile backup *' -print 2>/dev/null | LC_ALL=C sort)"
  [ -n "$backups" ] || return 0
  oldest="$(printf '%s\n' "$backups" | head -n 1)"
  while IFS= read -r old_backup; do
    [ -n "$old_backup" ] || continue
    [ "$old_backup" != "$oldest" ] || continue
    [ "$old_backup" != "$BACKUP" ] || continue
    say "Removing an older profile backup, keeping the first and the newest: $old_backup"
    run rm -rf "$old_backup"
  done <<EOF_BACKUPS
$backups
EOF_BACKUPS
}

preflight_app_management() {
  [ -d "$DESTAPP/Contents" ] || return 0
  local probe="$DESTAPP/Contents/.Arc Alive write test.$$.tmp" stale
  # A probe left by a run killed in between would break the bundle's seal.
  for stale in "$DESTAPP/Contents/.Arc Alive write test."*.tmp; do
    [ ! -e "$stale" ] || rm -f "$stale" 2>/dev/null || true
  done
  if touch "$probe" 2>/dev/null; then
    rm -f "$probe" 2>/dev/null || true
    return 0
  fi
  rm -f "$probe" 2>/dev/null || true
  say ''
  say 'macOS is not letting Terminal change Arc.app, so the installation cannot finish.'
  say 'Nothing was changed.'
  say ''
  say 'To fix this:'
  say '  1. System Settings will open at Privacy & Security > App Management.'
  say '  2. Turn on Terminal.'
  say '  3. When macOS says Terminal must quit and reopen, choose Quit & Reopen.'
  say '  4. Run this installer again.'
  if [ "$DRY_RUN" = 1 ]; then
    printf 'DRY RUN: %q %q\n' open 'x-apple.systempreferences:com.apple.preference.security?Privacy_AppManagement'
  else
    open 'x-apple.systempreferences:com.apple.preference.security?Privacy_AppManagement' 2>/dev/null || true
  fi
  fail 'Terminal does not yet have App Management permission. Nothing was changed.'
}

ensure_work() {
  [ -z "$WORK" ] || return 0
  mkdir -p "$SUPPORT" || return 1
  WORK="$(mktemp -d "$SUPPORT/build.XXXXXX")" || return 1
}

cached_zip_valid() {
  [ -f "$PIN_ZIP_CACHE" ] || return 1
  [ "$(shasum -a 256 "$PIN_ZIP_CACHE" 2>/dev/null | awk '{print $1}')" = "$PIN_ZIP_SHA256" ]
}

PINNED_PROBLEM=""
PIN_ZIP_PATH=""
prepare_pinned_zip() {
  PINNED_PROBLEM=""
  PIN_ZIP_PATH=""
  if cached_zip_valid; then
    PIN_ZIP_PATH="$PIN_ZIP_CACHE"
    say "Using the verified Arc download already saved at: $PIN_ZIP_CACHE"
    return 0
  fi
  if [ -e "$PIN_ZIP_CACHE" ]; then
    say 'The saved Arc download is damaged, so it will be downloaded again.'
    rm -f "$PIN_ZIP_CACHE"
  fi
  if [ "$OFFLINE" = 1 ]; then
    PINNED_PROBLEM="offline mode was selected and no verified download is cached"
    return 1
  fi

  local url
  url="${KEEPALIVE_DOWNLOAD_URL:-$PIN_URL}"
  mkdir -p "$PIN_DOWNLOAD_DIR" || { PINNED_PROBLEM="the download temporary folder could not be created"; return 1; }
  # A run stopped between the end of the download and the move leaves a
  # complete part file; asking the server to resume past its end can fail.
  if [ -s "$PIN_ZIP_PART" ] && [ "$(shasum -a 256 "$PIN_ZIP_PART" 2>/dev/null | awk '{print $1}')" = "$PIN_ZIP_SHA256" ]; then
    say 'An earlier run had already finished the download.'
  else
    say "Downloading the official Arc $PIN_VERSION build $PIN_BUILD release, about 440 MB."
    say 'The download can be resumed if it is interrupted.'
    if ! /usr/bin/curl --fail --location --continue-at - --progress-bar --output "$PIN_ZIP_PART" "$url"; then
      if [ ! -s "$PIN_ZIP_PART" ]; then
        rm -f "$PIN_ZIP_PART"
        rmdir "$PIN_DOWNLOAD_DIR" 2>/dev/null || true
      fi
      PINNED_PROBLEM="the download did not complete"
      return 1
    fi
  fi
  if [ "$(shasum -a 256 "$PIN_ZIP_PART" 2>/dev/null | awk '{print $1}')" != "$PIN_ZIP_SHA256" ]; then
    rm -f "$PIN_ZIP_PART"
    rmdir "$PIN_DOWNLOAD_DIR" 2>/dev/null || true
    PINNED_PROBLEM="the downloaded zip does not match the pinned release SHA-256"
    return 1
  fi
  mv "$PIN_ZIP_PART" "$PIN_ZIP_CACHE" || { PINNED_PROBLEM="the verified download could not be saved"; return 1; }
  rmdir "$PIN_DOWNLOAD_DIR" 2>/dev/null || true
  PIN_ZIP_PATH="$PIN_ZIP_CACHE"
  say 'Download verified.'
  return 0
}

PINNED_APP=""
PINNED_PLANNED=0
PINNED_FROM_ROLLBACK=0
prepare_pinned_source() {
  PINNED_APP=""
  PINNED_PLANNED=0
  PINNED_FROM_ROLLBACK=0

  if [ "$DRY_RUN" = 1 ]; then
    if [ -d "$ROLLBACK" ] && validate_pinned_app "$ROLLBACK"; then
      PINNED_APP="$ROLLBACK"
      PINNED_FROM_ROLLBACK=1
      say "Using the saved pinned Arc $PIN_VERSION build $PIN_BUILD as the original copy."
      return 0
    fi
    if cached_zip_valid; then
      say "A verified pinned download is already saved at: $PIN_ZIP_CACHE"
    elif [ "$OFFLINE" = 1 ]; then
      PINNED_PROBLEM="offline mode was selected and no verified download is cached"
      return 1
    else
      say "Dry run note: a real run would download the official Arc $PIN_VERSION build $PIN_BUILD release, about 440 MB."
    fi
    PINNED_APP="<verified pinned Arc $PIN_VERSION build $PIN_BUILD>"
    PINNED_PLANNED=1
    return 0
  fi

  if [ -d "$ROLLBACK" ] && validate_pinned_app "$ROLLBACK"; then
    PINNED_APP="$ROLLBACK"
    PINNED_FROM_ROLLBACK=1
    say "Using the saved pinned Arc $PIN_VERSION build $PIN_BUILD as the original copy."
    return 0
  fi

  prepare_pinned_zip || return 1
  ensure_work || { PINNED_PROBLEM="the installer temporary folder could not be created"; return 1; }
  local extract_dir="$WORK/pinned-extract"
  mkdir -p "$extract_dir" || { PINNED_PROBLEM="the pinned extraction folder could not be created"; return 1; }
  say 'Extracting and checking the pinned Arc release.'
  if ! ditto -x -k "$PIN_ZIP_PATH" "$extract_dir"; then
    rm -rf "$extract_dir"
    PINNED_PROBLEM="the pinned zip could not be extracted"
    return 1
  fi
  if ! validate_pinned_app "$extract_dir/Arc.app"; then
    rm -rf "$extract_dir"
    PINNED_PROBLEM="the extracted pinned Arc failed verification: $CHECK_REASON"
    return 1
  fi
  PINNED_APP="$extract_dir/Arc.app"
  say "Pinned Arc $PIN_VERSION build $PIN_BUILD verified."
  return 0
}

# An interrupted swap or move can leave a bundle under a hidden name in the
# Applications folder; the original must be found again before anything else.
recover_leftovers() {
  local left version previous
  for left in "$DESTDIR"/.Arc\ Alive\ new.*.app "$DESTDIR"/.Arc\ Alive\ original\ restoring.*.app; do
    [ -d "$left" ] || continue
    if [ -f "$left/Contents/Resources/keepalive-install.txt" ]; then
      say "Removing a patched Arc left over from an interrupted run: $left"
      run rm -rf "$left"
    elif validate_stock_app "$left"; then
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

say 'Arc Alive installer'
say '==================='
say "This installer uses one tested build: Arc $PIN_VERSION build $PIN_BUILD."
say 'It downloads the official release, verifies it, and uses it as the patching source whenever possible.'
if [ "$DRY_RUN" = 1 ]; then say 'Dry run mode: checks run, but every change is only printed.'; fi
if [ "$OFFLINE" = 1 ]; then say 'Offline mode: no download will be attempted.'; fi
say ''

if [ "$DRY_RUN" = 1 ]; then
  printf 'DRY RUN: %q %q %q %q\n' xattr -dr com.apple.quarantine "$ROOT"
else
  xattr -dr com.apple.quarantine "$ROOT" 2>/dev/null || true
fi

if [ -n "$ENGINE" ] && [ "$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" != 1 ]; then
  fail "this package includes a replacement engine for Apple Silicon Macs only."
fi

[ -d "$DESTDIR" ] || fail "$DESTDIR does not exist."
preflight_app_management
HOME_VOLUME_PATH="$HOME/Library/Application Support"
if [ "$DRY_RUN" = 1 ] && [ ! -d "$HOME_VOLUME_PATH" ]; then
  HOME_VOLUME_PATH="$HOME"
else
  mkdir -p "$HOME_VOLUME_PATH"
fi
if [ "$(stat -f %d "$DESTDIR")" != "$(stat -f %d "$HOME_VOLUME_PATH")" ]; then
  fail "$DESTDIR and your home folder are on different disks. This installer only supports the usual setup where both are on the same disk. Nothing was changed."
fi

recover_leftovers

STANDALONE_COPIES=()
for standalone in "$HOME/Applications/Arc Keep-Alive.app" "$HOME/Applications/Arc Alive.app" "$DESTDIR/Arc Keep-Alive.app" "$DESTDIR/Arc Alive.app"; do
  if [ -f "$standalone/Contents/Frameworks/ArcKeepAlive.dylib" ]; then STANDALONE_COPIES+=("$standalone"); fi
done

MODE=""
USER_APP=""
USER_VERSION=""
USER_BUILD=""
PRISTINE_CANDIDATE=""
if [ -f "$DESTAPP/Contents/Resources/keepalive-install.txt" ]; then
  MODE="upgrade"
  [ -d "$ROLLBACK" ] || fail "Arc Alive is installed, but the saved original Arc is missing at $ROLLBACK."
  validate_stock_app "$ROLLBACK" || fail "the saved original Arc is damaged: $CHECK_REASON"
  USER_APP="$DESTAPP"
  PRISTINE_CANDIDATE="$ROLLBACK"
  say 'Found an existing Arc Alive installation. This run will update it in place.'
elif [ -e "$DESTAPP" ]; then
  MODE="install"
  USER_APP="$DESTAPP"
  PRISTINE_CANDIDATE="$DESTAPP"
else
  MODE="install-copy"
  HOME_ARC="$HOME/Applications/Arc.app"
  if [ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$HOME_ARC/Contents/Info.plist" 2>/dev/null || true)" = "company.thebrowser.Browser" ]; then
    fail "Arc is in the Applications folder inside your home folder, $HOME_ARC. The patched copy goes into $DESTDIR, and the official Arc left in your home folder could still be opened from the Dock; once Arc's servers shut down, opening it can sign you out of Arc for good. Quit Arc, drag Arc from $HOME/Applications into $DESTDIR, then rerun this installer. Nothing was changed."
  fi
  if [ -n "$APP_OVERRIDE" ]; then
    USER_APP="$APP_OVERRIDE"
    PRISTINE_CANDIDATE="$APP_OVERRIDE"
  fi
fi

if [ -n "$USER_APP" ]; then
  if ! app_meta "$USER_APP"; then
    fail "Arc at $USER_APP cannot be inspected, so I cannot tell whether it is newer than the pinned tested build. Nothing was changed."
  fi
  [ "$META_ID" = "company.thebrowser.Browser" ] ||
    fail "the app at $USER_APP is not Arc, so it will not be replaced. Move it away and rerun this installer. Nothing was changed."
  USER_VERSION="$META_VERSION"
  USER_BUILD="$META_BUILD"
  case "$USER_BUILD" in
    *[!0-9]*|"")
      fail "Arc at $USER_APP has an unreadable build number, so I cannot tell whether it is newer than the pinned tested build. Nothing was changed."
      ;;
  esac
fi

SOURCE=""
SOURCE_KIND=""
SOURCE_VERSION="$PIN_VERSION"
SOURCE_BUILD="$PIN_BUILD"

if [ -n "$USER_BUILD" ] && [ "$USER_BUILD" -gt "$PIN_BUILD" ]; then
  if [ -n "$PRISTINE_CANDIDATE" ] && validate_stock_app "$PRISTINE_CANDIDATE" && [ "$CHECK_BUILD" = "$USER_BUILD" ]; then
    SOURCE="$PRISTINE_CANDIDATE"
    SOURCE_KIND="local"
    SOURCE_VERSION="$CHECK_VERSION"
    SOURCE_BUILD="$CHECK_BUILD"
    say "Your Arc $USER_VERSION build $USER_BUILD is newer than the pinned build and is a known-good release, so it will be used instead of downloading."
  else
    fail "Arc $USER_VERSION build $USER_BUILD is newer than the pinned Arc $PIN_VERSION build $PIN_BUILD, but it is not a known-good untouched release. A newer Arc was released and this installer needs an update. Nothing was changed."
  fi
fi

STATE="$PROFILE/StorableAuthState.json"
AUTH_USER_ID=""
if [ -f "$STATE" ]; then
  AUTH_USER_ID="$(plutil -extract session.user.id raw -expect string -o - "$STATE" 2>/dev/null || true)"
fi
if [ -n "$AUTH_USER_ID" ]; then
  say 'Found your saved Arc sign-in. Arc Alive will keep using that user id.'
else
  say 'No saved Arc sign-in was found. Arc Alive will create a stable local user for this profile.'
fi

if [ -z "$SOURCE" ]; then
  if prepare_pinned_source; then
    SOURCE="$PINNED_APP"
    SOURCE_KIND="pinned"
    SOURCE_VERSION="$PIN_VERSION"
    SOURCE_BUILD="$PIN_BUILD"
  else
    FALLBACK_CANDIDATE="$PRISTINE_CANDIDATE"
    if [ -z "$FALLBACK_CANDIDATE" ] && [ -z "$APP_OVERRIDE" ]; then
      FALLBACK_CANDIDATE="$(prompt_for_app)" || FALLBACK_CANDIDATE=""
    fi
    if [ -n "$FALLBACK_CANDIDATE" ] && validate_stock_app "$FALLBACK_CANDIDATE"; then
      SOURCE="$FALLBACK_CANDIDATE"
      SOURCE_KIND="local"
      SOURCE_VERSION="$CHECK_VERSION"
      SOURCE_BUILD="$CHECK_BUILD"
      say "The pinned Arc $PIN_VERSION build $PIN_BUILD could not be used: $PINNED_PROBLEM."
      say "Using your untouched known-good Arc $SOURCE_VERSION build $SOURCE_BUILD instead."
    else
      FALLBACK_REASON="no usable Arc app was found"
      if [ -n "$FALLBACK_CANDIDATE" ]; then FALLBACK_REASON="$CHECK_REASON"; fi
      fail "the pinned Arc $PIN_VERSION build $PIN_BUILD could not be used: $PINNED_PROBLEM. Your existing Arc cannot be used instead because $FALLBACK_REASON. Nothing was changed."
    fi
  fi
fi

if [ "$SOURCE_KIND" = "pinned" ]; then
  say "Using pinned Arc $SOURCE_VERSION build $SOURCE_BUILD as the patching source."
else
  say "Using Arc: $SOURCE"
fi

if [ "$MODE" = "upgrade" ]; then
  installed_engine="$(engine_version_of_app "$DESTAPP")"
  installed_engine_tree="$(engine_tree_hash_of_app "$DESTAPP")"
  new_engine=""
  new_engine_tree=""
  if [ -n "$ENGINE" ]; then
    new_engine="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ENGINE/Versions/A/Resources/Info.plist" 2>/dev/null || true)"
    new_engine_tree="$(framework_tree_hash "$ENGINE" 2>/dev/null || true)"
  elif [ "$PINNED_PLANNED" = 1 ]; then
    new_engine=""
  else
    new_engine="$(engine_version_of_app "$SOURCE")"
    new_engine_tree="$(engine_tree_hash_of_app "$SOURCE")"
  fi
  if [ -n "$installed_engine" ] && [ -n "$new_engine" ]; then
    if version_lt "$new_engine" "$installed_engine"; then
      fail "Arc Alive is installed with Chromium engine $installed_engine, and this package would replace it with the older engine $new_engine. An older engine can discard saved form data, addresses, cards and custom search engines from your profile. Use the newer Arc Alive package instead. Nothing was changed."
    fi
    if [ "$new_engine" != "$installed_engine" ]; then
      if [ -n "$ENGINE" ]; then
        say "Engine replacement: installed Chromium $installed_engine will be replaced with Chromium $new_engine from this package."
      else
        say "Engine replacement: installed Chromium $installed_engine will be replaced with Chromium $new_engine from the official Arc source."
      fi
    elif [ -n "$installed_engine_tree" ] && [ -n "$new_engine_tree" ]; then
      if [ "$installed_engine_tree" = "$new_engine_tree" ]; then
        say "Engine check: this is the same Chromium $new_engine engine build already installed; it will be reinstalled unchanged."
      else
        say "Engine replacement: the installed Chromium $installed_engine build (tree hash ${installed_engine_tree:0:12}) will be replaced with this package's build (tree hash ${new_engine_tree:0:12}). Both report the same version, so the installer cannot tell which build is newer."
      fi
    elif [ -z "$installed_engine_tree" ] && [ -z "$new_engine_tree" ]; then
      say "Engine check: the official Chromium $new_engine engine stays the same."
    else
      say "Engine replacement: the installed Chromium $installed_engine engine will be replaced, but its build hash cannot be compared with this package."
    fi
  fi
fi

if [ -n "$ENGINE" ]; then
  if [ "$PINNED_PLANNED" = 1 ]; then
    say 'Dry run note: the replacement Chromium engine would be checked against the verified pinned Arc build.'
  else
    say 'Checking the replacement Chromium engine. No files are being changed yet.'
    ENGINE_CHECK="$("$PAYLOAD/check-engine.sh" "$ENGINE" "$SOURCE/Contents/MacOS/Arc" 2>&1)" || {
      ENGINE_CHECK_DETAIL="$(printf '%s\n' "$ENGINE_CHECK" | sed -n 's/^    FAIL  //p' | head -n 1)"
      [ -n "$ENGINE_CHECK_DETAIL" ] || ENGINE_CHECK_DETAIL="$(printf '%s\n' "$ENGINE_CHECK" | tail -n 1)"
      [ -n "$ENGINE_CHECK_DETAIL" ] || ENGINE_CHECK_DETAIL="no details were printed"
      fail "the bundled replacement engine failed its safety checks: $ENGINE_CHECK_DETAIL"
    }
    say 'Engine check passed.'
  fi
fi

wait_for_arc_quit

[ -w "$DESTDIR" ] || fail "this user cannot write to $DESTDIR. Run this installer from an administrator account."

profile_stats
PROFILE_KB="$PROFILE_STAT_KB"
BACKUP_ROOT="$SUPPORT/Profile Backups"
BACKUP_STATE="$BACKUP_ROOT/backup-state.txt"
BACKUP="$BACKUP_ROOT/Arc profile backup $STAMP"
SKIP_BACKUP=0
RECENT_BACKUP=""
ENGINE_CHANGES=0
if [ -n "$ENGINE" ]; then
  if [ "$MODE" != "upgrade" ] || [ -z "${installed_engine_tree:-}" ] || [ "${new_engine_tree:-}" != "$installed_engine_tree" ]; then
    ENGINE_CHANGES=1
  fi
fi
# A new engine migrates the profile on first launch, so the backup must be taken right before it.
if [ "$ENGINE_CHANGES" = 0 ] && recent_backup_is_close; then
  SKIP_BACKUP=1
  RECENT_BACKUP="$BACKUP_CANDIDATE"
fi
if [ -d "$SOURCE" ]; then
  APP_KB="$(du -sk "$SOURCE" 2>/dev/null | awk '{print $1}' || true)"
else
  APP_KB=1500000
fi
FREE_KB="$(df -kP "$HOME" 2>/dev/null | awk 'NR==2 {print $4}' || true)"
APP_KB="${APP_KB:-1500000}"
FREE_KB="${FREE_KB:-0}"
EXTRA_APP=1
if [ "$MODE" = "install-copy" ] && [ "$SOURCE_KIND" = "local" ]; then EXTRA_APP=2; fi
if [ "$PINNED_PLANNED" = 1 ]; then EXTRA_APP=3; fi
BACKUP_NEED_KB="$PROFILE_KB"
[ "$SKIP_BACKUP" = 1 ] && BACKUP_NEED_KB=0
NEED_KB=$((BACKUP_NEED_KB + APP_KB * EXTRA_APP + 1048576))
[ "$FREE_KB" -ge "$NEED_KB" ] || fail "not enough free disk space. About $((NEED_KB / 1024)) MB is needed for the download, safety backup and patched copy, but only $((FREE_KB / 1024)) MB is free."
HIDDEN="$DESTDIR/.Arc Alive new.$$.app"
PARKED=""
if [ -e "$ROLLBACK" ] && { [ "$SOURCE_KIND" != "pinned" ] || [ "$PINNED_FROM_ROLLBACK" != 1 ]; }; then
  if [ "$MODE" != "upgrade" ]; then
    PARKED="$(unique_parked_path)"
  elif [ "$SOURCE_KIND" = "pinned" ]; then
    PARKED="$(unique_parked_path)"
  fi
fi
PREVIOUS_APP=""
if [ "$MODE" = "install" ] && [ "$SOURCE_KIND" = "pinned" ]; then
  PREVIOUS_APP="$(unique_previous_path "$USER_VERSION")"
fi

say ''
say 'Ready to install. Here is what will happen:'
if [ "$SKIP_BACKUP" = 1 ]; then
  say "  1. The recent backup at $RECENT_BACKUP is still close to your current Arc data, so no new backup will be made."
else
  say "  1. Your Arc data will be backed up to: $BACKUP"
fi
if [ "$SOURCE_KIND" = "pinned" ]; then
  say "  2. A patched copy of pinned Arc $SOURCE_VERSION build $SOURCE_BUILD will be built and checked away from Applications."
else
  say "  2. A patched copy of your Arc $SOURCE_VERSION build $SOURCE_BUILD will be built and checked away from Applications."
fi
say "  3. $DESTAPP will become the patched copy."
if [ "$MODE" = "upgrade" ]; then
  if [ "$SOURCE_KIND" = "pinned" ] && [ "$PINNED_FROM_ROLLBACK" != 1 ]; then
    say "  4. The pinned original Arc will replace the older saved original at: $ROLLBACK"
  else
    say '  4. Your saved original Arc will stay in place for uninstalling.'
  fi
elif [ "$SOURCE_KIND" = "pinned" ]; then
  say "  4. The verified pinned original Arc will be saved for uninstalling at: $ROLLBACK"
  if [ -n "$PREVIOUS_APP" ]; then
    say "  5. Your previous Arc will be kept at: $PREVIOUS_APP"
  fi
elif [ "$MODE" = "install-copy" ]; then
  say "  4. A copy of the untouched official Arc will be saved at: $ROLLBACK"
else
  say "  4. The untouched official Arc will be moved to: $ROLLBACK"
fi
[ -z "$PARKED" ] || say "  An older saved copy of the original Arc will be renamed to: $PARKED"
say "  Profile backups are kept in: $BACKUP_ROOT"
if [ "${#STANDALONE_COPIES[@]}" -gt 0 ]; then
  for standalone in "${STANDALONE_COPIES[@]}"; do
    say "  An older separate keep-alive copy was found at $standalone. It is not deleted; the end of this window says what to do with it."
  done
fi
say '  The first profile backup and the newest one are kept; backups in between are removed.'
say 'Nothing outside your home folder is written except Arc.app in Applications.'
printf '\nPress Return to continue, or close this window to stop: '
IFS= read -r _ || fail "stopped before Arc was changed."

say ''
if [ "$SKIP_BACKUP" = 1 ]; then
  say 'Step 1 of 4: checking your Arc data backup.'
  say "Recent backup reused: $RECENT_BACKUP"
  say "Profile backups are in: $BACKUP_ROOT"
else
  say 'Step 1 of 4: backing up your Arc data.'
  run mkdir -p "$BACKUP_ROOT"
  if ! run ditto "$PROFILE" "$BACKUP"; then
    rm -rf "$BACKUP"
    fail "the backup of your Arc data could not be completed, for example because the disk is full. Arc was not changed. The incomplete backup copy was removed."
  fi
  write_backup_state
  prune_profile_backups
  if [ "$DRY_RUN" = 1 ]; then say "Backup step printed for: $BACKUP"; else say "Backup complete: $BACKUP"; fi
  say "Profile backups are in: $BACKUP_ROOT"
fi

say ''
say 'Step 2 of 4: building and checking the patched copy.'
if [ "$DRY_RUN" = 1 ]; then
  run mkdir -p "$SUPPORT"
  if [ "$SOURCE_KIND" = "pinned" ]; then
    printf 'DRY RUN: verify and extract the pinned Arc download\n'
  else
    printf 'DRY RUN: copy the official Arc to a temporary folder\n'
  fi
  [ -z "$ENGINE" ] || printf 'DRY RUN: replace its engine with %q\n' "$ENGINE"
  printf 'DRY RUN: copy ArcKeepAlive.dylib into the copy and add its load command\n'
  printf 'DRY RUN: remove quarantine attributes and the obsolete provisioning profile\n'
  printf 'DRY RUN: create or reuse the local signing certificate; a password prompt can appear here\n'
  printf 'DRY RUN: sign all nested binaries, sign the app and verify the signature\n'
  printf 'DRY RUN: write the default Arc Alive configuration if none exists\n'
else
  ensure_work || fail "the installer temporary folder could not be created. Arc was not changed."
  ARCCORE="$ENGINE" KEEPALIVE_SKIP_KEYCHAIN_GRANT=1 "$PAYLOAD/apply.sh" "$SOURCE" "$WORK/Arc.app" ||
    fail "building the patched copy failed. Arc in Applications was not changed."
fi

wait_for_arc_quit

say ''
say 'Step 3 of 4: putting the patched copy in Applications.'
if [ "$DRY_RUN" = 1 ]; then
  [ -z "$PARKED" ] || run mv "$ROLLBACK" "$PARKED"
  if [ "$SOURCE_KIND" = "pinned" ] && [ "$PINNED_FROM_ROLLBACK" != 1 ]; then
    run mv '<verified pinned Arc.app>' "$ROLLBACK"
  elif [ "$MODE" = "install-copy" ]; then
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
  if [ "$SOURCE_KIND" = "pinned" ] && [ "$PINNED_FROM_ROLLBACK" != 1 ]; then
    mv "$SOURCE" "$ROLLBACK" || fail "the verified pinned Arc could not be saved for uninstalling. Arc was not changed."
    SOURCE="$ROLLBACK"
  elif [ "$MODE" = "install-copy" ] && [ "$SOURCE_KIND" = "local" ]; then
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
elif [ "$SOURCE_KIND" = "pinned" ]; then
  if [ "$DRY_RUN" = 1 ]; then
    [ -z "$PREVIOUS_APP" ] || run mv "$HIDDEN" "$PREVIOUS_APP"
  else
    if ! mv "$HIDDEN" "$PREVIOUS_APP"; then
      say 'Your previous Arc could not be moved to its safety copy. Restoring the unchanged Arc.'
      if "$PAYLOAD/bin/app-swap" "$DESTAPP" "$HIDDEN"; then
        mv "$HIDDEN" "$WORK/patched-not-installed.app" 2>/dev/null || true
        fail "installation was not completed because your previous Arc could not be kept. The unchanged Arc was restored."
      fi
      fail "installation was not completed because your previous Arc could not be kept. The patched Arc is in Applications and your previous Arc is at $HIDDEN. Rerunning this installer moves it to its safety copy."
    fi
    say "Your previous Arc was kept at: $PREVIOUS_APP"
  fi
  say "Pinned original Arc saved at: $ROLLBACK"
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
  [ -z "$PREVIOUS_APP" ] || lsregister -u "$PREVIOUS_APP"
  lsregister -f "$DESTAPP"
  if [ "${#STANDALONE_COPIES[@]}" -gt 0 ]; then
    for standalone in "${STANDALONE_COPIES[@]}"; do lsregister -u "$standalone"; done
  fi
fi

say ''
if [ -z "${KEEPALIVE_SKIP_KEYCHAIN_GRANT:-}" ]; then
  say 'One password prompt may appear next. Type your Mac login password and press Return; nothing is shown while you type. It lets the patched Arc use your existing saved Arc cookies and passwords.'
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
  if [ -n "$PREVIOUS_APP" ]; then say "Previous Arc saved at: $PREVIOUS_APP"; fi
  if [ "$MODE" = "install-copy" ] && [ "$SOURCE_KIND" = "local" ]; then
    say "The official Arc you chose is still at: $SOURCE"
    say "Delete it and do not open it: once Arc's servers shut down, opening the official Arc can sign you out of Arc for good. A copy is saved at: $ROLLBACK"
  fi
  if [ "$SOURCE_KIND" = "pinned" ] && [ "$PINNED_FROM_ROLLBACK" != 1 ]; then
    say "Pinned download kept for reruns at: $PIN_ZIP_CACHE"
  fi
  if [ "$SKIP_BACKUP" = 1 ]; then
    say "Recent Arc data backup reused at: $RECENT_BACKUP"
  else
    say "Arc data backup saved at: $BACKUP"
  fi
  say "Profile backups are kept in: $BACKUP_ROOT"
  if [ "${#STANDALONE_COPIES[@]}" -gt 0 ]; then
    for standalone in "${STANDALONE_COPIES[@]}"; do
      say "Delete the older separate copy at $standalone and do not open it: it shares your Arc data with this installation and may run an older engine."
    done
  fi
  if [ -n "$ENGINE" ]; then
    engine_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ENGINE/Versions/A/Resources/Info.plist" 2>/dev/null || echo unknown)"
    say "Replacement engine installed: Chromium $engine_version"
  fi
fi
