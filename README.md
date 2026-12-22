<div align="center">

<h1>T3 Agent Notify</h1>

<p><strong>Native macOS focus notifications for T3 Code across Antigravity, Claude, and Codex</strong></p>

<p>
  <img src="https://img.shields.io/badge/platform-macOS-1c1c1e?style=flat-square&logo=apple&logoColor=white" alt="macOS" />
  <img src="https://img.shields.io/badge/built%20with-Swift%20%2F%20AppKit-0a84ff?style=flat-square&logo=swift&logoColor=white" alt="Swift / AppKit" />
  <img src="https://img.shields.io/badge/for-T3%20Code-2c2c2e?style=flat-square" alt="T3 Code" />
  <img src="https://img.shields.io/badge/agents-Antigravity%20%C2%B7%20Claude%20%C2%B7%20Codex-3a3a3c?style=flat-square" alt="Antigravity, Claude, Codex" />
</p>

<p>
  <a href="#why-t3-agent-notify">Why</a> &nbsp;&middot;&nbsp;
  <a href="#features">Features</a> &nbsp;&middot;&nbsp;
  <a href="#screenshots">Screenshots</a> &nbsp;&middot;&nbsp;
  <a href="#how-it-works">How It Works</a> &nbsp;&middot;&nbsp;
  <a href="#install--rebuild">Install</a> &nbsp;&middot;&nbsp;
  <a href="#hook-configuration">Hook Setup</a>
</p>

<br />

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/hero-dark.png" />
  <source media="(prefers-color-scheme: light)" srcset="docs/hero-light.png" />
  <img alt="T3 Agent Notify floating panel stacking waiting threads across Codex, Claude, and Antigravity" src="docs/hero-dark.png" width="820" />
</picture>

</div>

---

## Why T3 Agent Notify

> **Parallel AI coding threads are great — until one quietly stalls in the background.**
>
> Switch to your browser, docs, or another window while an agent runs, and a finished turn or blocked approval can sit unnoticed for twenty minutes. **T3 Agent Notify** keeps you on track by bringing your focus straight back to what needs attention — stacking every waiting thread into one calm, native macOS panel where you can skim the response, send a quick reply, snooze a per-thread reminder, or jump right back into T3 Code.

---

## Features

| | Capability | What it does |
| :---: | :--- | :--- |
| **Stacking** | **Unified Floating Panel** | Single native AppKit `NSPanel` (`.nonactivatingPanel`) that adapts from a compact single-thread card to a scrollable multi-thread queue — no duplicate windows, no focus stealing. |
| **Signal** | **T3 Code–Only Filtering** | Ignores standalone CLI, IDE, and Orca sessions, and stays out of your way while you're actively working in T3 Code. |
| **Idle** | **Idle-Aware Alerts** | Still shows notifications (and plays sound when on) while T3 Code is open once your Mac has been hardware-idle (HID input) for >= 5 minutes — including events that happened before the idle threshold elapsed, while preserving unresolved approval/input prompts across activity in other threads. Configure (`1–30 min` presets or custom `1–1440 min`) or disable via the in-dialog Settings (`⚙`) menu, CLI flags, or `~/.config/agent-notify/prefs.json`. |
| **Accuracy** | **Pre-Show & Live Verification** | Verifies `Stop` hooks against `t3 thread show --json` before alerting (no false popups while subagents or background tasks are still running) and reconciles visible items automatically. |
| **Approvals** | **Live Approval Monitor** | Background `--monitor` watches active runs for pending approvals (`pendingRequestCount > 0`) and clears them automatically once resolved. |
| **Flow** | **Inline Preview & Quick Reply** | Collapsed by default; expand any ready or input-needed thread to read the latest assistant message (with lightweight Markdown formatting) and reply directly via `t3 thread send`. |
| **Snooze** | **Per-Thread Reminders** | `Remind in 2 / 5 / 15 / 30 min` (saved in `~/.config/agent-notify/prefs.json`). Each thread keeps its own countdown, survives switching to T3 Code or dismissing other threads, auto-clears if resumed/settled/archived, defers while T3 Code is frontmost (firing once you switch away or go idle), and stacks back into any open dialog when it fires. |
| **Sound** | **Notification Bell & Mute Toggle** | Plays the native macOS `Pop` sound by default on alert entrance, stacked arrivals, and reminder wakes (with cooldown). Click the bell (`🔔`) button in the action bar to mute/unmute, or pick from 12 curated macOS system sounds (with inline ▶ preview buttons) via right-click or the Settings (`⚙`) menu (persisted in `~/.config/agent-notify/prefs.json`). |
| **Polish** | **First-Click Responsiveness** | `acceptsFirstMouse` and pass-through border chrome ensure every button responds on the very first click even while another app has focus. |

---

## Screenshots

*All previews automatically adapt to GitHub's light and dark themes (matching macOS Light & Dark Mode).*

<table>
  <tr>
    <td align="center" valign="top" width="50%">
      <strong>Response Ready</strong><br />
      <sub>Compact single-thread notification with one-click jump or snooze</sub><br /><br />
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/single-ready-dark.png" />
        <source media="(prefers-color-scheme: light)" srcset="docs/screenshots/single-ready-light.png" />
        <img alt="Single thread response ready notification" src="docs/screenshots/single-ready-dark.png" width="460" />
      </picture>
    </td>
    <td align="center" valign="top" width="50%">
      <strong>Approval Needed</strong><br />
      <sub>Surfaces the exact pending command or prompt blocking the agent</sub><br /><br />
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/single-approval-dark.png" />
        <source media="(prefers-color-scheme: light)" srcset="docs/screenshots/single-approval-light.png" />
        <img alt="Approval needed notification showing pending command" src="docs/screenshots/single-approval-dark.png" width="460" />
      </picture>
    </td>
  </tr>
</table>

<div align="center">
  <strong>Expanded Message Preview &amp; Inline Reply</strong><br />
  <sub>Read the last assistant turn and send a follow-up directly via <code>t3 thread send</code> without switching apps</sub><br /><br />
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/single-reply-dark.png" />
    <source media="(prefers-color-scheme: light)" srcset="docs/screenshots/single-reply-light.png" />
    <img alt="Expanded notification showing last assistant message and inline reply composer" src="docs/screenshots/single-reply-dark.png" width="520" />
  </picture>
</div>

---

## How It Works

```mermaid
flowchart LR
    H["Provider Hooks<br/>(Antigravity · Claude · Codex)"] --> S["focus-t3-code.sh<br/>(T3-only filter + debounce)"]
    S -->|"Stop"| V["agent-notify --verify-and-enqueue<br/>(confirms thread is truly idle)"]
    S -->|"PreInvocation /<br/>UserPromptSubmit"| M["agent-notify --monitor<br/>(watches pendingRequestCount)"]
    S -->|"Permission / Input / Secret"| Q["Shared Queue<br/>(/tmp/t3-notify-queue.json)"]
    V --> Q
    M --> Q
    Q -->|"SIGUSR1"| D["Floating Panel Daemon<br/>(live stacking · idle deferral · snooze)"]
```

---

## Install & Rebuild

Requires **macOS** with Swift (`swiftc`), `/usr/bin/jq`, and the T3 Code CLI (`~/.t3/bin/t3`).

```bash
./install.sh
```

This compiles the native binary to `~/.local/bin/agent-notify` and symlinks `focus-t3-code.sh` into `~/.local/bin/`.

### Optional Environment Variables

| Variable | Default | Purpose |
| :--- | :--- | :--- |
| `AGENT_NOTIFY_IDLE_MINUTES` | `5` | Idle threshold in minutes before notifying while T3 Code is frontmost, or `off`/`0` to disable (also configurable via the in-dialog `⚙` menu, CLI, or `~/.config/agent-notify/prefs.json`) |
| `AGENT_NOTIFY_SOUND` | `Pop` | macOS system sound name (e.g. `Pop`, `Glass`, `Tink`, `Ping`) or `off`/`none` to force silent (in-dialog bell toggles & persists in `~/.config/agent-notify/prefs.json`) |
| `AGENT_NOTIFY_DEBOUNCE` | `2` | Per-thread+kind debounce window in seconds |
| `AGENT_NOTIFY_BIN` | `~/.local/bin/agent-notify` | Custom path to the compiled binary |
| `T3CODE_CLI_PATH` | `~/.t3/bin/t3` | Custom path to the T3 Code CLI |

### Settings CLI

You can also inspect or update persistent preferences (`~/.config/agent-notify/prefs.json`) directly from the terminal:

```bash
agent-notify --show-settings         # Show current saved preferences
agent-notify --set-idle-notify off   # Disable idle notifications when T3 Code is open
agent-notify --set-idle-notify on    # Enable idle notifications when T3 Code is open
agent-notify --set-idle-minutes 10   # Change idle threshold to 10 minutes (also enables it)
```

---

## Hook Configuration

Point your provider hooks at `/bin/bash ~/.local/bin/focus-t3-code.sh`:

| Provider | Config File | Command | Hook Events |
| :--- | :--- | :--- | :--- |
| **Antigravity** | `~/.gemini/config/hooks.json` | `/bin/bash ~/.local/bin/focus-t3-code.sh` | `PreInvocation`, `PreToolUse` (`ask_question\|ask_user_question\|.*request_secret.*`), `PostToolUse`, `Stop` |
| **Claude** | `~/.claude/settings.json` | `/bin/bash ~/.local/bin/focus-t3-code.sh --provider claude` | `UserPromptSubmit`, `PermissionRequest`, `PreToolUse`, `PostToolUse`, `PostToolUseFailure`, `Elicitation`, `ElicitationResult`, `Stop`, `StopFailure`, `SessionEnd` |
| **Codex** | `~/.codex/hooks.json` | `/bin/bash ~/.local/bin/focus-t3-code.sh --provider codex` | `UserPromptSubmit`, `PermissionRequest`, `PreToolUse`, `PostToolUse`, `Stop`, `Interrupt` |

---

## Repository Structure

| Path | Description |
| :--- | :--- |
| [`src/main.swift`](src/main.swift) | Native macOS AppKit dialog daemon, pre-show verifier, idle-aware deferral, per-thread snooze scheduler, settings/sound controls, and approval monitor |
| [`scripts/focus-t3-code.sh`](scripts/focus-t3-code.sh) | Unified lifecycle hook script for Antigravity, Claude, and Codex |
| [`install.sh`](install.sh) | Compiles `agent-notify` to `~/.local/bin/agent-notify` and installs symlinks |
| [`docs/`](docs/) | Theme-adaptive hero showcase (`hero-dark.png`, `hero-light.png`) and UI screenshots |
