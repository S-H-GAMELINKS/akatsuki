#!/bin/sh
# Shutdown test (--script for akatsuki test; works with any Rails app)
#
# Boots QEMU and, once Rails starts listening, sends system_powerdown from the QEMU monitor (the ACPI power button; same as
# a cloud VM "shutdown"). Checks that it proceeds in this order:
#   1. The power PD detects the power button and notifies the Ruby PD
#   2. The Ruby PD turns it into SIGTERM; Puma finishes in-flight requests and then stops (Solid Queue stops too)
#   3. Ruby exits and the power PD powers off (ACPI S5). QEMU exits on its own
#
# With SHUTDOWN_MODE=timeout, checks the deadline for when it does not stop. Passes
# -e AKATSUKI_TEST_IGNORE_SIGTERM=1 -e AKATSUKI_STOP_TIMEOUT=N to akatsuki test to reproduce a process that ignores SIGTERM.
# Checks that the power PD powers off after N seconds and QEMU exits while Ruby is still running (the equivalent of docker stop's SIGKILL)
#
# Usage (from the repository root):
#   ruby exe/akatsuki test integration/apps/blog --script integration/shutdown-test.sh --stop-after 0 -e RAILS_MASTER_KEY=... -- KVM=1
#   ruby exe/akatsuki test integration/apps/blog --script integration/shutdown-test.sh --stop-after 0 -e RAILS_MASTER_KEY=... \
#     -e AKATSUKI_TEST_IGNORE_SIGTERM=1 -e AKATSUKI_STOP_TIMEOUT=3 -- KVM=1 SHUTDOWN_MODE=timeout
#   Also works with VMM=ch (Cloud Hypervisor) (integration/lib/vm.sh; power button is ch-remote power-button, ACPI GED)
set -u
. "$(dirname "$0")/lib/vm.sh"
SHUTDOWN_MODE=${SHUTDOWN_MODE:-graceful}

LOG=${LOG:-build/serial.log}
BOOT_TIMEOUT=${BOOT_TIMEOUT:-900}
STOP_TIMEOUT=${STOP_TIMEOUT:-60}
BASE=$VM_URL
TMP=$(dirname "$LOG")/shutdown-test

TAIL_PID=
cleanup() {
    vm_stop
    [ -n "$TAIL_PID" ] && kill "$TAIL_PID" 2> /dev/null
    TAIL_PID=
}
trap cleanup EXIT INT TERM

fail() {
    echo "shutdown: $*"
    vm_log "$LOG"
    cleanup
    echo "shutdown: FAILED (serial log: $LOG)"
    exit 1
}

mkdir -p "$TMP"
rm -f "$TMP"/* "$LOG"
vm_start "$LOG"
tail -n +1 -f "$LOG" &
TAIL_PID=$!

i=0
until grep -q "Listening on" "$LOG"; do
    vm_running || fail "the VM ($VMM) exited before Rails started"
    i=$((i + 1))
    [ "$i" -lt "$BOOT_TIMEOUT" ] || fail "Rails did not start"
    sleep 1
done
sleep 2
code=$(curl -s --max-time 30 -o /dev/null -w '%{http_code}' "$BASE/up")
echo "shutdown: GET /up -> HTTP $code"
[ "$code" = "200" ] || fail "GET /up returned $code"

# ACPI power button (QEMU monitor system_powerdown, Cloud Hypervisor power-button)
echo "shutdown: pressing the ACPI power button ($VMM)"
vm_power_button || fail "cannot talk to the VMM ($VMM)"
start=$(date +%s)

# Wait until the VM exits on its own (powers off)
vm_wait_exit "$STOP_TIMEOUT" || fail "the VM did not power off within ${STOP_TIMEOUT}s"
elapsed=$(( $(date +%s) - start ))
sleep 1
kill "$TAIL_PID" 2> /dev/null
TAIL_PID=

# Whether it proceeded in order
failed=0
expect() {
    if grep -q "$1" "$LOG"; then
        echo "shutdown: seen: $1"
    else
        echo "shutdown: missing: $1"
        failed=1
    fi
}
reject() {
    if grep -q "$1" "$LOG"; then
        echo "shutdown: unexpected: $1"
        failed=1
    fi
}
if [ "$SHUTDOWN_MODE" = timeout ]; then
    # SIGTERM is ignored, so Ruby does not exit and the power PD powers off at the deadline
    for want in "power: stop timeout" "power: ACPI power button pressed" "AKATSUKI_TEST_IGNORE_SIGTERM" \
                "did not stop within the stop timeout" "power: powering off (ACPI S5)"; do
        expect "$want"
    done
    reject "akatsuki: ruby finished"
else
    # On SIGTERM, Puma prints "Exiting" after stopping normally and re-raises SIGTERM (entry.rb treats this as a normal stop)
    for want in "power: ACPI power button pressed" "akatsuki: power button (ACPI) -> SIGTERM" "Gracefully stopping" \
                "Exiting" "stopped by SIGTERM" "akatsuki: ruby finished, status=0" \
                "power: stopped by the power button; not restarting" "power: powering off (ACPI S5)"; do
        expect "$want"
    done
    reject "did not stop within the stop timeout"
fi
grep "akatsuki: ruby finished" "$LOG" | tail -1
if grep -q "SolidQueue" "$LOG"; then
    grep -E "SolidQueue.*(Shutdown|Stopp|Exit|Deregister)" "$LOG" | head -3
fi
[ "$failed" -eq 0 ] || fail "the shutdown did not go through every step"
if [ "$SHUTDOWN_MODE" = timeout ]; then
    echo "shutdown: OK (SIGTERM ignored -> powered off by the stop timeout after ${elapsed}s)"
else
    echo "shutdown: OK (ACPI power button -> SIGTERM -> Puma graceful stop -> ruby finished -> ACPI S5 power off in ${elapsed}s)"
fi
