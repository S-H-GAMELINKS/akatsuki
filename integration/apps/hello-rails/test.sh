#!/bin/sh
# hello-rails test (called from make test; make test has recreated the disk)
#
# Checks:
#   - PCI enumeration: the QEMU devices are placed in slots other than the ones the sDDF drivers assume (NET_SLOT and
#     BLK_SLOT in runtime.mk). The pci PD finds both devices, and both networking and the disk work
#   - Persistence: the database from the first boot is still there on the second boot
#   - NTP: make test deliberately boots QEMU with a skewed RTC (TEST_RTC_BASE in runtime.mk; 2 hours behind). Checks that
#     NTP corrected it (ntp: synchronized) and that the date of the time the app returns is today
# The NTP server (default pool.ntp.org) must be reachable (QEMU user-mode networking goes out through the host)
#
# Boots QEMU twice. Both runs use the same disk (build/disk.img):
#   Run 1: the fs PD formats the empty disk and db:prepare creates the database. Accessing / twice gives
#          counts 1 and 2
#   Run 2: the database from run 1 is still there, so two accesses to / give counts 3 and 4
# Each run waits for the ruby PD to get an address via DHCP and for bin/rails server to start listening (Listening on),
# then accesses /no-such-path, /, /, /up in that order on host port 8080 (QEMU forwards it to port 3000 of the ruby PD).
# The ruby PD's watcher thread stops Puma, as Ctrl-C would, after counting 3 controller actions.
#
# Serial output is streamed to the screen while waiting (to see how far it got).
#
# Environment: QEMU_ARGS (QEMU arguments other than -serial), LOG (where the serial log goes; .1 and .2 are appended per run)
set -u

LOG=${LOG:-build/serial.log}
DHCP_TIMEOUT=${DHCP_TIMEOUT:-120}
# On QEMU (TCG), Rails takes a while to start (loads about 1000 files)
BOOT_TIMEOUT=${BOOT_TIMEOUT:-900}
DONE_TIMEOUT=${DONE_TIMEOUT:-60}
BASE=http://localhost:8080

QEMU_PID=
TAIL_PID=
cleanup() {
    [ -n "$QEMU_PID" ] && kill "$QEMU_PID" 2> /dev/null && wait "$QEMU_PID" 2> /dev/null
    [ -n "$TAIL_PID" ] && kill "$TAIL_PID" 2> /dev/null
    QEMU_PID=
    TAIL_PID=
}
# Always stop QEMU, even on failure midway (or Ctrl-C)
trap cleanup EXIT INT TERM

# Wait up to $2 seconds for $1 to appear in log $3
wait_for() {
    i=0
    while [ "$i" -lt "$2" ]; do
        if grep -q "$1" "$3" 2> /dev/null; then
            return 0
        fi
        if grep -q "akatsuki: ruby finished" "$3" 2> /dev/null; then
            echo "test-rails: ruby finished before '$1'"
            return 1
        fi
        if ! kill -0 "$QEMU_PID" 2> /dev/null; then
            echo "test-rails: QEMU exited unexpectedly"
            return 1
        fi
        sleep 1
        i=$((i + 1))
    done
    echo "test-rails: timed out waiting for '$1'"
    return 1
}

# Print the response body and HTTP status
http_get() {
    if command -v curl > /dev/null 2>&1; then
        curl -s --max-time 30 -w ' [HTTP %{http_code}]\n' "$BASE$1"
    else
        python3 -c '
import sys, urllib.request, urllib.error
try:
    r = urllib.request.urlopen(sys.argv[1], timeout=30)
    print(r.read().decode(), "[HTTP %d]" % r.status)
except urllib.error.HTTPError as e:
    print(e.read().decode(), "[HTTP %d]" % e.code)
' "$BASE$1"
    fi
}

# One run: $1 is the run number, $2 is the count expected in the last / response
boot() {
    log="$LOG.$1"
    out="$LOG.$1.http"
    rm -f "$log" "$out"
    echo "test-rails: ===== boot $1 ====="
    # shellcheck disable=SC2086
    qemu-system-x86_64 $QEMU_ARGS -serial file:"$log" -monitor none < /dev/null &
    QEMU_PID=$!
    touch "$log"
    tail -n +1 -f "$log" &
    TAIL_PID=$!

    ok=0
    if wait_for "DHCP finished" "$DHCP_TIMEOUT" "$log" && wait_for "Listening on" "$BOOT_TIMEOUT" "$log"; then
        sleep 1
        for path in /no-such-path / / /up; do
            printf 'test-rails: GET %s -> ' "$path" | tee -a "$out"
            http_get "$path" | tee -a "$out" || echo "(failed)"
        done
        if wait_for "RUBY TEST DONE" "$DONE_TIMEOUT" "$log" && grep -q "\"visits\":$2," "$out"; then
            ok=1
        else
            echo "test-rails: boot $1: expected \"visits\":$2 in the last response"
        fi
        # PCI: the pci PD found the two devices placed in slots other than sDDF assumes and assigned them without problems.
        # The disk is NVMe or virtio-blk (BLK_DRIVER in runtime.mk)
        if ! grep -q "pci: virtio-net found at" "$log" || ! grep -Eq "pci: (NVMe|virtio-blk) found at" "$log" || grep -q "pci:.*ERROR" "$log"; then
            echo "test-rails: boot $1: the pci PD did not set up both devices"
            ok=0
        fi
        # Secure random numbers: the seed came from a CPU instruction and the ChaCha20 self-test passed
        if ! grep -Eq "akatsuki: random: ChaCha20 seeded from (RDSEED|RDRAND)( \+ virtio-rng)? \(self-test ok\)" "$log" ||
           ! grep -q "SecureRandom: .* differs=true" "$log"; then
            echo "test-rails: boot $1: the random number generator was not seeded from the CPU"
            ok=0
        fi
        # With virtio-rng attached (RNG=1 in runtime.mk), the rng PD found the device and mixed it into the seed.
        # The rng PD's "rng: virtio-rng ready" can get garbled when mixed with other PDs' output, so it is not checked
        # (mixing into the seed shows in the ruby PD's "seeded from ... + virtio-rng")
        case "$QEMU_ARGS" in
        *virtio-rng-pci*)
            if ! grep -q "pci: virtio-rng found at" "$log" || ! grep -q "seeded from .* + virtio-rng" "$log"; then
                echo "test-rails: boot $1: virtio-rng was not mixed into the seed"
                ok=0
            fi
            ;;
        esac
        # Secrets: master.key is not in the boot image, the key arrived from the disk's config area, and credentials decrypted
        if ! grep -q "credentials: master.key in image=false, RAILS_MASTER_KEY from disk=true, secret_key_base=ok" "$log"; then
            echo "test-rails: boot $1: the master key did not come from the disk's config area"
            ok=0
        fi
        # Clock: the RTC is deliberately skewed (RTC_BASE). If NTP corrected it, the date of the time the app returns is today (UTC)
        today=$(date -u +%Y-%m-%d)
        if ! grep -q "akatsuki: ntp: synchronized" "$log"; then
            echo "test-rails: boot $1: the clock was not synchronized by NTP"
            ok=0
        elif ! grep -q "\"time\":\"$today" "$out"; then
            echo "test-rails: boot $1: expected the app's time to be today ($today)"
            ok=0
        else
            echo "test-rails: boot $1: the app's time is today ($today) after NTP"
        fi
    fi
    sleep 1
    cleanup
    [ "$ok" -eq 1 ]
}

status=0
boot 1 2 || status=1
if [ "$status" -eq 0 ]; then
    boot 2 4 || status=1
fi

if [ "$status" -eq 0 ]; then
    echo "test-rails: OK (devices in non-default PCI slots, the database survived the reboot, and NTP corrected the clock)"
else
    echo "test-rails: FAILED (serial logs: $LOG.1, $LOG.2)"
fi
exit $status
