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
- **Prompt watcher:** polls Google Chrome's Accessibility tree for the
  `Allow remote debugging?` sheet and presses **Allow** / **Cancel** inside it.
- **Client attribution:** diffs established client connections on `127.0.0.1:9222`
  (`lsof`) against a baseline to find the process that just connected, then walks
  its parent chain up to `launchd` and identifies the initiating app.
- **Saved allow rules:** matching connections are approved automatically; unknown
  connections raise a native alert with **Allow Once**, **Always Allow**, and **Deny**.
- **Menu bar controls:** status, allow-rule list with remove, open policy file,
  reload policy, pause/resume, quit.
- **Decision log:** every prompt, decision and AXPress attempt is appended to
  `~/Library/Logs/ChromeMCPAllow.log`.

## 🚀 Build & Install

Requires macOS 13+ and Xcode/Swift toolchain.

```bash
# Run from source (development)
swift run ChromeMCPAllow

# Build the app bundle (ad-hoc signed; set SIGN_ID for a Developer ID)
./scripts/build-app.sh
open build/ChromeMCPAllow.app
```

To install, copy `build/ChromeMCPAllow.app` to `/Applications` and launch it.

```bash
# Regenerate the app icon from Design/icon-source.png (824pt body on 1024 canvas, soft shadow)
swift Design/make-icon.swift Design/icon-source.png build/AppIcon.iconset
iconutil -c icns build/AppIcon.iconset -o Resources/AppIcon.icns
```
Then grant **Accessibility** permission (System Settings → Privacy & Security →
Accessibility) — required to read and drive Chrome's prompt. The app checks
permission every second and starts watching once it is granted; the menu bar
item has a **Grant Accessibility Permission…** action if you need to re-prompt.

## ⚙️ How to Use

Launch `ChromeMCPAllow`; a shield icon appears in the menu bar.

- **Watching Chrome for prompts:** prompts are attributed and handled automatically.
- **Unknown connection:** a dialog shows each requester's process chain (with full
  executable paths) and offers:
  - **Allow Once** — presses Allow for this prompt only; nothing is saved.
  - **Always Allow** — presses Allow and saves a rule to `policy.json`; matching
    connections are approved automatically from then on.
  - **Deny** — presses Cancel on Chrome's prompt; nothing is saved.
- **Paused:** no Accessibility or `lsof` polling happens; on resume the current connections
  become the baseline (and the same happens when Accessibility permission is missing or
  Chrome is not running).
- **Allow Rules (N):** each saved rule has a submenu with its kind/value and **Remove Rule**.
- **Open Policy File / Reload Policy:** edit `policy.json` by hand and reload.
- **Quit ChromeMCPAllow**.

## 📄 Policy File

Default location: `~/Library/Application Support/ChromeMCPAllow/policy.json`
(override: `CHROME_MCP_ALLOW_POLICY`).

```json
{
  "version": 1,
  "rules": [
    {
      "kind": "executablePath",
      "value": "/Users/rxliuli/.local/bin/agy",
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
(Deny is once-only). Rules are added when you choose **Always Allow**; you can also
author them by hand and press **Reload Policy**. An empty/unresolvable ancestry chain
never matches a rule and never produces one (no empty `chainSignature`).

To inspect what the production heuristic would derive for a process (used by the E2E
harness), run the built binary with `--identity <pid>`: it prints `kind`, `value`,
`initiator`, `chain_signature` and the resolved ancestry chain, without touching Chrome,
policy, or logs.

## 🧠 How It Works

1. **Prompt detection (Accessibility, structure-first):** every 300 ms the app inspects
   Google Chrome's (`com.google.Chrome`) windows for the prompt. It never walks the full
   window tree: it only reads each window's `AXSheets` attribute and direct `AXSheet`
   children, then scans inside that small sheet subtree (17 nodes on Chrome 159) for an
   `AXApplicationAlertDialog` group containing a heading, static texts and three `AXPress`
   buttons. Ghost copies of the alert outside the sheet and web-content siblings are ignored,
   so a large DOM cannot slow detection or exhaust a node budget (the small per-sheet budget
   is 512 nodes; hitting it is logged as `event=sheet_scan_truncated`).
   **Localization without Chromium sources:** Chrome's prompt is a native alert rendered in
   the browser's UI language. The app reads Chrome's installed
   `Google Chrome Framework.framework/Versions/<ver|Current>/Resources/<locale>.lproj/locale.pak`
   files directly (Chromium DataPack v5: header, u16→u32 resource table, sentinel, alias table,
   offset-bounded UTF-8 strings; aliases resolved, e.g. French/Russian/Italian/Vietnamese
   `Cancel`). Message IDs are not hardcoded: they are discovered at runtime by matching the
   English source strings (`Allow remote debugging?`, `Allow`, `Cancel`,
   `Turn off in settings`) in `en.lproj/locale.pak`. The active locale comes from Chrome's
   per-app `AppleLanguages` defaults (e.g. `zh-Hans-SG` → `zh_CN`) and is **self-calibrated**
   by matching the observed `AXSheet` title against the localized titles of all installed
   locale packs (so an unknown tag or changed mapping still resolves). Buttons are identified
   by the localized `Allow`/`Cancel` strings from the active pack; when the pack is missing or
   a label is unfamiliar, the app falls back to the fixed AX button order observed across all
   tested locales (including RTL Arabic): `[Turn off in settings, Cancel, Allow]`.
   The match source is logged on every prompt
   (`event=prompt_detected ... title="..." match=pak|title|structure locale=zh_CN allow_title="..." cancel_title="..."`);
   `match=pak` means structure + installed locale.pak strings matched, `match=title` means the
   English fallback title matched without locale data, `match=structure` means pure structural
   + button-order detection (unknown locale/pack unavailable). Observed sheet titles are also
   logged (`event=observed_sheets`, `event=unrecognized_sheet`) so localization problems are
   diagnosable instead of silent.
2. **Who connected:** `lsof -nP -Fpcn -iTCP:9222 -sTCP=ESTABLISHED` lists client-side
   rows (`local -> 127.0.0.1:9222`). Connections are keyed by `(pid, localPort)`; the process
   name is informational only. The tracker keeps a baseline of existing connections. Each
   tick checks the prompt first and lists connections afterwards, so a connection that caused
   a visible prompt is included in the snapshot. A connection is only promoted to the baseline
   after it has survived ~1.5 s without any prompt appearing (and never while a prompt is
   visible), so a connection observed one tick before the prompt shows up is still correctly
   attributed. If the prompt appears *after* the connection already settled (busy Chrome,
   queued prompt), connections promoted within the last ~5 s are attributed to it. When the
   prompt is dismissed, only the pre-existing baseline plus the requesters the decision applied
   to are promoted; a connection that appears after dismissal stays pending so its own prompt
   is still attributed. While a prompt is visible and no client has been attributed yet, a
   client connecting later is still attributed to that prompt. Requesters whose process has
   already exited (empty chain) are dropped and never raise an alert. If no new client can be
   identified, the app does nothing and logs it. No AX or `lsof` polling happens while paused,
   without Accessibility permission, or when Chrome is not running.
3. **Ancestry chain:** ppid comes from `sysctl(KERN_PROC_PID)`; the executable path
   from `proc_pidpath`; the process title (`argv[0]`) from `sysctl(KERN_PROCARGS2)`.
   Node rewrites its process title (`process.title`), which is how `pi` and
   `chrome-devtools-mcp` are distinguishable from a plain `node` binary.
4. **Initiator heuristic (used by "Always Allow"):** walk the chain from the client
   upwards and skip generic runtimes/wrappers/shells/interpreters/terminals: `node`, `npm`,
   `npx`, `yarn`, `pnpm`, `bun`, `deno`, `sh`, `bash`, `zsh`, `fish`, `dash`, `ksh`, `tcsh`,
   `env`, `login`, `launchd`, `chrome-devtools-mcp`, `Terminal`, `iTerm*`, and general-purpose
   interpreters `python*` (including versioned binaries), `ruby`, `perl`, `java`, `php`,
   `osascript`, `uv`, `uvx`, `pipx`.
   - The first remaining process is the initiator. A real binary yields an
     `executablePath` rule (e.g. `/Users/rxliuli/.local/bin/agy` for the `agy` chain).
     A runtime carrying its own process title yields a `processTitle` rule (e.g. `pi`
     for the `pi` chain: `chrome-devtools-mcp → node → … → pi → -zsh → login → iTermServer → iTerm2 → launchd`).
   - If the whole chain is runtimes only (e.g. a detached trigger:
     `chrome-devtools-mcp → node → launchd`, or a `python3` script), a `chainSignature` rule
     is saved: the SHA-256 of the ordered `executablePath|processTitle` pairs excluding
     launchd. It is stable for repeat connections from the same runtime chain, regardless of
     PIDs, and is much tighter than approving every `python3` process. An empty/unresolvable
     chain never yields a rule.
5. **Acting on the prompt (prompt identity):** each visible sheet gets a generation id
   (`PromptSnapshot.generation`) that changes whenever a different sheet element appears or
   after the prompt disappears. Decisions and retries carry the snapshot captured when the
   prompt was attributed; every press re-validates it (and the controller re-checks the sheet
   identity atomically before pressing). If the prompt closed in the meantime, the action is
   treated as dismissed; if a *different* prompt is visible, the action aborts and logs
   `event=stale_prompt_abort` without pressing it. A changed prompt also dismisses an open
   alert (`event=prompt_changed_before_decision`) and is re-evaluated from scratch.
   After `AXPress` on Allow/Cancel the app verifies that same prompt disappears, retries once,
   and then uses a safe fallback: first the sheet's own Cancel button via AX; only if Chrome
   still shows the prompt does it activate Chrome and post Escape — and only when
   `NSWorkspace.frontmostApplication` is really Google Chrome, so no keystroke can land in
   another app. Chrome sometimes reports `AXPress` success while the dialog stays on screen;
   the retry/verify step handles that.

## 🧪 Testing

```bash
# Unit tests (policy persistence/matching, identity heuristic, connection tracker,
# prompt tree traversal with fake AX trees, coordinator retry/escape, watcher flows)
swift test

# Real end-to-end tests against a live Chrome with remote debugging on 127.0.0.1:9222
./scripts/e2e.sh

# Multilingual real E2E: switches Chrome's per-app UI language (ja-JP, de-DE, fr-FR, ar-SA,
# en-US, and the current zh-Hans-SG), runs scripts/e2e.sh per language, then ALWAYS restores
# the original AppleLanguages array and relaunches Chrome
./scripts/e2e-locales.sh
```

`scripts/e2e.sh` builds the app bundle, compiles `scripts/e2e/ax-helper.swift`, and runs
the built app binary directly (so it inherits the shell's Accessibility trust) with
isolated `CHROME_MCP_ALLOW_POLICY` / `CHROME_MCP_ALLOW_LOG` paths. It drives real
Chrome prompts through `chrome-devtools-mcp --autoConnect`:

- **Scenario A (known chain auto-allow):** derives the expected rule with the app's own
  `--identity` CLI on a probe process whose chain shape matches the trigger
  (`chrome-devtools-mcp`-titled node → node → shell → … → `pi`), seeds that rule, then
  triggers a real connection. Asserts the prompt appears (independent AX check), the logged
  `chain_summary` has the derived initiator/signature/`matched_rule`, the logged ancestry
  chain contains the seeded identity, the app auto-approves with no alert, `list_pages`
  succeeds, prompt disappears and policy is unchanged.
- **Scenario B (unknown chain → alert):** empty policy and a detached trigger
  (double-fork + `setsid`, chain `chrome-devtools-mcp → node → launchd`).
  - **Deny:** alert visible via AX with all three buttons; Cancel is pressed; the
    prompt disappears; the MCP connection fails; policy stays empty.
  - **Allow Once:** Allow is pressed; the MCP connection succeeds; policy stays empty.
  - **Always Allow:** Allow is pressed; a `chainSignature` rule is persisted; a second
    detached connection is auto-approved with no alert and no manual action.
- **Cleanup checks:** no Chrome prompt left on screen (AX verified, Escape fallback if
  needed), no leftover test MCP clients, pre-existing connections on 9222 untouched.
  Logs are collected under `build/e2e/artifacts/` (override with `E2E_ART_DIR`). Exits
  non-zero on any failure.

`scripts/e2e-locales.sh` tests real localized prompts end-to-end. It snapshots Chrome's
per-app language list from `~/Library/Preferences/com.google.Chrome.plist` (`AppleLanguages`),
switches languages with the same command macOS System Settings uses:

```bash
defaults write com.google.Chrome AppleLanguages -array "ja-JP" en "en-US"
osascript -e 'tell application "Google Chrome" to quit'   # wait for process exit
open -a "Google Chrome"                                   # wait for process + 127.0.0.1:9222
```

For each language it runs the full `scripts/e2e.sh` (auto-allow + Deny/Allow Once/Always
Allow/repeat) against the live localized Chrome and verifies from the app logs that the
localized `AXSheet` title, localized Allow/Cancel button titles and `match=pak` +
`locale=<lproj>` were observed (per-language logs under `build/e2e-locales/<tag>/`).
A trap always restores the original `AppleLanguages` array and relaunches Chrome in its
original language, even on failure.

Real localized prompts observed with Chrome 159 (macOS per-app language → Chrome lproj):

| macOS tag | Chrome lproj | AXSheet title | Allow | Cancel |
| --- | --- | --- | --- | --- |
| `zh-Hans-SG` | `zh_CN` | `要允许远程调试吗？` | `允许` | `取消` |
| `ja-JP` | `ja` | `リモート デバッグを許可しますか？` | `許可する` | `キャンセル` |
| `de-DE` | `de` | `Remote-Fehlerbehebung zulassen?` | `Zulassen` | `Abbrechen` |
| `fr-FR` | `fr` | `Autoriser le débogage à distance ?` | `Autoriser` | `Annuler` (alias) |
| `ar-SA` | `ar` | `السماح بتصحيح الأخطاء عن بُعد؟` | `سماح` | `إلغاء` |
| `en-US` | `en` | `Allow remote debugging?` | `Allow` | `Cancel` |

## ⚠️ Caveats

- **Concurrent new connections:** requesters are attributed at the moment the prompt is
  first seen. If two unknown clients connect simultaneously, their chains are shown in one
  alert; any unknown chain triggers the alert. A connection that arrives while our alert is
  already open is not merged into that alert.
- **Localized Chrome UI:** localization reads Chrome's installed `locale.pak` files and is
  self-calibrating from the observed sheet title; structure + fixed button order remains the
  fallback if a pak is missing or a future locale changes wording. Real prompts were verified
  live for `zh_CN`, `ja`, `de`, `fr` (alias resolution), `ar` (RTL) and `en`. The fixed AX
  button order (`[other, Cancel, Allow]`) held for all tested locales including Arabic; a
  locale that changes both button labels and ordering without a matching pak would need the
  pak data. Unknown sheet titles/titles with unmatched buttons are logged.
- **Trust model / spoofing:** a rule matches anything in the ancestor chain that carries
  the saved executable path or process title. A process able to spoof a process title
  (e.g. node setting `process.title = "pi"`) or launch from the saved executable path can
  inherit that trust. Rules only control the local Chrome remote-debugging prompt; they do
  not grant code execution. Review rules before choosing **Always Allow**.
- **Chrome internals may change:** the detection relies on Chrome's AX sheet structure
  (`AXSheet` + `AXApplicationAlertDialog` + 3 AXPress buttons), the installed `locale.pak`
  DataPack layout/message strings, the remote debugging port (`9222`), and how new client
  connections appear in `lsof`. Chrome updates may change these; the decision log records
  what was observed (`event=prompt_detected ... match=...`, `event=observed_sheets`,
  `event=prompt_still_visible`, `event=press … result=not_found`) to help diagnose.
- **First AXPress occasionally ineffective:** Chrome sometimes returns success on
  `AXPress` without closing the dialog; the app waits ~1 s, retries once (verified to
  work in tests), then falls back to Escape. This adds ~1–1.5 s to those prompts.
- **Accessibility permission is per-app:** when running the built `.app` from Finder or
  login items, grant Accessibility to `ChromeMCPAllow.app` itself. Running the binary
  directly from a terminal inherits the terminal's trust, which the E2E harness uses.
- **Remote debugging must already be enabled in Chrome** (Chrome 159+ shows the prompt
  for each external connection on `127.0.0.1:9222`; `agy`/`pi`/`chrome-devtools-mcp` are
  the primary tested clients).
- **Process titles vs paths:** `pi` runs on Node and overwrites its process title, so the
  kernel exposes no `/Users/rxliuli/.pi/.../pi` executable path; its identity is the process
  title `pi`. `agy` is a Mach-O binary and resolves to its executable path. Chain signatures
  include executable paths, so upgrading Node changes the signature for runtime-only chains
  (re-approve after an upgrade).

## 📄 License

This project is licensed under the [MIT License](./LICENSE).
