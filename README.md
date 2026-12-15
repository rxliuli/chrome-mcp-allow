# ChromeMCPAllow

A lightweight macOS menu bar utility that automatically approves Google Chrome's **"Allow remote debugging?"** prompt based on which app initiated the connection to `127.0.0.1:9222`.

<p>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/prompt-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="docs/prompt-light.png">
    <img alt="ChromeMCPAllow confirmation panel" src="docs/prompt-light.png" width="540">
  </picture>
</p>

## Why

Chrome asks for manual confirmation whenever a new external client connects to its remote debugging port — and resets that approval roughly every day for tools like `chrome-devtools-mcp --autoConnect`. Chrome has no per-app allowlist, so ChromeMCPAllow inspects the connecting client's process ancestry and handles the prompt for you: known apps are approved silently, unknown ones show the panel above.

## Install

### Homebrew

```bash
brew install --cask rxliuli/tap/chrome-mcp-allow
```

### Download

Grab the latest notarized DMG from [Releases](https://github.com/rxliuli/chrome-mcp-allow/releases).

### Requirements

- macOS 13 (Ventura) or later
- Google Chrome with remote debugging enabled on `127.0.0.1:9222`
- Accessibility permission (**System Settings → Privacy & Security → Accessibility**)

## Features

- **Menu bar only** — native Swift + AppKit (`LSUIElement`), no Dock icon, minimal idle footprint
- **Per-app policy by process ancestry** — walks the connecting socket's parent chain (`sysctl` / `proc_pidpath`) and skips generic shells, runtimes, interpreters, and terminals so rules target the real initiating app
- **Low-overhead detection** — native Darwin `libproc` socket inspection (no `lsof` polling) paired with `AXObserver` (`kAXSheetCreatedNotification`), suspending timers completely when paused or Chrome is closed
- **Multilingual Chrome UI** — reads Chrome's installed `locale.pak` directly (verified across `en`, `zh_CN`, `ja`, `de`, `fr`, `ar`) with structural fallback
- **Non-blocking confirmation panel** — previews the exact rule **Always Allow** will save and displays the full ancestor chain with one-click copy
- **Menu bar controls** — allow-rule management, recent activity log, auto-reloading `policy.json`, decision log (`~/Library/Logs/ChromeMCPAllow.log` with rotation), Launch at Login, and pause/resume

## Policy

Rules are stored in `~/Library/Application Support/ChromeMCPAllow/policy.json` (override with `CHROME_MCP_ALLOW_POLICY`) and reload automatically on edit:

```json
{
  "version": 1,
  "rules": [
    {
      "kind": "executablePath",
      "value": "/Users/you/.local/bin/agy",
      "displayName": "agy",
      "decision": "allow",
      "createdAt": "2026-12-15T02:50:33Z"
    }
  ]
}
```

| Kind | Matches when |
| --- | --- |
| `executablePath` | A process in the client's ancestor chain has this executable path (symlinks resolved) |
| `processTitle` | A process in the chain has this `argv[0]` / `process.title` (e.g. `pi`) |
| `chainSignature` | SHA-256 of the ordered runtime-only chain matches (used when no app initiator exists) |

Deny and Allow Once never write to the policy file. Run the binary with `--identity <pid>` to inspect what rule the heuristic derives for any live process.

## Build & Test

Requires macOS 13+ and Xcode 27+.

```bash
# Unit tests
swift test

# Build Release app
xcodebuild -project ChromeMCPAllow.xcodeproj -scheme ChromeMCPAllow -configuration Release build

# Real end-to-end test against a live Chrome on 127.0.0.1:9222
./scripts/e2e.sh
```

## License

[GPL-3.0](LICENSE)
