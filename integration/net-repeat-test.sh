#!/bin/sh
# Checks network setup over repeated boots (--script for akatsuki test; docs/spec.md §11.2)
#
# Boots the VM REPEAT times on the same disk and measures the seconds until DHCP finishes ("akatsuki: DHCP finished") each time.
# Counts it as a failure if it does not finish in DHCP_TIMEOUT seconds. Each boot is stopped by killing the VMM (same as test cleanup).
# On Cloud Hypervisor, DHCP occasionally never finished on some boots (the second boot of test-db). Used to reproduce that and
# to confirm the fix. With VMM=ch, prints the container's dnsmasq log at the end
#
# Usage (from the repository root):
#   ruby exe/akatsuki test integration/apps/blog --script integration/net-repeat-test.sh --stop-after 0 -e RAILS_MASTER_KEY=... -- VMM=ch KVM=1
# Environment: REPEAT (default 10), DHCP_TIMEOUT (default 60)
set -u
. "$(dirname "$0")/lib/vm.sh"

LOG=${LOG:-build/serial.log}
REPEAT=${REPEAT:-10}
DHCP_TIMEOUT=${DHCP_TIMEOUT:-60}
DIR=$(dirname "$LOG")/net-repeat
mkdir -p "$DIR"
rm -f "$DIR"/*

trap 'vm_stop' EXIT INT TERM

failed=0
i=1
while [ "$i" -le "$REPEAT" ]; do
    log="$DIR/boot$i.log"
    vm_start "$log"
    start=$(date +%s)
    got=
    while :; do
        if grep -aq "akatsuki: DHCP finished" "$log"; then
            got=$(( $(date +%s) - start ))
            break
        fi
        if ! vm_running; then
            break
        fi
        if [ $(( $(date +%s) - start )) -ge "$DHCP_TIMEOUT" ]; then
            break
        fi
        sleep 1
    done
    if [ -n "$got" ]; then
        echo "net-repeat: boot $i: DHCP finished after ${got}s"
    else
        echo "net-repeat: boot $i: DHCP did NOT finish within ${DHCP_TIMEOUT}s (log $log)"
        grep -aE "ETH|virtio-net|net|DHCP|lwip" "$log" | tail -8
        vm_log "$log"
        failed=$((failed + 1))
    fi
    vm_stop
    i=$((i + 1))
done

if [ "$VMM" = ch ] && [ -r /tmp/akatsuki-dnsmasq.log ]; then
    echo "net-repeat: dnsmasq (DHCP messages):"
    grep -E "DHCP[A-Z]+\(|no address|lease" /tmp/akatsuki-dnsmasq.log | tail -80
fi
if [ "$failed" -eq 0 ]; then
    echo "net-repeat: OK (DHCP finished in all $REPEAT boots)"
else
    echo "net-repeat: FAILED ($failed of $REPEAT boots did not get DHCP)"
    exit 1
fi
