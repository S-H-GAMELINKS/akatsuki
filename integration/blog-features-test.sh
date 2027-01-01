#!/bin/sh
# Tests Rails features in integration/apps/blog: Active Storage, Solid Queue, Action Cable (--script for akatsuki test)
#
# Boots the VM twice. Both runs use the same disk (build/disk.img, freshly recreated by make test):
#   Run 1:
#     - Opens the index (/), receives the Turbo Streams subscription name, and subscribes to Action Cable over WebSocket (ws_listen.rb)
#     - Creates a post with an attached file via the form (multipart POST; Active Storage saves it under /rails/storage)
#     - Waits for the job (PostSummaryJob; Solid Queue runs inside Puma in async mode) to write the summary
#     - Checks that the summary update is broadcast over WebSocket via Action Cable (Solid Cable)
#     - Fetches the attached file and checks it matches what was sent
#   Run 2: checks that the attached file can still be fetched after a reboot (persistence to the FAT volume)
#
# Usage (from the repository root):
#   ruby exe/akatsuki test integration/apps/blog --script integration/blog-features-test.sh --stop-after 0 \
#     -e RAILS_MASTER_KEY=... -e SOLID_QUEUE_IN_PUMA=true -e SOLID_QUEUE_MODE=async -- KVM=1
# Also works with VMM=ch (Cloud Hypervisor) (integration/lib/vm.sh)
set -u
. "$(dirname "$0")/lib/vm.sh"

LOG=${LOG:-build/serial.log}
BOOT_TIMEOUT=${BOOT_TIMEOUT:-900}
JOB_TIMEOUT=${JOB_TIMEOUT:-90}
BASE=$VM_URL
TMP=$(dirname "$LOG")/blog-features
HERE=$(cd "$(dirname "$0")" && pwd)
RUBY=$(command -v ruby || echo /opt/akatsuki/cruby/build/host-ruby/bin/ruby)
TITLE="Features $(date -u +%Y%m%d%H%M%S)"
MARK="summarized by PostSummaryJob"

TAIL_PID=
WS_PID=
cleanup() {
    [ -n "$WS_PID" ] && kill "$WS_PID" 2> /dev/null
    vm_stop
    [ -n "$TAIL_PID" ] && kill "$TAIL_PID" 2> /dev/null
    TAIL_PID=
    WS_PID=
}
trap cleanup EXIT INT TERM

wait_for() {
    i=0
    while [ "$i" -lt "$2" ]; do
        grep -q "$1" "$3" 2> /dev/null && return 0
        if grep -q "akatsuki: ruby finished" "$3" 2> /dev/null; then
            echo "features: ruby finished before '$1'"
            return 1
        fi
        if ! vm_running; then
            echo "features: the VM ($VMM) exited unexpectedly"
            vm_log "$3"
            return 1
        fi
        sleep 1
        i=$((i + 1))
    done
    echo "features: timed out waiting for '$1'"
    return 1
}

start() {
    log="$LOG.$1"
    rm -f "$log"
    echo "features: ===== boot $1 ====="
    vm_start "$log"
    tail -n +1 -f "$log" &
    TAIL_PID=$!
    wait_for "Listening on" "$BOOT_TIMEOUT" "$log" && sleep 1
}

fail() {
    echo "features: $*"
    cleanup
    echo "features: FAILED (serial logs: $LOG.1, $LOG.2)"
    exit 1
}

mkdir -p "$TMP"
rm -f "$TMP"/*
printf 'Hello from Active Storage on seL4 (%s)\n' "$TITLE" > "$TMP/upload.txt"

# ---- Run 1 ----
start 1 || fail "boot 1 did not reach 'Listening on'"

# Whether Solid Queue started in async mode (Puma plugin)
wait_for "SolidQueue" 30 "$LOG.1" || echo "features: (no SolidQueue log line yet)"

# Action Cable: receive the index's Turbo Streams subscription name and subscribe over WebSocket
code=$(curl -s --max-time 60 -o "$TMP/index.html" -w '%{http_code}' "$BASE/")
[ "$code" = "200" ] || fail "GET / returned $code"
stream=$(grep -o 'signed-stream-name="[^"]*"' "$TMP/index.html" | head -1 | sed 's/^signed-stream-name="//; s/"$//')
[ -n "$stream" ] || fail "no turbo-cable-stream-source in /"
identifier="{\"channel\":\"Turbo::StreamsChannel\",\"signed_stream_name\":\"$stream\"}"
"$RUBY" "$HERE/ws_listen.rb" "ws://$VM_HOSTPORT/cable" "$BASE" "$identifier" "$MARK" "$JOB_TIMEOUT" \
    "$TMP/ws.status" > "$TMP/ws.log" 2>&1 &
WS_PID=$!
i=0
while [ ! -s "$TMP/ws.status" ] && [ "$i" -lt 30 ] && kill -0 "$WS_PID" 2> /dev/null; do
    sleep 1
    i=$((i + 1))
done
cat "$TMP/ws.log"
[ -s "$TMP/ws.status" ] || fail "could not subscribe to Action Cable"
echo "features: Action Cable: subscribed to the posts stream over WebSocket"

# Active Storage: create a post with an attached file via the form
code=$(curl -s --max-time 60 -c "$TMP/cookies" -o "$TMP/new.html" -w '%{http_code}' "$BASE/posts/new")
[ "$code" = "200" ] || fail "GET /posts/new returned $code"
token=$(grep -o 'name="authenticity_token" value="[^"]*"' "$TMP/new.html" | head -1 | sed 's/.*value="//; s/"$//')
[ -n "$token" ] || fail "no authenticity_token in the form"
result=$(curl -s --max-time 60 -b "$TMP/cookies" -c "$TMP/cookies" -o "$TMP/create.html" -w '%{http_code} %{redirect_url}' \
    -F "authenticity_token=$token" -F "post[title]=$TITLE" -F "post[body]=A post with an attachment" \
    -F "post[attachment]=@$TMP/upload.txt;type=text/plain" "$BASE/posts")
code=${result%% *}
location=${result#* }
echo "features: POST /posts (multipart) -> HTTP $code, Location $location"
[ "$code" = "302" ] || { head -c 2000 "$TMP/create.html"; fail "POST /posts returned $code"; }
path="/posts/${location##*/posts/}"

# Solid Queue: wait for the job to write the summary
i=0
until curl -s --max-time 30 -o "$TMP/show.html" "$BASE$path" && grep -q "$MARK" "$TMP/show.html"; do
    i=$((i + 1))
    [ "$i" -lt "$JOB_TIMEOUT" ] || fail "the job did not write the summary within ${JOB_TIMEOUT}s"
    sleep 1
done
echo "features: Solid Queue: PostSummaryJob ran ($(grep -o '[0-9]* characters, summarized by PostSummaryJob' "$TMP/show.html"))"

# Action Cable: whether the summary update was broadcast
wait "$WS_PID"
ws_status=$?
WS_PID=
cat "$TMP/ws.log"
[ "$ws_status" -eq 0 ] || fail "the update was not broadcast over Action Cable"
echo "features: Action Cable: the job's update was broadcast (Turbo Streams over Solid Cable)"

# Active Storage: fetch the attached file and compare it with what was sent
blob=$(grep -o 'href="/rails/active_storage/blobs/[^"]*"' "$TMP/show.html" | head -1 | sed 's/^href="//; s/"$//; s/&amp;/\&/g')
[ -n "$blob" ] || fail "no attachment link on $path"
code=$(curl -s -L --max-time 60 -o "$TMP/download1.txt" -w '%{http_code}' "$BASE$blob")
echo "features: GET $blob -> HTTP $code"
[ "$code" = "200" ] || fail "downloading the attachment returned $code"
cmp -s "$TMP/upload.txt" "$TMP/download1.txt" || fail "the downloaded attachment differs from the upload"
echo "features: Active Storage: the attachment was stored and served back"
cleanup

# ---- Run 2: the attached file is still there ----
start 2 || fail "boot 2 did not reach 'Listening on'"
code=$(curl -s -L --max-time 60 -o "$TMP/download2.txt" -w '%{http_code}' "$BASE$blob")
echo "features: GET $blob -> HTTP $code"
[ "$code" = "200" ] || fail "downloading the attachment after the reboot returned $code"
cmp -s "$TMP/upload.txt" "$TMP/download2.txt" || fail "the attachment after the reboot differs"
echo "features: boot 2: the attachment survived the reboot"
cleanup

echo "features: OK (Active Storage upload/download and persistence, Solid Queue job in Puma, Action Cable broadcast)"
