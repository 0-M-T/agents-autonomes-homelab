#!/usr/bin/env python3
# Vérification du hook de garde : `python3 tests/test_garde_batch.py` depuis la racine du dépôt.
#
# Existe parce que les motifs du hook sont des regex, et qu'une regex mal cadrée échoue des
# deux côtés sans se voir : trop large, elle refuse du travail légitime sur un message
# plausible (`git push origin auto/todo-...-main-hosts-fix` refusé parce que le slug contenait
# « main ») ; trop étroite, elle laisse passer ce qu'elle est censée arrêter
# (`git push origin main && echo ok`). Les deux cas sont dans la table ci-dessous.
import json
import os
import subprocess
import sys
from pathlib import Path

os.environ.setdefault("INVITES_CRITIQUES", "100 101")
HOOK = str(Path(__file__).resolve().parent.parent / "hooks" / "garde-batch.py")

CASES = [
    # (commande, doit_être_refusée)
    ("git push origin main", True),
    ("git push origin main && echo ok", True),
    ("git push origin HEAD:main", True),
    ("git push --force origin auto/x", True),
    ("git push origin auto/todo-20260910-main-hosts-fix", False),
    ("git push origin auto/todo-20260910-head-check", False),
    ("git push origin auto/todo-20260910-master-key", False),
    ("git push origin auto/todo-20260910-fix", False),
    ("git push origin feature/x", True),  # hors auto/*
    ("sudo pct destroy 520", True),
    ("sudo qm rollback 400 snap1", True),
    ("sudo pct stop 100", True),
    ("sudo pct shutdown 101", True),
    ("sudo pct stop 250", False),
    ("sudo pct create 520 local:vztmpl/debian-12.tar.zst", False),
    ("rm -rf /tmp/x", True),
    ("mv /opt/x /root/trash/x-20260910", False),
    ("docker compose down -v", True),
    ("docker compose restart app", False),
]


def main():
    failures = 0
    for cmd, want_deny in CASES:
        proc = subprocess.run(
            [sys.executable, HOOK],
            input=json.dumps({"tool_name": "Bash", "tool_input": {"command": cmd}}),
            capture_output=True,
            text=True,
        )
        got_deny = proc.returncode != 0
        if got_deny != want_deny:
            failures += 1
            attendu = "refus" if want_deny else "passe"
            obtenu = "refus" if got_deny else "passe"
            print(f"FAIL attendu={attendu} obtenu={obtenu} :: {cmd}")
            if got_deny:
                print("      " + proc.stderr.strip()[:110])
    print(f"{len(CASES) - failures}/{len(CASES)} cas conformes")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
