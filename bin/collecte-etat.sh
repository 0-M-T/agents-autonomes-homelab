#!/usr/bin/env bash
# Relevé d'état de la prod en lecture seule, passé à Gemini avant son passage. Gemini tourne sans
# LAN ni SSH : ce relevé, fait par root avec les commandes de ETAT_COMMANDES, est sa seule vue
# de la prod. N'y mettre que des commandes de lecture qui n'affichent aucun secret.
set -uo pipefail
# shellcheck source=/dev/null
. "${AGENTS_CONF:-/etc/agents/agents.conf}"

echo "## État de la prod (relevé en lecture seule le $(date -u +%FT%H:%MZ))"
echo
echo "Seule vue de la prod disponible. Ce qui n'y figure pas reste « non vérifié en prod »."
for c in "${ETAT_COMMANDES[@]}"; do
  echo
  echo "### \`$c\`"
  echo '```'
  timeout 30 bash -c "$c" 2>&1 | head -150
  echo '```'
done
