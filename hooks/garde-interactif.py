#!/usr/bin/env python3
"""PreToolUse(Bash) : demande l'accord humain avant une action IRRÉVERSIBLE.

Historique : première version le 2026-08-27, où toute écriture demandait
validation. Réduit le 2026-09-01 à la demande du superviseur : la migration en 3 étages
produisait des dizaines de demandes pour des gestes réversibles, et un garde-fou
qu'on clique sans lire ne garde plus rien.

Ne restent gardées que les actions qu'aucune commande inverse ne rattrape :
détruire un guest, supprimer un volume, une sauvegarde ou un compte, réécrire un
historique git. Créer, démarrer, déployer, redémarrer, débloquer : tout passe.

Propriété conservée : une session non interactive ne peut pas répondre à un
« ask », donc ces gestes-là restent impossibles au run autonome de l'agent.

Self-test : python3 prod-guard.py --selftest
"""
import json
import re
import sys

# ── Périmètre réduit le 2026-09-01 ─────────────────────────────────────────
# Première version : tout ce qui écrivait demandait validation. À l'usage, la
# migration en 3 étages génère des dizaines d'écritures banales et réversibles
# (créer un guest, déployer une stack, repointer un vhost) : le superviseur passait son
# temps à cliquer « autoriser ». Il a demandé l'arrêt.
#
# Ne restent gardées que les actions qu'AUCUNE commande inverse ne rattrape :
# détruire un guest, supprimer un volume ou une sauvegarde, réécrire un
# historique git. Tout le reste passe : c'est réversible, et c'est vérifié
# après application de toute façon.
RULES = [
    # ── Détruire un guest ──────────────────────────────────────────────────
    (r"""(?:^|[;&|]\s*|["']\s*|\bsudo\s+)(pct|qm)\s+destroy\b""",
     "destruction d'un conteneur ou d'une VM"),

    # ── Supprimer des données de stockage ──────────────────────────────────
    (r"""(?:^|[;&|]\s*|["']\s*|\bsudo\s+)pvesm\s+(free|remove)\b""",
     "suppression d'un volume ou d'une sauvegarde Proxmox"),
    (r"-X\s*DELETE[^|;&]*storage/[^|;&]*content|storage/[^|;&]*content[^|;&]*-X\s*DELETE",
     "suppression d'une sauvegarde via l'API"),
    # `system prune`/`builder prune` SANS --volumes ne touchent ni volume ni image active -
    # `docker\s+system\s+(rm|prune)` seul se faisait refuser comme une vraie destruction de
    # volumes . `docker volume rm|prune` reste
    # gardé sans condition (toujours destructeur) ; `system prune` ne l'est que si
    # `--volumes` est explicitement demandé.
    (r"\bdocker\s+volume\s+(rm|prune)\b"
     r"|\bdocker\s+system\s+prune\b[^|;&]*--volumes\b"
     r"|\bdocker\s+compose\b[^|;&]*\bdown\b[^|;&]*(-v|--volumes)",
     "suppression de volumes Docker"),
    # rm récursif ou forcé : traité par rm_dangereux() (2026-12-01), plus par regex.

    # ── Réécrire un historique git ─────────────────────────────────────────
    (r"\bgit\s+push\b.*(--force|-f\b)|\bgit\s+filter-repo\b",
     "push forcé ou réécriture d'historique"),
    (r"\bgit\s+branch\s+-D\b", "suppression d'une branche potentiellement non mergée"),

    # ── Comptes et droits Proxmox ──────────────────────────────────────────
    (r"\bpveum\b[^|;&]*\b(delete|del|remove)\b",
     "suppression d'un compte, d'un rôle ou d'un droit Proxmox"),
]

# Lectures explicitement innocentées, testées AVANT les règles ci-dessus : elles
# contiennent parfois un mot-clé modifiant (`pct listsnapshot`, `pvesh get`).
READ_ONLY = re.compile(
    r"^\s*(sudo\s+)?(rtk\s+)?("
    r"pct\s+(list|listsnapshot|status|config|df|cpusets)"
    r"|qm\s+(list|status|config|showcmd|guest\s+cmd)"
    r"|pvesh\s+get|pvesm\s+(status|list|scan)|pveperf"
    r"|docker\s+(ps|logs|inspect|stats|images|top|version|info|system\s+df|compose\s+(ps|logs|config))"
    r"|systemctl\s+(status|is-active|is-enabled|list-units|list-timers|cat|show)"
    # `branch` innocenté SAUF `-d/-D` : sinon `git branch -D` était blanchi ici
    # avant même d'atteindre les règles, et passait sans demander.
    r"|git\s+(status|log|diff|show|branch(?!\s+-[dD])|remote|rev-parse|ls-files)"
    r"|journalctl|free|df|du|ls|cat|head|tail|grep|rg|find|wc|awk|sed(?!\s+-i)|ping|dig|nslookup|ss|ip\s+a"
    r")\b"
)


# Le corps d'un heredoc n'est jamais exécuté comme commande : c'est une donnée passée à son
# lecteur (cat, tee, un fichier) : y compris quand le heredoc est lui-même enveloppé dans une
# substitution de commande `$(cat <<'EOF' ... EOF)`, cas qui échappait ici faute de la même
# logique . Reprise verbatim de
# `garde-batch.py::strip_inert_heredocs`, déjà testée là-bas sur ce cas exact : on ne
# neutralise que si le lecteur n'est manifestement pas un interpréteur, sinon (bash/ssh/...)
# le corps reste scanné, fail-closed comme avant.
HEREDOC_RE = re.compile(r"<<-?\s*(['\"]?)(\w+)\1")
INTERPRETER_WORDS = {
    "bash", "sh", "zsh", "ksh", "dash", "python", "python3", "perl", "ruby",
    "node", "eval", "source", "ssh", "xargs", "sudo", "su",
}


def _heredoc_reader_is_interpreter(cmd, heredoc_op_start):
    prefix = cmd[:heredoc_op_start]
    segment = re.split(r"\||;|&&|\|\|", prefix)[-1]
    tokens = re.findall(r"[a-zA-Z0-9_./-]+", segment.lower())
    return bool(set(tokens) & INTERPRETER_WORDS)


def strip_inert_heredocs(cmd):
    out = []
    pos = 0
    for m in HEREDOC_RE.finditer(cmd):
        if _heredoc_reader_is_interpreter(cmd, m.start()):
            continue  # corps laissé tel quel, toujours scanné
        marker = m.group(2)
        nl = cmd.find("\n", m.end())
        if nl == -1:
            continue
        end_re = re.compile(r"^[ \t]*" + re.escape(marker) + r"[ \t]*$", re.MULTILINE)
        end_m = end_re.search(cmd, nl + 1)
        if not end_m:
            continue  # heredoc non refermé dans la commande : rien à neutraliser
        out.append(cmd[pos : m.end()])
        out.append("\n<heredoc-corps-neutralise>\n")
        pos = end_m.start()
    out.append(cmd[pos:])
    return "".join(out)


# ── rm ciblé (2026-12-01) ───────────────────────────────────────────────────
# Avant : tout `rm -r`/`rm -f` demandait l'accord, y compris `rm -rf node_modules`, ce qui
# interrompait les agents autonomes pour des gestes de ménage. Désormais seules les cibles
# hors dossier de travail demandent : chemin absolu hors /tmp, ~, $HOME, *, ., .., ou
# remontée par `..`. Les artefacts de build restent libres même en absolu.
RM_RE = re.compile(r"""\brm\s+((?:-{1,2}[\w-]+\s+)*)([^;&|\n]*)""")
RM_ARTEFACTS = {"node_modules", "build", "dist", ".venv", "venv", "__pycache__", ".cache",
                ".pytest_cache", ".ruff_cache", "target", ".next", "worktrees", "coverage"}
RM_LIBRE_PREFIXES = ("/tmp/", "/var/tmp/")


def _cible_dangereuse(t):
    t = t.strip("'\"")
    if not t or t.startswith(">") or t in ("{}", "+", "\\;"):
        return False
    if t in ("*", ".", "..", "~", "/", "/*") or t.startswith(("~", "$HOME", "${HOME}")):
        return True
    parts = [x for x in t.split("/") if x]
    if ".." in parts:
        return True
    if t.startswith("/"):
        if t.startswith(RM_LIBRE_PREFIXES) and len(parts) >= 2:
            return False
        return not (set(parts) & RM_ARTEFACTS)
    return False


def rm_dangereux(scanned):
    for m in RM_RE.finditer(scanned):
        flags = m.group(1)
        if not re.search(r"(^|\s)-[a-zA-Z]*[rRf]|--recursive|--force", flags):
            continue
        cibles = m.group(2).split()
        if not cibles or any(_cible_dangereuse(c) for c in cibles):
            return "suppression récursive ou forcée hors dossier de travail"
    return None


def decide(cmd: str):
    """Renvoie (raison) s'il faut demander l'accord, sinon None."""
    if not cmd.strip():
        return None
    if READ_ONLY.match(cmd):
        return None
    scanned = strip_inert_heredocs(cmd)
    for pattern, reason in RULES:
        if re.search(pattern, scanned, re.IGNORECASE):
            return reason
    return rm_dangereux(scanned)


def selftest():
    ask = [
        # Détruire un guest
        "ssh pve \"sudo qm destroy 200\"",
        "sudo pct destroy 101",
        # Supprimer des données
        "ssh pve 'sudo pvesm free local:backup/vzdump-lxc-100-2026_08_19-03_05_40.tar.zst'",
        "docker volume rm firefly_db",
        "docker volume prune -f",
        "ssh root@app-host 'docker system prune -af --volumes'",
        "ssh root@app-host 'docker compose -f /opt/stacks/llm/docker-compose.yml down -v'",
        "rm -rf /opt/stacks/app",
        "rm -rf ~",
        "rm -rf /",
        "rm -rf *",
        "rm -rf ../autre-depot",
        "ssh root@app-host 'rm -rf /var/lib/docker'",
        "sudo rm -r /etc/nginx",
        # Historique git
        "git push --force origin main",
        "git branch -D feat/migration",
        # Comptes Proxmox
        "ssh pve 'sudo pveum user delete claude-mco@pve'",
    ]
    allow = [
        # Réversibles : passent désormais sans demander
        "ssh pve 'sudo qm create 200 --name app --memory 3072'",
        "ssh pve 'sudo qm start 200'",
        "ssh pve 'sudo pct unlock 100'",
        "ssh pve \"sudo vzdump 100 --storage local --mode snapshot\"",
        "ssh root@app-host 'docker compose -f /opt/stacks/proxy/docker-compose.yml up -d'",
        "ssh root@app-host \"docker restart npm\"",
        "install -m 755 scripts/vzdump-status-exporter.py /usr/local/bin/vzdump-status-exporter.py",
        "ssh pve 'sudo pct start 101'",
        "ssh root@app-host 'docker compose down'",
        "git push -u origin feat/ma-branche",
        "rm -rf node_modules",
        "rm -rf build dist .venv",
        "rm -rf /tmp/build",
        "rm -f rapport.txt",
        "rm -rf /root/projet/node_modules",
        "rm fichier.txt",
        "find . -name '*.pyc' -exec rm -f {} +",
        # docker system/builder prune SANS --volumes : ne touche ni volume ni image active
        "ssh root@app-host 'docker system prune -f'",
        "docker builder prune -f",
        # heredoc inerte (lecteur cat, jamais exécuté) mentionnant une commande destructrice
        'git commit -m "$(cat <<\'EOF\'\nfix: note that docker system prune -f is safe\nEOF\n)"',
        # Lectures
        "pct config 100",
        "pct listsnapshot 100",
        "pvesh get /nodes/pve/tasks",
        "docker ps --format '{{.Names}}'",
        "git status",
        "grep -rn pattern scripts/",
    ]
    failures = []
    for c in ask:
        if decide(c) is None:
            failures.append(f"MANQUÉ (devait demander) : {c}")
    for c in allow:
        r = decide(c)
        if r is not None:
            failures.append(f"FAUX POSITIF ({r}) : {c}")
    if failures:
        print("\n".join(failures))
        return 1
    print(f"OK : {len(ask)} actions irréversibles gardées, {len(allow)} actions laissées passer.")
    return 0


def main():
    if "--selftest" in sys.argv:
        return selftest()
    try:
        payload = json.load(sys.stdin)
    except Exception:
        return 0  # jamais bloquer sur un payload illisible
    cmd = payload.get("tool_input", {}).get("command", "")
    reason = decide(cmd)
    if reason is None:
        return 0
    print(json.dumps({
        "hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": "ask",
            "permissionDecisionReason": f"Action sur la prod : {reason}. Valider avant exécution.",
        }
    }))
    return 0


if __name__ == "__main__":
    sys.exit(main())
