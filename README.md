# ClaudeBar

A native macOS menu bar app that shows your Claude (and optionally Codex) usage limits as a percentage — always visible, no clicking required.

![macOS](https://img.shields.io/badge/platform-macOS%2013%2B-lightgrey)
![Swift](https://img.shields.io/badge/swift-5.9-orange)
![License](https://img.shields.io/badge/license-MIT-green)

> Swift/SwiftUI rewrite of [wtjohns/claude-usage-tool](https://github.com/wtjohns/claude-usage-tool) (Electron),
> which is itself a fork of [IgniteStudiosLtd/claude-usage-tool](https://github.com/IgniteStudiosLtd/claude-usage-tool).
> ~2MB (universal: Apple Silicon + Intel) vs ~300MB — no bundled Chromium.

## Features

- **Menu bar percentage** — shows your 5-hour session usage (e.g. `62%`) directly in the menu bar; with Codex enabled, a compact two-line `C 62%` / `X 18%`
- **Usage bars** — Claude session and weekly limits with reset timers
- **Codex usage** — ChatGPT plan Codex limits (uses your existing Codex sign-in, or sign in, reconnect and sign out from Settings)
- **API credit balance** — read from platform.claude.com every 30 minutes, and when you open the popover
- **Admin API tab** — 30-day token usage, cost breakdown by model, and credit balance (requires Admin API key)
- **Auto-refresh** — updates every 60 seconds, pauses while your Mac is asleep or locked
- **Light on battery** — each refresh is a few small HTTPS requests; no hidden web pages loading in the background
- **Native login windows** — log in to claude.ai and platform.claude.com without leaving the app
- **Persistent sessions** — stays logged in across restarts
- **Configurable** — show or hide Claude, Codex, credit balance and the debug log in Settings
- **Self-updating** — checks GitHub for new releases and installs them in place

## Requirements

- macOS 13 (Ventura) or later
- Xcode 15+ to build from source (`scripts/release.sh` builds a signed universal DMG)

## Installation

1. Download the latest `ClaudeBar-x.x.x.dmg` from [Releases](https://github.com/wtjohns/ClaudeBar/releases)
2. Open the DMG and drag **ClaudeBar.app** to **Applications**
3. Open ClaudeBar. macOS will say it can't verify the developer — click **Done**
4. Open **System Settings → Privacy & Security**, scroll down, and click **Open Anyway** next to the ClaudeBar message, then confirm

ClaudeBar appears in your menu bar with no Dock icon.

> **Why step 4?** ClaudeBar is free and open source, so it isn't notarized by Apple (that requires a paid developer account). macOS asks you to approve it once. On macOS 13–14 you can instead right-click the app → **Open**.
>
> Upgrading from 1.1.x or earlier? Those builds had an incomplete signature that made macOS report the app as *damaged*; from 1.2.0 the normal **Open Anyway** flow works.

### Updates

ClaudeBar checks for new releases every few hours. When one is available, an **Update to x.y.z** button appears in the popover footer (or use **Settings → Check for Updates**). Updates are downloaded by the app itself, verified against the release checksum, and installed in place — no Gatekeeper approval needed after the first install.

> **Keychain prompt:** ClaudeBar reads Claude Code's token through macOS's built-in `security` tool, which Claude Code already trusts, so you shouldn't see a Keychain prompt for it. If you save an Admin API key, macOS may ask once after each update to read it — click **Always Allow**.

## Build from Source

```bash
# Install xcodegen if you don't have it
brew install xcodegen

# Clone and open
git clone https://github.com/wtjohns/ClaudeBar.git
cd ClaudeBar

# Regenerate the Xcode project (optional, already included)
xcodegen generate

# Open in Xcode
open ClaudeBar.xcodeproj
```

In Xcode: select your Team under **Signing & Capabilities**, then hit **Run** (⌘R).

## Admin API Key (Optional)

For the 30-day usage and cost breakdown, you need an Anthropic Admin API key:

1. Get one from [Anthropic Console](https://console.anthropic.com/settings/admin-keys)
2. Open the app → click **Settings** in the popover footer
3. Paste your key — it's stored securely in Keychain

## How It Works

You log in to claude.ai and platform.claude.com once, in ClaudeBar's own login windows (`WKWebView` with a persistent session store), so your sessions survive restarts.

**Claude:** each refresh is a single request to claude.ai's usage API, using the session cookie from that login. WebKit is only used to read the cookie (at launch, after logging in, or after the session expires), never to load a page. If that fails, ClaudeBar tries the Anthropic OAuth usage API with the token Claude Code stores in your Keychain, and as a last resort loads claude.ai/settings/usage in a hidden web view (at most every 10 minutes).

**Credit balance:** there's no JSON endpoint for this, so it's still read from the platform.claude.com billing page in a hidden web view, but only every 30 minutes, and when you open the popover if it's more than 5 minutes old.

**Battery:** refreshes pause while your Mac is asleep, its display is off, the screen is locked, or you've switched users, and resume when you're back. Failed refreshes back off (1, 2, 5, then 10 minutes) instead of retrying every minute.

**Codex:** usage comes from ChatGPT's usage endpoint, using the sign-in Codex stores in `~/.codex/auth.json` (read-only — ClaudeBar never modifies it). If that token has expired, or Codex keeps its login in the Keychain instead of `auth.json`, ClaudeBar asks the Codex CLI's app server (`codex app-server`) for the limits, at most every 5 minutes; Codex renews the token itself. As a last resort it reads the most recent rate-limit snapshot from Codex's session logs in `~/.codex/sessions`.

**Codex sign-in:** Settings → Codex Account has Sign In / Reconnect and Sign Out. They run the Codex CLI's own ChatGPT login through its app server, so the login is stored wherever Codex normally keeps it (`~/.codex/auth.json`, or the macOS Keychain if `~/.codex/config.toml` sets `cli_auth_credentials_store = "keyring"`) and the Codex CLI and app share it. ClaudeBar finds the CLI in the usual install places (Homebrew, npm, nvm, the Codex app); if yours is elsewhere, choose it in Settings.

## Privacy

All data stays on your machine. No analytics, no telemetry. The app only makes outbound requests to:
- `claude.ai` — usage data
- `platform.claude.com` — credit balance
- `api.anthropic.com` — Claude usage (OAuth) and Admin API (if key configured)
- `chatgpt.com` — Codex usage (only if Codex display is enabled); the Codex CLI it runs also talks to `chatgpt.com` and `auth.openai.com`
- `api.github.com` / `github.com` — update checks and downloads

---

**Note:** Unofficial tool, not affiliated with or endorsed by Anthropic.
