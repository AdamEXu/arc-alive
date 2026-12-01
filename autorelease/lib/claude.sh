# shellcheck shell=bash

ARC_CLAUDE_MODEL="${ARC_CLAUDE_MODEL:-opus}"
ARC_CLAUDE_UNATTENDED_NOTE="You are running unattended inside the Arc Alive release pipeline on Side B. No human will read or answer anything until you exit. Do the work directly in this session; do not wait for input, ask questions, start background sessions or schedule follow-ups."

arc_claude_run() {
  local seconds="$1" effort="$2" format="$3" prompt="$4"
  arc_load_claude_token
  arc_run_with_timeout "$seconds" "$ARC_CLAUDE" -p \
    --model "$ARC_CLAUDE_MODEL" \
    --effort "$effort" \
    --permission-mode bypassPermissions \
    --permission-prompts none \
    --no-session-persistence \
    --setting-sources project,local \
    --append-system-prompt "$ARC_CLAUDE_UNATTENDED_NOTE" \
    --output-format "$format" \
    "$prompt"
}

arc_claude_health_check() {
  local out="$1"
  [[ -x "$ARC_CLAUDE" ]] || { echo "claude is not executable at $ARC_CLAUDE" > "$out"; return 1; }
  if ! arc_claude_run 300 medium json "Reply with the single word OK." > "$out" 2> "$out.err"; then
    cat "$out.err" >> "$out"
    return 1
  fi
  jq -e '.is_error == false and (.result | tostring | test("OK"))' "$out" >/dev/null 2>&1
}
