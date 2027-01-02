# ChromeMCPAllow

A lightweight macOS menu bar utility that automatically approves Google Chrome's **"Allow remote debugging?"** prompt across Chrome channels (Stable, Beta, Dev, Canary) based on which app initiated the connection to Chrome's local remote debugging port.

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
- Google Chrome (Stable, Beta, Dev, or Canary) with remote debugging enabled (`chrome://inspect/#remote-debugging` or `--remote-debugging-port`)
- Accessibility permission (**System Settings → Privacy & Security → Accessibility**)

## Features

- **Menu bar only** — native Swift + AppKit (`LSUIElement`), no Dock icon, minimal idle footprint
- **Per-app policy by process ancestry** — walks the connecting socket's parent chain (`sysctl` / `proc_pidpath`) and skips generic shells, runtimes, interpreters, and terminals so rules target the real initiating app
- **Low-overhead detection** — native Darwin `libproc` socket inspection (no `lsof` polling) with automatic `DevToolsActivePort` & dynamic port discovery across Chrome channels, paired with multi-PID `AXObserver` (`kAXSheetCreatedNotification`), suspending timers completely when paused or Chrome is closed
- **Multilingual Chrome UI** — reads Chrome's installed `locale.pak` directly (verified across `en`, `zh_CN`, `ja`, `de`, `fr`, `ar`) with structural fallback
- **Non-blocking confirmation panel** — pre-selects the auto-detected initiator, lets you click any eligible process in the ancestor chain to override which level **Always Allow** saves (with an inline warning for broad runtimes/shells/terminals), previews the exact rule in real time, and offers one-click copy of the full chain
- **Menu bar popover** — compact two-tab popover for allow rules (hover to remove with undo) and recent activity, plus auto-reloading `policy.json`, decision log (`~/Library/Logs/ChromeMCPAllow.log` with rotation), and Launch at Login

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

Deny and Allow Once never write to the policy file. In the confirmation panel, you can click any eligible process in the ancestor chain (excluding `launchd`) to override the auto-detected default — choosing a parent app saves its `executablePath`, while selecting a generic runtime, shell, or terminal shows a broad-rule warning. Run the binary with `--identity <pid>` to inspect what rule the heuristic derives for any live process.

## Security & Limitations

- **Local-only, zero network access:** ChromeMCPAllow never phones home, does not modify Chrome files or flags, and is Apple-notarized (Developer ID) with source code auditable in this repository.
- **Threat model:** Rules refine Chrome's single global confirmation into per-app ancestry checks shared across Chrome channels; unknown connections are still blocked behind the confirmation panel. Because `processTitle` (`argv[0]`) can be rewritten by any process running as your macOS user, this tool assumes a trusted local user session — it only automates Chrome's local loopback remote-debugging prompt and grants no additional privileges.
- **Platform & scope:** macOS 13+ only (uses Accessibility API and Darwin `libproc`). Prompt matching is structure-first with runtime `locale.pak` parsing so it avoids hardcoded UI strings, though future Chrome UI changes may still require updates.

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
