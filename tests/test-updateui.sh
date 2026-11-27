#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMPBASE="${TMPDIR:-/tmp}/arc-alive-updateui-test.$$"
trap 'if [ "$?" = 0 ]; then rm -rf "$TMPBASE"; else echo "test files kept at $TMPBASE" >&2; fi' EXIT
mkdir -p "$TMPBASE"

CFLAGS=(-fobjc-arc -fmodules -O1 -g -Wall -mmacosx-version-min=13.0 -I"$ROOT/build" -framework Foundation)

clang "${CFLAGS[@]}" -o "$TMPBASE/updateui-harness" "$ROOT/tests/updateui-harness.m" "$ROOT/src/updatestandin.m"
"$TMPBASE/updateui-harness" "$TMPBASE/fake"

SPARKLE="${KA_TEST_SPARKLE:-}"
if [ -z "$SPARKLE" ] && [ -n "${KA_TEST_ARC_APP:-}" ]; then
  SPARKLE="$KA_TEST_ARC_APP/Contents/Frameworks/Sparkle.framework/Sparkle"
fi
if [ -n "$SPARKLE" ]; then
  clang "${CFLAGS[@]}" -DKA_TEST_REAL_SPARKLE=1 -o "$TMPBASE/updateui-harness-sparkle" "$ROOT/tests/updateui-harness.m" "$ROOT/src/updatestandin.m"
  KA_TEST_SPARKLE="$SPARKLE" "$TMPBASE/updateui-harness-sparkle" "$TMPBASE/real"
else
  echo "real Sparkle run skipped (set KA_TEST_ARC_APP to an Arc.app to run it)"
fi

HOSTDIR="$TMPBASE/host"
STORE="$HOSTDIR/store"
mkdir -p "$STORE/Generations/1/Runtime/bin" "$STORE/Staging"
chmod 755 "$HOSTDIR" "$STORE" "$STORE/Generations" "$STORE/Generations/1" "$STORE/Generations/1/Runtime" "$STORE/Generations/1/Runtime/bin"
chmod 700 "$STORE/Staging"
printf '{"owner_uid":%s}\n' "$(id -u)" > "$STORE/store.json"
printf '{"version":1,"phase":"idle"}\n' > "$STORE/state.json"
: > "$STORE/run.lock"
printf '{"release_id":"2026.47.2","release_build":100002}\n' > "$STORE/Generations/1/generation.json"
ln -s Generations/1 "$STORE/Active"
HELPER="$STORE/Generations/1/Runtime/bin/arc-alive-update"
cat > "$HELPER" <<'SH'
#!/bin/bash
store=""
previous=""
for arg in "$@"; do
  if [ "$previous" = "--store" ]; then store="$arg"; fi
  previous="$arg"
done
echo "$*" >> "$store/helper-log"
case "$1" in
  check)
    mode="$(cat "$store/mode" 2>/dev/null)"
    if [ "$mode" = "wait" ]; then
      trap 'printf "%s\n" "{\"event\":\"result\",\"outcome\":\"error\",\"reason\":\"cancelled\"}"; exit 0' TERM
      printf '%s\n' '{"event":"checking"}'
      while true; do sleep 0.05; done
    fi
    printf '%s\n' '{"event":"checking"}'
    head -c 1200000 /dev/zero | tr '\0' 'x'
    printf '\n%s\n' '{"event":"update_found","release":{"id":"2026.48.1","build":100003}}'
    printf '%s' '{"event":"result","outcome":"no_update"}'
    exit 3
    ;;
  *)
    printf '%s\n' '{"schema":1,"ok":true,"result":"not_needed"}'
    ;;
esac
SH
chmod 755 "$HELPER"
clang "${CFLAGS[@]}" -o "$TMPBASE/updateui-host-harness" "$ROOT/tests/updateui-host-harness.m" "$ROOT/src/updatestandin.m"
"$TMPBASE/updateui-host-harness" "$STORE"

LINKSTORE="$TMPBASE/links/store"
mkdir -p "$LINKSTORE/Generations/1"
printf '{"release_id":"2026.47.2","release_build":100002}\n' > "$LINKSTORE/Generations/1/generation.json"
ln -s Generations/1 "$LINKSTORE/Active"
printf '{"version":2,"updates":{"ui":"minimal"}}\n' > "$TMPBASE/links/config.json"
for variant in "" "-DKA_TEST_WRONG_SHAPE=1"; do
  clang "${CFLAGS[@]}" -I"$ROOT/src" -framework AppKit $variant -o "$TMPBASE/updateui-links-harness" "$ROOT/tests/updateui-links-harness.m" \
    "$ROOT/src/updateui.m" "$ROOT/src/updatestandin.m" "$ROOT/src/ka.m"
  ARC_KEEPALIVE_CONFIG="$TMPBASE/links/config.json" "$TMPBASE/updateui-links-harness" "$LINKSTORE"
done
