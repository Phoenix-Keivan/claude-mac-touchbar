#!/bin/bash
# Remove Claude Touch Bar: app, hooks, CLI, login item and state.
set -uo pipefail
pkill -x ClaudeTouchBar 2>/dev/null
rm -rf "$HOME/Applications/ClaudeTouchBar.app"
rm -f "$HOME/Library/LaunchAgents/com.claude.touchbar.plist"
[ -L /usr/local/bin/claude-touchbar ] && rm -f /usr/local/bin/claude-touchbar
python3 - <<'PY'
import json, os
p = os.path.expanduser("~/.claude/settings.json")
if os.path.exists(p):
    cfg = json.load(open(p))
    cmd = "python3 ~/.claude/touchbar/hook.py"
    hooks = cfg.get("hooks", {})
    for ev in list(hooks):
        groups = []
        for g in hooks[ev]:
            g["hooks"] = [h for h in g.get("hooks", []) if h.get("command") != cmd]
            if g["hooks"]:
                groups.append(g)
        if groups: hooks[ev] = groups
        else: del hooks[ev]
    if not hooks: cfg.pop("hooks", None)
    json.dump(cfg, open(p, "w"), indent=2)
PY
rm -rf "$HOME/.claude/touchbar"
tccutil reset Accessibility com.claude.touchbar >/dev/null 2>&1 || true
echo "Claude Touch Bar removed."
