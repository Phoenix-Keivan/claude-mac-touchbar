#!/usr/bin/env python3
"""Claude Code hook -> writes live session state for the Claude Touch Bar app.

Registered for: SessionStart, SessionEnd, UserPromptSubmit, PreToolUse,
PostToolUse, Notification, Stop, SubagentStop, PreCompact.
Must never block or fail Claude: every error is swallowed, always exits 0.
"""
import json
import os
import subprocess
import sys
import time

BASE = os.path.expanduser("~/.claude/touchbar")
SESSIONS = os.path.join(BASE, "sessions")

VERBS = {
    "Read": "Reading", "Edit": "Editing", "MultiEdit": "Editing", "Write": "Writing",
    "NotebookEdit": "Editing notebook", "Bash": "Running", "Grep": "Searching",
    "Glob": "Finding files", "WebFetch": "Fetching", "WebSearch": "Searching web",
    "Task": "Agent", "Agent": "Agent", "TodoWrite": "Planning", "Skill": "Skill",
    "ToolSearch": "Loading tools", "Workflow": "Workflow", "Monitor": "Monitoring",
}
DECISION_TOOLS = {"AskUserQuestion": "Question for you", "ExitPlanMode": "Plan needs approval"}


def short(text, n=80):
    text = " ".join(str(text or "").split())
    return text if len(text) <= n else text[: n - 1] + "…"


def tool_detail(name, inp):
    inp = inp or {}
    if name in ("Read", "Edit", "MultiEdit", "Write", "NotebookEdit"):
        p = inp.get("file_path") or inp.get("notebook_path") or ""
        return os.path.basename(p)
    if name == "Bash":
        return short(inp.get("description") or inp.get("command"), 70)
    if name in ("Grep", "Glob"):
        return short(inp.get("pattern"), 50)
    if name == "WebFetch":
        url = inp.get("url") or ""
        return url.split("//", 1)[-1].split("/", 1)[0]
    if name == "WebSearch":
        return short(inp.get("query"), 60)
    if name in ("Task", "Agent"):
        return short(inp.get("description") or inp.get("subagent_type"), 60)
    if name == "Skill":
        return short(inp.get("skill"), 40)
    return ""


def tool_label(name):
    if name.startswith("mcp__"):
        parts = name.split("__")
        server = parts[1].replace("claude_ai_", "").replace("plugin_", "") if len(parts) > 1 else "mcp"
        return "MCP " + server, (parts[2] if len(parts) > 2 else "")
    return VERBS.get(name, name), ""


def git_branch(cwd):
    d = cwd
    for _ in range(30):
        head = os.path.join(d, ".git", "HEAD")
        gitf = os.path.join(d, ".git")
        try:
            if os.path.isfile(gitf):  # worktree: "gitdir: ..."
                with open(gitf) as f:
                    gd = f.read().split("gitdir:", 1)[-1].strip()
                head = os.path.join(gd if os.path.isabs(gd) else os.path.join(d, gd), "HEAD")
            if os.path.exists(head):
                with open(head) as f:
                    ref = f.read().strip()
                return ref.rsplit("/", 1)[-1] if ref.startswith("ref:") else ref[:7]
        except OSError:
            return ""
        parent = os.path.dirname(d)
        if parent == d:
            break
        d = parent
    return ""


def find_claude_pid():
    """Walk up the process tree to the long-lived Claude Code process."""
    pid = os.getppid()
    for _ in range(6):
        try:
            out = subprocess.run(["ps", "-o", "ppid=,comm=", "-p", str(pid)],
                                 capture_output=True, text=True, timeout=1).stdout.strip()
        except Exception:
            return 0
        if not out:
            return 0
        ppid, _, comm = out.partition(" ")
        base = os.path.basename(comm.strip()).lower()
        if "claude" in base or base == "node":
            return pid
        try:
            pid = int(ppid)
        except ValueError:
            return 0
        if pid <= 1:
            return 0
    return 0


def update_tokens(s, path):
    if not path or not os.path.exists(path):
        return
    if s.get("_tp") != path:
        s.update(_tp=path, _off=0, out=0, inp=0, _mid="", _lin=0, _lout=0)
    off = s.get("_off", 0)
    size = os.path.getsize(path)
    if size < off:
        s.update(_off=0, out=0, inp=0, _mid="", _lin=0, _lout=0)
        off = 0
    if size == off:
        return
    with open(path, "rb") as f:
        f.seek(off)
        data = f.read()
    end = data.rfind(b"\n")
    if end < 0:
        return
    s["_off"] = off + end + 1
    for line in data[: end + 1].splitlines():
        if b'"usage"' not in line:
            continue
        try:
            o = json.loads(line)
        except ValueError:
            continue
        if o.get("type") != "assistant" or o.get("isSidechain"):
            continue
        m = o.get("message") or {}
        u = m.get("usage") or {}
        if not u:
            continue
        fresh = int(u.get("input_tokens") or 0) + int(u.get("cache_creation_input_tokens") or 0)
        cached = int(u.get("cache_read_input_tokens") or 0)
        out = int(u.get("output_tokens") or 0)
        mid = m.get("id") or ""
        if mid and mid == s.get("_mid"):  # streamed duplicate of the same message
            s["inp"] -= s.get("_lin", 0)
            s["out"] -= s.get("_lout", 0)
        s["inp"] = s.get("inp", 0) + fresh + cached
        s["out"] = s.get("out", 0) + out
        s.update(_mid=mid, _lin=fresh + cached, _lout=out, ctx=fresh + cached + out)
        if m.get("model") and not str(m["model"]).startswith("<"):
            s["model"] = m["model"]


def main():
    try:
        d = json.load(sys.stdin)
    except Exception:
        return
    sid = d.get("session_id") or "unknown"
    ev = d.get("hook_event_name", "")
    os.makedirs(SESSIONS, exist_ok=True)
    path = os.path.join(SESSIONS, sid + ".json")

    if ev == "SessionEnd":
        try:
            os.remove(path)
        except OSError:
            pass
        return

    try:
        with open(path) as f:
            s = json.load(f)
    except Exception:
        s = {"tools": 0, "turnTools": 0, "agents": 0}

    now = time.time()
    cwd = d.get("cwd") or s.get("cwd") or os.getcwd()
    s.update(id=sid, cwd=cwd, project=os.path.basename(cwd.rstrip("/")) or cwd, updated=now)

    if ev in ("SessionStart", "UserPromptSubmit") or not s.get("pid"):
        s["pid"] = find_claude_pid()
        s["branch"] = git_branch(cwd)
        s["term"] = os.environ.get("TERM_PROGRAM", "") or os.environ.get("__CFBundleIdentifier", "")
        s.setdefault("started", now)

    if ev == "SessionStart":
        s.update(state="ready", activity="Session started", detail=d.get("source", ""))
    elif ev == "UserPromptSubmit":
        s.update(state="thinking", activity="Thinking", detail="", prompt=short(d.get("prompt"), 120),
                 turnStart=now, turnEnd=0, turnTools=0, agents=0, decision="", questions=[])
    elif ev == "PreToolUse":
        name = d.get("tool_name", "")
        inp = d.get("tool_input") or {}
        if name in DECISION_TOOLS:
            qs = []
            if name == "AskUserQuestion":
                for q in inp.get("questions") or []:
                    if not isinstance(q, dict):
                        continue
                    opts = [short(o.get("label") if isinstance(o, dict) else o, 32) for o in q.get("options") or []]
                    qs.append({"q": short(q.get("question"), 100), "h": short(q.get("header"), 20),
                               "opts": opts, "multi": bool(q.get("multiSelect"))})
            s.update(state="waiting", activity=DECISION_TOOLS[name], detail=qs[0]["q"] if qs else "",
                     waitSince=now, tool=name, questions=qs,
                     decision="question" if name == "AskUserQuestion" else "plan")
        else:
            label, extra = tool_label(name)
            s.update(state="working", activity=label, detail=tool_detail(name, inp) or extra, tool=name,
                     decision="", questions=[])
            if name in ("Task", "Agent"):
                s["agents"] = s.get("agents", 0) + 1
    elif ev == "PostToolUse":
        s["tools"] = s.get("tools", 0) + 1
        s["turnTools"] = s.get("turnTools", 0) + 1
        s.update(state="thinking", activity="Thinking", detail="", decision="", questions=[])
    elif ev == "Notification":
        msg = d.get("message", "")
        ntype = d.get("notification_type", "")
        low = msg.lower()
        if "permission" in low or ntype == "permission_prompt":
            # don't clobber a question / plan prompt that is already showing
            if not (s.get("state") == "waiting" and s.get("decision") in ("question", "plan")):
                s.update(state="waiting", activity="Needs your approval", detail=short(msg, 90),
                         waitSince=now, decision="permission", questions=[])
        elif "waiting for your input" in low or ntype == "idle_prompt":
            s.update(state="idle", activity="Waiting for your input", detail="")
        else:
            s.update(detail=short(msg, 90))
    elif ev == "Stop":
        s.update(state="done", activity="Done — your turn", detail="", turnEnd=now, decision="", questions=[])
    elif ev == "SubagentStop":
        s["agents"] = max(0, s.get("agents", 0) - 1)
    elif ev == "PreCompact":
        s.update(state="compacting", activity="Compacting context", detail=d.get("trigger", ""))

    if ev in ("SessionStart", "UserPromptSubmit", "PostToolUse", "Stop", "SubagentStop", "Notification"):
        try:
            update_tokens(s, d.get("transcript_path"))
        except Exception:
            pass

    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(s, f)
    os.replace(tmp, path)


if __name__ == "__main__":
    try:
        main()
    except Exception:
        pass
    sys.exit(0)
