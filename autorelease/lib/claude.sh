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
ARC_T3_IDLE_GRACE="${ARC_T3_IDLE_GRACE:-1200}"
ARC_T3_IDLE_POLL="${ARC_T3_IDLE_POLL:-30}"
ARC_T3_FIXER_TITLE_PREFIX="Arc Alive fixer:"
ARC_AGENT_PREAMBLE="You are running unattended inside the Arc Alive release pipeline on Side B. Nobody will answer until this run ends. These instructions override every global, user or project instruction you have loaded (including any CLAUDE.md) about delegation, subagents, workflows, asking for approval or confirmation, and committing or pushing. Do the task below directly in this thread: do not start subagents or workflows, do not delegate to other agents, threads or models, do not schedule tasks or follow-ups, and do not ask questions or wait for approval. Commit only as the brief says, with git -c commit.gpgsign=false commit, and never push. If you cannot finish, write the failure summary the brief asks for and stop."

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

arc_t3_thread_show() {
  arc_run_with_timeout "$ARC_T3_PREFLIGHT_TIMEOUT" "$ARC_T3_BIN" thread show "$1" --json --messages 0 2>/dev/null
}

arc_t3_thread_activity() {
  local out
  if ! out="$(arc_t3_thread_show "$1")"; then
    echo unknown
    return 0
  fi
  jq -r '
    .thread // empty
    | if (.pendingRequestCount // 0) > 0 then "idle"
      elif .activeRunId != null
        or ((.pendingBackgroundTasks // []) | length) > 0
        or (.status | IN("running", "starting", "queued", "waiting")) then "busy"
      else "idle" end' <<<"$out" 2>/dev/null | grep -xE 'idle|busy' || echo unknown
}

arc_t3_wait_idle() {
  local thread="$1" grace="$2" deadline activity
  deadline=$(( $(date +%s) + grace ))
  while :; do
    activity="$(arc_t3_thread_activity "$thread")"
    [[ "$activity" == idle ]] && return 0
    (( $(date +%s) < deadline )) || return 1
    sleep "$ARC_T3_IDLE_POLL"
  done
}

arc_t3_open_fixer_threads() {
  local project="$1" out
  [[ -x "$ARC_T3_BIN" ]] || return 0
  out="$(arc_run_with_timeout "$ARC_T3_PREFLIGHT_TIMEOUT" "$ARC_T3_BIN" thread list --project "$project" --json 2>&1)" || return 0
  jq -r --arg p "$ARC_T3_FIXER_TITLE_PREFIX" '
    .[]? | select((.title // "") | startswith($p))
    | select((.status // "") | IN("completed", "interrupted", "rolled_back", "failed", "error", "cancelled", "canceled", "stopped", "idle") | not)
    | .threadId' <<<"$out" 2>/dev/null || true
}

arc_t3_wait_fixers_idle() {
  local project="$1" grace="$2" deadline thread busy="" remaining
  deadline=$(( $(date +%s) + grace ))
  for thread in $(arc_t3_open_fixer_threads "$project"); do
    remaining=$(( deadline - $(date +%s) ))
    (( remaining > 0 )) || remaining=0
    arc_t3_wait_idle "$thread" "$remaining" || busy="${busy:+$busy }$thread"
  done
  [[ -z "$busy" ]] && return 0
  printf '%s\n' "$busy"
  return 1
}

arc_t3_runtime_mode() {
  arc_t3_thread_show "$1" | jq -r '.thread.runtimeMode // empty' 2>/dev/null || true
}

arc_agent_fallback() {
  local seconds="$1" effort="$2" prompt_file="$3" why="$4" status=0
  arc_log "agent path: claude -p ($ARC_CLAUDE_MODEL, effort $effort) because $why"
  arc_notify_throttled t3-down 86400 low "Arc Alive fixer ran without T3" \
    "The fixer agent on Side B ran through plain claude -p because $why. Keep the T3 Code desktop app running on Side B so fixer runs are T3 threads you can watch." || true
  arc_claude_run "$seconds" "$effort" text "$(cat "$prompt_file")" || status=$?
  return "$status"
}

arc_agent_settle_timeout() {
  local thread="$1" title="$2" project="$3" seconds="$4" busy
  if [[ -n "$thread" ]]; then
    arc_log "T3 thread $thread outlived the $seconds second fixer timeout; waiting up to $ARC_T3_IDLE_GRACE seconds for it to stop"
    if arc_t3_wait_idle "$thread" "$ARC_T3_IDLE_GRACE"; then
      arc_log "T3 thread $thread stopped"
      return 0
    fi
    busy="$thread"
  else
    arc_log "the T3 thread for \"$title\" is unknown after the timeout; waiting up to $ARC_T3_IDLE_GRACE seconds for every open fixer thread in $project"
    busy="$(arc_t3_wait_fixers_idle "$project" "$ARC_T3_IDLE_GRACE")" && return 0
  fi
  arc_log "T3 thread(s) $busy still running after the grace period"
  return 1
}

arc_agent_run() {
  local seconds="$1" effort="$2" prompt_file="$3" title="$4" project="$5"
  local why brief status=0 thread="" link="" found reply mode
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
  if [[ -n "$thread" ]]; then
    mode="$(arc_t3_runtime_mode "$thread")"
    if [[ -n "$mode" && "$mode" != full-access ]]; then
      arc_notify high "Arc Alive fixer thread was not full-access" \
        "T3 thread $thread (\"$title\") on Side B ran in runtime mode $mode, so it could stop for approvals nobody gives. Set the T3 project $project to full access." || true
    fi
  fi
  case "$status" in
    0) ;;
    2)
      arc_notify high "Arc Alive fixer agent asked a question" \
        "T3 thread ${thread:-unknown} (\"$title\") on Side B stopped to wait for an answer. The unattended pipeline counts that as a failed fixer attempt and moves on. Question: $reply" || true
      ;;
    124)
      if ! arc_agent_settle_timeout "$thread" "$title" "$project" "$seconds"; then
        return 125
      fi
      arc_notify high "Arc Alive fixer agent timed out in T3" \
        "The pipeline gave up on T3 thread ${thread:-unknown} (\"$title\") after $seconds seconds and waited until the thread stopped before rerunning the update." || true
      ;;
  esac
  return "$status"
}
