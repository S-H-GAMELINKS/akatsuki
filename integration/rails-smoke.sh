#!/bin/sh
# Simple sanity check usable with any Rails app (--script for akatsuki test)
#
# Boots QEMU once and, once Rails starts listening, sends requests in this order:
#   GET /up           Rails health check (200)
#   GET /             first page (200). Also fetches the CSS the HTML references (/assets/...) and expects 200
#   GET $SMOKE_PATH   another page (default /; 200)
# After 3 controller actions, akatsuki's entry.rb stops Puma (AKATSUKI_STOP_AFTER_REQUESTS=3).
#
# Usage: akatsuki test APP --script integration/rails-smoke.sh -e RAILS_MASTER_KEY=...
# Environment: VMM and QEMU_ARGS / CH_ARGS, VM_URL, LOG (passed by make test in runtime.mk; integration/lib/vm.sh),
#              SMOKE_PATH, BOOT_TIMEOUT
set -u
. "$(dirname "$0")/lib/vm.sh"

LOG=${LOG:-build/serial.log}
BOOT_TIMEOUT=${BOOT_TIMEOUT:-900}
DONE_TIMEOUT=${DONE_TIMEOUT:-60}
SMOKE_PATH=${SMOKE_PATH:-/}
BASE=$VM_URL

TAIL_PID=
cleanup() {
    vm_stop
    [ -n "$TAIL_PID" ] && kill "$TAIL_PID" 2> /dev/null
    TAIL_PID=
}
trap cleanup EXIT INT TERM

wait_for() {
    i=0
    while [ "$i" -lt "$2" ]; do
        grep -q "$1" "$LOG" 2> /dev/null && return 0
        if grep -q "akatsuki: ruby finished" "$LOG" 2> /dev/null; then
            echo "smoke: ruby finished before '$1'"
            return 1
        fi
        if ! vm_running; then
            echo "smoke: the VM ($VMM) exited unexpectedly"
            vm_log "$LOG"
            return 1
        fi
        sleep 1
        i=$((i + 1))
    done
    echo "smoke: timed out waiting for '$1'"
    return 1
}

# Fetch path $1, write the body to $2, and print the HTTP status
get() {
    curl -s --max-time 60 -o "$2" -w '%{http_code}' "$BASE$1"
}

failed=0
check() {
    # $1: name, $2: path, $3: where to put the body
    code=$(get "$2" "$3")
    echo "smoke: GET $2 -> HTTP $code ($(wc -c < "$3") bytes)"
    if [ "$code" != "200" ]; then
        echo "smoke: $1 failed; body (first lines):"
        head -c 2000 "$3"
        echo
        failed=1
    fi
}

rm -f "$LOG"
vm_start "$LOG"
tail -n +1 -f "$LOG" &
TAIL_PID=$!

if wait_for "Listening on" "$BOOT_TIMEOUT"; then
    sleep 1
    tmp=$(dirname "$LOG")/smoke
    mkdir -p "$tmp"
    check "health check" /up "$tmp/up.html"
    check "first page" / "$tmp/index.html"
    css=$(grep -o 'href="/assets/[^"]*\.css"' "$tmp/index.html" | head -1 | sed 's/^href="//; s/"$//')
    if [ -n "$css" ]; then
        check "stylesheet" "$css" "$tmp/style.css"
    else
        echo "smoke: no stylesheet link in / (assets are not precompiled?)"
        failed=1
    fi
    check "second page" "$SMOKE_PATH" "$tmp/second.html"
    wait_for "RUBY TEST DONE" "$DONE_TIMEOUT" || failed=1
else
    failed=1
fi
cleanup

if [ "$failed" -eq 0 ]; then
    echo "smoke: OK"
else
    echo "smoke: FAILED (serial log: $LOG)"
fi
exit "$failed"
