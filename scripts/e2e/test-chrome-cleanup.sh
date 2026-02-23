#!/usr/bin/env bash
# test-chrome-cleanup.sh — Integration tests for the Chrome Cleanup Daemon
# Run as: bash tests/test-chrome-cleanup.sh
#
# Requires google-chrome-stable installed on the target system.
# Spawns headless Chrome instances and verifies cleanup behavior.
set -euo pipefail

CLEANUP="$HOME/.openclaw/browser/chrome-cleanup.sh"
CONF="$HOME/.openclaw/browser/chrome-cleanup.conf"
PASS=0
FAIL=0

assert_eq() {
    local test_name="$1" expected="$2" actual="$3"
    if [[ "$expected" == "$actual" ]]; then
        echo "  PASS: $test_name (expected=$expected)"
        ((PASS++)) || true
    else
        echo "  FAIL: $test_name (expected=$expected, got=$actual)"
        ((FAIL++)) || true
    fi
}

assert_le() {
    local test_name="$1" max="$2" actual="$3"
    if [[ "$actual" -le "$max" ]]; then
        echo "  PASS: $test_name (${actual} <= ${max})"
        ((PASS++)) || true
    else
        echo "  FAIL: $test_name (${actual} > ${max})"
        ((FAIL++)) || true
    fi
}

count_main_chrome() {
    local n
    n="$(ps -u "$(whoami)" -o pid=,args= 2>/dev/null \
        | { grep -E '/chrome\b' || true; } \
        | { grep -v 'crashpad_handler' || true; } \
        | { grep -v -- '--type=' || true; } \
        | { grep -v 'grep' || true; } \
        | { grep -v 'chrome-cleanup' || true; } \
        | wc -l)"
    echo "${n// /}"
}

spawn_chrome() {
    local port="$1" profile="$2"
    /usr/bin/google-chrome-stable \
        --headless=new --no-sandbox --disable-dev-shm-usage --disable-gpu \
        --remote-debugging-port="$port" \
        --user-data-dir="$HOME/.openclaw/browser/_test-${profile}/user-data" \
        about:blank &>/dev/null &
}

cleanup_test() {
    "$CLEANUP" kill-all &>/dev/null || true
    sleep 2
    rm -rf "$HOME/.openclaw/browser/_test-"* 2>/dev/null || true
}

# ── Setup ────────────────────────────────────────────────────────────────────
echo "=== Chrome Cleanup Integration Tests ==="
echo ""

# Stop daemon to avoid interference
systemctl --user stop chrome-cleanup.service 2>/dev/null || true
cleanup_test

# ── Test 1: Clean baseline ───────────────────────────────────────────────────
echo "[Test 1] Clean baseline"
count="$(count_main_chrome)"
assert_eq "No Chrome at start" "0" "$count"

# ── Test 2: Detection ────────────────────────────────────────────────────────
echo "[Test 2] Detection accuracy"
spawn_chrome 9501 "detect-1"
spawn_chrome 9502 "detect-2"
spawn_chrome 9503 "detect-3"
sleep 3
count="$(count_main_chrome)"
assert_eq "3 main Chrome detected" "3" "$count"
cleanup_test

# ── Test 3: Max-instance enforcement ─────────────────────────────────────────
echo "[Test 3] Max-instance enforcement (max=2)"
spawn_chrome 9511 "max-1"
spawn_chrome 9512 "max-2"
spawn_chrome 9513 "max-3"
spawn_chrome 9514 "max-4"
sleep 3
"$CLEANUP" once &>/dev/null
sleep 2
count="$(count_main_chrome)"
assert_le "At most 2 after scan" "2" "$count"
cleanup_test

# ── Test 4: Idle eviction ────────────────────────────────────────────────────
echo "[Test 4] Idle eviction (3s timeout)"
local_orig="$(grep '^IDLE_TIMEOUT_SECS=' "$CONF")"
sed -i 's/^IDLE_TIMEOUT_SECS=.*/IDLE_TIMEOUT_SECS=3/' "$CONF"
spawn_chrome 9521 "idle-1"
sleep 5
"$CLEANUP" once &>/dev/null
sleep 2
count="$(count_main_chrome)"
assert_eq "Idle Chrome evicted" "0" "$count"
sed -i "s/^IDLE_TIMEOUT_SECS=.*/$local_orig/" "$CONF"
cleanup_test

# ── Test 5: kill-all ─────────────────────────────────────────────────────────
echo "[Test 5] kill-all command"
spawn_chrome 9531 "killall-1"
spawn_chrome 9532 "killall-2"
spawn_chrome 9533 "killall-3"
sleep 3
"$CLEANUP" kill-all &>/dev/null
sleep 2
count="$(count_main_chrome)"
assert_eq "All killed" "0" "$count"
cleanup_test

# ── Test 6: Daemon auto-scan ─────────────────────────────────────────────────
echo "[Test 6] Daemon auto-scan"
local_interval="$(grep '^CHECK_INTERVAL_SECS=' "$CONF")"
sed -i 's/^CHECK_INTERVAL_SECS=.*/CHECK_INTERVAL_SECS=5/' "$CONF"
systemctl --user start chrome-cleanup.service
sleep 2
spawn_chrome 9541 "daemon-1"
spawn_chrome 9542 "daemon-2"
spawn_chrome 9543 "daemon-3"
spawn_chrome 9544 "daemon-4"
spawn_chrome 9545 "daemon-5"
sleep 12
count="$(count_main_chrome)"
assert_le "Daemon enforced max 2" "2" "$count"
systemctl --user stop chrome-cleanup.service 2>/dev/null || true
sed -i "s/^CHECK_INTERVAL_SECS=.*/$local_interval/" "$CONF"
cleanup_test

# ── Restart daemon ───────────────────────────────────────────────────────────
systemctl --user start chrome-cleanup.service 2>/dev/null || true

# ── Summary ──────────────────────────────────────────────────────────────────
echo ""
echo "=== Results: $PASS passed, $FAIL failed ==="
[[ "$FAIL" -eq 0 ]] && exit 0 || exit 1
