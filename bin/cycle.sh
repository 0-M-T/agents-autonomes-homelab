#!/usr/bin/env bash
# Un cycle d'agent autonome : verrou, dépôt à jour, balayeur de PR, aiguillage, Gemini isolé
# puis Claude. Lancé par agents-cycle.timer. AGENT_DRYRUN=1 : tout sauf l'appel aux modèles.
set -uo pipefail
# shellcheck source=/dev/null
. "${AGENTS_CONF:-/etc/agents/agents.conf}"
BIN="$AGENT_HOME/bin"
STAMP="$(date -u +%Y%m%d-%H%M)"
LOG="$AGENT_HOME/logs/$STAMP.log"
mkdir -p "$AGENT_HOME/logs" "$AGENT_HOME/state"
[ -f "$AGENT_HOME/state/curseur.json" ] || echo '{"faits": []}' > "$AGENT_HOME/state/curseur.json"

log() { printf '%s  %s\n' "$(date -u +%H:%M:%S)" "$*" | tee -a "$LOG"; }
notify() { # titre, corps, [priorité], [tags]
  local tok; tok="$(cat "$AGENT_HOME/secrets/ntfy-token" 2>/dev/null || true)"
  local auth=(); [ -n "$tok" ] && auth=(-H "Authorization: Bearer $tok")
  curl -fsS -m 10 "${auth[@]}" -H "Title: $1" -H "Priority: ${3:-default}" -H "Tags: ${4:-robot}" \
    -d "$2" "$NTFY_URL_BASE/$NTFY_SUJET" >/dev/null 2>&1 || log "notification ntfy échouée"
}
heartbeat() { # issue : 0 ok, 1 erreur, 2 sauté, 3 pause
  local f="$TEXTFILE_DIR/agents_cycle.prom"
  { echo "# TYPE agents_cycle_dernier_timestamp_seconds gauge"
    echo "agents_cycle_dernier_timestamp_seconds $(date +%s)"
    echo "# TYPE agents_cycle_issue gauge"
    echo "agents_cycle_issue $1"; } > "$f.tmp" 2>/dev/null && mv "$f.tmp" "$f"
}

[ -f "$AGENT_HOME/PAUSE" ] && { log "PAUSE présent, cycle annulé."; heartbeat 3; exit 0; }

# Prompts avec $AGENT_HOME et $AGENT_REPO remplacés par leurs valeurs.
prompt_rendu() { sed -e "s#\$AGENT_HOME#$AGENT_HOME#g" -e "s#\$AGENT_REPO#$AGENT_REPO#g" "$AGENT_HOME/prompts/$1"; }
prompt_rendu PROMPT.md > "$AGENT_HOME/state/PROMPT.md"
prompt_rendu PROMPT_GEMINI.md > "$AGENT_HOME/state/PROMPT_GEMINI.md"

exec 9>"$AGENT_HOME/state/agent.lock"
flock -n 9 || { log "un autre agent occupe le dépôt, cycle sauté."; heartbeat 2; exit 0; }

cd "$AGENT_REPO" || { log "dépôt introuvable : $AGENT_REPO"; heartbeat 1; exit 1; }
# Résidu non commité : rangé sur une branche poussée plutôt qu'annulé, rien n'est jeté.
if ! git diff --quiet || ! git diff --cached --quiet; then
  r="rescue/agent-$STAMP"
  git checkout -q -b "$r" && git commit -qam "rescue: résidu trouvé avant le cycle $STAMP" \
    && git push -q -u origin "$r" 2>>"$LOG"
  log "arbre sale rangé sur $r"
fi
git fetch -q --prune && git checkout -q main && git pull -q --ff-only \
  || { log "git pull en échec"; heartbeat 1; exit 1; }

[ "${AGENT_DRYRUN:-0}" = 1 ] || "$BIN/balayeur-pr.sh" >> "$LOG" 2>&1 || log "balayeur en échec"

if [ "${AGENT_DRYRUN:-0}" = 1 ]; then
  log "DRYRUN : moteur=$AGENT_MOTEUR, items gemini : $("$BIN/aiguillage.py" "$AGENT_REPO/agent/TODO.md" gemini | grep -c . || true)"
  heartbeat 0; exit 0
fi

# --- Gemini d'abord, isolé, seulement s'il existe un item [repo] -------------------------------
gemini_fait=0
if [ "$AGENT_MOTEUR" = gemini-first ]; then
  ouvertes="$(gh pr list --state open --search '[gemini] in:title' --json number -q length 2>/dev/null || echo 99)"
  if [ "$ouvertes" -ge 2 ]; then
    log "PR [gemini] en attente de relecture : cycle laissé à Claude"
  elif ! "$BIN/aiguillage.py" "$AGENT_REPO/agent/TODO.md" gemini >/dev/null 2>&1; then
    log "aucun item [repo] : Gemini sauté"
  else
    br="gemini/$STAMP"; etat="$AGENT_HOME/state/etat.md"
    "$BIN/collecte-etat.sh" > "$etat" 2>&1
    git checkout -q -b "$br" main
    "$BIN/relais-gemini.sh" "$AGENT_REPO" "$GEMINI_USER" \
      "$AGENT_HOME/state/PROMPT_GEMINI.md" "$etat" "$AGENT_HOME/state/PROMPT.md" \
      > "$AGENT_HOME/logs/$STAMP-gemini.log" 2>&1 9>&-
    if [ "$(git rev-list --count main.."$br")" -gt 0 ] && git push -q -u origin "$br" 2>>"$LOG"; then
      pr="$(gh pr create --head "$br" --base main --title "[gemini] $(git log -1 --format=%s "$br")" \
        --body "Produit par Gemini (relais isolé, cycle $STAMP). Relu par Claude avant merge." 2>>"$LOG")"
      log "PR Gemini : ${pr:-aucune}"; gemini_fait=1
    else
      log "Gemini n'a rien produit"
      git checkout -q main; git branch -q -D "$br" 2>/dev/null
    fi
    git checkout -q main
  fi
fi
[ "$gemini_fait" = 1 ] && { heartbeat 0; exit 0; }

# --- Claude ------------------------------------------------------------------------------------
# shellcheck source=bin/lib-claude.sh
. "$BIN/lib-claude.sh"
claude_run "$AGENT_TIMEOUT" cycle "$(cat "$AGENT_HOME/state/PROMPT.md")" \
  --model "$AGENT_MODELE" --permission-mode acceptEdits \
  --settings "$AGENT_HOME/hooks/settings-batch.json"
rc=$?
if grep -qiE 'usage limit|rate.limit|limit reached' "$LOG"; then
  log "limite d'usage Claude atteinte, reprise au créneau suivant"; heartbeat 2; exit 0
fi
[ "$rc" = 124 ] && notify "Agents : timeout" "Cycle $STAMP interrompu après $AGENT_TIMEOUT." high warning
git checkout -q main 2>/dev/null
if [ "$rc" = 0 ]; then heartbeat 0; else heartbeat 1; fi
exit "$rc"
