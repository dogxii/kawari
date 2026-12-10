<div align="center">

<img src="docs/icon.png" width="96" alt="">

# kawari

**替わり** — a menu bar switcher for Claude Code, Codex & Antigravity accounts

Light, open source, and zero heartburn.

macOS 14+　·　under 1 MB　·　native AppKit　·　no background polling

[![Release](https://img.shields.io/github/v/release/dogxii/kawari?style=flat-square&color=5856D6)](https://github.com/dogxii/kawari/releases/latest)
[![Downloads](https://img.shields.io/github/downloads/dogxii/kawari/total?style=flat-square&color=5856D6)](https://github.com/dogxii/kawari/releases)
[![Stars](https://img.shields.io/github/stars/dogxii/kawari?style=flat-square&color=5856D6)](https://github.com/dogxii/kawari/stargazers)
[![License](https://img.shields.io/github/license/dogxii/kawari?style=flat-square&color=5856D6)](LICENSE)

[中文](README.md)

<img src="docs/sheet.png" alt="kawari panel: not connected, connected, hovering to switch, in light and dark">

</div>

## Usage

The ring in the menu bar is the current account's 5-hour usage; it turns orange past 80%. Open the panel, hover an account and click **Switch**. Right-click an account to sign in again or remove it.

## Install

Download from [Releases](https://github.com/dogxii/kawari/releases) and drag it into Applications. It isn't notarized yet: the first time, right-click it in Finder → Open.

Then click **Connect** at the top of the panel to start syncing quota.

## Command line

Turn on **Command Line Tool** in the right-click menu, then use `kawari`, or the short name `kwr`, in a terminal:

```
kwr [codex|agy]                 List accounts and quotas (default: Claude)
kwr [codex|agy] use B           Switch by letter, number, or email prefix
kwr [codex|agy] run B           Start claude / codex / agy with B; other arguments pass through
kwr [codex|agy] status          Current account and 5-hour usage, for your prompt or tmux
```

## How it works

Built on each tool’s own commands and configuration, no private APIs. Click the tool logo at the top-right of the panel to cycle between Claude Code, Codex, and Antigravity (right-click to pick directly).

- **Accounts**:
  - **Claude Code**: primary is `~/.claude`; secondary accounts get `~/.claude-accounts/<n>` isolated via `CLAUDE_CONFIG_DIR`. Sign-in runs `claude auth login`.
  - **Codex**: primary is `~/.codex`; secondary accounts get `~/.codex-accounts/<n>` isolated via `CODEX_HOME`, sharing `sessions` and `skills`. Sign-in runs `codex login`.
  - **Antigravity (AGY)**: snapshots are kept locally in `~/Library/Application Support/kawari/agy/` (`0700` dir / `0600` file). Switching updates the official Keychain slot (`gemini/antigravity`) via `/usr/bin/security` with email-guarded slot matching.
- **Shared data**: apart from account config and credentials, everything in Claude / Codex secondary directories is symlinked to the primary directory so sessions, `--resume`, settings, skills and plugins remain one copy; Claude MCP servers sync from primary.
- **Browser for sign-in** (optional, follows the system by default): pick Chrome or Edge in the menu and kawari sets `BROWSER` inside the sign-in script only, so the official sign-in page opens in a data directory reserved for that account (`~/Library/Application Support/kawari/Browsers/`). You complete sign-in yourself and the browser keeps its own session; kawari doesn’t read cookies or tokens and automates nothing.
  - It makes signing in again easier. It doesn’t make sign-outs less frequent.
  - `/login` inside a session doesn’t go through kawari and still uses your default browser.
  - The official docs only mention `BROWSER` for WSL2, so this may change; if the browser doesn’t open, the terminal still shows a sign-in link you can copy.
  - Browsers managed by enterprise policy may not use the separate directory.
- **Switching**: the selected directory is written to `~/.config/kawari/current` (`current-codex` for Codex). A short snippet in `~/.zshrc` reads it before each command, so open terminals follow along; `launchctl setenv` covers apps opened afterwards, such as VS Code. Running sessions are left alone.
- **Quota & refresh**:
  - **Claude Code**: official `rate_limits` are captured via the status line hook into `~/.config/kawari/usage/` and forwarded unchanged.
  - **Codex**: scans `~/.codex/sessions/` locally on panel open for the latest `rate_limits` and 14-day tokens — no network calls.
  - **Antigravity**: queries `agy usage --json` on demand to show both Gemini and Claude / GPT limits; configurable auto-refresh interval (`2 / 5 / 15 / 30 min` or `Manual Only`), with zero background timers.
  - **Quota Display** lets you choose **Used** or **Remaining** across the menu bar ring, panel, hover card, and CLI.
- **Tokens**: the last 14 days of transcripts under `~/.claude/projects` and `~/.codex/sessions` are read incrementally, cache reads and writes included.
- **Updates**: lazy check at most once every 7 days on panel open using a single non-redirect `HEAD` request to GitHub `/releases/latest` (no cookies, no body), plus manual check in the menu.

**Connect Claude Code** only touches `statusLine` in `~/.claude/settings.json` and a marked block in `~/.zshrc`. Turning it off in the menu restores both.

## Build

```sh
./scripts/build.sh              # build/kawari.app (Apple Silicon)
./scripts/build.sh --universal  # also Intel
./scripts/build.sh --dmg        # also a DMG
swift test                      # accounts, integration, hook script, token ledger
./scripts/snapshot.sh           # render the panel sheet to build/snapshots/
./scripts/icon.sh               # regenerate the app icon
```

## Star History

<a href="https://star-history.com/#dogxii/kawari&Date">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/svg?repos=dogxii/kawari&type=Date&theme=dark">
    <img alt="Star History" src="https://api.star-history.com/svg?repos=dogxii/kawari&type=Date" width="600">
  </picture>
</a>

## License

[MIT](LICENSE)
