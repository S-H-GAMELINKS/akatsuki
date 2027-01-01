# Functions test scripts use to run the VM (source with sh's .; docs/spec.md §15)
#
# The VMM is chosen from environment variables passed by make test in runtime.mk:
#   VMM=qemu: QEMU_ARGS (boots with -kernel and -initrd; forwards host port 8080 to VM port 3000)
#   VMM=ch:   CH_BIN, CH_REMOTE, CH_ARGS (boots boot.img with UEFI firmware; VM port 3000 behind the tap)
#   VM_URL:   URL that reaches Rails (http://localhost:8080 or http://192.168.249.10:3000)
#
# Functions:
#   vm_start SERIAL_LOG   boots the VM in the background (serial written to SERIAL_LOG); sets VM_PID
#   vm_running            whether the VM is running
#   vm_power_button       presses the ACPI power button (QEMU monitor system_powerdown, Cloud Hypervisor power-button)
#   vm_wait_exit SECONDS  waits until the VM exits on its own (powers off); returns 1 on timeout
#   vm_stop               stops the VM (like pulling the plug; for cleanup)
# The VM control endpoints (QEMU monitor, Cloud Hypervisor API socket) are created in the same directory as SERIAL_LOG.
# On reset (fault recovery), the VMM process does not exit in either case; it reboots with the same VM_PID.
VMM=${VMM:-qemu}
VM_URL=${VM_URL:-http://localhost:8080}
# Host and port for ws:// etc. (localhost:8080 etc.)
VM_HOSTPORT=${VM_URL#http://}
VM_PID=
VM_CONTROL=
VM_COPY_PID=

# Wait for the serial copy (Cloud Hypervisor) to flush everything and finish
vm_copy_wait() {
    if [ -n "$VM_COPY_PID" ]; then
        wait "$VM_COPY_PID" 2> /dev/null
    fi
    VM_COPY_PID=
}

vm_start() {
    _log=$1
    VM_CONTROL="$(dirname "$_log")/vm-control.sock"
    rm -f "$VM_CONTROL"
    case "$VMM" in
    qemu)
        # shellcheck disable=SC2086
        qemu-system-x86_64 $QEMU_ARGS -serial file:"$_log" -monitor unix:"$VM_CONTROL",server,nowait < /dev/null &
        ;;
    ch)
        # Cloud Hypervisor recreates the VM on reset and truncates and reopens the serial file. To keep the previous boot's
        # output, have it write to a separate file (.ch) and append to SERIAL_LOG with tail -F (rereads from the start when truncated).
        # tail flushes the rest and exits when the VMM exits (--pid). The VMM's own output is kept separate from the serial (vm_log)
        rm -f "$_log.ch"
        : > "$_log.ch"
        # shellcheck disable=SC2086
        # -v: also keep info records such as BAR moves in .vmm (for investigating failures)
        "$CH_BIN" -v $CH_ARGS --serial file="$_log.ch" --api-socket "$VM_CONTROL" < /dev/null \
            > "$_log.vmm" 2>&1 &
        VM_PID=$!
        : > "$_log"
        tail -n +1 -s 0.2 --pid="$VM_PID" -F "$_log.ch" >> "$_log" 2> /dev/null &
        VM_COPY_PID=$!
        return 0
        ;;
    *)
        echo "vm: unknown VMM=$VMM" >&2
        return 1
        ;;
    esac
    VM_PID=$!
    touch "$_log"
}

vm_running() {
    [ -n "$VM_PID" ] && kill -0 "$VM_PID" 2> /dev/null
}

vm_power_button() {
    case "$VMM" in
    qemu)
        _ruby=$(command -v ruby || echo /opt/akatsuki/cruby/build/host-ruby/bin/ruby)
        "$_ruby" -rsocket -e 's = UNIXSocket.new(ARGV[0]); s.write("system_powerdown\n"); sleep 0.5; s.close' \
            "$VM_CONTROL"
        ;;
    ch)
        "$CH_REMOTE" --api-socket "$VM_CONTROL" power-button
        ;;
    esac
}

vm_wait_exit() {
    _i=0
    while vm_running; do
        _i=$((_i + 1))
        [ "$_i" -lt "$1" ] || return 1
        sleep 1
    done
    wait "$VM_PID" 2> /dev/null
    VM_PID=
    vm_copy_wait
}

vm_stop() {
    if [ -n "$VM_PID" ]; then
        kill "$VM_PID" 2> /dev/null && wait "$VM_PID" 2> /dev/null
    fi
    VM_PID=
    vm_copy_wait
}

# Cloud Hypervisor's output (separate from the serial), minus harmless warnings. Printed on failure
vm_log() {
    [ "$VMM" = ch ] && [ -f "$1.vmm" ] &&
        grep -v "WARN:.*\(sparse\|SCHED_CORE\|No writable configuration fields\)" "$1.vmm" | tail -20
    return 0
}
