#!/usr/bin/env bash
# Résumé quotidien ntfy de ce que les agents ont changé en 24 h.
# Supervision a posteriori : remplace les demandes d'accord au fil de l'eau. Le superviseur lit un message
# par jour au lieu de cliquer sur chaque PR.
set -euo pipefail
# shellcheck source=/dev/null
. "${AGENTS_CONF:-/etc/agents/agents.conf}"

STATE_DIR="$AGENT_HOME"
NTFY_URL="$NTFY_URL_BASE/$NTFY_SUJET"
NTFY_TOKEN="$(cat "$STATE_DIR/secrets/ntfy-token" 2>/dev/null || true)"
DEPOTS="$AGENT_DEPOTS"
NODE="$PVE_NODE"
DEPUIS="$(date -u -d '-24 hours' +%Y-%m-%dT%H:%M:%SZ)"

corps=""
total=0
for d in $DEPOTS; do
  merges=$(gh pr list --repo "$d" --state merged --search "merged:>=$DEPUIS" --limit 50 \
    --json number,title -q '.[] | "  #\(.number) \(.title[:70])"' 2>/dev/null || echo "  (gh en échec)")
  ouvertes=$(gh pr list --repo "$d" --state open --limit 100 --json number -q 'length' 2>/dev/null || echo "?")
  n=$(printf '%s' "$merges" | grep -c . || true)
  total=$((total + n))
  [ "$n" -gt 0 ] || [ "$ouvertes" != "0" ] || continue
  corps+="${d#*/} : ${n} mergée(s), ${ouvertes} ouverte(s)"$'\n'
  [ "$n" -gt 0 ] && corps+="$merges"$'\n'
done

snaps=$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$PVE_SSH" \
  "sudo pvesh get /cluster/resources --type vm --output-format json" 2>/dev/null \
  | python3 -c 'import json,sys;print(" ".join(f"{r[\"type\"]}/{r[\"vmid\"]}" for r in json.load(sys.stdin)))' 2>/dev/null || true)
liste=""
for r in $snaps; do
  t=${r%/*}; id=${r#*/}
  s=$(ssh -o BatchMode=yes "$PVE_SSH" "sudo pvesh get /nodes/$NODE/$t/$id/snapshot --output-format json" 2>/dev/null \
    | python3 -c 'import json,sys;print(" ".join(x["name"] for x in json.load(sys.stdin) if x["name"].startswith("agent")))' 2>/dev/null || true)
  [ -n "$s" ] && liste+="  $id : $s"$'\n'
done
[ -n "$liste" ] && corps+="Snapshots de sécurité :"$'\n'"$liste"

attend=$(python3 "$STATE_DIR/bin/aiguillage.py" "$AGENT_REPO/agent/TODO.md" attend-humain 2>/dev/null || true)
[ -n "$attend" ] && corps+="Attend l'humain :"$'\n'"$attend"$'\n'

[ -n "$corps" ] || corps="Aucun changement des agents en 24 h."
auth=()
[ -n "$NTFY_TOKEN" ] && auth=(-H "Authorization: Bearer $NTFY_TOKEN")
curl -fsS -m 15 "${auth[@]}" -H "Title: Agents : ${total} changement(s) en 24 h" -H "Priority: low" \
  -H "Tags: clipboard" -d "$corps" "$NTFY_URL" >/dev/null
printf '%s\n' "$corps"
