# t3-agent-notify

Native macOS floating notification dialog and hook suite for **T3 Code** across **Antigravity**, **Claude**, and **Codex** threads.

## Screenshots

*Automatically adapts to GitHub's light and dark themes (matching macOS Light & Dark Mode).*

### Response Ready & Inline Reply

<table>
  <tr>
    <td align="center" valign="top" width="50%">
      <strong>Compact notification</strong><br /><br />
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/single-ready-dark.png" />
        <source media="(prefers-color-scheme: light)" srcset="docs/screenshots/single-ready-light.png" />
        <img alt="Single thread response ready notification" src="docs/screenshots/single-ready-dark.png" width="480" />
      </picture>
    </td>
    <td align="center" valign="top" width="50%">
      <strong>Expanded message preview &amp; quick reply</strong><br /><br />
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/single-reply-dark.png" />
        <source media="(prefers-color-scheme: light)" srcset="docs/screenshots/single-reply-light.png" />
        <img alt="Expanded notification showing last assistant message and inline reply composer" src="docs/screenshots/single-reply-dark.png" width="480" />
      </picture>
    </td>
  </tr>
</table>

### Approval Prompts & Multiple Threads

<table>
  <tr>
    <td align="center" valign="top" width="50%">
      <strong>Approval needed</strong><br /><br />
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/single-approval-dark.png" />
        <source media="(prefers-color-scheme: light)" srcset="docs/screenshots/single-approval-light.png" />
        <img alt="Approval needed notification showing pending command" src="docs/screenshots/single-approval-dark.png" width="480" />
      </picture>
    </td>
    <td align="center" valign="top" width="50%">
      <strong>Multiple waiting threads</strong><br /><br />
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/multi-threads-dark.png" />
        <source media="(prefers-color-scheme: light)" srcset="docs/screenshots/multi-threads-light.png" />
        <img alt="Multi-thread notification panel across Codex, Claude, and Antigravity" src="docs/screenshots/multi-threads-dark.png" width="480" />
      </picture>
    </td>
  </tr>
</table>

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
