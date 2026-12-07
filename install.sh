#!/bin/bash
# Build ClaudeTouchBar.app, install hook + CLI, register Claude Code hooks.
set -euo pipefail
cd "$(dirname "$0")"
APP="$HOME/Applications/ClaudeTouchBar.app"
TB="$HOME/.claude/touchbar"

echo "→ Building"
rm -rf build && mkdir -p build
swiftc -O -import-objc-header src/Bridge.h src/main.swift -o build/ClaudeTouchBar -framework AppKit

echo "→ Packaging $APP"
pkill -x ClaudeTouchBar 2>/dev/null || true
rm -rf "$APP" && mkdir -p "$APP/Contents/MacOS"
cp build/ClaudeTouchBar "$APP/Contents/MacOS/"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>com.claude.touchbar</string>
  <key>CFBundleName</key><string>Claude Touch Bar</string>
  <key>CFBundleExecutable</key><string>ClaudeTouchBar</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>LSUIElement</key><true/>
  <key>LSMinimumSystemVersion</key><string>10.15</string>
</dict></plist>
PLIST
codesign --force -s - "$APP" >/dev/null 2>&1 || true
# A rebuilt (ad-hoc signed) app no longer matches an earlier Accessibility grant:
# clear it so macOS asks again on the first Touch Bar button tap.
tccutil reset Accessibility com.claude.touchbar >/dev/null 2>&1 || true

echo "→ Installing hook + CLI"
mkdir -p "$TB/sessions"
cp hooks/hook.py "$TB/hook.py" && chmod +x "$TB/hook.py"
cp bin/claude-touchbar "$TB/claude-touchbar" && chmod +x "$TB/claude-touchbar"
if [ -d /usr/local/bin ] && [ -w /usr/local/bin ]; then ln -sf "$TB/claude-touchbar" /usr/local/bin/claude-touchbar; fi

echo "→ Registering Claude Code hooks in ~/.claude/settings.json"
python3 - <<'PY'
import json, os
p = os.path.expanduser("~/.claude/settings.json")
cfg = json.load(open(p)) if os.path.exists(p) else {}
cmd = "python3 ~/.claude/touchbar/hook.py"
hooks = cfg.setdefault("hooks", {})
for ev in ["SessionStart", "SessionEnd", "UserPromptSubmit", "PreToolUse", "PostToolUse",
           "Notification", "Stop", "SubagentStop", "PreCompact"]:
    groups = hooks.setdefault(ev, [])
    if any(h.get("command") == cmd for g in groups for h in g.get("hooks", [])):
        continue
    entry = {"hooks": [{"type": "command", "command": cmd, "timeout": 5}]}
    if ev in ("PreToolUse", "PostToolUse"):
        entry["matcher"] = "*"
    groups.append(entry)
json.dump(cfg, open(p, "w"), indent=2)
PY

echo "→ Launching"
open "$APP"
echo "Done. Toggle with the menu-bar spark icon or: claude-touchbar on|off"
