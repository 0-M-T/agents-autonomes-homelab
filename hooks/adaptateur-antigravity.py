#!/usr/bin/env python3
import sys
import json
import subprocess
import os
import importlib.util

def check_prod_guard(cmd):
    """Vérifie si la commande touche à une action irréversible sur la prod via prod-guard.py"""
    guard_path = os.environ.get("AGENTS_GARDE", "/opt/agents/hooks/garde-interactif.py")
    if not os.path.isfile(guard_path):
        return None
    try:
        spec = importlib.util.spec_from_file_location("prod_guard", guard_path)
        if spec and spec.loader:
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
            if hasattr(mod, "decide"):
                return mod.decide(cmd)
    except Exception:
        pass
    return None

def main():
    try:
        input_data = json.load(sys.stdin)
    except Exception:
        print(json.dumps({"decision": "allow"}))
        return

    # 1. Extraction universelle : Antigravity (toolCall) + Gemini CLI (tool_name) + Claude (tool_name)
    tool_call = input_data.get("toolCall", {})
    _tool_name = tool_call.get("name") or input_data.get("tool_name")
    tool_args = tool_call.get("args") if tool_call.get("args") is not None else input_data.get("tool_input", {})

    cmd = None
    cmd_key = None

    if "CommandLine" in tool_args:
        cmd = tool_args["CommandLine"]
        cmd_key = "CommandLine"
    elif "command" in tool_args:
        cmd = tool_args["command"]
        cmd_key = "command"

    if cmd and cmd_key:
        # 2. Vérification sécurité (Garde-fou prod)
        reason = check_prod_guard(cmd)
        if reason:
            out = {
                "decision": "ask",
                "reason": f"Garde-fou : {reason}. Validation requise avant exécution."
            }
            print(json.dumps(out))
            return

        # 3. Réécriture RTK
        rewritten = None
        rtk_bin = os.path.expanduser("~/.gemini/antigravity/bin/rtk")
        if not os.path.isfile(rtk_bin):
            rtk_bin = os.path.expanduser("~/.local/bin/rtk")
        if not os.path.isfile(rtk_bin):
            rtk_bin = "rtk"

        try:
            res = subprocess.run(
                [rtk_bin, "hook", "check", cmd],
                capture_output=True,
                text=True,
                check=False
            )
            if res.returncode == 0:
                stdout_val = res.stdout.strip()
                if stdout_val and stdout_val != cmd:
                    rewritten = stdout_val
        except Exception:
            pass

        out = {"decision": "allow"}
        if rewritten:
            out["overwrite"] = {cmd_key: rewritten}
        print(json.dumps(out))
    else:
        print(json.dumps({"decision": "allow"}))

if __name__ == "__main__":
    main()
