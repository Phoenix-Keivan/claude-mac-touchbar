# Claude Touch Bar

Turn your MacBook Pro's Touch Bar into a live status display for **Claude Code**: see what Claude is doing, how much context it has used, and whether it is waiting on you. You can also answer its questions with a tap.

![Working](docs/working.png)

![Thinking](docs/thinking.png)

A small pixel mascot hammers a wall together while Claude works, looks up with a thought bubble while it thinks, jumps and waves when Claude needs you, and sits down when it's your turn.

---

## Features

**Live status across the whole Touch Bar**

| Segment | What it shows |
|---|---|
| Mascot lane | Animated mascot: hammers bricks into a wall (working), looks up with a thought bubble (thinking), jogs (compacting), jumps with a red **!** (needs you), sits and blinks (your turn), sleeps (idle) |
| Status pill | `WORKING` · `THINKING` · `NEEDS YOU` (pulsing) · `YOUR TURN` · `IDLE` · `COMPACTING` |
| Sessions badge | `+N` when other Claude Code sessions are open, in the color of the most urgent one (pulsing red = needs you, green = your turn). Tap to switch |
| Activity | What Claude is doing right now (`Editing · auth/session.ts`, `Running · npm test`, `Searching web · …`) plus your last prompt |
| Project | Project folder and git branch |
| Tokens | Context usage bar with % (turns yellow, then red as it fills), total input / output tokens |
| Turn stats | Time spent on the current turn, tool calls this turn and in total, running sub-agents |
| Model | Model name (e.g. `Opus 5.5`) and session switcher when several Claude Code sessions are open |

With other sessions open, the `+N` badge sits next to the status pill (here: two more, and one of them is waiting for your next message):

![Other sessions badge](docs/sessions.png)

**Answer Claude from the Touch Bar**

When Claude needs a decision, buttons replace the stats on the right:

| Permission prompt | Question (`AskUserQuestion`) | Plan approval |
|---|---|---|
| ![Permission](docs/permission.png) | ![Question](docs/question.png) | ![Plan](docs/plan.png) |

* **Permission:** Yes · Always · No · Terminal
* **Questions:** the real answer options. Multi-question prompts are stepped through, then submitted.
* **Plan:** Approve · Approve, review edits · Keep planning
* **Your turn:** tap the green `YOUR TURN` pill for quick replies (*Continue · Yes · No · OK, thanks*).
* **While working:** tap the blue `WORKING` pill for an **Interrupt** button. It needs a second tap, so a stray touch can't stop Claude.

![Done](docs/done.png)

**Smart behaviour**

* Appears automatically when a Claude Code session is running and hides when none is, giving you your normal Touch Bar back.
* Tap the mascot to shrink the display to an icon in the Control Strip. It pops back up by itself when Claude needs a decision.
* Handles several sessions at once. A session that needs you always takes priority. Tap the project or model segment to switch between sessions.
* Sessions with no activity for 12 hours are hidden and not counted. They come back as soon as you use them.
* Takes over the full width of the Touch Bar (Control Strip hidden).

---

## Requirements

* A MacBook Pro **with a Touch Bar** (2016–2022 models)
* macOS 10.15 or later (tested on macOS 26 Tahoe, Intel MacBook Pro 16" 2019)
* Xcode Command Line Tools (`xcode-select --install`) to compile the Swift app
* `python3` on your `PATH`
* [Claude Code](https://claude.com/claude-code)

## Install

```bash
git clone https://github.com/Phoenix-Keivan/claude-mac-touchbar.git
cd claude-mac-touchbar
./install.sh
```

The installer:

1. compiles the app and installs it to `~/Applications/ClaudeTouchBar.app`
2. copies the hook to `~/.claude/touchbar/hook.py`
3. registers the hook for Claude Code events in `~/.claude/settings.json` (existing settings are kept)
4. installs the `claude-touchbar` command (to `/usr/local/bin` if it is writable)
5. launches the app

Start a new Claude Code session (or keep using the current one: hooks are picked up live) and the Touch Bar comes alive.

### Allow Accessibility (for the buttons)

The status display works without any permissions. The **buttons** answer Claude by pressing keys in your terminal, and macOS only allows that with Accessibility access. The first time you tap a button, macOS asks: choose **Open System Settings**, switch **ClaudeTouchBar** on, then tap again.

> Every rebuild produces a new ad-hoc signature, so `install.sh` clears the old permission entry and macOS asks once more after each reinstall.

## Usage

### Turn it on and off

* **Menu bar:** click the spark icon, then **Show on Touch Bar** (⌘E)
* **Terminal:**

```bash
claude-touchbar off      # hide the display
claude-touchbar on       # show it again (launches the app if needed)
claude-touchbar toggle
claude-touchbar status
claude-touchbar quit
```

### Menu bar options

| Option | |
|---|---|
| Show on Touch Bar | Master on/off switch |
| Keep Visible When No Session | Keep the bar (with a sleeping mascot) even when no Claude session is running |
| Show Other Sessions Badge | Show the `+N` badge when more than one session is open (default: on) |
| Return to Previous App After Answering | After a Touch Bar answer, jump back to the app you were in (default: on) |
| Open at Login | Start automatically (installs a LaunchAgent) |

### Touch targets

| Tap | Action |
|---|---|
| Mascot | Shrink to the Control Strip (tap the icon there to restore) |
| Status pill | Quick replies (your turn), Interrupt (working), or open the terminal (needs you) |
| Activity text | Bring the session's terminal to the front |
| Sessions badge / project / model | Next session |

## How it works

```
Claude Code ──hooks──▶ hook.py ──writes──▶ ~/.claude/touchbar/sessions/<id>.json
                                                       │
                                            polled every 200 ms
                                                       ▼
                                          ClaudeTouchBar.app ──▶ Touch Bar
                                                       │
                                          button tap ──▶ keystroke in your terminal
```

* **`hooks/hook.py`** runs on `SessionStart`, `SessionEnd`, `UserPromptSubmit`, `PreToolUse`, `PostToolUse`, `Notification`, `Stop`, `SubagentStop` and `PreCompact`. It records the current state and reads token usage incrementally from the session transcript (about 50–90 ms per call). It never blocks Claude, and errors are swallowed.
* **`src/main.swift`** is a menu-bar app with no Dock icon. It takes over the whole Touch Bar using the private system-modal Touch Bar API (the same technique as MTMR and Pock), and draws everything, mascot included, in one custom view at about 30 fps.
* **Buttons** bring the session's terminal to the front and press the key you would press: `1`/`2`/`3`, Esc or Return. Quick replies are pasted (keyboard-layout independent) and your clipboard is restored afterwards.

Supported terminals for focusing and answering: Ghostty, Terminal.app, iTerm2, VS Code, Cursor, Warp, WezTerm, Hyper.

**Privacy:** everything stays on your Mac. The app makes no network requests.

## Troubleshooting

| Problem | Fix |
|---|---|
| Touch Bar shows nothing | `claude-touchbar status`. Is it enabled and running? Is a Claude Code session active? Check that `~/.claude/touchbar/sessions/` gets files. |
| Buttons show a ⚠ "Allow … Accessibility" message | Grant Accessibility (see above). If ClaudeTouchBar is already listed but buttons still fail, run `tccutil reset Accessibility com.claude.touchbar` and allow it again. |
| Answer went to the wrong window | Keys go to the frontmost window of the terminal app. With several Claude windows in the same terminal, focus the right one first. |
| Token numbers lag a bit | They are read from the transcript after each tool call and at the end of each reply, not while text is streaming. |
| Context % looks off | The window size is assumed to be 200k and switches to 1M once usage passes 200k. |

A log of taps and sent keys is kept in `~/.claude/touchbar/app.log`.

## Uninstall

```bash
./uninstall.sh
```

This removes the app, the login item, the CLI, the state folder, and **only this project's hooks** from `~/.claude/settings.json`.

## Project layout

```
src/main.swift        Touch Bar app (UI, mascot, menu, buttons)
src/Bridge.h          private Touch Bar API declarations
hooks/hook.py         Claude Code hook → session state files
bin/claude-touchbar   on/off CLI
install.sh            build + install + register hooks
uninstall.sh          remove everything
docs/                 screenshots
```

## License

Public domain ([The Unlicense](LICENSE)). Use it, fork it, change it, sell it, do whatever you want. No permission or credit needed.

## Disclaimer

This is an unofficial community project, not affiliated with or endorsed by Anthropic. It uses private macOS APIs to own the Touch Bar, which a future macOS update could break.
