#!/bin/sh
# Fault recovery test (--script for akatsuki test; works with any Rails app; docs/spec.md §11.5)
#
# With -e AKATSUKI_TEST_FAULT=<kind> passed to akatsuki test, the Ruby PD causes a fault on the first boot only (ruby_main.c).
# Checks that the power PD resets the machine according to the policy (default on-failure) and Rails runs normally on the second boot:
#   1. A fault occurs, and the preemptor (CPU exception, watchdog) or the Ruby PD (exit, panic) notifies the power PD
#   2. The power PD waits (1 second), then resets the machine (QEMU does not exit; it reboots)
#   3. On the second boot, the Ruby PD prints the previous reason (AKATSUKI_RESTART_COUNT=1) and Rails answers GET /up
#   4. Stopping with the power button powers off without restarting
# Set RESTART_FAULT (make variable) to the same value as AKATSUKI_TEST_FAULT (it decides what to wait for).
# With RESTART_FAULT=exit RESTART_POLICY=no, checks that it powers off without restarting.
#
# Usage (from the repository root):
#   ruby exe/akatsuki test integration/apps/blog --script integration/restart-test.sh --stop-after 0 -e RAILS_MASTER_KEY=... \
#     -e AKATSUKI_TEST_FAULT=segv -- RESTART_FAULT=segv KVM=1
# Also works with VMM=ch (Cloud Hypervisor) (integration/lib/vm.sh; Cloud Hypervisor recreates the VM on reset, but the
# restart count is kept on the data disk, so it survives)
set -u
. "$(dirname "$0")/lib/vm.sh"
RESTART_FAULT=${RESTART_FAULT:?set RESTART_FAULT (segv, abort, hang, panic, exit, oom)}
RESTART_POLICY=${RESTART_POLICY:-on-failure}

LOG=${LOG:-build/serial.log}
BOOT_TIMEOUT=${BOOT_TIMEOUT:-900}
BASE=$VM_URL
TMP=$(dirname "$LOG")/restart-test

TAIL_PID=
cleanup() {
    vm_stop
    [ -n "$TAIL_PID" ] && kill "$TAIL_PID" 2> /dev/null
    TAIL_PID=
}
trap cleanup EXIT INT TERM

fail() {
    echo "restart: $*"
    vm_log "$LOG"
    cleanup
    echo "restart: FAILED (serial log: $LOG)"
    exit 1
}

# Wait until $1 appears (up to $2 seconds). Fails if the VM exits
wait_for() {
    i=0
    until grep -q -- "$1" "$LOG"; do
        vm_running || return 1
        i=$((i + 1))
        [ "$i" -lt "$2" ] || return 1
        sleep 1
    done
}

mkdir -p "$TMP"
rm -f "$TMP"/* "$LOG"
# The restart count is kept on the data disk. make test recreates the disk, so no value from a previous test remains
vm_start "$LOG"
tail -n +1 -f "$LOG" &
TAIL_PID=$!

case "$RESTART_FAULT" in
segv | abort) detected="preemptor: ruby faulted"; reason="the ruby PD stopped: CPU fault" ;;
hang) detected="preemptor: watchdog"; reason="the ruby PD stopped: watchdog timeout" ;;
panic) detected="akatsuki: PANIC"; reason="the ruby PD stopped: runtime panic" ;;
exit) detected="akatsuki: ruby finished, status=3"; reason="the ruby PD stopped: non-zero exit status (status 3)" ;;
oom) detected="akatsuki: OUT OF MEMORY"; reason="the ruby PD stopped: out of memory" ;;
*) fail "unknown RESTART_FAULT=$RESTART_FAULT" ;;
esac

wait_for "akatsuki: test: injecting a failure" "$BOOT_TIMEOUT" || fail "the failure was not injected"
wait_for "$detected" 120 || fail "the failure was not detected ($detected)"
wait_for "$reason" 30 || fail "power PD did not get the failure ($reason)"
if [ "$RESTART_FAULT" = oom ]; then
    # Before memory ran out, a single oversized allocation ended with NoMemoryError (no restart)
    grep -q "akatsuki: test: NoMemoryError for a single oversize request" "$LOG" ||
        fail "a single oversize request did not raise NoMemoryError"
fi

if [ "$RESTART_POLICY" = no ]; then
    # AKATSUKI_RESTART=no: power off without restarting
    vm_wait_exit 30 || fail "the VM did not power off (AKATSUKI_RESTART=no)"
    sleep 1
    grep -q "power: restarting" "$LOG" && fail "restarted although AKATSUKI_RESTART=no"
    grep -q "power: powering off (ACPI S5)" "$LOG" || fail "did not power off"
    echo "restart: OK ($RESTART_FAULT with AKATSUKI_RESTART=no -> powered off without restarting)"
    exit 0
fi

wait_for "power: restarting in" 10 || fail "power PD did not schedule a restart"
wait_for "power: resetting the machine" 30 || fail "the machine was not reset"
start=$(date +%s)
wait_for "akatsuki: restarted after a failure; restarts in a row=1" "$BOOT_TIMEOUT" || fail "the second boot did not report the restart"
wait_for "Listening on" "$BOOT_TIMEOUT" || fail "Rails did not start after the restart"
elapsed=$(( $(date +%s) - start ))
sleep 2
code=$(curl -s --max-time 30 -o /dev/null -w '%{http_code}' "$BASE/up")
echo "restart: GET /up after the restart -> HTTP $code"
[ "$code" = "200" ] || fail "GET /up returned $code"

# Do not restart when stopping
echo "restart: pressing the ACPI power button ($VMM)"
vm_power_button || fail "cannot talk to the VMM ($VMM)"
vm_wait_exit 60 || fail "the VM did not power off"
sleep 1
kill "$TAIL_PID" 2> /dev/null
TAIL_PID=

[ "$(grep -c "power: resetting the machine" "$LOG")" = 1 ] || fail "the machine was reset more than once"
grep -q "stopped by the power button; not restarting" "$LOG" || fail "the stop was not handled as a stop"
grep -E "preemptor: (ruby faulted|watchdog)|akatsuki: PANIC|power: the ruby PD stopped|power: restarting|previous boot stopped" "$LOG"
echo "restart: OK ($RESTART_FAULT -> detected -> machine reset -> Rails served /up ${elapsed}s after the reset -> power button stopped it without a restart)"
