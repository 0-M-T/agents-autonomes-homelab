#!/usr/bin/env bash
# Balayeur de PR déterministe, lancé en début de cycle par cycle.sh.
# Sans modèle, donc sans quota.
#
#   - PR des agents (`auto/`, `agent/`, `gemini/`) qui ne touchent que de la doc ou le journal,
#     CI verte et mergeable : merge.
#   - PR des agents de plus de 14 jours en conflit : fermée avec un commentaire (branche gardée).
#   - Le reste n'est pas touché : c'est à l'agent de le relire.
#
# AGENT_BALAYEUR_DRYRUN=1 : affiche sans agir.
set -euo pipefail

DRY="${AGENT_BALAYEUR_DRYRUN:-0}"
LIMITE_JOURS="${AGENT_BALAYEUR_JOURS:-14}"
doc_seule() {
  # Merge sans relecture : doc et journal uniquement. Les consignes des agents (PROMPT*.md,
  # CLAUDE.md, AGENTS.md) changent leur comportement : jamais ici.
  [ -n "$1" ] || return 1
  grep -qE '(^|/)(CLAUDE|AGENTS)\.md$|^agent/PROMPT' <<<"$1" && return 1
  grep -vqE '^(docs/|agent/journal/)|\.md$' <<<"$1" && return 1
  return 0
}

limite=$(date -u -d "-${LIMITE_JOURS} days" +%s)
gh pr list --state open --limit 100 \
  --json number,headRefName,createdAt,mergeable,files,statusCheckRollup \
  -q '.[] | select(.headRefName|test("^(auto|agent|gemini)/")) |
      [.number, .createdAt, .mergeable,
       ([.statusCheckRollup[]? | (.conclusion // .state)] | if length==0 then "AUCUNE" elif all(.=="SUCCESS" or .=="SKIPPED" or .=="NEUTRAL") then "VERTE" else "AUTRE" end),
       ([.files[].path] | join(","))] | @tsv' |
while IFS=$'\t' read -r n cree mergeable ci fichiers; do
  liste=$(tr ',' '\n' <<<"$fichiers")
  if [ "$ci" = "VERTE" ] && [ "$mergeable" = "MERGEABLE" ] && doc_seule "$liste"; then
    echo "merge #$n (doc seule, CI verte)"
    [ "$DRY" = 1 ] || gh pr merge "$n" --squash --delete-branch >/dev/null 2>&1 \
      || echo "  merge #$n en échec, laissé à l'agent"
    continue
  fi
  if [ "$mergeable" = "CONFLICTING" ] && [ "$(date -u -d "$cree" +%s)" -lt "$limite" ]; then
    echo "fermeture #$n (conflit, plus de ${LIMITE_JOURS} jours)"
    [ "$DRY" = 1 ] || gh pr close "$n" --comment "Fermée par le balayeur : en conflit depuis plus de ${LIMITE_JOURS} jours. Branche gardée ; rouvrir ou refaire l'item si besoin." >/dev/null
  fi
done
