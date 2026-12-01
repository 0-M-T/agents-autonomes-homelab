#!/usr/bin/env python3
# Hook PreToolUse du cycle autonome (root, non surveillé).
#
# Posture : permissif par défaut. L'agent a le droit d'agir sur la prod de cette machine
# (docker, /opt/stacks). Ce hook ne bloque que ce qu'un agent sans surveillance ne peut pas
# se permettre : l'irréversible, ce qui le couperait du réseau, et ce qui déclencherait un
# déploiement complet sans relecture humaine.
#
# stdin = JSON du tool ; exit 0 = autorisé, exit 2 = refusé (raison sur stderr).
# Fail-closed sur entrée illisible ou erreur interne.
import json
import os
import re
import sys

REPO = os.environ.get("AGENT_REPO", "/opt/agents/depot")
CRITIQUES = os.environ.get("INVITES_CRITIQUES", "").split()


def deny(msg):
    # Newline finale : sans elle, un message de sortie du harness collé juste après pouvait
    # rendre la raison illisible/invisible dans le transcript (cf. agent/BAC.md, entrée
    # "permission refusée sans motif affiché" : le hook expliquait déjà, mais mal séparé).
    sys.stderr.write("REFUSE (agent-todo) : " + msg + "\n")
    sys.exit(2)


def is_secret_env(path):
    base = os.path.basename(path).lower()
    if base == ".env":
        return True
    return base.startswith(".env.") and not base.endswith(
        ("example", "sample", "template", "dist")
    )


# Commandes refusées en toute circonstance. (motif, raison)
BASH_DENY = [
    (
        r"\brm\s+(-\w*[rRf]\w*\s+)+",
        "rm récursif ou forcé : irréversible. Mettre au rebut à la place, avec "
        "mv <cible> /root/trash/<nom>-<horodatage>",
    ),
    (
        r"docker\s+(compose\s+)?down[^|;&]*(-v\b|--volumes\b)",
        "docker compose down -v : détruit les volumes de données",
    ),
    (r"docker\s+volume\s+(rm|prune)\b", "suppression de volume Docker"),
    (
        r"docker\s+system\s+prune[^|;&]*--volumes\b",
        "docker system prune --volumes : détruit les volumes",
    ),
    (r"docker\s+rm\b[^|;&]*\s-v\b", "docker rm -v : détruit les volumes du conteneur"),
    (
        r"\bsystemctl\s+(stop|disable|mask)\s+[^|;&]*\b(ssh|sshd|tailscaled|docker|containerd)\b",
        "arrêter sshd/tailscaled/docker couperait l'accès à la machine",
    ),
    (
        r"\btailscale\s+(down|logout)\b",
        "couper Tailscale rendrait la machine injoignable depuis le téléphone",
    ),
    (r"\bmkfs\b|\bfdisk\b|\bwipefs\b", "opération disque destructive"),
    (r"\bdd\b[^|;&]*of=/dev/", "dd vers un périphérique bloc"),
    # `destroy` détruit l'invité et ses volumes, `rollback` jette l'état courant : ni l'un ni
    # l'autre ne passe par le rebut, donc aucun retour en arrière possible. Ils restent refusés.
    # `stop`/`shutdown` se défont d'un `pct start` : refusés seulement sur les invités qui
    # portent des services. Assoupli le 2026-09-10 : l'agent doit pouvoir agir seul sur le
    # reste du parc au lieu d'attendre un arbitrage qui ne vient pas.
    (r"\b(pct|qm)\s+(destroy|rollback)\b", "destruction d'un invité ou de son état courant"),
    # `gh pr merge` / `gh pr close` : garde-fou retiré le 2026-08-16 sur décision explicite de
    # deploy.yml, donc un redéploiement sans relecture humaine.
    (
        r"\bgh\s+(repo\s+(delete|archive|rename)|secret|auth\s+(logout|token))\b",
        "mutation GitHub hors périmètre",
    ),
    (
        r"\bgit\s+push[^|;&]*(--force|--force-with-lease|(^|\s)-f(\s|$))",
        "git push --force",
    ),
    # Ancré sur le refspec, pas sur la commande entière : `git push origin
    # auto/todo-20260910-main-hosts-fix` était refusé parce que son slug contenait « main »
    # (reproduit le 2026-09-10, idem pour « head » et « master »).
    (
        r"\bgit\s+push\b[^|;&]*?\s(main|master|head)(:\S+)?(?=\s*([|;&]|$))",
        "push sur main : déclencherait un déploiement complet sans relecture",
    ),
    (r"\bgit\s+(reset\s+--hard|clean\s+-[a-z]*f)\b", "perte de travail non commité"),
    (
        r"\bchmod\s+(-R\s+)?777\b",
        "chmod 777",
    ),
    (r"\bhistory\s+-c\b|\bshred\b", "effacement de traces"),
]

# git push : autorisé uniquement vers une branche auto/* nommée.
if CRITIQUES:
    BASH_DENY.append((
        r"\b(pct|qm)\s+(stop|shutdown)\s+(" + "|".join(map(re.escape, CRITIQUES)) + r")\b",
        "arrêter un invité critique (INVITES_CRITIQUES)",
    ))

PUSH_RE = re.compile(r"\bgit\s+push\b")
PUSH_AUTO_RE = re.compile(r"\bgit\s+push[^|;&]*\bauto/")

# Le corps d'un heredoc n'est jamais exécuté comme commande : c'est une donnée passée à
# son lecteur (cat, tee, un fichier). Écrire une doc qui *mentionne* `rm -rf` dans un
# heredoc se faisait refuser comme si la commande elle-même était destructive. On ne
# neutralise le corps que si son lecteur n'est manifestement pas un interpréteur -
# sinon (bash/sh/python/ssh...) le corps reste scanné, fail-closed comme avant.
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


def check(data):
    tool = data.get("tool_name", "")
    ti = data.get("tool_input", {}) or {}

    if tool in ("Write", "Edit", "MultiEdit", "NotebookEdit"):
        path = ti.get("file_path") or ti.get("notebook_path") or ""
        if not path:
            deny("écriture sans chemin.")
        real = os.path.realpath(path)
        # Un .env peut être édité côté prod si la tâche l'exige, jamais dans le dépôt :
        # il finirait dans une PR ou, gitignoré, créerait une divergence invisible.
        if is_secret_env(real) and real.startswith(os.path.realpath(REPO) + os.sep):
            deny(
                "écriture d'un .env dans le dépôt interdite (secrets). Chemin : " + path
            )
        if real.startswith("/etc/") and not real.startswith("/etc/systemd/system/"):
            deny("écriture sous /etc interdite hors unités systemd. Chemin : " + path)
        return

    if tool == "Bash":
        cmd = ti.get("command", "")
        low = " " + strip_inert_heredocs(cmd).lower() + " "
        for pattern, reason in BASH_DENY:
            if re.search(pattern, low):
                deny(reason + " : " + cmd)
        if PUSH_RE.search(low) and not PUSH_AUTO_RE.search(low):
            deny(
                "git push autorisé uniquement vers une branche auto/* nommée explicitement : "
                + cmd
            )
        return


try:
    payload = json.loads(sys.stdin.read())
except Exception:
    deny("entrée illisible (fail-closed).")

try:
    check(payload)
except SystemExit:
    raise
except Exception as exc:
    deny("erreur interne du hook (fail-closed) : " + repr(exc))

sys.exit(0)
