# shellcheck shell=bash
# Bibliothèque sourcée par cycle.sh : lance `claude -p` sans invite de permission, journalise
# le résultat, et exporte en textfile Prometheus le quota lu dans les événements rate_limit et le
# coût estimé. Le binaire Claude Code est utilisé tel quel, avec l'abonnement de l'utilisateur.

claude_run() { # délai, déclencheur, prompt, [arguments claude...]
  local tmo="$1" trigger="$2" prompt="$3"; shift 3
  local raw out rc cost
  raw="$(mktemp)"; out="$(mktemp)"
  timeout "$tmo" claude -p "$prompt" --permission-prompts none --output-format stream-json --verbose "$@" \
    < /dev/null > "$raw" 2>> "$LOG" 9>&-
  rc=$?
  jq -c 'select(.type == "result")' "$raw" 2>/dev/null | tail -n 1 > "$out"
  quota_write "$raw"
  if jq -e . "$out" >/dev/null 2>&1; then
    jq -r '.result // empty' "$out" >> "$LOG"
    cost="$(jq -r '.total_cost_usd // 0' "$out")"
    printf '%s  claude : coût estimé %s $, %s tours, %s refus\n' "$(date -u +%H:%M:%S)" "$cost" \
      "$(jq -r '.num_turns // 0' "$out")" "$(jq -r '.permission_denials | length' "$out")" >> "$LOG"
    cost_add "$trigger" "$cost"
  else
    cat "$raw" >> "$LOG"
  fi
  rm -f "$raw" "$out"
  return $rc
}

quota_write() {
  local f="$TEXTFILE_DIR/agents_claude_quota.prom" body
  body="$(jq -rs --arg now "$(date +%s)" '
    [.[] | select(.type == "rate_limit_event") | .rate_limit_info.unifiedWindows // empty] | last // empty
    | ("# TYPE agents_claude_quota_utilisation gauge",
       (to_entries[] | "agents_claude_quota_utilisation{fenetre=\"\(.key)\"} \(.value.utilization)"),
       "# TYPE agents_claude_quota_remise_timestamp_seconds gauge",
       (to_entries[] | "agents_claude_quota_remise_timestamp_seconds{fenetre=\"\(.key)\"} \(.value.resetsAt)"),
       "agents_claude_quota_lecture_timestamp_seconds \($now)")' "$1" 2>/dev/null)"
  [ -n "$body" ] && printf '%s\n' "$body" > "$f.tmp" 2>/dev/null && mv "$f.tmp" "$f"
}

cost_add() {
  local etat="$AGENT_HOME/state/cout_$1" total f="$TEXTFILE_DIR/agents_cout_$1.prom"
  total="$(awk -v a="$(cat "$etat" 2>/dev/null || echo 0)" -v b="$2" 'BEGIN{printf "%.6f", a+b}')"
  echo "$total" > "$etat"
  { echo "# TYPE agents_cout_usd_total counter"
    echo "agents_cout_usd_total{declencheur=\"$1\"} $total"; } > "$f.tmp" 2>/dev/null && mv "$f.tmp" "$f"
}
