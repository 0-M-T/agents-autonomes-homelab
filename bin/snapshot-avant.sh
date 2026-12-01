#!/usr/bin/env bash
# Snapshot Proxmox de sécurité avant un changement risqué fait par un agent.
#
#   snapshot-avant.sh <vmid> <motif>      prend le snapshot, affiche son nom
#   snapshot-avant.sh --menage            supprime les snapshots agent de plus de 3 jours
#
# Filet qui remplace l'accord humain : l'agent applique seul, et un
# retour arrière reste possible par `pct rollback <vmid> <nom>` (ou `qm rollback`), geste que
# l'humain ou un agent fait sur décision explicite (le hook bloque `rollback` sans accord).
# Seuls les snapshots nommés `agentAAAAMMJJHHMM...` sont créés et purgés ici : les autres ne
# sont jamais touchés.
set -euo pipefail
# shellcheck source=/dev/null
. "${AGENTS_CONF:-/etc/agents/agents.conf}"

PVE="$PVE_SSH"
NODE="$PVE_NODE"
RETENTION_JOURS="${SNAPSHOT_RETENTION_JOURS:-3}"
SEUIL_THIN="${SNAPSHOT_SEUIL_THIN:-85}"

pve() { ssh -o BatchMode=yes -o ConnectTimeout=10 "$PVE" "$@"; }

type_invite() {
  if pve "sudo pct status $1" >/dev/null 2>&1; then echo pct
  elif pve "sudo qm status $1" >/dev/null 2>&1; then echo qm
  else echo "invité $1 introuvable sur l'hôte" >&2; exit 2; fi
}

menage() {
  local limite now id t snaps
  now=$(date +%s); limite=$((now - RETENTION_JOURS * 86400))
  for t in lxc qemu; do
    for id in $(pve "sudo pvesh get /nodes/$NODE/$t --output-format json" | python3 -c 'import json,sys;print(" ".join(str(x["vmid"]) for x in json.load(sys.stdin)))'); do
      snaps=$(pve "sudo pvesh get /nodes/$NODE/$t/$id/snapshot --output-format json" \
        | python3 -c 'import json,sys,re
lim=int(sys.argv[1])
for s in json.load(sys.stdin):
    if re.match(r"^agent\d{12}", s.get("name","")) and int(s.get("snaptime",0)) < lim:
        print(s["name"])' "$limite")
      for s in $snaps; do
        if [ "$t" = lxc ]; then pve "sudo pct delsnapshot $id $s"; else pve "sudo qm delsnapshot $id $s"; fi
        echo "purgé : $id $s"
      done
    done
  done
}

if [ "${1:-}" = "--menage" ]; then menage; exit 0; fi

[ $# -ge 2 ] || { echo "usage : $0 <vmid> <motif> | --menage" >&2; exit 2; }
id="$1"; motif="$(printf '%s' "$2" | tr 'A-Z' 'a-z' | tr -c 'a-z0-9-' '-' | cut -c1-20)"
[[ "$id" =~ ^[0-9]+$ ]] || { echo "vmid invalide : $id" >&2; exit 2; }

# Thin pool trop plein : un snapshot de plus peut le saturer et figer tous les invités.
usage=$(pve "sudo pvesm status" | awk '$2=="lvmthin"{gsub("%","",$7); print int($7)}' | sort -n | tail -1)
if [ -n "$usage" ] && [ "$usage" -ge "$SEUIL_THIN" ]; then
  echo "thin pool à ${usage} % (seuil ${SEUIL_THIN} %) : pas de snapshot. Faire un vzdump à la place." >&2
  exit 3
fi

kind=$(type_invite "$id")
nom="agent$(date +%Y%m%d%H%M)-${motif}"; nom="${nom:0:40}"; nom="${nom%-}"
pve "sudo $kind snapshot $id $nom --description 'agent : $(printf '%s' "$2" | tr -d "'")'" >&2
echo "$nom"
