#!/usr/bin/env bash
# Relais Gemini (Antigravity CLI, `agy`) : exécute un prompt contre une copie d'un dépôt, sous
# un utilisateur Linux isolé, puis rapatrie ses commits.
#
# Un process `agy` lancé ici n'a pas les garde-fous Claude : la seule barrière est l'isolation
# systemd ci-dessous (home privé, /opt et /srv vides, système en lecture seule, pas de nouveaux
# privilèges). Ne jamais l'affaiblir pour simplifier un appel.
#
# Usage : relais-gemini.sh <répertoire_dépôt> <utilisateur_isolé> <fichier_prompt...>
#   répertoire_dépôt   dépôt source, jamais touché en écriture sauf le merge --ff-only final
#   utilisateur_isolé  compte Linux sans sudo, sans clé SSH, hors groupe docker
#   fichier_prompt...  concaténés dans l'ordre, passés à `agy -p`
#
# Réseau : agy doit joindre Google ; couper le LAN de l'utilisateur isolé par nftables (README),
# `IPAddressDeny` étant sans effet dans un LXC.
#
# Codes de sortie : 0 relais et merge OK ; 1 agy ou utilisateur absent ; 2 agy en échec (commits
# rapatriés quand même) ; 3 commits non rapatriés (historique divergent, laissés dans la copie).
set -uo pipefail
# shellcheck source=/dev/null
. "${AGENTS_CONF:-/etc/agents/agents.conf}"

log() { printf '%s  [gemini-relay] %s\n' "$(date -u +%H:%M:%S)" "$*"; }

REPO="${1:?usage: gemini-relay.sh <répertoire_dépôt> <utilisateur_isolé> <fichier_prompt...>}"
RELAY_USER="${2:?usage: gemini-relay.sh <répertoire_dépôt> <utilisateur_isolé> <fichier_prompt...>}"
shift 2
PROMPT_FILES=("$@")
[ "${#PROMPT_FILES[@]}" -ge 1 ] || { log "aucun fichier de prompt fourni"; exit 1; }

command -v agy >/dev/null 2>&1 || { log "agy introuvable"; exit 1; }
id "$RELAY_USER" >/dev/null 2>&1 || { log "utilisateur $RELAY_USER introuvable"; exit 1; }
[ -d "$REPO/.git" ] || { log "$REPO n'est pas un dépôt git"; exit 1; }
for f in "${PROMPT_FILES[@]}"; do
  [ -r "$f" ] || { log "prompt illisible : $f"; exit 1; }
done

RELAY_HOME="$(getent passwd "$RELAY_USER" | cut -d: -f6)"
WORKER="$RELAY_HOME/$(basename "$REPO")"
# Un entier de minutes, pas une durée toute faite : systemd (RuntimeMaxSec) accepte "Nmin",
# agy (--print-timeout, en Go) veut "Nm" : les deux syntaxes divergent sur la même valeur.
# Reproduit le 2026-09-25 : "40min" passé tel quel à agy sort en erreur d'argument avant
# même de lancer le prompt, agy code 2, sans toucher au dépôt.
TIMEOUT_MIN="${GEMINI_RELAY_TIMEOUT_MIN:-40}"

# Plancher de secrets exclus systématiquement, complété par un fichier projet optionnel
# (une exclusion rsync par ligne) : un dépôt peut avoir ses propres chemins sensibles hors
# .env (ex. state/lock, data/logs volumineux) sans que ce script ait à les connaître.
EXCLUDES=(--exclude .env --exclude '.env.*' --exclude secrets/ --exclude credentials.md
          --exclude ssl/ --exclude '*.pem' --exclude '*.key' --exclude '*.token' --exclude 'id_rsa*')
EXCLUDE_FILE="$AGENT_HOME/relais-exclusions.txt"
[ -r "$EXCLUDE_FILE" ] && EXCLUDES+=(--exclude-from="$EXCLUDE_FILE")

log "copie $REPO -> $WORKER (utilisateur $RELAY_USER)"
rsync -a --delete "${EXCLUDES[@]}" "$REPO/" "$WORKER/"
chown -R "$RELAY_USER:$RELAY_USER" "$WORKER"

PROMPT="$(cat "${PROMPT_FILES[@]}")"

log "lancement agy isolé (timeout ${TIMEOUT_MIN}min)"
systemd-run --wait --pipe --quiet --uid="$RELAY_USER" --gid="$RELAY_USER" \
  -p ProtectHome=tmpfs -p "BindPaths=$RELAY_HOME" -p TemporaryFileSystem=/opt:ro \
  -p TemporaryFileSystem=/srv:ro -p ProtectSystem=strict -p "ReadWritePaths=$RELAY_HOME" \
  -p PrivateTmp=yes -p NoNewPrivileges=yes -p "RuntimeMaxSec=${TIMEOUT_MIN}min" -p "WorkingDirectory=$WORKER" \
  -E "HOME=$RELAY_HOME" -E ANTIGRAVITY_SENTRY_SAMPLE_RATE=0 -E DO_NOT_TRACK=1 \
  -E GIT_AUTHOR_NAME=gemini-relay -E GIT_COMMITTER_NAME=gemini-relay \
  -E GIT_AUTHOR_EMAIL=${GEMINI_EMAIL:-agent@example.invalid} -E GIT_COMMITTER_EMAIL=${GEMINI_EMAIL:-agent@example.invalid} \
  agy -p "$PROMPT" --dangerously-skip-permissions --print-timeout "${TIMEOUT_MIN}m"
RC=$?
log "agy code $RC"
# Pas de sortie avant le rapatriement : un run interrompu (timeout, limite) peut avoir commité
# avant de tomber, et ce commit serait perdu à la copie suivante (`rsync --delete`).

# git refuse de lire un dépôt appartenant à un autre uid ("dubious ownership") même avec
# safe.directory passé en -c ou en env GIT_CONFIG_* : la vérification retombe sur le
# sous-processus git-upload-pack du transport local, qui ne les hérite pas (reproduit le
# 2026-09-25). L'exécution isolée est terminée à ce stade, plus rien n'écrit dans $WORKER :
# reprendre l'appartenance pour la seule lecture git est sans risque.
chown -R root:root "$WORKER"
git -C "$REPO" fetch -q "$WORKER" HEAD || { log "fetch du worker en échec"; exit 3; }
if git -C "$REPO" merge -q --ff-only FETCH_HEAD; then
  log "commits Gemini rapatriés"
  [ "$RC" -eq 0 ] || exit 2
  exit 0
fi
log "commits Gemini NON rapatriés : historique divergent, laissés dans $WORKER"
exit 3
