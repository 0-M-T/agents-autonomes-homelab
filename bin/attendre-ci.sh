#!/usr/bin/env bash
# Attend la fin des checks CI d'une PR, lancé par l'agent avant `gh pr merge`. Bornée à 10 min
# par défaut : un check resté `pending` ne doit pas consommer tout le délai du cycle.
set -euo pipefail

pr="${1:?usage: attendre-ci.sh <numéro-de-PR> [timeout_s]}"
deadline=$(( $(date +%s) + ${2:-600} ))

# gh 2.46 n'a pas `gh pr checks --json` : on lit statusCheckRollup via `gh pr view`.
# pending = status != COMPLETED ; pass = conclusion SUCCESS/SKIPPED/NEUTRAL ; le reste = échec.
while :; do
  if ! s=$(gh pr view "$pr" --json statusCheckRollup --jq '.statusCheckRollup' 2>&1); then
    echo "attendre-ci: gh a échoué pour la PR $pr : $s" >&2
    exit 1
  fi
  if [ "$s" != "[]" ] && [ -n "$s" ] \
     && printf '%s' "$s" | jq -e 'all(.[]; (.status // "COMPLETED") == "COMPLETED")' >/dev/null; then
    printf '%s' "$s" | jq -r '.[] | "\(.name // .context)\t\(.conclusion // .state)"'
    printf '%s' "$s" | jq -e 'all(.[]; .conclusion == "SUCCESS" or .conclusion == "SKIPPED" or .conclusion == "NEUTRAL")' >/dev/null
    exit $?
  fi
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "attendre-ci: checks de la PR $pr toujours pending (ou absents) après le délai imparti" >&2
    exit 2
  fi
  sleep 15
done
