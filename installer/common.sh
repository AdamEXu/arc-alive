#!/bin/bash
# Shared by Install Arc Alive.command and Uninstall Arc Alive.command.
# Source it with PAYLOAD set, then call start_log before anything else.
# Terminal output goes through say (fd 3); everything else goes to the log.

SUPPORT="$HOME/Library/Application Support/Arc Alive"
PROFILE="$HOME/Library/Application Support/Arc"
DESTAPP="${ARC_ALIVE_DEST:-/Applications/Arc.app}"
DESTDIR="$(dirname "$DESTAPP")"
BACKUP_ROOT="$SUPPORT/Profile Backups"
LOG_DIR="$HOME/Library/Logs/Arc Alive"
STAMP="$(date +%Y-%m-%d-%H%M%S)"
MARKER_PATH="Contents/Resources/keepalive-install.txt"
TBC_REQUIREMENT='anchor apple generic and identifier "company.thebrowser.Browser" and certificate leaf[subject.OU] = S6N382Y83G'
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
LOG=/dev/null
EXPLAINED=0
WORK=""
DL_PID=""
# Set by Install Arc Alive.command when docs/install started it: the installer then
# runs in the user's own Terminal window, which stays open after it exits.
RERUN_COMMAND=""

start_log() {
  local name="$LOG_DIR/$1-$STAMP.log"
  [ ! -e "$name" ] || name="$LOG_DIR/$1-$STAMP-$$.log"
  if mkdir -p "$LOG_DIR" 2>/dev/null && : >>"$name" 2>/dev/null; then
    LOG="$name"
    ls -1t "$LOG_DIR"/*.log 2>/dev/null | tail -n +21 | while IFS= read -r old; do rm -f "$old"; done
  fi
  exec 3>&1
  exec >>"$LOG" 2>&1
  trap 'log "error: line $LINENO: $BASH_COMMAND"' ERR
  log "Arc Alive $1, $(date), macOS $(sw_vers -productVersion 2>/dev/null || echo unknown) $(uname -m)"
}

log() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*"; }
say() {
  printf '%s\n' "$*" >&3
  printf '> %s\n' "$*"
}
pretty_path() {
  case "$1" in
    "$HOME"/*) printf '~/%s\n' "${1#"$HOME"/}" ;;
    *) printf '%s\n' "$1" ;;
  esac
}

fail() {
  say "$*"
  [ "$LOG" = /dev/null ] || say "Details: $(pretty_path "$LOG")"
  EXPLAINED=1
  exit 1
}

rerun() {
  if [ -n "$RERUN_COMMAND" ]; then
    printf '%s\n  %s' "$2" "$RERUN_COMMAND"
  else
    printf '%s' "$1"
  fi
}

cancel_hint() {
  if [ -n "$RERUN_COMMAND" ]; then printf 'press Control-C'; else printf 'close this window'; fi
}

finish() {
  local st=$?
  if [ -n "$DL_PID" ]; then kill "$DL_PID" 2>/dev/null || true; fi
  if [ -n "$WORK" ] && [ -d "$WORK" ]; then rm -rf "$WORK"; fi
  if [ "$st" != 0 ] && [ "$EXPLAINED" != 1 ]; then
    say "Something went wrong. $(rerun "Open this file again to retry." "Run the install command again to retry:")"
    [ "$LOG" = /dev/null ] || say "Details: $(pretty_path "$LOG")"
  fi
  log "exit status $st"
  if [ -z "$RERUN_COMMAND" ]; then
    printf '\nPress Return to close this window.' >&3
    IFS= read -r _ 2>/dev/null </dev/tty || true
  fi
  exit "$st"
}

ask_to_continue() {
  printf '%s ' "$1" >&3
  IFS= read -r _ || fail "Stopped. Nothing was changed."
}

lsregister() {
  [ -z "${KEEPALIVE_SKIP_LSREGISTER:-}" ] || return 0
  [ -x "$LSREGISTER" ] && "$LSREGISTER" "$@" >/dev/null 2>&1 || true
}


canonical_store_root() {
  local file="$PAYLOAD/store-root.txt"
  [ -f "$file" ] || return 1
  sed -n '1p' "$file"
}

choose_store_root() {
  local canonical=""
  canonical="$(canonical_store_root || true)"
  canonical="${canonical%/}"
  if [ -n "${KEEPALIVE_STORE_ROOT:-}" ]; then
    STORE_ROOT="${KEEPALIVE_STORE_ROOT%/}"
    STORE_SHARED=1
  elif [ -n "$canonical" ] && [ -d "$(dirname "$canonical")" ]; then
    STORE_ROOT="$canonical"
    STORE_SHARED=1
  else
    STORE_ROOT="$SUPPORT/Store"
    STORE_SHARED=0
  fi
}

shell_format_of_app() {
  local format
  format="$(marker_value "$1" format)"
  case "$format" in ''|*[!0-9]*) printf '1\n' ;; *) printf '%s\n' "$format" ;; esac
}

cdhash_of_app() {
  codesign -dv --verbose=4 "$1" 2>&1 | sed -n 's/^CDHash=//p' | head -n 1
}

sha256_of() {
  local out
  if out="$(/usr/bin/openssl dgst -sha256 "$1" 2>/dev/null)" && [ -n "$out" ]; then
    printf '%s\n' "${out##* }"
  else
    shasum -a 256 "$1" 2>/dev/null | awk '{print $1}'
  fi
}

file_size() { stat -f %z "$1" 2>/dev/null || echo 0; }

app_value() { /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist" 2>/dev/null || true; }

is_arc_alive() { [ -f "$1/$MARKER_PATH" ]; }

marker_value() { sed -n "s/^$2: //p" "$1/$MARKER_PATH" 2>/dev/null | head -n 1; }

read_pinned_release() {
  PIN_VERSION="" PIN_BUILD="" PIN_ZIP_SHA256="" PIN_EXECUTABLE_SHA256="" PIN_URL="" PIN_ZIP_SIZE=""
  local key value
  while read -r key value _; do
    case "$key" in
      version) PIN_VERSION="$value" ;;
      build) PIN_BUILD="$value" ;;
      zip-sha256) PIN_ZIP_SHA256="$value" ;;
      executable-sha256) PIN_EXECUTABLE_SHA256="$value" ;;
      url) PIN_URL="$value" ;;
      zip-size) PIN_ZIP_SIZE="$value" ;;
    esac
  done < "$PAYLOAD/pinned-release.txt"
  [ -n "$PIN_VERSION" ] && [ -n "$PIN_BUILD" ] && [ -n "$PIN_ZIP_SHA256" ] && [ -n "$PIN_EXECUTABLE_SHA256" ] && [ -n "$PIN_URL" ] || return 1
  case "$PIN_BUILD" in *[!0-9]*) return 1 ;; esac
  case "$PIN_ZIP_SIZE" in *[!0-9]*) PIN_ZIP_SIZE="" ;; esac
  PIN_ZIP_CACHE="$SUPPORT/Arc-$PIN_VERSION-$PIN_BUILD.zip"
  PIN_DOWNLOAD_DIR="$SUPPORT/download.tmp"
  PIN_ZIP_PART="$PIN_DOWNLOAD_DIR/Arc-$PIN_VERSION-$PIN_BUILD.zip.part"
}

# Sets CHECK_VERSION, CHECK_BUILD, CHECK_SUM, and CHECK_REASON on failure.
validate_stock_app() {
  local app="$1" expected="" v b h
  CHECK_REASON="" CHECK_VERSION="" CHECK_BUILD="" CHECK_SUM=""
  [ -f "$app/Contents/Info.plist" ] || { CHECK_REASON="not an app bundle"; return 1; }
  [ "$(app_value "$app" CFBundleIdentifier)" = "company.thebrowser.Browser" ] || { CHECK_REASON="not Arc"; return 1; }
  CHECK_VERSION="$(app_value "$app" CFBundleShortVersionString)"
  CHECK_BUILD="$(app_value "$app" CFBundleVersion)"
  while read -r v b h; do
    if [ "$CHECK_VERSION" = "$v" ] && [ "$CHECK_BUILD" = "$b" ]; then expected="$h"; break; fi
  done < "$PAYLOAD/known-releases.txt"
  [ -n "$expected" ] || { CHECK_REASON="Arc $CHECK_VERSION ($CHECK_BUILD) is not a known-good release"; return 1; }
  CHECK_SUM="$(sha256_of "$app/Contents/MacOS/Arc")"
  [ "$CHECK_SUM" = "$expected" ] || { CHECK_REASON="executable SHA-256 $CHECK_SUM does not match $expected"; return 1; }
  if [ -n "${KEEPALIVE_TEST_SKIP_STOCK_SIGNATURE:-}" ]; then
    log "test mode: official signature check skipped"
  else
    verify_signature -R="$TBC_REQUIREMENT" "$app" || { CHECK_REASON="The Browser Company signature is not intact"; return 1; }
  fi
  log "verified official Arc $CHECK_VERSION ($CHECK_BUILD) at $app, executable SHA-256 $CHECK_SUM"
}

# For an Arc that validate_stock_app just refused: sets UNKNOWN_REASON to that
# refusal, and CHECK_REASON on failure.
validate_official_app() {
  UNKNOWN_REASON="$CHECK_REASON"
  [ "$(app_value "$1" CFBundleIdentifier)" = "company.thebrowser.Browser" ] || { CHECK_REASON="not Arc"; return 1; }
  if [ -n "${KEEPALIVE_TEST_SKIP_STOCK_SIGNATURE:-}" ]; then
    log "test mode: official signature check skipped"
  else
    verify_signature -R="$TBC_REQUIREMENT" "$1" || { CHECK_REASON="The Browser Company signature is not intact"; return 1; }
  fi
  log "verified official Arc $(app_value "$1" CFBundleShortVersionString) ($(app_value "$1" CFBundleVersion)) at $1"
}

validate_pinned_app() {
  validate_stock_app "$1" || return 1
  if [ "$CHECK_VERSION" != "$PIN_VERSION" ] || [ "$CHECK_BUILD" != "$PIN_BUILD" ]; then
    CHECK_REASON="it is Arc $CHECK_VERSION ($CHECK_BUILD), not the pinned $PIN_VERSION ($PIN_BUILD)"
    return 1
  fi
  [ "$CHECK_SUM" = "$PIN_EXECUTABLE_SHA256" ] || { CHECK_REASON="executable does not match the pinned release"; return 1; }
}

DIA_DATA="$HOME/Library/Application Support/Dia/User Data"
IMPORT_DIA=0

dia_installed() {
  [ -d "$DIA_DATA" ] || return 1
  [ -d "${KEEPALIVE_DIA_APP:-/Applications/Dia.app}" ] || [ -d "$HOME/Applications/Dia.app" ]
}

# Asked once, before anything changes, and only when both Dia and its data are on this Mac,
# since the import needs Dia.app to read its key.
ask_dia_import() {
  IMPORT_DIA=0
  [ -x "$PAYLOAD/bin/arc-alive-import" ] && dia_installed || return 0
  local answer=""
  printf '%s ' "Bring your tabs and logins over from Dia? This replaces your current Arc data. (y/N)" >&3
  IFS= read -r answer || answer=""
  case "$answer" in [yY]|[yY][eE][sS]) IMPORT_DIA=1 ;; esac
  log "Dia import answer '${answer}', import $IMPORT_DIA"
}

wait_for_dia_quit() {
  [ -z "${KEEPALIVE_TEST_SKIP_PROCESS_WAIT:-}" ] || return 0
  pgrep -x Dia >/dev/null 2>&1 || return 0
  say "Quit Dia to continue (Dia > Quit Dia)."
  while pgrep -x Dia >/dev/null 2>&1; do sleep 1; done
  log "Dia quit"
}

IMPORT_RECORD="$SUPPORT/import-pending.json"

import_record_value() { plutil -extract "$1" raw -o - "$IMPORT_RECORD" 2>/dev/null || true; }

# A killed import is undone before Arc can open a half-placed profile,
# whatever the answer to the Dia question is this time.
recover_interrupted_import() {
  [ -x "$PAYLOAD/bin/arc-alive-import" ] && [ -f "$IMPORT_RECORD" ] || return 0
  [ "$(import_record_value state)" = placing ] || return 0
  wait_for_arc_quit
  local st=0 line
  log "undoing an interrupted import"
  "$PAYLOAD/bin/arc-alive-import" recover --log-file "$LOG" </dev/null |
    while IFS= read -r line; do say "$line"; done || st=$?
  log "arc-alive-import recover exit status $st"
}

# Without Arc Alive nothing deletes the profile an import kept aside.
report_import_aside() {
  [ -f "$IMPORT_RECORD" ] || return 0
  recover_interrupted_import
  local aside
  aside="$(import_record_value aside)"
  [ -n "$aside" ] && [ -d "$aside" ] || return 0
  say "Your Arc data from before the import is still in $(pretty_path "$aside"). Delete it once Arc shows your imported tabs."
}

# Replaces the Arc profile with Dia's data. Runs after Arc is installed and
# before it is opened; on failure the importer has already put Arc's data back.
run_dia_import() {
  if [ "$IMPORT_DIA" != 1 ]; then
    recover_interrupted_import
    return 0
  fi
  wait_for_arc_quit
  wait_for_dia_quit
  local st=0 line extra=()
  [ -z "${KEEPALIVE_IMPORT_TEST_ARGS:-}" ] || read -r -a extra <<<"$KEEPALIVE_IMPORT_TEST_ARGS"
  log "running arc-alive-import dia"
  "$PAYLOAD/bin/arc-alive-import" dia --log-file "$LOG" --arc-app "$DESTAPP" ${extra[@]+"${extra[@]}"} </dev/null |
    while IFS= read -r line; do say "$line"; done || st=$?
  log "arc-alive-import exit status $st"
  case "$st" in
    0) say "Your Dia tabs and logins are now in Arc." ; return 0 ;;
    3) say "Dia or Arc was still open, so nothing was brought over from Dia; quit both and $(rerun "open this installer again." "run the install command again:")" ;;
    4) say "Dia's saved logins could not be read, so nothing was brought over from Dia and your Arc data is unchanged." ;;
    6) say "Bringing your data over from Dia did not work, and your earlier Arc data could not be put back yet. It is safe in $(pretty_path "$SUPPORT") and is put back the next time you $(rerun "open this installer." "run the install command:")" ;;
    *) say "Bringing your data over from Dia did not work, so your Arc data is unchanged." ;;
  esac
  [ "$LOG" = /dev/null ] || say "Details: $(pretty_path "$LOG")"
}

wait_for_arc_quit() {
  [ -z "${KEEPALIVE_TEST_SKIP_PROCESS_WAIT:-}" ] || return 0
  pgrep -x Arc >/dev/null 2>&1 || return 0
  say "Quit Arc to continue (Arc > Quit Arc)."
  while pgrep -x Arc >/dev/null 2>&1; do sleep 1; done
  log "Arc quit"
}

check_destination() {
  [ -d "$DESTDIR" ] || fail "The Applications folder was not found."
  mkdir -p "$SUPPORT" || fail "Could not create $(pretty_path "$SUPPORT")."
  [ "$(stat -f %d "$DESTDIR")" = "$(stat -f %d "$SUPPORT")" ] ||
    fail "Arc Alive needs Applications and your home folder on the same disk."
  [ -w "$DESTDIR" ] || fail "This Mac account cannot change the Applications folder. Use an administrator account."
}

# macOS App Management blocks changes inside another developer's app; probing
# inside the bundle finds that before anything is changed.
preflight_app_management() {
  [ -d "$DESTAPP/Contents" ] || return 0
  local probe="$DESTAPP/Contents/.Arc Alive write test.$$.tmp" stale
  for stale in "$DESTAPP/Contents/.Arc Alive write test."*.tmp; do
    [ ! -e "$stale" ] || rm -f "$stale" 2>/dev/null || true
  done
  if touch "$probe" 2>/dev/null; then
    rm -f "$probe" 2>/dev/null || true
    return 0
  fi
  rm -f "$probe" 2>/dev/null || true
  open 'x-apple.systempreferences:com.apple.preference.security?Privacy_AppManagement' 2>/dev/null || true
  fail "macOS needs your permission first: in the System Settings window that opened, turn on Terminal, choose Quit & Reopen, then $(rerun "open this file again." "run the install command again:")"
}

ensure_work() {
  [ -z "$WORK" ] || return 0
  local stale
  for stale in "$SUPPORT"/work.* "$SUPPORT"/build.* "$SUPPORT"/uninstall.*; do
    [ ! -d "$stale" ] || { log "removing stale $stale"; rm -rf "$stale"; }
  done
  WORK="$(mktemp -d "$SUPPORT/work.XXXXXX")"
}

trash_app() {
  local src="$1" name="$2" dest n=2
  mkdir -p "$HOME/.Trash" 2>/dev/null || true
  dest="$HOME/.Trash/$name $STAMP.app"
  while [ -e "$dest" ]; do
    dest="$HOME/.Trash/$name $STAMP-$n.app"
    n=$((n + 1))
  done
  if mv "$src" "$dest"; then
    log "moved $src to $dest"
    lsregister -u "$dest"
    return 0
  fi
  log "could not move $src to the Trash"
  return 1
}

# An interrupted run can leave a bundle under a hidden name in the
# Applications folder. A patched one is rebuilt by the next run; any other
# Arc goes back into place if Arc.app is missing, else to the Trash.
recover_leftovers() {
  local left
  for left in "$DESTDIR"/.Arc\ Alive\ new.*.app "$DESTDIR"/.Arc\ Alive\ original\ restoring.*.app; do
    [ -d "$left" ] || continue
    if is_arc_alive "$left"; then
      log "removing patched leftover $left"
      rm -rf "$left"
    elif [ "$(app_value "$left" CFBundleIdentifier)" = "company.thebrowser.Browser" ]; then
      if [ ! -e "$DESTAPP" ]; then
        log "moving leftover $left back to $DESTAPP"
        mv "$left" "$DESTAPP" || log "could not move it back"
      else
        trash_app "$left" "Arc (replaced)" || true
      fi
    else
      log "leaving unrecognized leftover $left"
    fi
  done
}

# Copies of Arc that earlier installer versions kept, and official copies in
# ~/Applications that the Dock could still open.
collect_old_copies() {
  OLD_COPIES=()
  local p
  for p in "$SUPPORT/Arc-original.app" "$SUPPORT"/Arc-original\ saved\ *.app "$SUPPORT"/Arc-previous\ *.app; do
    [ ! -d "$p" ] || OLD_COPIES+=("$p")
  done
  for p in "$HOME/Applications/Arc Alive.app" "$HOME/Applications/Arc Keep-Alive.app" "$DESTDIR/Arc Alive.app" "$DESTDIR/Arc Keep-Alive.app"; do
    [ ! -f "$p/Contents/Frameworks/ArcKeepAlive.dylib" ] || OLD_COPIES+=("$p")
  done
  p="$HOME/Applications/Arc.app"
  if [ "$p" != "$DESTAPP" ] && [ -e "$DESTAPP" ] && [ "$(app_value "$p" CFBundleIdentifier)" = "company.thebrowser.Browser" ]; then
    OLD_COPIES+=("$p")
  fi
}

trash_old_copies() {
  local p n=0
  collect_old_copies
  for p in ${OLD_COPIES[@]+"${OLD_COPIES[@]}"}; do
    if trash_app "$p" "$(basename "$p" .app) (old)"; then n=$((n + 1)); fi
  done
  if [ "$n" = 1 ]; then
    say "Moved an old copy of Arc to the Trash."
  elif [ "$n" -gt 1 ]; then
    say "Moved $n old copies of Arc to the Trash."
  fi
}

remove_download() {
  rm -f "$PIN_ZIP_CACHE" "$BACKUP_ROOT/backup-state.txt"
  rm -rf "$PIN_DOWNLOAD_DIR"
}

show_progress() {
  local have
  have="$(file_size "$1")"
  if [ -n "$PIN_ZIP_SIZE" ]; then
    printf '\rDownloading Arc... %d%%' "$((have * 100 / PIN_ZIP_SIZE))" >&3
  else
    printf '\rDownloading Arc... %d MB' "$((have / 1048576))" >&3
  fi
}

fetch() {
  local url="$1" out="$2" st=0
  if [ -n "$PIN_ZIP_SIZE" ] && [ "$(file_size "$out")" -ge "$PIN_ZIP_SIZE" ]; then
    log "using the complete partial download $out"
    return 0
  fi
  log "downloading $url to $out, $(file_size "$out") bytes already there"
  /usr/bin/curl --fail --location --silent --show-error --continue-at - \
    --connect-timeout 30 --speed-limit 1024 --speed-time 120 --output "$out" "$url" &
  DL_PID=$!
  if [ -t 3 ]; then
    while kill -0 "$DL_PID" 2>/dev/null; do
      show_progress "$out"
      sleep 0.5
    done
  elif [ -z "${DL_ANNOUNCED:-}" ]; then
    say "Downloading Arc..."
    DL_ANNOUNCED=1
  fi
  wait "$DL_PID" || st=$?
  DL_PID=""
  if [ -t 3 ]; then
    if [ "$st" = 0 ]; then
      show_progress "$out"
      printf '\n' >&3
    else
      printf '\r\033[K' >&3
    fi
  fi
  log "curl exit status $st, $(file_size "$out") bytes"
  return "$st"
}

# Sets PIN_ZIP_PATH, or PINNED_PROBLEM (network or verify).
download_pinned_zip() {
  PIN_ZIP_PATH="" PINNED_PROBLEM=""
  local sum attempt
  if [ -f "$PIN_ZIP_CACHE" ]; then
    sum="$(sha256_of "$PIN_ZIP_CACHE")"
    if [ "$sum" = "$PIN_ZIP_SHA256" ]; then
      log "using the verified download $PIN_ZIP_CACHE"
      PIN_ZIP_PATH="$PIN_ZIP_CACHE"
      return 0
    fi
    log "saved download $PIN_ZIP_CACHE has SHA-256 $sum; removing it"
    rm -f "$PIN_ZIP_CACHE"
  fi
  if [ "${OFFLINE:-0}" = 1 ]; then
    log "offline: no download"
    PINNED_PROBLEM=network
    return 1
  fi
  mkdir -p "$PIN_DOWNLOAD_DIR" || { PINNED_PROBLEM=network; return 1; }
  for attempt in 1 2; do
    if ! fetch "${KEEPALIVE_DOWNLOAD_URL:-$PIN_URL}" "$PIN_ZIP_PART"; then
      rmdir "$PIN_DOWNLOAD_DIR" 2>/dev/null || true
      PINNED_PROBLEM=network
      return 1
    fi
    sum="$(sha256_of "$PIN_ZIP_PART")"
    log "download SHA-256 $sum, expected $PIN_ZIP_SHA256"
    if [ "$sum" = "$PIN_ZIP_SHA256" ]; then
      mv "$PIN_ZIP_PART" "$PIN_ZIP_CACHE"
      rmdir "$PIN_DOWNLOAD_DIR" 2>/dev/null || true
      PIN_ZIP_PATH="$PIN_ZIP_CACHE"
      return 0
    fi
    rm -f "$PIN_ZIP_PART"
  done
  rmdir "$PIN_DOWNLOAD_DIR" 2>/dev/null || true
  PINNED_PROBLEM=verify
  return 1
}

# Extracts the verified pinned zip into WORK. Sets PINNED_APP, or PINNED_PROBLEM.
extract_pinned_app() {
  PINNED_APP=""
  ensure_work
  local dir="$WORK/pinned"
  rm -rf "$dir"
  mkdir -p "$dir"
  ditto -x -k "$PIN_ZIP_PATH" "$dir" || { PINNED_PROBLEM=disk; return 1; }
  if ! validate_pinned_app "$dir/Arc.app"; then
    log "extracted Arc failed verification: $CHECK_REASON"
    rm -f "$PIN_ZIP_CACHE"
    PINNED_PROBLEM=verify
    return 1
  fi
  PINNED_APP="$dir/Arc.app"
}

# Moves a finished app into DESTAPP. With an existing DESTAPP the two are
# exchanged atomically, so the path the Dock and LaunchServices use never
# disappears; the previous app is then at SWAPPED_OUT.
place_app() {
  local new="$1" hidden="$2"
  SWAPPED_OUT=""
  mv "$new" "$hidden" || return 1
  if [ -e "$DESTAPP" ]; then
    if ! "$PAYLOAD/bin/app-swap" "$DESTAPP" "$hidden"; then
      mv "$hidden" "$new" 2>/dev/null || true
      return 1
    fi
    SWAPPED_OUT="$hidden"
  else
    mv "$hidden" "$DESTAPP" || { mv "$hidden" "$new" 2>/dev/null || true; return 1; }
  fi
  log "placed $new at $DESTAPP${SWAPPED_OUT:+, previous app at $SWAPPED_OUT}"
}

undo_place_app() {
  [ -n "$SWAPPED_OUT" ] && "$PAYLOAD/bin/app-swap" "$DESTAPP" "$SWAPPED_OUT"
}

engine_version_of_app() {
  local marker="$1/Contents/Resources/keepalive-engine.txt"
  if [ -f "$marker" ]; then
    sed -n 's/^version: //p' "$marker" | head -n 1
  else
    /usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$1/Contents/Frameworks/ArcCore.framework/Versions/A/Resources/Info.plist" 2>/dev/null || true
  fi
}

engine_tree_of_app() {
  sed -n 's/^tree-sha256: //p' "$1/Contents/Resources/keepalive-engine.txt" 2>/dev/null | head -n 1 || true
}

framework_tree_hash() {
  (cd "$1" && { find . -type l -print0 | LC_ALL=C sort -z | while IFS= read -r -d '' l; do echo "link $l -> $(readlink "$l")"; done
    find . -type f -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256; } | shasum -a 256 | awk '{print $1}')
}

# Applying Arc's custom app icon adds an unsealed Icon\r file and sets only the
# custom-icon flag in the bundle's root FinderInfo, which --strict rejects.
# Exactly those two are tolerated: a temporary copy without them must pass.
verify_signature() {
  local app="${!#}" icon info copy st=1 strict=--strict
  [ "$(shell_format_of_app "$app")" != 2 ] || strict=--strict=sideband
  codesign --verify --deep "$strict" "$@" && return 0
  icon="$app/$(printf 'Icon\r')"
  [ -f "$icon" ] && [ ! -L "$icon" ] || return 1
  info="$(xattr -px com.apple.FinderInfo "$app" 2>/dev/null | tr -d ' \n' || true)"
  [ -z "$info" ] || [ "$info" = 0000000000000000040000000000000000000000000000000000000000000000 ] || return 1
  copy="$(mktemp -d "${TMPDIR:-/tmp}/arc-alive-check.XXXXXX")" || return 1
  if ditto "$app" "$copy/Arc.app"; then
    rm -f "$copy/Arc.app/$(printf 'Icon\r')"
    xattr -d com.apple.FinderInfo "$copy/Arc.app" 2>/dev/null || true
    codesign --verify --deep "$strict" "${@:1:$#-1}" "$copy/Arc.app" && st=0
  fi
  rm -rf "$copy"
  log "signature checked without the custom icon: status $st"
  return "$st"
}

version_lt() {
  [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -t. -k1,1n -k2,2n -k3,3n -k4,4n | head -n 1)" = "$1" ]
}
