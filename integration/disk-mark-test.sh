#!/bin/sh
# Data disk mark test (--script for akatsuki test; docs/spec.md §11.1, §12.8)
#
# Akatsuki does not use a disk without the mark at the start of the data disk's config area (the Akatsuki mark; FS_CONFIG_MAGIC in
# fs_protocol.h), so it never mistakes the boot disk or another disk for it and formats it. Erases the mark on the disk created
# by make test, boots, and checks the following:
#   1. The fs PD detects the missing mark and does not format
#   2. The Ruby PD aborts boot and the power PD powers off without restarting (a configuration error; restarting will not fix it)
#   3. The disk contents are unchanged
# With VMM=ch (Cloud Hypervisor), the boot disk is also virtio-blk, so the pci PD finds no mark on either and
# attaches the first candidate (the boot disk). The blk virtualiser cannot use its partition table, so the fs PD gives up after 30 seconds
#
# Usage (from the repository root):
#   ruby exe/akatsuki test integration/apps/blog --script integration/disk-mark-test.sh --stop-after 0 -e RAILS_MASTER_KEY=... -- KVM=1
# Environment: VMM and QEMU_ARGS / CH_ARGS, LOG, DISK (passed by make test in runtime.mk)
set -u
. "$(dirname "$0")/lib/vm.sh"

LOG=${LOG:-build/serial.log}
DISK=${DISK:?DISK (the data disk image) is required}
BOOT_TIMEOUT=${BOOT_TIMEOUT:-300}
RUBY=$(command -v ruby || echo /opt/akatsuki/cruby/build/host-ruby/bin/ruby)

TAIL_PID=
cleanup() {
    vm_stop
    [ -n "$TAIL_PID" ] && kill "$TAIL_PID" 2> /dev/null
    TAIL_PID=
}
trap cleanup EXIT INT TERM

fail() {
    echo "disk-mark: $*"
    vm_log "$LOG"
    cleanup
    echo "disk-mark: FAILED (serial log: $LOG)"
    exit 1
}

# Zero the mark (the first line of partition 0). Also erase the rest of the config area (secrets)
"$RUBY" -e '
  require ARGV[1]
  File.open(ARGV[0], "r+b") do |io|
    start, = AkatsukiDisk.partition0(io)
    io.seek(start * AkatsukiDisk::SECTOR)
    io.write("\0".b * (AkatsukiDisk::CONFIG_BLOCKS * AkatsukiDisk::BLOCK))
  end' "$DISK" "$(cd "$(dirname "$0")/.." && pwd)/tools/akatsuki_disk.rb" || fail "cannot erase the mark"
before=$(sha256sum "$DISK" | cut -d' ' -f1)
echo "disk-mark: erased the Akatsuki mark of $DISK"

rm -f "$LOG"
vm_start "$LOG"
tail -n +1 -f "$LOG" &
TAIL_PID=$!

# Wait until it powers off (the VM exits on its own)
vm_wait_exit "$BOOT_TIMEOUT" || fail "the VM did not power off within ${BOOT_TIMEOUT}s"
sleep 1
kill "$TAIL_PID" 2> /dev/null
TAIL_PID=

failed=0
expect() {
    if grep -q -- "$1" "$LOG"; then
        echo "disk-mark: seen: $1"
    else
        echo "disk-mark: missing: $1"
        failed=1
    fi
}
reject() {
    if grep -q -- "$1" "$LOG"; then
        echo "disk-mark: unexpected: $1"
        failed=1
    fi
}
# The fs PD line ("fs: ERROR: the disk has no Akatsuki mark") can get garbled when mixed with other PDs' output, so it is not checked
expect "akatsuki: ERROR: no usable Akatsuki data disk"
expect "power: no Akatsuki data disk; not restarting"
expect "power: powering off (ACPI S5)"
reject "formatting it"
reject "power: restarting"
reject "Listening on"
if [ "$VMM" = ch ]; then
    expect "no candidate has the Akatsuki mark"
fi
after=$(sha256sum "$DISK" | cut -d' ' -f1)
if [ "$before" = "$after" ]; then
    echo "disk-mark: the disk was not modified"
else
    echo "disk-mark: the disk was modified"
    failed=1
fi
[ "$failed" -eq 0 ] || fail "a disk without the Akatsuki mark was not handled safely"
echo "disk-mark: OK (no Akatsuki mark -> not formatted, not restarted, powered off; the disk is unchanged)"
