#!/usr/bin/env python3
"""Aiguillage déterministe des items de agent/TODO.md.

  aiguillage.py <TODO.md> gemini     liste les items `[repo]` éligibles pour Gemini ; code 1 si aucun
  aiguillage.py <TODO.md> attend-humain liste les items bloqués sur l'humain (pour le résumé quotidien)
  aiguillage.py --selftest

Lancer Gemini seulement quand un item `[repo]` existe libère le créneau pour Claude et ne
brûle pas le quota Gemini pour rien.
"""
import re
import sys

ITEM = re.compile(r"^- \[ \] (.*)")


def sections(texte):
    courant, out = None, {}
    for ligne in texte.splitlines():
        if ligne.startswith("## "):
            courant = ligne[3:].strip()
            out.setdefault(courant, [])
            continue
        m = ITEM.match(ligne)
        if m and courant:
            out[courant].append(m.group(1).strip())
    return out


def eligibles_gemini(texte):
    return [
        i for i in sections(texte).get("À faire", [])
        if "[repo]" in i and "blocked:" not in i and "(L)" not in i
    ]


def attend_humain(texte):
    s = sections(texte)
    bloques = [i for i in s.get("À faire", []) if "blocked:" in i]
    return bloques + s.get("Bloqué : humain", [])


def selftest():
    exemple = """# TODO
## À faire
- [ ] (S) [repo] Documenter X
- [ ] (M) [prod] Redémarrer Y
- [ ] (S) [repo] blocked: attendre Z
- [ ] (L) [repo] Gros chantier
- [x] (S) [repo] déjà fait
## Bloqué : humain
- [ ] (S) Jeton à créer
## Propositions
- [ ] (S) [repo] proposition pas encore promue
"""
    g = eligibles_gemini(exemple)
    t = attend_humain(exemple)
    erreurs = []
    if g != ["(S) [repo] Documenter X"]:
        erreurs.append(f"gemini : {g}")
    if len(t) != 2 or "Jeton à créer" not in t[1]:
        erreurs.append(f"attend-humain : {t}")
    if eligibles_gemini("## À faire\n- [ ] (S) [prod] rien\n"):
        erreurs.append("gemini devrait être vide sans item [repo]")
    if erreurs:
        print("\n".join(erreurs))
        return 1
    print("OK : aiguillage gemini et attend-humain")
    return 0


def main(argv):
    if "--selftest" in argv:
        return selftest()
    if len(argv) != 3 or argv[2] not in ("gemini", "attend-humain"):
        print(__doc__, file=sys.stderr)
        return 2
    texte = open(argv[1], encoding="utf-8").read()
    items = eligibles_gemini(texte) if argv[2] == "gemini" else attend_humain(texte)
    for i in items:
        print(f"- {i[:160]}")
    return 0 if items or argv[2] == "attend-humain" else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
