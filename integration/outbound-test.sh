#!/bin/sh
# Outbound networking test (--script for akatsuki test; works with any Rails app)
#
# With AKATSUKI_TEST_FETCH=URL, akatsuki's entry.rb does the following before starting the app and prints the results:
#   - DNS servers in /etc/resolv.conf (written by the Ruby PD from the DHCP result)
#   - getaddrinfo (musl's resolver; queries DNS over UDP)
#   - Resolv (Ruby's DNS client; uses UDPSocket)
#   - Fetches URL with Net::HTTP (for HTTPS, verifies the server with the CA certificates in /etc/ssl/cert.pem)
# Boots QEMU and checks that these succeeded (needs outside access through QEMU user-mode networking).
#
# Usage (from the repository root):
#   ruby exe/akatsuki test integration/apps/blog --script integration/outbound-test.sh --stop-after 0 -e RAILS_MASTER_KEY=... \
#     -e AKATSUKI_TEST_FETCH=https://www.ruby-lang.org/en/ -- KVM=1
# Also works with VMM=ch (Cloud Hypervisor) (integration/lib/vm.sh; outbound traffic goes through NAT inside the container)
set -u
. "$(dirname "$0")/lib/vm.sh"

LOG=${LOG:-build/serial.log}
BOOT_TIMEOUT=${BOOT_TIMEOUT:-900}

TAIL_PID=
cleanup() {
    vm_stop
    [ -n "$TAIL_PID" ] && kill "$TAIL_PID" 2> /dev/null
    TAIL_PID=
}
trap cleanup EXIT INT TERM

rm -f "$LOG"
vm_start "$LOG"
tail -n +1 -f "$LOG" &
TAIL_PID=$!

i=0
until grep -q -- "--- R1 fetch" "$LOG"; do
    if ! vm_running || grep -q "akatsuki: ruby finished" "$LOG"; then
        break
    fi
    i=$((i + 1))
    [ "$i" -lt "$BOOT_TIMEOUT" ] || break
    sleep 1
done
sleep 1
cleanup

failed=0
check() {
    # $1: name, $2: regex the line must match
    line=$(grep -E -- "$2" "$LOG" | head -1)
    if [ -n "$line" ]; then
        echo "outbound: ok: $1: $line"
    else
        echo "outbound: missing: $1"
        failed=1
    fi
}
check "/etc/resolv.conf" "^--- R1 resolv.conf nameservers: [0-9]"
check "getaddrinfo (musl, UDP)" "^--- R1 getaddrinfo [^:]+: [0-9a-f]"
check "Resolv (Ruby, UDPSocket)" "^--- R1 Resolv [^:]+: [0-9a-f]"
check "HTTPS (Net::HTTP, CA certificates)" "^--- R1 fetch [^ ]+: HTTP [23][0-9][0-9]"
grep -E -- "^--- R1 fetch .* failed" "$LOG" | head -1
if [ "$failed" -eq 0 ]; then
    echo "outbound: OK (DNS over UDP through musl and Resolv, HTTPS with certificate verification)"
else
    echo "outbound: FAILED (serial log: $LOG)"
fi
exit "$failed"
