# ChromeMCPAllow

Chrome MCP Allow — a native macOS menu bar utility that automatically answers Google Chrome's
**"Allow remote debugging?"** prompt based on which app (ancestor process chain)
initiated the connection to `127.0.0.1:9222`.

Chrome's remote debugging server asks for confirmation whenever a new external
client connects — which resets roughly every day for tools like `agy` and `pi`
that launch `chrome-devtools-mcp --autoConnect`. Chrome's setting is a single
global boolean with no per-app memory, so the policy lives in this app instead.

## ✨ Features

- **Native & lightweight:** Swift + AppKit, no Dock icon (`LSUIElement`), lives in the menu bar.
- **Custom app icon:** full-bleed square artwork masked to Apple's continuous squircle and packaged as a macOS icon (`Design/icon-source.png` → `Design/make-icon.swift` → `Resources/AppIcon.icns`).
- **Low-overhead prompt & connection watcher:** uses native Darwin `libproc` (two-tier fast path, zero `lsof` subprocesses) and `AXObserver` (`kAXSheetCreatedNotification`) for instant prompt detection with minimal idle CPU.
- **Multilingual Chrome UI support:** reads Chrome's installed `locale.pak` (DataPack v5) directly with zero-copy binary search and self-calibrates to Chrome's active UI language.
- **Saved allow rules & hot reload:** matching connections are approved automatically; unknown connections raise a non-blocking floating confirmation panel with **Deny**, **Allow Once**, and **Always Allow** (showing a preview of the rule to be saved and a scrollable ancestor chain). External edits to `policy.json` reload automatically.
- **Menu bar controls:** detailed status (Chrome running / port 9222 active / watching), allow-rule list with copy & remove, recent activity log, open policy/log files, Launch at Login, pause/resume, quit.
- **Decision log:** every prompt, decision and AXPress attempt is appended to `~/Library/Logs/ChromeMCPAllow.log` with automatic 5 MB rotation.

## 📦 Install

### Homebrew

```bash
brew install --cask rxliuli/tap/chrome-mcp-allow
```

### Download

Grab the latest notarized DMG from [Releases](https://github.com/rxliuli/chrome-mcp-allow/releases).

### First launch

Grant **Accessibility** permission (**System Settings → Privacy & Security → Accessibility**) — required to read and drive Chrome's prompt. The app checks permission automatically and starts watching once granted; the menu bar item also has a **Grant Accessibility Permission…** shortcut that opens System Settings directly.

## 🚀 Build from Source

Requires macOS 13+, Xcode, and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```bash
# Run unit tests (SwiftPM)
swift test

# Generate the Xcode project from project.yml and build a signed Release .app
xcodegen generate
xcodebuild -project ChromeMCPAllow.xcodeproj \
  -scheme ChromeMCPAllow \
  -configuration Release \
  -derivedDataPath build/DerivedData \
  CONFIGURATION_BUILD_DIR="$(pwd)/build" \
  build

open build/ChromeMCPAllow.app
```

To regenerate the app icon from `Design/icon-source.png`:

```bash
swift Design/make-icon.swift Design/icon-source.png build/AppIcon.iconset
iconutil -c icns build/AppIcon.iconset -o Resources/AppIcon.icns
```

## ⚙️ How to Use

Launch `ChromeMCPAllow`; a shield icon appears in the menu bar.

- **Watching Chrome (127.0.0.1:9222):** prompts are attributed and handled automatically.
- **Unknown connection:** a non-blocking floating panel shows the initiating app, previews the exact rule **Always Allow** will save, and displays the full process ancestor chain:
  - **Always Allow** — presses Allow and saves a rule to `policy.json`; matching connections are approved automatically from then on.
  - **Allow Once** — presses Allow for this prompt only; nothing is saved.
  - **Deny** (`Esc`) — presses Cancel on Chrome's prompt; nothing is saved.
- **Paused / Chrome closed / permission missing:** polling timer suspends completely (zero wakeups); on resume the current connections become the baseline.
- **Allow Rules (N):** each saved rule has a submenu with its kind, value, local timestamp, **Copy Value**, and **Remove Rule**.
- **Recent Activity:** inspect the last 10 handled decisions right from the menu bar.
- **Open Policy File (`⌘,`) / Open Log File (`⌘L`) / Reload Policy (`⌘R`):** edit `policy.json` by hand (changes auto-reload).
- **Launch at Login / Pause Watching (`⌘P`) / Quit (`⌘Q`)**.

## 📄 Policy File

Default location: `~/Library/Application Support/ChromeMCPAllow/policy.json`
(override: `CHROME_MCP_ALLOW_POLICY`).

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

Rule kinds:

| kind | matches when |
| --- | --- |
| `executablePath` | a process in the client's ancestor chain has this executable path (symlinks resolved) |
| `processTitle` | a process in the chain has this process title (`argv[0]`), e.g. `pi` |
| `chainSignature` | the SHA-256 digest of the ordered runtime-only chain matches |

Only rules with `"decision": "allow"` are written by the app and used for matching
(Deny is once-only). An empty/unresolvable ancestry chain never matches a rule and never produces one.

To inspect what the production heuristic would derive for a process (used by the E2E harness), run the binary with `--identity <pid>`: it prints `kind`, `value`, `initiator`, `chain_signature` and the resolved ancestry chain without touching Chrome, policy, or logs.

## 🧠 How It Works

1. **Prompt detection (Accessibility, structure-first + `AXObserver`):**
   An `AXObserver` listens for Chrome's `kAXSheetCreatedNotification` for immediate wakeups, backed by a lightweight polling fallback (which suspends completely when paused, untrusted, or Chrome is closed). Scans inspect `AXSheets` first and never descend into web content (per-sheet budget: 512 nodes). Localized prompt strings are read directly from Chrome's installed `locale.pak` (DataPack v5) via zero-copy binary search, with fixed AX button order `[Turn off in settings, Cancel, Allow]` as fallback.
2. **Client attribution (native `libproc`):**
   Inspects Chrome's listening/established sockets on port `9222` directly via Darwin `libproc` (~0.04 ms fast path), and only scans process socket tables when the set of established client ports changes (~0.8 ms, zero subprocesses). Connections are keyed by `(pid, localPort)` and tracked with settle + recent-promotion windows to handle busy/queued Chrome prompts cleanly.
3. **Ancestry chain & initiator heuristic:**
   Parent PIDs come from `sysctl(KERN_PROC_PID)`, canonical executable paths from `proc_pidpath`, and process titles (`argv[0]`) from `sysctl(KERN_PROCARGS2)`. Generic runtimes, shells, interpreters, terminals, and multiplexers (`node`, `npm`, `npx`, `pnpm`, `bun`, `deno`, `sh`/`bash`/`zsh`/`fish`, `python*`, `ruby`, `perl`, `java`, `php`, `uv`/`uvx`, `Terminal`, `iTerm2`, `Ghostty`, `WezTerm`, `Warp`, `Alacritty`, `kitty`, `tmux`, `screen`, `chrome-devtools-mcp`, `launchd`) are skipped so rules target the actual initiating app or fall back to a tight `chainSignature`.
4. **Prompt identity & verified pressing:**
   Each visible sheet gets a monotonic `generation` id re-validated atomically before pressing. After `AXPress`, the app verifies dismissal, retries once (handling Chromium's ~500 ms input activation protector), and falls back to AX Cancel or frontmost-guarded Escape if needed.

## 🧪 Testing

```bash
# Unit tests
swift test

# Real end-to-end tests against a live Chrome with remote debugging on 127.0.0.1:9222
./scripts/e2e.sh

# Multilingual real E2E (switches Chrome's per-app AppleLanguages across locales and restores)
./scripts/e2e-locales.sh
```

## 🚢 Release & Distribution

Releases are automated via `.github/workflows/release.yml` using shared actions (`rxliuli/version-check@v1`, `rxliuli/apple-release/dmg@v1`, and `rxliuli/apple-release/tap-update@v1`):

1. Bump `MARKETING_VERSION` in `project.yml` and push to `main`.
2. CI runs `swift test`, generates `ChromeMCPAllow.xcodeproj` via XcodeGen, archives a Universal (`arm64` + `x86_64`) Developer ID signed app, builds & notarizes `ChromeMCPAllow-macos.dmg`, creates the GitHub Release `v<version>`, and updates `rxliuli/homebrew-tap`.

## ⚠️ Caveats

- **Trust model / spoofing:** a rule matches any process in the ancestor chain carrying the saved executable path or process title. Rules only control Chrome's local remote-debugging prompt; review the initiator and chain before choosing **Always Allow**.
- **Remote debugging must already be enabled in Chrome** on `127.0.0.1:9222`.
- **Single-instance guard:** running a second copy against the same `policy.json` exits cleanly without duplicating the menu bar icon (E2E runs with isolated `CHROME_MCP_ALLOW_POLICY` coexist safely).

## 📄 License

This project is licensed under the [MIT License](./LICENSE).
