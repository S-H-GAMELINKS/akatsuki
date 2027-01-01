#!/bin/sh
# Test for integration/apps/blog (Rails 8 default setup plus a Post scaffold) (--script for akatsuki test)
#
# Boots the VM twice. Both runs use the same disk (build/disk.img, freshly recreated by make test):
#   Run 1: GET /posts/new to receive the form's CSRF token and the session cookie, then POST /posts to create a post.
#          Checks the redirect (302) to the post page, and that the post title appears there and in the index (/)
#   Run 2: checks that the post created in run 1 is still in the index (/) (persistence to SQLite on disk)
# Stops the VM once checks are done (use with akatsuki test --stop-after 0; Puma is not stopped by request count).
#
# Usage (from the repository root):
#   ruby exe/akatsuki test integration/apps/blog --script integration/blog-test.sh --stop-after 0 -e RAILS_MASTER_KEY=... -- KVM=1
# Also works with VMM=ch (Cloud Hypervisor) (integration/lib/vm.sh).
# Environment: VMM and QEMU_ARGS / CH_ARGS, VM_URL, LOG (passed by make test in runtime.mk), BOOT_TIMEOUT
set -u
. "$(dirname "$0")/lib/vm.sh"

LOG=${LOG:-build/serial.log}
BOOT_TIMEOUT=${BOOT_TIMEOUT:-900}
BASE=$VM_URL
TMP=$(dirname "$LOG")/blog-test
TITLE="Akatsuki post $(date -u +%Y%m%d%H%M%S)"
BODY="Written through a form on seL4"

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
        grep -q "$1" "$3" 2> /dev/null && return 0
        if grep -q "akatsuki: ruby finished" "$3" 2> /dev/null; then
            echo "blog-test: ruby finished before '$1'"
            return 1
        fi
        if ! vm_running; then
            echo "blog-test: the VM ($VMM) exited unexpectedly"
            vm_log "$3"
            return 1
        fi
        sleep 1
        i=$((i + 1))
    done
    echo "blog-test: timed out waiting for '$1'"
    return 1
}

start() {
    log="$LOG.$1"
    rm -f "$log"
    echo "blog-test: ===== boot $1 ====="
    vm_start "$log"
    tail -n +1 -f "$log" &
    TAIL_PID=$!
    wait_for "Listening on" "$BOOT_TIMEOUT" "$log" && sleep 1
}

fail() {
    echo "blog-test: $*"
    cleanup
    echo "blog-test: FAILED (serial logs: $LOG.1, $LOG.2)"
    exit 1
}

# Whether the body contains $2 (inside HTML, & etc. become entity references, so titles use only alphanumerics and spaces)
has() { grep -q "$2" "$1"; }

mkdir -p "$TMP"
rm -f "$TMP"/*

# ---- Run 1: create a post via the form ----
start 1 || fail "boot 1 did not reach 'Listening on'"

code=$(curl -s --max-time 60 -c "$TMP/cookies" -o "$TMP/new.html" -w '%{http_code}' "$BASE/posts/new")
echo "blog-test: GET /posts/new -> HTTP $code"
[ "$code" = "200" ] || fail "GET /posts/new returned $code"
token=$(grep -o 'name="authenticity_token" value="[^"]*"' "$TMP/new.html" | head -1 | sed 's/.*value="//; s/"$//')
[ -n "$token" ] || fail "no authenticity_token in the form"
grep -q "_blog_session" "$TMP/cookies" || fail "no session cookie (_blog_session) was set"
echo "blog-test: got the CSRF token and the session cookie"

result=$(curl -s --max-time 60 -b "$TMP/cookies" -c "$TMP/cookies" -o "$TMP/create.html" \
    -w '%{http_code} %{redirect_url}' \
    --data-urlencode "authenticity_token=$token" \
    --data-urlencode "post[title]=$TITLE" \
    --data-urlencode "post[body]=$BODY" \
    "$BASE/posts")
code=${result%% *}
location=${result#* }
echo "blog-test: POST /posts -> HTTP $code, Location $location"
[ "$code" = "302" ] || { head -c 2000 "$TMP/create.html"; fail "POST /posts returned $code (expected a redirect)"; }
case "$location" in
*/posts/[0-9]*) ;;
*) fail "unexpected redirect $location" ;;
esac

path="/posts/${location##*/posts/}"
code=$(curl -s --max-time 60 -b "$TMP/cookies" -o "$TMP/show.html" -w '%{http_code}' "$BASE$path")
echo "blog-test: GET $path -> HTTP $code"
[ "$code" = "200" ] || fail "GET $path returned $code"
has "$TMP/show.html" "$TITLE" || fail "the post page does not show the title"
has "$TMP/show.html" "Post was successfully created" || fail "no flash message (the session did not carry it)"

code=$(curl -s --max-time 60 -o "$TMP/index1.html" -w '%{http_code}' "$BASE/")
echo "blog-test: GET / -> HTTP $code"
[ "$code" = "200" ] || fail "GET / returned $code"
has "$TMP/index1.html" "$TITLE" || fail "the index does not list the new post"
echo "blog-test: boot 1: created \"$TITLE\" through the form"
cleanup

# ---- Run 2: the post is still there ----
start 2 || fail "boot 2 did not reach 'Listening on'"
code=$(curl -s --max-time 60 -o "$TMP/index2.html" -w '%{http_code}' "$BASE/")
echo "blog-test: GET / -> HTTP $code"
[ "$code" = "200" ] || fail "GET / returned $code"
has "$TMP/index2.html" "$TITLE" || fail "the post did not survive the reboot"
echo "blog-test: boot 2: \"$TITLE\" survived the reboot"
cleanup

echo "blog-test: OK (CSRF token, session cookie, flash, form POST, redirect, and persistence across reboots)"
