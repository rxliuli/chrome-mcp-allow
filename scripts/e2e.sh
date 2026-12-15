#!/bin/bash
# Real end-to-end test for ChromeMCPAllow against a live Google Chrome with remote debugging
# on 127.0.0.1:9222. Uses isolated policy/log paths and drives real Chrome prompts.
#
# Usage: scripts/e2e.sh
set -uo pipefail

cd "$(dirname "$0")/.."
ROOT_DIR="$(pwd)"
E2E_DIR="${ROOT_DIR}/build/e2e"
ART_DIR="${E2E_ART_DIR:-${E2E_DIR}/artifacts}"
BIN_DIR="${E2E_DIR}/bin"
APP_BUNDLE="${ROOT_DIR}/build/ChromeMCPAllow.app"
APP_BIN="${APP_BUNDLE}/Contents/MacOS/ChromeMCPAllow"
AX_HELPER="${BIN_DIR}/ax-helper"
TRIGGER_JS="${ROOT_DIR}/scripts/e2e/trigger-mcp-connect.mjs"
IDENTITY_PROBE_JS="${ROOT_DIR}/scripts/e2e/identity-probe.mjs"
SPAWN_PY="${ROOT_DIR}/scripts/e2e/spawn-trigger.py"

APP_PID=""
PASS_COUNT=0
FAIL_COUNT=0
FAILURES=()
INITIAL_CLIENT_PIDS=""
CLEANED_UP=0

# MARK: - Generic helpers

wait_for() { # wait_for <timeout_seconds> <description> <command...>
    local timeout="$1" desc="$2"
    shift 2
    local deadline=$(($(date +%s) + timeout))
    while true; do
        if "$@" >/dev/null 2>&1; then return 0; fi
        if [ "$(date +%s)" -ge "$deadline" ]; then
            echo "  [wait] TIMEOUT (${timeout}s): ${desc}" >&2
            return 1
        fi
        sleep 0.05
    done
}

check() { # check <description> <command...>
    local desc="$1"
    shift
    if "$@"; then
        echo "  PASS: ${desc}"
        PASS_COUNT=$((PASS_COUNT + 1))
        return 0
    fi
    echo "  FAIL: ${desc}"
    FAIL_COUNT=$((FAIL_COUNT + 1))
    FAILURES+=("${desc}")
    return 1
}

log_has() { grep -qF -- "$2" "$1" 2>/dev/null; }
log_not_has() { ! grep -qF -- "$2" "$1" 2>/dev/null; }
log_after_has() { tail -n +"$(($2 + 1))" "$1" 2>/dev/null | grep -qF -- "$3"; }
log_after_not_has() { ! tail -n +"$(($2 + 1))" "$1" 2>/dev/null | grep -qF -- "$3"; }
log_after_has_regex() { tail -n +"$(($2 + 1))" "$1" 2>/dev/null | grep -qE -- "$3"; }
log_after_not_has_regex() { ! tail -n +"$(($2 + 1))" "$1" 2>/dev/null | grep -qE -- "$3"; }
log_offset() { wc -l <"$1" 2>/dev/null | tr -d ' '; }
log_after_chain_title_is() { # <log> <offset> <exact process title>
    tail -n +"$(($2 + 1))" "$1" 2>/dev/null | awk -v want="$3" '
        / chain pid=/ { n = split($0, parts, " title="); if (n >= 2 && parts[n] == want) found = 1 }
        END { exit found ? 0 : 1 }'
}
log_after_chain_exe_contains() { # <log> <offset> <exact executable path>
    tail -n +"$(($2 + 1))" "$1" 2>/dev/null | awk -v want="exe=$3 " '
        / chain pid=/ { if (index($0, want) > 0) found = 1 }
        END { exit found ? 0 : 1 }'
}

json_ok() { python3 -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1])).get("ok") is True else 1)' "$1" 2>/dev/null; }
json_failed() { python3 -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1])).get("ok") is False else 1)' "$1" 2>/dev/null; }

policy_rule_count() { python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("rules", [])))' "$1" 2>/dev/null; }
policy_has_rule_count() { [ "$(policy_rule_count "$1")" = "$2" ]; }
policy_has_allow_rule_kind() {
    python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); ok=any(r.get("kind")==sys.argv[2] and r.get("decision")=="allow" for r in d.get("rules", [])); sys.exit(0 if ok else 1)' "$1" "$2" 2>/dev/null
}

prompt_visible() { [ "$("$AX_HELPER" prompt-status 2>/dev/null)" = "prompt" ]; }
prompt_gone() { [ "$("$AX_HELPER" prompt-status 2>/dev/null)" = "none" ]; }
alert_present() { "$AX_HELPER" alert-status "$APP_PID" 2>/dev/null | grep -q '^alert:'; }
alert_absent() { [ "$("$AX_HELPER" alert-status "$APP_PID" 2>/dev/null)" = "none" ]; }

current_client_pids() {
    lsof -nP -Fpcn -iTCP:9222 -sTCP:ESTABLISHED 2>/dev/null | awk '
        /^p/ { pid = substr($0, 2) }
        /^n/ && /->127\.0\.0\.1:9222$/ { print pid }
    ' | sort -u | tr '\n' ' '
}

# MARK: - Process / app control

pgid_alive() {
    ps -axo pgid= 2>/dev/null | awk -v g="$1" '$1 == g { found = 1 } END { exit found ? 0 : 1 }'
}
pgid_gone() { ! pgid_alive "$1"; }

kill_pgid() {
    local pgrp="$1"
    [ -n "$pgrp" ] || return 0
    if pgid_alive "$pgrp"; then
        kill -TERM -- "-${pgrp}" 2>/dev/null || kill -TERM "${pgrp}" 2>/dev/null || true
        sleep 0.1
    fi
    if pgid_alive "$pgrp"; then
        kill -KILL -- "-${pgrp}" 2>/dev/null || kill -KILL "${pgrp}" 2>/dev/null || true
    fi
}

wait_pgid_gone_and_kill() {
    local pgrp="$1"
    [ -n "$pgrp" ] || return 0
    if wait_for 8 "trigger process group ${pgrp} exited" pgid_gone "$pgrp"; then return 0; fi
    echo "  [cleanup] killing lingering trigger process group ${pgrp}"
    kill_pgid "$pgrp"
    wait_for 3 "trigger process group ${pgrp} killed" pgid_gone "$pgrp" || true
}

start_app() { # start_app <policy> <applog> <stdoutlog>
    local policy="$1" applog="$2" stdoutlog="$3"
    CHROME_MCP_ALLOW_POLICY="$policy" CHROME_MCP_ALLOW_LOG="$applog" \
        "$APP_BIN" >"$stdoutlog" 2>&1 &
    APP_PID=$!
    if ! wait_for 10 "app watcher started (pid ${APP_PID})" log_has "$applog" "event=watcher_started"; then
        echo "--- app stdout:" >&2
        cat "$stdoutlog" 2>/dev/null >&2 || true
        echo "--- app log:" >&2
        cat "$applog" 2>/dev/null >&2 || true
        return 1
    fi
    if ! wait_for 10 "app status watching" log_has "$applog" "event=status status=watching"; then
        echo "--- app log:" >&2
        cat "$applog" 2>/dev/null >&2 || true
        return 1
    fi
    return 0
}

stop_app() {
    if [ -n "${APP_PID:-}" ]; then
        if kill -0 "$APP_PID" 2>/dev/null; then
            kill "$APP_PID" 2>/dev/null || true
        fi
        local i
        for i in $(seq 1 40); do
            kill -0 "$APP_PID" 2>/dev/null || break
            sleep 0.05
        done
        kill -9 "$APP_PID" 2>/dev/null || true
        wait "$APP_PID" 2>/dev/null || true
        APP_PID=""
    fi
}

write_policy() { # write_policy <file> [kind value displayName]
    python3 - "$@" <<'PY'
import json, sys
path = sys.argv[1]
rules = []
if len(sys.argv) >= 5:
    kind, value, display = sys.argv[2], sys.argv[3], sys.argv[4]
    rules.append({
        "kind": kind,
        "value": value,
        "displayName": display,
        "decision": "allow",
        "createdAt": "2026-01-01T00:00:00Z",
    })
with open(path, "w") as f:
    json.dump({"version": 1, "rules": rules}, f, indent=2)
    f.write("\n")
PY
}

# MARK: - Trigger helpers

SPAWNED_TRIGGER_PID=""
SPAWNED_TRIGGER_PGRP=""
SPAWNED_RESULT_FILE=""

spawn_trigger() { # spawn_trigger <session|detach> <name> <timeoutMs> [scriptPath]
    local mode="$1" name="$2" timeout_ms="$3" script="${4:-$TRIGGER_JS}"
    local result="${ART_DIR}/result-${name}.json"
    local pidfile="${ART_DIR}/trigger-${name}.pid"
    local logfile="${ART_DIR}/trigger-${name}.log"
    rm -f "$result" "$pidfile" "$logfile"
    # Background the launcher: in session mode it execs node in place (so bash would otherwise
    # wait for the whole MCP session), in detach mode it exits immediately after the double fork.
    python3 "$SPAWN_PY" "$mode" "$script" "$result" "$pidfile" "$logfile" "$timeout_ms" &
    local tries=0
    while [ ! -s "$pidfile" ]; do
        sleep 0.02
        tries=$((tries + 1))
        if [ "$tries" -gt 300 ]; then
            echo "  [trigger] pidfile not written for ${name}" >&2
            break
        fi
    done
    SPAWNED_TRIGGER_PID=""
    SPAWNED_TRIGGER_PGRP=""
    if [ -s "$pidfile" ]; then
        read -r SPAWNED_TRIGGER_PID SPAWNED_TRIGGER_PGRP <"$pidfile"
        echo "${SPAWNED_TRIGGER_PGRP}" >>"${ART_DIR}/trigger-pgids.txt"
    fi
    SPAWNED_RESULT_FILE="$result"
}

press_alert_expect() { # press_alert_expect <label> <title>
    local label="$1" title="$2" out
    out=$("$AX_HELPER" press-alert "$APP_PID" "$title" 2>&1)
    local rc=$?
    echo "  AX: ${out}"
    if [ "$rc" -ne 0 ]; then
        echo "  FAIL: ${label} press alert '${title}' (exit ${rc})"
        FAIL_COUNT=$((FAIL_COUNT + 1))
        FAILURES+=("${label} press alert ${title}")
        return 1
    fi
    check "${label} pressed alert button '${title}'" grep -qF "pressed ${title} err=0" <<<"$out"
}

# Derives the expected identity rule with the app's own production code (`--identity`) on a
# probe process whose chain shape matches the session-mode trigger:
#   node(title chrome-devtools-mcp) → node → bash(e2e.sh) → … → launchd
# No connection is made to Chrome, so no prompt is triggered by the probe.
DERIVED_KIND=""
DERIVED_VALUE=""
DERIVED_INITIATOR=""
DERIVED_SIGNATURE=""
derive_trigger_identity() {
    spawn_trigger session "probe" 30000 "$IDENTITY_PROBE_JS"
    local probe_pgrp="$SPAWNED_TRIGGER_PGRP"
    if ! wait_for 5 "identity probe child pid" grep -q "^PROBE_CHILD_PID=" "${ART_DIR}/trigger-probe.log"; then
        echo "  [identity] probe did not report a child pid" >&2
        cat "${ART_DIR}/trigger-probe.log" >&2 2>/dev/null || true
        kill_pgid "$probe_pgrp"
        return 1
    fi
    local child_pid
    child_pid=$(sed -n 's/^PROBE_CHILD_PID=//p' "${ART_DIR}/trigger-probe.log" | head -1 | tr -d '[:space:]')
    local out rc
    out=$("$APP_BIN" --identity "$child_pid" 2>&1)
    rc=$?
    # The probe idles until killed; stop it now that the identity has been read.
    kill_pgid "$probe_pgrp"
    wait_for 3 "identity probe exited" pgid_gone "$probe_pgrp" || true
    echo "  --identity ${child_pid} (exit ${rc}):"
    printf '%s\n' "$out" | sed 's/^/    /'
    if [ "$rc" -ne 0 ]; then return 1; fi
    DERIVED_KIND=$(printf '%s\n' "$out" | sed -n 's/^kind=//p' | head -1)
    DERIVED_VALUE=$(printf '%s\n' "$out" | sed -n 's/^value=//p' | head -1)
    DERIVED_INITIATOR=$(printf '%s\n' "$out" | sed -n 's/^initiator=//p' | head -1)
    DERIVED_SIGNATURE=$(printf '%s\n' "$out" | sed -n 's/^chain_signature=//p' | head -1)
    [ -n "$DERIVED_KIND" ] && [ -n "$DERIVED_VALUE" ] && [ -n "$DERIVED_INITIATOR" ] && [ -n "$DERIVED_SIGNATURE" ]
}

# MARK: - Scenarios

run_scenario_a() {
    echo
    echo "=== Scenario A: known chain auto-allow ==="
    local policy="${ART_DIR}/policy-A.json"
    local applog="${ART_DIR}/app-A.log"
    local stdoutlog="${ART_DIR}/app-A.stdout.log"

    if ! derive_trigger_identity; then
        check "A derive expected identity via app --identity" false
        return
    fi
    local kind="$DERIVED_KIND" value="$DERIVED_VALUE" initiator="$DERIVED_INITIATOR" signature="$DERIVED_SIGNATURE"
    echo "  Expected rule from production identity heuristic: kind=${kind} value=${value} initiator=${initiator}"
    check "A --identity derived a non-empty kind/value" test -n "$kind" -a -n "$value"

    write_policy "$policy" "$kind" "$value" "${value##*/}"
    local policy_hash
    policy_hash=$(shasum -a 256 "$policy" | awk '{print $1}')

    if ! start_app "$policy" "$applog" "$stdoutlog"; then
        check "A app starts" false
        return
    fi

    local a_lines
    a_lines=$(log_offset "$applog")
    spawn_trigger session "A" 15000
    local pgrp="$SPAWNED_TRIGGER_PGRP" result="$SPAWNED_RESULT_FILE"

    # Observe Chrome's prompt directly via AX while the app auto-approves it (the app polls
    # every 300ms, so this may or may not catch the prompt before it disappears).
    local observed_prompt=0
    local deadline=$(($(date +%s) + 10))
    while [ "$(date +%s)" -le "$deadline" ]; do
        if [ "$("$AX_HELPER" prompt-status 2>/dev/null)" = "prompt" ]; then
            observed_prompt=1
            break
        fi
        if [ -s "$result" ]; then break; fi
        sleep 0.02
    done
    echo "  Direct AX prompt observation while connecting: $([ "$observed_prompt" -eq 1 ] && echo yes || echo 'missed (auto-approved before sample)')"

    check "A trigger result file written" wait_for 16 "result-A.json" test -s "$result"
    check "A MCP trigger connected and list_pages succeeded" json_ok "$result"
    check "A Chrome prompt detected via AX (app log)" wait_for 4 "prompt_detected (A)" log_after_has "$applog" "$a_lines" "event=prompt_detected"
    check "A prompt identity/generation and match kind logged" log_after_has_regex "$applog" "$a_lines" 'event=prompt_detected chrome_pid=[0-9]+ title="[^"]+" generation=[0-9]+ match=(pak|title|structure) locale=[A-Za-z0-9_]+ allow_title="[^"]+" cancel_title="[^"]+"'
    check "A observed AXSheet titles logged for diagnosis" log_after_has_regex "$applog" "$a_lines" 'event=observed_sheets titles="[^"]+"'
    check "A new client attributed to connection" log_after_has "$applog" "$a_lines" "event=new_clients"
    check "A auto-approved without user action (auto_allow)" log_after_has "$applog" "$a_lines" "event=auto_allow"
    check "A auto_allow matched the rule derived by --identity" log_after_has "$applog" "$a_lines" "rules=${kind}:${value}"
    check "A chain_summary reports derived initiator" log_after_has "$applog" "$a_lines" "initiator=${initiator} "
    check "A chain_summary reports matched_rule from identity" log_after_has "$applog" "$a_lines" "matched_rule=${kind}:${value}"
    check "A chain_summary signature matches identity probe signature" log_after_has "$applog" "$a_lines" "signature=${signature:0:16}"
    if [ "$kind" = "executablePath" ]; then
        check "A logged ancestry chain contains the derived executable path" log_after_chain_exe_contains "$applog" "$a_lines" "$value"
    else
        check "A logged ancestry chain contains the derived process title" log_after_chain_title_is "$applog" "$a_lines" "$value"
    fi
    check "A no alert shown" log_after_not_has "$applog" "$a_lines" "event=alert_shown"
    check "A no alert requested" log_after_not_has "$applog" "$a_lines" "event=alert_requested"
    check "A AXPress Allow succeeded" log_after_has "$applog" "$a_lines" "event=press action=allow attempt=1 result=pressed"
    check "A prompt dismissed after AXPress" log_after_has "$applog" "$a_lines" "event=prompt_dismissed action=allow"
    check "A Chrome prompt gone via AX" wait_for 4 "prompt gone (A)" prompt_gone
    check "A policy file unchanged" test "$(shasum -a 256 "$policy" | awk '{print $1}')" = "$policy_hash"

    wait_pgid_gone_and_kill "$pgrp"
    stop_app
}

run_scenario_b() {
    echo
    echo "=== Scenario B: unknown chain → alert decisions ==="
    local policy="${ART_DIR}/policy-B.json"
    local applog="${ART_DIR}/app-B.log"
    local stdoutlog="${ART_DIR}/app-B.stdout.log"
    write_policy "$policy"
    local initial_hash
    initial_hash=$(shasum -a 256 "$policy" | awk '{print $1}')

    if ! start_app "$policy" "$applog" "$stdoutlog"; then
        check "B app starts" false
        return
    fi

    # ---- B1: Deny ----
    echo "  --- B1: Deny ---"
    local b1_lines
    b1_lines=$(log_offset "$applog")
    spawn_trigger detach "B1" 8000
    local pgrp_b1="$SPAWNED_TRIGGER_PGRP" result_b1="$SPAWNED_RESULT_FILE"
    check "B1 Chrome prompt visible via AX" wait_for 10 "prompt visible (B1)" prompt_visible
    check "B1 app NSAlert visible via AX" wait_for 10 "alert visible (B1)" alert_present
    local buttons_b1
    buttons_b1=$("$AX_HELPER" alert-status "$APP_PID" 2>/dev/null || true)
    echo "  AX alert buttons: ${buttons_b1}"
    check "B1 alert offers Allow Once / Always Allow / Deny" test "$buttons_b1" = "alert:Allow Once,Always Allow,Deny"
    check "B1 prompt detected with generation in this step" wait_for 4 "prompt_detected (B1)" log_after_has "$applog" "$b1_lines" "event=prompt_detected"
    check "B1 alert logged" wait_for 4 "alert_shown (B1)" log_after_has "$applog" "$b1_lines" "event=alert_shown"
    press_alert_expect "B1" "Deny"
    check "B1 decision_deny logged" wait_for 4 "decision_deny" log_after_has "$applog" "$b1_lines" "event=decision_deny"
    check "B1 AXPress Cancel succeeded" wait_for 4 "press cancel (B1)" log_after_has "$applog" "$b1_lines" "event=press action=cancel attempt=1 result=pressed"
    check "B1 prompt dismissed" wait_for 4 "prompt_dismissed (B1)" log_after_has "$applog" "$b1_lines" "event=prompt_dismissed action=cancel"
    check "B1 Chrome prompt gone via AX" wait_for 4 "prompt gone (B1)" prompt_gone
    check "B1 trigger result file written" wait_for 12 "result-B1.json" test -s "$result_b1"
    check "B1 trigger failed as expected" json_failed "$result_b1"
    echo "  B1 trigger result: $(tr -d '\n' <"$result_b1" | cut -c1-160)"
    check "B1 policy file unchanged" test "$(shasum -a 256 "$policy" | awk '{print $1}')" = "$initial_hash"
    check "B1 policy has 0 rules" policy_has_rule_count "$policy" 0
    wait_pgid_gone_and_kill "$pgrp_b1"

    # ---- B2: Allow Once ----
    echo "  --- B2: Allow Once ---"
    local b2_lines
    b2_lines=$(log_offset "$applog")
    spawn_trigger detach "B2" 10000
    local pgrp_b2="$SPAWNED_TRIGGER_PGRP" result_b2="$SPAWNED_RESULT_FILE"
    check "B2 Chrome prompt visible via AX" wait_for 10 "prompt visible (B2)" prompt_visible
    check "B2 app NSAlert visible via AX" wait_for 10 "alert visible (B2)" alert_present
    press_alert_expect "B2" "Allow Once"
    check "B2 decision_allow_once logged" wait_for 4 "decision_allow_once" log_after_has "$applog" "$b2_lines" "event=decision_allow_once"
    check "B2 AXPress Allow succeeded" wait_for 4 "press allow (B2)" log_after_has "$applog" "$b2_lines" "event=press action=allow attempt=1 result=pressed"
    check "B2 prompt dismissed" wait_for 4 "prompt_dismissed (B2)" log_after_has "$applog" "$b2_lines" "event=prompt_dismissed action=allow"
    check "B2 Chrome prompt gone via AX" wait_for 4 "prompt gone (B2)" prompt_gone
    check "B2 trigger result file written" wait_for 12 "result-B2.json" test -s "$result_b2"
    check "B2 trigger succeeded" json_ok "$result_b2"
    check "B2 policy file unchanged" test "$(shasum -a 256 "$policy" | awk '{print $1}')" = "$initial_hash"
    check "B2 policy has 0 rules" policy_has_rule_count "$policy" 0
    wait_pgid_gone_and_kill "$pgrp_b2"

    # ---- B3: Always Allow ----
    echo "  --- B3: Always Allow ---"
    local b3_lines
    b3_lines=$(log_offset "$applog")
    spawn_trigger detach "B3" 10000
    local pgrp_b3="$SPAWNED_TRIGGER_PGRP" result_b3="$SPAWNED_RESULT_FILE"
    check "B3 Chrome prompt visible via AX" wait_for 10 "prompt visible (B3)" prompt_visible
    check "B3 app NSAlert visible via AX" wait_for 10 "alert visible (B3)" alert_present
    press_alert_expect "B3" "Always Allow"
    check "B3 decision_always_allow logged" wait_for 4 "decision_always_allow" log_after_has "$applog" "$b3_lines" "event=decision_always_allow"
    check "B3 AXPress Allow succeeded" wait_for 4 "press allow (B3)" log_after_has "$applog" "$b3_lines" "event=press action=allow attempt=1 result=pressed"
    check "B3 prompt dismissed" wait_for 4 "prompt_dismissed (B3)" log_after_has "$applog" "$b3_lines" "event=prompt_dismissed action=allow"
    check "B3 Chrome prompt gone via AX" wait_for 4 "prompt gone (B3)" prompt_gone
    check "B3 trigger result file written" wait_for 12 "result-B3.json" test -s "$result_b3"
    check "B3 trigger succeeded" json_ok "$result_b3"
    check "B3 policy now has 1 rule" wait_for 4 "policy 1 rule" policy_has_rule_count "$policy" 1
    check "B3 saved rule is chainSignature with decision allow" policy_has_allow_rule_kind "$policy" chainSignature
    echo "  B3 policy: $(tr -d '\n' <"$policy" | cut -c1-260)"
    wait_pgid_gone_and_kill "$pgrp_b3"

    # ---- B4: second connection from the saved chain is auto-approved, no alert ----
    echo "  --- B4: repeat connection auto-approved ---"
    local b4_lines
    b4_lines=$(log_offset "$applog")
    spawn_trigger detach "B4" 10000
    local pgrp_b4="$SPAWNED_TRIGGER_PGRP" result_b4="$SPAWNED_RESULT_FILE"
    check "B4 trigger result file written" wait_for 12 "result-B4.json" test -s "$result_b4"
    check "B4 trigger succeeded with no manual action" json_ok "$result_b4"
    check "B4 auto_allow logged" log_after_has "$applog" "$b4_lines" "event=auto_allow"
    check "B4 no alert shown for repeat connection" log_after_not_has "$applog" "$b4_lines" "event=alert_shown"
    check "B4 no alert requested for repeat connection" log_after_not_has "$applog" "$b4_lines" "event=alert_requested"
    check "B4 prompt dismissed via AXPress Allow" log_after_has "$applog" "$b4_lines" "event=prompt_dismissed action=allow"
    check "B4 Chrome prompt gone via AX" wait_for 4 "prompt gone (B4)" prompt_gone
    check "B4 app has no alert on screen" alert_absent
    check "B4 policy still has 1 rule" policy_has_rule_count "$policy" 1
    wait_pgid_gone_and_kill "$pgrp_b4"

    stop_app
}

# MARK: - Cleanup

clear_chrome_prompt() {
    if [ ! -x "$AX_HELPER" ]; then return 0; fi
    [ "$("$AX_HELPER" prompt-status 2>/dev/null)" = "prompt" ] || return 0
    echo "[cleanup] Chrome prompt still visible; pressing Cancel via AX"
    "$AX_HELPER" press-sheet Cancel >/dev/null 2>&1 || true
    sleep 0.4
    if [ "$("$AX_HELPER" prompt-status 2>/dev/null)" = "prompt" ]; then
        echo "[cleanup] AXPress did not clear prompt; sending Escape to Chrome via osascript"
        osascript -e 'tell application "Google Chrome" to activate' -e 'tell application "System Events" to key code 53' >/dev/null 2>&1 || true
        sleep 0.4
    fi
}

cleanup() {
    [ "$CLEANED_UP" -eq 1 ] && return 0
    CLEANED_UP=1
    set +e
    stop_app
    if [ -f "${ART_DIR}/trigger-pgids.txt" ]; then
        local pgrp
        while read -r pgrp; do
            [ -n "$pgrp" ] || continue
            kill_pgid "$pgrp"
        done <"${ART_DIR}/trigger-pgids.txt"
    fi
    clear_chrome_prompt
    local final_prompt
    final_prompt=$("$AX_HELPER" prompt-status 2>/dev/null || echo "unknown")
    echo "[cleanup] final Chrome prompt status: ${final_prompt}"
}
trap cleanup EXIT

no_leftover_clients() {
    local cur p
    cur=$(current_client_pids)
    for p in $cur; do
        case " ${INITIAL_CLIENT_PIDS:-} " in
        *" ${p} "*) ;;
        *) return 1 ;;
        esac
    done
    return 0
}

initial_clients_intact() {
    local cur p
    cur=" $(current_client_pids) "
    for p in ${INITIAL_CLIENT_PIDS:-}; do
        case "$cur" in
        *" ${p} "*) ;;
        *) return 1 ;;
        esac
        kill -0 "$p" 2>/dev/null || return 1
    done
    return 0
}

# MARK: - Main

main() {
    echo "== ChromeMCPAllow real E2E =="
    mkdir -p "$BIN_DIR" "$ART_DIR"
    rm -rf "${ART_DIR:?}"/*
    mkdir -p "$ART_DIR"

    # 0. Build app bundle (via XcodeGen + xcodebuild) + AX helper
    echo "-- Generating Xcode project and building app bundle..."
    if ! (
        xcodegen generate &&
            xcodebuild -project ChromeMCPAllow.xcodeproj \
                -scheme ChromeMCPAllow \
                -configuration Release \
                -derivedDataPath "${ROOT_DIR}/build/DerivedData" \
                CONFIGURATION_BUILD_DIR="${ROOT_DIR}/build" \
                build
    ) >"${ART_DIR}/build-app.log" 2>&1; then
        cat "${ART_DIR}/build-app.log"
        echo "FAIL: xcodebuild failed"
        exit 1
    fi
    echo "-- Compiling AX helper..."
    if ! swiftc -O "${ROOT_DIR}/scripts/e2e/ax-helper.swift" -o "$AX_HELPER" >"${ART_DIR}/ax-helper-build.log" 2>&1; then
        cat "${ART_DIR}/ax-helper-build.log"
        echo "FAIL: could not compile scripts/e2e/ax-helper.swift"
        exit 1
    fi

    # 1. Preconditions
    if ! "$AX_HELPER" trust >/dev/null 2>&1; then
        echo "FAIL: this shell lacks Accessibility permission (required to observe/drive Chrome's AX prompt)."
        exit 1
    fi
    if ! lsof -nP -iTCP:9222 -sTCP:LISTEN 2>/dev/null | grep -q "TCP 127.0.0.1:9222 (LISTEN)"; then
        echo "FAIL: Google Chrome is not listening on 127.0.0.1:9222 (remote debugging)."
        exit 1
    fi
    local mcp_bin_path
    mcp_bin_path=$(ls "$HOME"/.npm/_npx/*/node_modules/chrome-devtools-mcp/out/Default/gen/src/bin/chrome-devtools-mcp.js 2>/dev/null | head -1 || true)
    if [ -z "$mcp_bin_path" ]; then
        echo "FAIL: chrome-devtools-mcp not found under ~/.npm/_npx/*/node_modules"
        exit 1
    fi
    echo "-- chrome-devtools-mcp: ${mcp_bin_path}"

    if [ "$("$AX_HELPER" prompt-status 2>/dev/null)" = "prompt" ]; then
        echo "-- Pre-existing Chrome prompt visible; clearing it first..."
        clear_chrome_prompt
        if [ "$("$AX_HELPER" prompt-status 2>/dev/null)" = "prompt" ]; then
            echo "FAIL: could not clear the pre-existing Chrome prompt."
            exit 1
        fi
    fi

    INITIAL_CLIENT_PIDS=$(current_client_pids)
    echo "-- Existing client PIDs on 9222 (must stay untouched): ${INITIAL_CLIENT_PIDS:-none}"

    # 2. Scenarios
    run_scenario_a
    run_scenario_b

    # 3. Cleanup + final integrity checks
    echo
    echo "=== Cleanup and final checks ==="
    stop_app
    if [ -f "${ART_DIR}/trigger-pgids.txt" ]; then
        local pgrp
        while read -r pgrp; do
            [ -n "$pgrp" ] || continue
            kill_pgid "$pgrp"
        done <"${ART_DIR}/trigger-pgids.txt"
    fi
    check "Chrome prompt gone after tests (AX)" wait_for 5 "prompt gone after tests" prompt_gone
    if ! prompt_gone; then clear_chrome_prompt; fi
    check "Chrome prompt gone after fallback cleanup (AX)" wait_for 5 "prompt gone after cleanup" prompt_gone
    check "no leftover test MCP clients on 9222" wait_for 5 "no leftover clients" no_leftover_clients
    check "pre-existing clients on 9222 untouched" initial_clients_intact
    CLEANED_UP=1
    echo "[cleanup] final prompt status: $("$AX_HELPER" prompt-status 2>/dev/null || echo unknown)"
    echo "[cleanup] final client PIDs on 9222: $(current_client_pids)"

    echo
    echo "=== E2E Summary ==="
    echo "PASS: ${PASS_COUNT}  FAIL: ${FAIL_COUNT}"
    if [ "$FAIL_COUNT" -gt 0 ]; then
        echo "Failed checks:"
        local f
        for f in "${FAILURES[@]}"; do echo "  - ${f}"; done
        echo "Artifacts: ${ART_DIR}"
        echo "RESULT: FAIL"
        exit 1
    fi
    echo "Artifacts: ${ART_DIR}"
    echo "RESULT: PASS"
    exit 0
}

main "$@"
