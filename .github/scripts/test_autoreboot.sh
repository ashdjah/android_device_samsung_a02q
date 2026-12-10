#!/usr/bin/env bash
# Behaviour tests for recovery/root/system/bin/autoreboot.sh (#9).
# The script takes path and command overrides from the environment, so the
# tests run on a host without a device and never reboot anything.
set -euo pipefail

repo_root=$(cd "$(dirname "$0")/../.." && pwd)
script="$repo_root/recovery/root/system/bin/autoreboot.sh"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export AUTOREBOT_TMP="$tmp/run"
export AUTOREBOT_CACHE="$tmp/cache"
export AUTOREBOT_RECOVERY_LOG="$tmp/run/recovery.log"
mkdir -p "$AUTOREBOT_TMP" "$AUTOREBOT_CACHE"

errors=0
ok()   { echo "ok   - $*"; }
fail() { echo "FAIL - $*" >&2; errors=$((errors + 1)); }

# --- 1) cancel kills every watcher it started ------------------------------
sleep 300 &
watcher=$!
echo "$watcher" > "$AUTOREBOT_TMP/autoreboot.watch"

sh "$script" cancel >/dev/null 2>&1 || fail "cancel exit code"
sleep 0.2
if kill -0 "$watcher" 2>/dev/null; then
    kill -KILL "$watcher" 2>/dev/null
    fail "cancel left watcher $watcher running"
else
    ok "cancel stops watchers"
fi
[ -e "$AUTOREBOT_TMP/autoreboot.stop" ] && ok "cancel writes stop flag" || fail "cancel did not write stop flag"
[ -e "$AUTOREBOT_TMP/autoreboot.pid" ] && fail "cancel left pid file" || ok "cancel removes pid file"

# --- 2) idle countdown still reboots --------------------------------------
rm -rf "$AUTOREBOT_TMP" "$AUTOREBOT_CACHE"
mkdir -p "$AUTOREBOT_TMP" "$AUTOREBOT_CACHE"
printf 'I:operation_end\n' > "$AUTOREBOT_RECOVERY_LOG"
rm -f "$tmp/rebooted"
AUTOREBOT_DELAY=1 AUTOREBOT_REBOOT="touch $tmp/rebooted" \
    sh "$script" >/dev/null 2>&1 || fail "countdown run exit code"
[ -e "$tmp/rebooted" ] && ok "idle countdown reboots" || fail "idle countdown did not reboot"

# --- 3) open TWRP operation blocks the reboot -----------------------------
rm -rf "$AUTOREBOT_TMP" "$AUTOREBOT_CACHE"
mkdir -p "$AUTOREBOT_TMP" "$AUTOREBOT_CACHE"
printf 'I:operation_start: backup\n' > "$AUTOREBOT_RECOVERY_LOG"
rm -f "$tmp/rebooted"
AUTOREBOT_DELAY=1 AUTOREBOT_OP_WAIT=2 AUTOREBOT_REBOOT="touch $tmp/rebooted" \
    sh "$script" >/dev/null 2>&1 || fail "busy run exit code"
[ -e "$tmp/rebooted" ] && fail "reboot fired during a TWRP operation" || ok "operation blocks the reboot"
grep -q 'islem' "$AUTOREBOT_TMP/autoreboot.log" 2>/dev/null && ok "busy run is logged" || fail "busy run was not logged"

# --- 4) operation that finishes during the wait still reboots -------------
rm -rf "$AUTOREBOT_TMP" "$AUTOREBOT_CACHE"
mkdir -p "$AUTOREBOT_TMP" "$AUTOREBOT_CACHE"
printf 'I:operation_start: backup\n' > "$AUTOREBOT_RECOVERY_LOG"
rm -f "$tmp/rebooted"
( sleep 2; printf 'I:operation_end: backup\n' >> "$AUTOREBOT_RECOVERY_LOG" ) &
AUTOREBOT_DELAY=1 AUTOREBOT_OP_WAIT=20 AUTOREBOT_REBOOT="touch $tmp/rebooted" \
    sh "$script" >/dev/null 2>&1 || fail "late-finish run exit code"
wait
[ -e "$tmp/rebooted" ] && ok "reboot resumes after the operation ends" || fail "reboot did not resume"

if [ "$errors" -ne 0 ]; then
    echo "$errors autoreboot test failure(s)" >&2
    exit 1
fi
echo "autoreboot tests OK"
