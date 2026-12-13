# t3-agent-notify

Native macOS floating notification dialog and hook suite for **T3 Code** across **Antigravity**, **Claude**, and **Codex** threads.

## Features

- **Unified centered floating panel** (AppKit `NSPanel`, `.nonactivatingPanel`, adaptive single- and multi-thread views)
- **T3 Code–only filtering**: ignores standalone CLI / IDE / Orca sessions and suppresses popups when T3 Code is already frontmost
- **Pre-show & live thread verification**: verifies `Stop` hooks against `t3 thread show --json` before showing (preventing false alerts while background tasks, subagents, or delegated threads are still running) and periodically reconciles visible items
- **Live approval monitor (`--monitor`)**: watches active threads for `pendingRequestCount > 0` and clears alerts automatically once resolved
- **Inline message preview & reply**: collapsed by default; expandable for ready/input threads (and read-only details for long approval prompts) with direct replies via `t3 thread send`
- **Snooze reminders**: `Remind in 2 / 5 / 15 / 30 min` with remembered default in `~/.config/agent-notify/prefs.json`
- **Single-click responsiveness**: `acceptsFirstMouse` + pass-through border chrome so every button acts on the first click even while another app is focused

## Structure

- [`src/main.swift`](src/main.swift) — Native macOS AppKit dialog daemon, pre-show verifier, and background approval monitor
- [`scripts/focus-t3-code.sh`](scripts/focus-t3-code.sh) — Unified lifecycle hook script for Antigravity, Claude, and Codex
- [`install.sh`](install.sh) — Compiles `agent-notify` to `~/.local/bin/agent-notify` and symlinks `focus-t3-code.sh` and `main.swift`

## Install / Rebuild

```bash
./install.sh
```

Requires macOS with Swift (`swiftc`), `/usr/bin/jq`, and the T3 Code CLI (`~/.t3/bin/t3`).

## Hook Configuration

Point your provider hooks at `/bin/bash ~/.local/bin/focus-t3-code.sh`:

- **Antigravity** (`~/.gemini/config/hooks.json`): `PreInvocation`, `PreToolUse` (`ask_question|ask_user_question|.*request_secret.*`), `PostToolUse`, `Stop`
- **Claude** (`~/.claude/settings.json`, pass `--provider claude`): `UserPromptSubmit`, `PermissionRequest`, `PreToolUse`, `PostToolUse`, `Elicitation`, `ElicitationResult`, `Stop`, `StopFailure`, `SessionEnd`
- **Codex** (`~/.codex/hooks.json`, pass `--provider codex`): `UserPromptSubmit`, `PermissionRequest`, `PreToolUse`, `PostToolUse`, `Stop`, `Interrupt`
