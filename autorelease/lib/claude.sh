# shellcheck shell=bash

ARC_CLAUDE_MODEL="${ARC_CLAUDE_MODEL:-opus}"
ARC_CLAUDE_UNATTENDED_NOTE="You are running unattended inside the Arc Alive release pipeline on Side B. No human will read or answer anything until you exit. Do the work directly in this session; do not wait for input, ask questions, start background sessions or schedule follow-ups."

arc_claude_exec() {
  local token
  token="$(arc_claude_token)"
  if [[ -n "$token" ]]; then
    CLAUDE_CODE_OAUTH_TOKEN="$token" "$ARC_CLAUDE" "$@"
  else
    "$ARC_CLAUDE" "$@"
  fi
}

arc_claude_run() {
  local seconds="$1" effort="$2" format="$3" prompt="$4"
  arc_run_with_timeout "$seconds" arc_claude_exec -p \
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

ARC_T3_PROVIDER="${ARC_T3_PROVIDER:-claudeAgent}"
ARC_T3_MODEL="${ARC_T3_MODEL:-claude-opus-5-5}"
ARC_T3_PREFLIGHT_TIMEOUT="${ARC_T3_PREFLIGHT_TIMEOUT:-30}"
ARC_AGENT_PREAMBLE="You are running unattended inside the Arc Alive release pipeline on Side B. Nobody will answer until this run ends. Do the task below directly in this thread: do not start subagents, do not delegate to other agents, threads or models, do not schedule tasks or follow-ups, and do not ask questions. If you cannot finish, write the failure summary the brief asks for and stop."

arc_t3_preflight() {
  local project="$1" out
  if [[ ! -x "$ARC_T3_BIN" ]]; then
    echo "the T3 CLI is not executable at $ARC_T3_BIN"
    return 1
  fi
  if ! out="$(arc_run_with_timeout "$ARC_T3_PREFLIGHT_TIMEOUT" "$ARC_T3_BIN" thread list --project "$project" --json 2>&1)"; then
    echo "the T3 server did not list threads for $project: $(printf '%s' "$out" | tail -c 400)"
    return 1
  fi
  if ! jq -e 'type == "array"' >/dev/null 2>&1 <<<"$out"; then
    echo "the T3 thread list for $project was not JSON: $(printf '%s' "$out" | tail -c 400)"
    return 1
  fi
}

arc_t3_thread_start() {
  local effort="$1" title="$2" project="$3" brief="$4"
  "$ARC_T3_BIN" thread start \
    --provider "$ARC_T3_PROVIDER" \
    --model "$ARC_T3_MODEL" \
    --option "effort=$effort" \
    --title "$title" \
    --wait --json \
    "$project" - < "$brief"
}

arc_t3_find_thread() {
  local title="$1" project="$2"
  arc_run_with_timeout "$ARC_T3_PREFLIGHT_TIMEOUT" "$ARC_T3_BIN" thread list --project "$project" --json 2>/dev/null \
    | jq -r --arg t "$title" '[.[] | select(.title == $t)][0] // empty | "\(.threadId)\t\(.link // "")"' 2>/dev/null || true
}

arc_agent_fallback() {
  local seconds="$1" effort="$2" prompt_file="$3" why="$4" status=0
  arc_log "agent path: claude -p ($ARC_CLAUDE_MODEL, effort $effort) because $why"
  arc_notify_throttled t3-down 86400 low "Arc Alive fixer ran without T3" \
    "The fixer agent on Side B ran through plain claude -p because $why. Keep the T3 Code desktop app running on Side B so fixer runs are T3 threads you can watch." || true
  arc_claude_run "$seconds" "$effort" text "$(cat "$prompt_file")" || status=$?
  return "$status"
}

arc_agent_run() {
  local seconds="$1" effort="$2" prompt_file="$3" title="$4" project="$5"
  local why brief status=0 thread="" link="" found reply
  if ! why="$(arc_t3_preflight "$project")"; then
    arc_agent_fallback "$seconds" "$effort" "$prompt_file" "$why" || status=$?
    return "$status"
  fi
  brief="$(mktemp "${TMPDIR:-/tmp}/arc-agent-brief.XXXXXX")"
  { printf '%s\n\n' "$ARC_AGENT_PREAMBLE"; cat "$prompt_file"; } > "$brief"
  arc_log "agent path: T3 thread ($ARC_T3_PROVIDER $ARC_T3_MODEL, effort $effort) titled \"$title\" in $project"
  arc_run_with_timeout "$seconds" arc_t3_thread_start "$effort" "$title" "$project" "$brief" > "$brief.out" 2> "$brief.err" || status=$?
  cat "$brief.err"
  thread="$(jq -r '.threadId // empty' "$brief.out" 2>/dev/null || true)"
  [[ -n "$thread" ]] || thread="$(sed -nE 's/^Thread ([^[:space:]]+).*/\1/p' "$brief.err" | head -1)"
  if [[ -z "$thread" ]] && found="$(arc_t3_find_thread "$title" "$project")" && [[ -n "$found" ]]; then
    thread="${found%%$'\t'*}"
    link="${found#*$'\t'}"
  fi
  if [[ -z "$thread" && "$status" != 0 && "$status" != 124 ]]; then
    why="the T3 CLI exited $status before starting a thread: $(tail -c 400 "$brief.err")"
    rm -f "$brief" "$brief.out" "$brief.err"
    status=0
    arc_agent_fallback "$seconds" "$effort" "$prompt_file" "$why" || status=$?
    return "$status"
  fi
  arc_clear_throttle t3-down
  reply="$(jq -r '.reply // .error // empty | tostring' "$brief.out" 2>/dev/null || true)"
  [[ -n "$reply" ]] || reply="$(cat "$brief.out")"
  rm -f "$brief" "$brief.out" "$brief.err"
  arc_log "T3 thread ${thread:-unknown}${link:+ ($link)} ended with exit $status"
  printf '%s\n' "$reply"
  case "$status" in
    0) ;;
    2)
      arc_notify high "Arc Alive fixer agent asked a question" \
        "T3 thread ${thread:-unknown} (\"$title\") on Side B stopped to wait for an answer. The unattended pipeline counts that as a failed fixer attempt and moves on. Question: $reply" || true
      ;;
    124)
      arc_notify high "Arc Alive fixer agent timed out in T3" \
        "The pipeline gave up on T3 thread ${thread:-unknown} (\"$title\") after $seconds seconds. The T3 CLI cannot stop a thread, so it may still be editing $project while the pipeline reruns the update. Stop it in T3 Code on Side B." || true
      ;;
  esac
  return "$status"
}
