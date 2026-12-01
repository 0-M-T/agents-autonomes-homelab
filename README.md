# Agents autonomes pour homelab

Des agents de maintenance qui décident et appliquent seuls sur un homelab Proxmox, supervisés après coup plutôt qu'à chaque geste. Ils pilotent les binaires officiels `claude -p` (Claude Code) et `agy -p` (Antigravity CLI) avec vos propres abonnements : ni clé API, ni passerelle tierce qui manipulerait vos identifiants.

Né d'un homelab réel, où le modèle « l'agent demande, l'humain approuve » a échoué : 23 demandes d'accord en sept semaines, une seule traitée, des PR qui pourrissaient. Ce dépôt en est la version générique.

## Principe

L'humain n'est sollicité que pour trois cas : changement de flow d'authentification, migration de schéma ou montée majeure d'une base, suppression irréversible. Tout le reste est appliqué par l'agent, protégé par des filets :

| Filet | Fichier |
| :--- | :--- |
| Refus des actions irréversibles (cycle autonome) | `hooks/garde-batch.py` |
| Accord demandé seulement pour l'irréversible (sessions interactives Claude et Antigravity) | `hooks/garde-interactif.py`, `hooks/adaptateur-antigravity.py` |
| Snapshot Proxmox avant un changement risqué, purgé après 3 jours | `bin/snapshot-avant.sh` |
| Résumé quotidien ntfy : PR mergées, snapshots en place, ce qui attend l'humain | `bin/resume-quotidien.sh` |
| Accord par bouton ntfy, jeton à usage unique lié au commit vu | `bin/accord.sh` |
| Modèle non Claude isolé : utilisateur Unix dédié, sans LAN ni secrets | `bin/relais-gemini.sh` |
| Ménage déterministe des PR (doc à CI verte mergée, conflit ancien fermé) | `bin/balayeur-pr.sh` |

## Un cycle (`bin/cycle.sh`)

1. Verrou, coupure d'urgence (`$AGENT_HOME/PAUSE`), dépôt à jour, balayeur de PR.
2. Aiguillage (`bin/aiguillage.py`) : chaque item de `agent/TODO.md` porte `[repo]` ou `[prod]`. S'il existe un item `[repo]`, Gemini passe d'abord dans son bac isolé, avec un relevé d'état en lecture seule (`bin/collecte-etat.sh`). Le cycle ouvre sa PR.
3. Sinon, Claude prend un item, travaille sur une branche, ouvre la PR, attend la CI, merge, sonde le service, écrit le journal.
4. Métriques textfile Prometheus : dernier cycle, issue, quota Claude, coût estimé.

## Pourquoi pas Hermes, OpenClaw ou goose

Ces outils sont libres, mais ils ne peuvent pas utiliser vos abonnements grand public en restant dans les conditions des fournisseurs :

- Anthropic réserve l'OAuth des forfaits Pro et Max à Claude Code et claude.ai ; le binaire `claude` non modifié, connecté avec votre propre abonnement, reste autorisé ([conditions](https://code.claude.com/docs/en/legal-and-compliance)).
- Google interdit d'utiliser les jetons Antigravity dans un logiciel tiers, mais autorise `agy -p` en mode headless et son appel depuis un autre harness ([FAQ](https://antigravity.google/docs/faq)).

Piloter les binaires officiels depuis vos propres scripts est donc le montage gratuit et conforme.

## Installation

Prérequis : Debian ou Ubuntu en root (un LXC dédié convient), `claude` connecté avec votre abonnement, `gh` authentifié, `jq`, `git`, `rsync`, `curl` ; pour le moteur `gemini-first`, `agy` connecté sous un utilisateur dédié.

```bash
git clone https://github.com/<vous>/agents-autonomes-homelab && cd agents-autonomes-homelab
install -D -m 644 agents.conf.example /etc/agents/agents.conf   # puis l'adapter
bash install.sh
AGENT_DRYRUN=1 /opt/agents/bin/cycle.sh
systemctl enable --now agents-cycle.timer agents-accords.timer agents-resume.timer agents-snapshots-menage.timer
```

Dans le dépôt d'infrastructure : `agent/TODO.md` (modèle `prompts/TODO.exemple.md`) et `agent/JOURNAL.md`. Adaptez `/opt/agents/prompts/PROMPT.md` à votre infrastructure : l'installeur ne l'écrase jamais.

### Isolement de l'utilisateur Gemini

`relais-gemini.sh` lance `agy` dans une unité `systemd-run` (home privé, système en lecture seule, pas de nouveaux privilèges). Coupez aussi son accès au LAN par nftables, `IPAddressDeny` étant sans effet dans un LXC :

```nft
table inet agents_sortie {
  chain output {
    type filter hook output priority filter; policy accept;
    meta skuid "agentgem" ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10 } reject
  }
}
```

### Sessions interactives

Branchez `hooks/garde-interactif.py` en `PreToolUse` (matcher `Bash`) dans les réglages de Claude Code, et `hooks/adaptateur-antigravity.py` dans `~/.gemini/config/hooks.json` pour Antigravity (variable `AGENTS_GARDE` vers le garde). Seules les actions irréversibles demandent alors un accord.

## Tests

```bash
python3 tests/test_garde_batch.py
python3 hooks/garde-interactif.py --selftest
python3 bin/aiguillage.py --selftest
shellcheck -S warning bin/*.sh install.sh
```

## Licence

MIT.
