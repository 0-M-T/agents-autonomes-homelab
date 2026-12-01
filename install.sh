#!/usr/bin/env bash
# Installe les agents autonomes. À lancer en root depuis un clone de ce dépôt, après avoir écrit
# /etc/agents/agents.conf (modèle : agents.conf.example). Idempotent.
set -euo pipefail
cd "$(dirname "$0")"
[ -r /etc/agents/agents.conf ] || { echo "écrire d'abord /etc/agents/agents.conf (voir agents.conf.example)" >&2; exit 1; }
. /etc/agents/agents.conf

for c in claude gh jq git flock curl; do command -v "$c" >/dev/null || { echo "manquant : $c" >&2; exit 1; }; done
[ "$AGENT_MOTEUR" = claude ] || command -v agy >/dev/null || { echo "manquant : agy (moteur gemini-first)" >&2; exit 1; }

install -d -m 700 "$AGENT_HOME" "$AGENT_HOME/secrets"
install -d -m 755 "$AGENT_HOME/bin" "$AGENT_HOME/hooks" "$AGENT_HOME/prompts" "$AGENT_HOME/logs" "$AGENT_HOME/state" "$TEXTFILE_DIR"
install -m 755 bin/* "$AGENT_HOME/bin/"
install -m 755 hooks/*.py "$AGENT_HOME/hooks/"
for p in PROMPT.md PROMPT_GEMINI.md; do
  [ -e "$AGENT_HOME/prompts/$p" ] || install -m 644 "prompts/$p" "$AGENT_HOME/prompts/$p"
done
cat > "$AGENT_HOME/hooks/settings-batch.json" <<EOF
{
  "hooks": {
    "PreToolUse": [
      {"matcher": "Bash|Write|Edit|MultiEdit|NotebookEdit",
       "hooks": [{"type": "command", "command": "AGENT_REPO=$AGENT_REPO INVITES_CRITIQUES='$INVITES_CRITIQUES' python3 $AGENT_HOME/hooks/garde-batch.py"}]}
    ]
  }
}
EOF
[ -d "$AGENT_REPO/.git" ] || git clone -q "https://github.com/$AGENT_REPO_SLUG.git" "$AGENT_REPO"
[ -e "$AGENT_REPO/agent/TODO.md" ] || echo "créer agent/TODO.md dans le dépôt (modèle : prompts/TODO.exemple.md)"

install -m 644 systemd/*.service systemd/*.timer /etc/systemd/system/
systemctl daemon-reload
cat <<EOF

Installé dans $AGENT_HOME. Reste à faire :
  - jetons ntfy dans $AGENT_HOME/secrets/ (ntfy-token, ntfy-accord-token, ntfy-lecture-token)
  - claude connecté en root (abonnement) ; gh authentifié ; agy connecté sous $GEMINI_USER
  - essai à blanc : AGENT_DRYRUN=1 $AGENT_HOME/bin/cycle.sh
  - activation : systemctl enable --now agents-cycle.timer agents-accords.timer agents-resume.timer agents-snapshots-menage.timer
EOF
