#!/bin/bash
# Multilingual real end-to-end test for ChromeMCPAllow.
#
# Switches Google Chrome's per-app UI language with
#   defaults write com.google.Chrome AppleLanguages -array "<tag>" en "en-US"
# (the same key System Settings → Language & Region → Applications → Google Chrome writes),
# quits and relaunches Chrome so it picks the language up, then runs the full real-Chrome E2E
# (scripts/e2e.sh) for each language and verifies the real AXSheet title + localized
# Allow/Cancel button titles from the app's logs.
#
# The original AppleLanguages array is snapshotted first and ALWAYS restored (trap on EXIT/INT/
# TERM), relaunching Chrome in its original language with remote debugging listening again.
#
# Usage: scripts/e2e-locales.sh
set -uo pipefail

cd "$(dirname "$0")/.."
ROOT_DIR="$(pwd)"
LOCALES_DIR="${ROOT_DIR}/build/e2e-locales"
E2E_SCRIPT="${ROOT_DIR}/scripts/e2e.sh"
AX_HELPER="${ROOT_DIR}/build/e2e/bin/ax-helper"
VERIFY_PY="${ROOT_DIR}/scripts/e2e/verify-locale-evidence.py"
ORIGINAL_JSON="${LOCALES_DIR}/original-AppleLanguages.json"
CHROME_PLIST="${HOME}/Library/Preferences/com.google.Chrome.plist"

# tag | expected Chrome lproj locale | real localized AXSheet title | Allow button | Cancel button
# Strings verified against Chrome 159's installed <locale>.lproj/locale.pak and live AXSheets.
# (The French title contains a NBSP before "?"; verification normalizes NBSP to a regular space.)
LANGUAGES=(
    "zh-Hans-SG|zh_CN|要允许远程调试吗？|允许|取消"
    "ja-JP|ja|リモート デバッグを許可しますか？|許可する|キャンセル"
    "de-DE|de|Remote-Fehlerbehebung zulassen?|Zulassen|Abbrechen"
    "fr-FR|fr|Autoriser le débogage à distance ?|Autoriser|Annuler"
    "ar-SA|ar|السماح بتصحيح الأخطاء عن بُعد؟|سماح|إلغاء"
    "en-US|en|Allow remote debugging?|Allow|Cancel"
)

ORIGINAL_EXISTS=0
ORIGINAL_ITEMS=()
RESTORED=0
PASS_COUNT=0
FAIL_COUNT=0
RESULT_LINES=()

# MARK: - Chrome process control

chrome_pids() { pgrep -f "/Google Chrome.app/Contents/MacOS/Google Chrome" 2>/dev/null || true; }
chrome_running() { [ -n "$(chrome_pids)" ]; }

wait_chrome_exit() { # up to 20s
    local i
    for i in $(seq 1 200); do
        chrome_running || return 0
        sleep 0.1
    done
    return 1
}

chrome_port_ready() {
    lsof -nP -iTCP:9222 -sTCP:LISTEN 2>/dev/null | grep -q "127.0.0.1:9222 (LISTEN)"
}

wait_chrome_ready() { # up to 40s: process running + remote debugging port listening
    local i
    for i in $(seq 1 400); do
        if chrome_running && chrome_port_ready; then return 0; fi
        sleep 0.1
    done
    return 1
}

quit_chrome() {
    if ! chrome_running; then return 0; fi
    osascript -e 'tell application "Google Chrome" to quit' >/dev/null 2>&1 || true
    if wait_chrome_exit; then return 0; fi
    echo "  [chrome] quit timed out after 20s; retrying AppleScript quit" >&2
    osascript -e 'tell application "Google Chrome" to quit' >/dev/null 2>&1 || true
    wait_chrome_exit
}

launch_chrome() {
    open -a "Google Chrome"
    if wait_chrome_ready; then return 0; fi
    echo "  [chrome] relaunch did not bring up 127.0.0.1:9222 within 40s" >&2
    return 1
}

# Switches Chrome's per-app language and relaunches it (quit → defaults write → open).
set_language() { # set_language <macOS language tag>
    local tag="$1"
    if ! quit_chrome; then
        echo "  [chrome] could not quit Chrome for ${tag}" >&2
        return 1
    fi
    defaults write com.google.Chrome AppleLanguages -array "$tag" en "en-US"
    if ! launch_chrome; then
        echo "  [chrome] could not relaunch Chrome for ${tag}" >&2
        return 1
    fi
    return 0
}

# MARK: - Original language snapshot / restore

snapshot_original_languages() {
    mkdir -p "$LOCALES_DIR"
    rm -f "$ORIGINAL_JSON"
    eval "$(python3 - "$CHROME_PLIST" "$ORIGINAL_JSON" <<'PY'
import json, plistlib, shlex, sys
plist_path, out_json = sys.argv[1], sys.argv[2]
try:
    with open(plist_path, 'rb') as f:
        pl = plistlib.load(f)
except Exception:
    pl = {}
arr = pl.get('AppleLanguages')
if isinstance(arr, list):
    with open(out_json, 'w') as f:
        json.dump(arr, f)
    print('ORIGINAL_EXISTS=1')
    for item in arr:
        print('ORIGINAL_ITEMS+=(%s)' % shlex.quote(str(item)))
else:
    print('ORIGINAL_EXISTS=0')
PY
)"
}

verify_language_restored() {
    python3 - "$CHROME_PLIST" "$ORIGINAL_JSON" <<'PY'
import json, os, plistlib, sys
plist_path, orig_json = sys.argv[1], sys.argv[2]
try:
    with open(plist_path, 'rb') as f:
        pl = plistlib.load(f)
except Exception:
    pl = {}
current = pl.get('AppleLanguages')
if os.path.exists(orig_json):
    with open(orig_json) as f:
        expected = json.load(f)
    sys.exit(0 if current == expected else 1)
sys.exit(0 if current is None else 1)
PY
}

restore_chrome_language() {
    [ "$RESTORED" -eq 1 ] && return 0
    RESTORED=1
    set +e
    echo
    echo "=== Restoring original Chrome language ==="
    quit_chrome
    if [ "$ORIGINAL_EXISTS" -eq 1 ]; then
        defaults write com.google.Chrome AppleLanguages -array "${ORIGINAL_ITEMS[@]}"
    else
        defaults delete com.google.Chrome AppleLanguages >/dev/null 2>&1 || true
    fi
    if launch_chrome; then
        echo "[restore] Chrome relaunched, 127.0.0.1:9222 listening"
    else
        echo "[restore] WARN: Chrome relaunch did not bring up 9222" >&2
    fi
    if verify_language_restored; then
        echo "[restore] AppleLanguages restored: $(defaults read com.google.Chrome AppleLanguages 2>/dev/null | tr '\n' ' ')"
    else
        echo "[restore] FAIL: AppleLanguages does not match original snapshot" >&2
    fi
    if [ -x "$AX_HELPER" ]; then
        local prompt_state
        prompt_state=$("$AX_HELPER" prompt-status 2>/dev/null || echo unknown)
        if [ "$prompt_state" = "prompt" ]; then
            echo "[restore] clearing leftover Chrome prompt"
            "$AX_HELPER" press-sheet Cancel >/dev/null 2>&1 || true
        fi
        echo "[restore] Chrome prompt status: $("$AX_HELPER" prompt-status 2>/dev/null || echo unknown)"
    fi
}

on_signal() {
    restore_chrome_language
    exit 130
}

# MARK: - Locale run

run_one_language() { # run_one_language <tag> <locale> <title> <allow> <cancel>
    local tag="$1" locale="$2" expected_title="$3" expected_allow="$4" expected_cancel="$5"
    local lang_dir="${LOCALES_DIR}/${tag}"
    mkdir -p "$lang_dir"
    echo
    echo "================ Language ${tag} (expected locale ${locale}) ================"

    if ! set_language "$tag"; then
        echo "  FAIL: could not switch Chrome to ${tag}"
        RESULT_LINES+=("${tag} | locale=${locale} | FAIL | switch failed")
        FAIL_COUNT=$((FAIL_COUNT + 1))
        return 1
    fi
    echo "  defaults AppleLanguages: $(defaults read com.google.Chrome AppleLanguages 2>/dev/null | tr '\n' ' ')"

    rm -rf "${lang_dir}/artifacts" "${lang_dir}/observed.txt"
    E2E_ART_DIR="${lang_dir}/artifacts" "$E2E_SCRIPT" >"${lang_dir}/e2e.log" 2>&1
    local e2e_rc=$?
    tail -n 6 "${lang_dir}/e2e.log" | sed 's/^/  [e2e] /'

    local verify_rc=1
    python3 "$VERIFY_PY" "$lang_dir" "$locale" "$expected_title" "$expected_allow" "$expected_cancel" 2>&1 | tee "${lang_dir}/verify.log" | sed 's/^/  [verify] /'
    verify_rc=${PIPESTATUS[0]}

    local status="PASS"
    if [ "$e2e_rc" -ne 0 ]; then
        status="FAIL"
        echo "  FAIL: e2e.sh exited ${e2e_rc}"
    fi
    if [ "$verify_rc" -ne 0 ]; then
        status="FAIL"
        echo "  FAIL: localized prompt evidence verification failed"
    fi

    local obs_locale="$locale" obs_title="?" obs_allow="?" obs_cancel="?" obs_match="?"
    if [ -s "${lang_dir}/observed.txt" ]; then
        local v_status
        IFS="$(printf '\t')" read -r v_status obs_locale obs_title obs_allow obs_cancel obs_match <"${lang_dir}/observed.txt"
    fi
    RESULT_LINES+=(
        "${tag} | locale=${obs_locale} | ${status} | title=${obs_title} | allow=${obs_allow} | cancel=${obs_cancel} | match=${obs_match}"
    )
    if [ "$status" = "PASS" ]; then
        PASS_COUNT=$((PASS_COUNT + 1))
        return 0
    fi
    FAIL_COUNT=$((FAIL_COUNT + 1))
    return 1
}

main() {
    echo "== ChromeMCPAllow multilingual E2E =="
    mkdir -p "$LOCALES_DIR"

    # Compile helper early if possible (e2e.sh also rebuilds it).
    if [ ! -x "$AX_HELPER" ]; then
        mkdir -p "$(dirname "$AX_HELPER")"
        swiftc -O "${ROOT_DIR}/scripts/e2e/ax-helper.swift" -o "$AX_HELPER" 2>/dev/null || true
    fi

    snapshot_original_languages
    echo "-- Original AppleLanguages: ${ORIGINAL_ITEMS[*]:-<unset>} (exists=${ORIGINAL_EXISTS})"
    trap restore_chrome_language EXIT
    trap on_signal INT TERM

    if [ -x "$AX_HELPER" ] && [ "$("$AX_HELPER" prompt-status 2>/dev/null)" = "prompt" ]; then
        echo "-- Clearing pre-existing Chrome prompt before tests"
        "$AX_HELPER" press-sheet Cancel >/dev/null 2>&1 || true
        sleep 0.4
    fi

    local spec
    for spec in "${LANGUAGES[@]}"; do
        IFS='|' read -r tag locale expected_title expected_allow expected_cancel <<<"$spec"
        run_one_language "$tag" "$locale" "$expected_title" "$expected_allow" "$expected_cancel" || true
    done

    # Explicit restore so the final verification runs against restored state.
    restore_chrome_language

    echo
    echo "=== Final checks after restoring original language ==="
    local final_ok=0
    if chrome_running && chrome_port_ready; then
        echo "  PASS: Chrome running with 127.0.0.1:9222 listening"
    else
        echo "  FAIL: Chrome not running or 9222 not listening"
        final_ok=1
    fi
    if verify_language_restored; then
        echo "  PASS: AppleLanguages restored to original (${ORIGINAL_ITEMS[*]:-unset})"
    else
        echo "  FAIL: AppleLanguages not restored"
        final_ok=1
    fi
    if [ -x "$AX_HELPER" ]; then
        local prompt_state
        prompt_state=$("$AX_HELPER" prompt-status 2>/dev/null || echo unknown)
        if [ "$prompt_state" = "none" ]; then
            echo "  PASS: no Chrome prompt on screen"
        else
            echo "  FAIL: Chrome prompt status is ${prompt_state}"
            final_ok=1
        fi
    fi
    local leftover
    leftover=$(pgrep -fl "Chrome MCP Allow|ChromeMCPAllow|identity-probe|trigger-mcp-connect|spawn-trigger" 2>/dev/null | head -5 || true)
    if [ -z "$leftover" ]; then
        echo "  PASS: no leftover test processes"
    else
        echo "  FAIL: leftover test processes: ${leftover}"
        final_ok=1
    fi

    echo
    echo "=== Locale E2E Summary ==="
    local line
    for line in "${RESULT_LINES[@]}"; do
        echo "  ${line}"
    done
    echo "Languages passed: ${PASS_COUNT}, failed: ${FAIL_COUNT}"
    echo "Artifacts: ${LOCALES_DIR}"
    if [ "$FAIL_COUNT" -gt 0 ] || [ "$final_ok" -ne 0 ]; then
        echo "RESULT: FAIL"
        exit 1
    fi
    echo "RESULT: PASS"
    exit 0
}

main "$@"
