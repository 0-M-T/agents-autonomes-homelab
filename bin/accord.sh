#!/usr/bin/env bash
# Accord du superviseur depuis le téléphone, pour merger une PR que l'agent n'a pas le droit de
# merger seul.
#
#   accord.sh request <PR> <texte>   notification ntfy avec Approuver / Refuser
#   accord.sh process                traite les réponses (agents-accords.timer, 2 min)
#
# Aucun service n'écoute : les boutons publient `approve|deny <jeton>` sur $NTFY_SUJET_ACCORDS,
# que ce script relit. Chaque demande a un jeton aléatoire à usage unique, valable 24 h, lié au
# numéro de PR et au dernier commit : un commit poussé après coup invalide l'accord. Le jeton
# ntfy des boutons ne peut qu'écrire sur le sujet des accords.
set -uo pipefail
# shellcheck source=/dev/null
. "${AGENTS_CONF:-/etc/agents/agents.conf}"

STATE_DIR="$AGENT_HOME"
REPO_SLUG="$AGENT_REPO_SLUG"
NTFY_BASE="$NTFY_URL_BASE"
NOTIFY_TOKEN="$(cat "$STATE_DIR/secrets/ntfy-token" 2>/dev/null || true)"            # écrit sur le sujet des agents
APPROVER_TOKEN="$(cat "$STATE_DIR/secrets/ntfy-accord-token" 2>/dev/null || true)" # embarqué dans les boutons
READ_TOKEN="$(cat "$STATE_DIR/secrets/ntfy-lecture-token" 2>/dev/null || true)"       # agents-accords, lit le sujet des accords
DIR="$STATE_DIR/state/approvals"
TTL="${APPROVAL_TTL:-86400}"
LOG="$STATE_DIR/logs/approvals.log"
mkdir -p "$DIR/done" "$STATE_DIR/logs" "$STATE_DIR/state"
# Hors de tout dépôt : `gh pr merge --delete-branch` lancé dans un clone tenterait de
# toucher aux branches locales et aux worktrees (piège connu, cf. CLAUDE.md global).
cd / || exit 1

log() { printf '%s  %s\n' "$(date -u '+%F %T')" "$*" | tee -a "$LOG" >&2; }

notify() { # titre, corps, [actions], [priorité]
  local h=(-H "Title: $1" -H "Tags: ${5:-key}" -H "Priority: ${4:-default}" -H "Authorization: Bearer $NOTIFY_TOKEN")
  [ -n "${3:-}" ] && h+=(-H "Actions: $3")
  local err
  err=$(curl -fsS -m 10 "${h[@]}" -d "$2" "$NTFY_BASE/$NTFY_SUJET" 2>&1 >/dev/null) \
    || { log "notification échouée : $err"; return 1; }
}

request() {
  local pr="$1" text="$2" info sha nonce
  [ -n "$APPROVER_TOKEN" ] && [ -n "$NOTIFY_TOKEN" ] || { log "jetons ntfy absents"; return 1; }
  info="$(gh pr view "$pr" -R "$REPO_SLUG" --json state,headRefOid,title,url 2>&1)" \
    || { log "PR #$pr illisible : $info"; return 1; }
  [ "$(jq -r .state <<<"$info")" = OPEN ] || { log "PR #$pr n'est pas ouverte"; return 1; }
  sha="$(jq -r .headRefOid <<<"$info")"
  nonce="$(openssl rand -hex 16)"
  printf 'pr=%s\nsha=%s\nexp=%s\n' "$pr" "$sha" "$(( $(date +%s) + TTL ))" > "$DIR/$nonce"
  local post="http, %s, $NTFY_BASE/$NTFY_SUJET_ACCORDS, method=POST, headers.Authorization=Bearer $APPROVER_TOKEN, body=%s $nonce, clear=true"
  notify "Accord requis : PR #$pr" \
    "$(jq -r .title <<<"$info")

$text

Valable 24 h, pour le commit ${sha:0:7} uniquement." \
    "$(printf "$post" Approuver approve); $(printf "$post" Refuser deny); view, Voir la PR, $(jq -r .url <<<"$info")" \
    high || { mv "$DIR/$nonce" "$DIR/done/$nonce.notif-ko"; return 1; }
  log "demande PR #$pr (commit ${sha:0:7}) jeton ${nonce:0:6}…"
  echo "$nonce"
}

# Décide d'une réponse. Sortie 0 = PR mergée.
decide() {
  local verb="$1" nonce="$2" f pr sha exp info
  f="$DIR/$nonce"
  [[ "$nonce" =~ ^[0-9a-f]{32}$ ]] && [ -f "$f" ] || { log "jeton inconnu ou déjà utilisé : ${nonce:0:6}…"; return 1; }
  pr="$(sed -n 's/^pr=//p' "$f")"; sha="$(sed -n 's/^sha=//p' "$f")"; exp="$(sed -n 's/^exp=//p' "$f")"
  mv "$f" "$DIR/done/$nonce.$verb"   # usage unique, quoi qu'il arrive ensuite
  if [ "$(date +%s)" -gt "$exp" ]; then
    log "PR #$pr : demande expirée"; notify "Accord expiré : PR #$pr" "Demande de plus de 24 h, rien n'a été fait. Relancer la demande."; return 1
  fi
  if [ "$verb" = deny ]; then
    log "PR #$pr : refusée par le superviseur"
    gh pr comment "$pr" -R "$REPO_SLUG" --body "Refusée par le superviseur depuis la notification d'accord." >/dev/null 2>&1
    notify "PR #$pr refusée" "Rien n'a été mergé." "" low; return 1
  fi
  info="$(gh pr view "$pr" -R "$REPO_SLUG" --json state,headRefOid,statusCheckRollup 2>&1)" \
    || { log "PR #$pr illisible : $info"; return 1; }
  local why=""
  [ "$(jq -r .state <<<"$info")" = OPEN ] || why="la PR n'est plus ouverte"
  [ -z "$why" ] && [ "$(jq -r .headRefOid <<<"$info")" != "$sha" ] && why="un commit a été poussé après la demande"
  [ -z "$why" ] && jq -e '[.statusCheckRollup[]? | (.conclusion // .state)] | any(. != "SUCCESS" and . != "SKIPPED" and . != "NEUTRAL")' <<<"$info" >/dev/null \
    && why="la CI n'est pas verte"
  if [ -n "$why" ]; then
    log "PR #$pr : accord non appliqué, $why"; notify "Accord non appliqué : PR #$pr" "Rien n'a été mergé : $why."; return 1
  fi
  local out
  if out="$(gh pr merge "$pr" -R "$REPO_SLUG" --merge --delete-branch --match-head-commit "$sha" 2>&1)"; then
    log "PR #$pr mergée sur accord du superviseur"
    notify "PR #$pr mergée" "Accord appliqué. Le déploiement prend le relais." "" low white_check_mark
  else
    log "PR #$pr : merge en échec : $out"; notify "Merge en échec : PR #$pr" "$out" "" high; return 1
  fi
}

process() {
  [ -n "$READ_TOKEN" ] || { log "pas de jeton de lecture"; return 1; }
  exec 8>"$STATE_DIR/state/approvals.lock"
  if ! flock -n 8; then
    log "un autre process approval est en cours, poll sauté."
    return 0
  fi
  local since resp line msg id event last=""
  since="$(cat "$STATE_DIR/state/approvals-since" 2>/dev/null || true)"
  since="${since:-all}"
  resp="$(curl -fsS -m 15 -H "Authorization: Bearer $READ_TOKEN" \
    "$NTFY_BASE/$NTFY_SUJET_ACCORDS/json?poll=1&since=$since" 2>&1)" || { log "poll échoué : $resp"; return 1; }
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    event="$(jq -r '.event // empty' <<<"$line")"
    [ "$event" = message ] || continue
    id="$(jq -r '.id // empty' <<<"$line")"
    [ -n "$id" ] && last="$id"
    msg="$(jq -r '.message // ""' <<<"$line")"
    if [[ "$msg" =~ ^(approve|deny)\ ([0-9a-f]{32})$ ]]; then
      decide "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
    else
      log "message ignoré sur le sujet des accords : ${msg:0:40}"
    fi
  done <<< "$resp"
  if [ -n "$last" ]; then
    printf '%s\n' "$last" > "$STATE_DIR/state/approvals-since.tmp" && \
      mv -f "$STATE_DIR/state/approvals-since.tmp" "$STATE_DIR/state/approvals-since"
  fi
  return 0
}

case "${1:-}" in
  request) [ $# -ge 3 ] || { echo "usage: $0 request <PR> <texte>" >&2; exit 2; }; request "$2" "$3" ;;
  process) process ;;
  decide) decide "$2" "$3" ;;  # tests uniquement
  *) echo "usage: $0 request <PR> <texte> | process" >&2; exit 2 ;;
esac
