#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMPBASE="${TMPDIR:-/tmp}/arc-alive-install-script-test.$$"
trap 'if [ "$?" = 0 ]; then rm -rf "$TMPBASE"; else echo "test files kept at $TMPBASE" >&2; fi' EXIT
mkdir -p "$TMPBASE/stage/Arc Alive Installer" "$TMPBASE/run-tmp"

bash -n "$ROOT/docs/install"
grep -q '^arc_alive_install "\$@"$' <(tail -n 1 "$ROOT/docs/install") || { echo "docs/install does not end with the function call" >&2; exit 1; }
tag="$(sed -n 's|^  local installer_url="https://github.com/AdamEXu/arc-alive/releases/download/\(installer-[0-9.]*\)/Arc-Alive-Installer.zip"$|\1|p' "$ROOT/docs/install")"
sha="$(sed -n 's/^  local installer_sha256="\([0-9a-f]*\)"$/\1/p' "$ROOT/docs/install")"
size="$(sed -n 's/^  local installer_size=\([0-9]*\)$/\1/p' "$ROOT/docs/install")"
"$ROOT/scripts/make-install-script.sh" --tag "$tag" --sha256 "$sha" --size "$size" --output - | cmp -s - "$ROOT/docs/install" ||
  { echo "docs/install is not the output of scripts/make-install-script.sh" >&2; exit 1; }

cat >"$TMPBASE/stage/Arc Alive Installer/Install Arc Alive.command" <<'EOF'
#!/bin/bash
IFS= read -r line
echo "stub args: $*"
echo "stub line: $line"
echo "stub launched by: ${ARC_ALIVE_LAUNCHED_BY:-Finder}"
exit "${STUB_STATUS:-0}"
EOF
chmod 755 "$TMPBASE/stage/Arc Alive Installer/Install Arc Alive.command"
(cd "$TMPBASE/stage" && zip -qry "$TMPBASE/Arc-Alive-Installer.zip" .)
ZIP_URL="file://$TMPBASE/Arc-Alive-Installer.zip"

"$ROOT/scripts/make-install-script.sh" --tag installer-2026.1.0 --zip "$TMPBASE/Arc-Alive-Installer.zip" --output "$TMPBASE/install"
"$ROOT/scripts/make-install-script.sh" --tag installer-2026.1.0 --sha256 "$(printf '0%.0s' {1..64})" \
  --size "$(stat -f %z "$TMPBASE/Arc-Alive-Installer.zip")" --output "$TMPBASE/install-bad-hash"
head -c "$(($(stat -f %z "$TMPBASE/install") * 2 / 3))" "$TMPBASE/install" >"$TMPBASE/install-truncated"

# Runs "curl ... | bash -s -- ARGS" under a pseudo-terminal, typing "hello" and Return.
# script(1) forwards end of input as ^D, so the typing side stays open until the run ends.
pipe_to_bash() {
  local script="$1" status=0 done="$TMPBASE/run.done"
  shift
  rm -f "$done"
  # shellcheck disable=SC2016
  { printf 'hello\n'; while [ ! -e "$done" ]; do sleep 0.1; done; } | TMPDIR="$TMPBASE/run-tmp" script -q /dev/null \
    /bin/bash -c 'cat "$1" | /bin/bash -s -- "${@:3}"; st=$?; : >"$2"; exit "$st"' _ "$script" "$done" "$@" >"$TMPBASE/out.log" 2>&1 || status=$?
  : >"$done"
  tr -d '\r' <"$TMPBASE/out.log" >"$TMPBASE/out.txt"
  return "$status"
}
expect() {
  grep -qF "$1" "$TMPBASE/out.txt" || { echo "$2: missing '$1' in output:" >&2; cat "$TMPBASE/out.txt" >&2; exit 1; }
}
refuse() {
  if grep -qF "$1" "$TMPBASE/out.txt"; then echo "$2: unexpected '$1' in output:" >&2; cat "$TMPBASE/out.txt" >&2; exit 1; fi
}
no_leftovers() {
  [ -z "$(ls -A "$TMPBASE/run-tmp")" ] || { echo "$1: temporary folder left behind" >&2; ls -la "$TMPBASE/run-tmp" >&2; exit 1; }
}

export ARC_ALIVE_INSTALL_TEST=1 ARC_ALIVE_INSTALL_TEST_URL="$ZIP_URL"

pipe_to_bash "$TMPBASE/install" --offline || { cat "$TMPBASE/out.txt" >&2; echo "verified install failed" >&2; exit 1; }
expect "stub args: --offline" "verified install"
expect "stub line: hello" "verified install"
expect "stub launched by: curl" "verified install"
no_leftovers "verified install"

status=0
STUB_STATUS=7 pipe_to_bash "$TMPBASE/install" || status=$?
[ "$status" = 7 ] || { cat "$TMPBASE/out.txt" >&2; echo "installer status 7 came back as $status" >&2; exit 1; }
no_leftovers "failing installer"

if pipe_to_bash "$TMPBASE/install-bad-hash"; then echo "a zip with the wrong SHA-256 was run" >&2; exit 1; fi
expect "could not be verified" "bad hash"
refuse "stub args" "bad hash"
no_leftovers "bad hash"

if pipe_to_bash "$TMPBASE/install-truncated"; then echo "a truncated script succeeded" >&2; exit 1; fi
refuse "stub args" "truncated script"
no_leftovers "truncated script"

if ARC_ALIVE_INSTALL_TEST=0 https_proxy=http://127.0.0.1:9 HTTPS_PROXY=http://127.0.0.1:9 pipe_to_bash "$TMPBASE/install"; then
  echo "the test URL was used without ARC_ALIVE_INSTALL_TEST=1" >&2; exit 1
fi
expect "Could not download Arc Alive" "test URL without opt-in"
refuse "stub args" "test URL without opt-in"
no_leftovers "test URL without opt-in"

echo "install script tests passed"
