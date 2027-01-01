#!/bin/sh
# One-off task test (akatsuki run APP COMMAND...; the equivalent of docker compose run; docs/spec.md §11.6)
#
# On the host, checks the following against integration/apps/blog through the akatsuki command (exe/akatsuki):
#   1. A rake task (bin/rails db:prepare) runs and exits with status 0
#   2. Data created with bin/rails runner is still there in the next task (same disk as the server)
#   3. The command's exit status becomes akatsuki run's exit status (exit 3 gives 3)
#   4. rails console accepts input from standard input (not a terminal; a pipe)
#   5. A command not in the app is rejected before booting
#   6. On a terminal (pseudo-terminal): line editing in rails console (Backspace), Ctrl-C stops a running statement, exit quits
#      (integration/task_console.rb; uses the PTY of the builder image's Ruby)
#
# If MAKE_ARGS contains VMM=ch, runs on Cloud Hypervisor (tools/cloud-hypervisor/serial_relay.rb connects the serial port)
#
# Usage (from the repository root): SECRETS=integration/apps/blog/.akatsuki/secrets.env MAKE_ARGS='KVM=1' sh integration/task-test.sh
# (called by make -C builder test-task)
set -u
cd "$(dirname "$0")/.."
AKATSUKI_ROOT=$(pwd)
SECRETS=${SECRETS:?SECRETS (the env file with RAILS_MASTER_KEY) is required}
MAKE_ARGS=${MAKE_ARGS:-}
IMAGE=${AKATSUKI_IMAGE:-akatsuki/builder:dev}
# BLOG_OUT: work directory for integration/apps/blog (akatsuki's -o; kept separate when test-all runs tests in parallel)
BLOG_OUT=${BLOG_OUT:-apps/blog/.akatsuki}
export BLOG_OUT
TMP=$BLOG_OUT/task-test
mkdir -p "$TMP"
FAILED=0

ok() { echo "task: ok: $*"; }
ng() { echo "task: FAILED: $*"; FAILED=1; }

# Run a one-off task; output goes to $TMP/out and the exit status to $STATUS
run_task() {
    # shellcheck disable=SC2086
    ruby exe/akatsuki run -o "$BLOG_OUT" integration/apps/blog "$@" -- $MAKE_ARGS < /dev/null > "$TMP/out" 2>&1
    STATUS=$?
}

# Reduce the config area (disk-config.env) to secrets only (drop AKATSUKI_TEST_FAULT etc. left by other tests)
# shellcheck disable=SC2086
ruby exe/akatsuki build integration/apps/blog -o "$BLOG_OUT" --env-file "$SECRETS" -- $MAKE_ARGS > "$TMP/build.log" 2>&1 ||
    { tail -30 "$TMP/build.log"; ng "akatsuki build"; exit 1; }

# 1. rake task
run_task bin/rails db:prepare
if [ "$STATUS" -eq 0 ] && grep -q "one-off command: bin/rails db:prepare" "$TMP/out" &&
    grep -q "akatsuki: ruby finished, status=0" "$TMP/out"; then
    ok "bin/rails db:prepare (status 0)"
else
    tail -40 "$TMP/out"; ng "bin/rails db:prepare (status $STATUS)"
fi
grep -q "no restart, no watchdog" "$TMP/out" && ok "no restart and no watchdog for a one-off command" ||
    ng "the one-off command mode was not seen in the log"
grep -q "Listening on" "$TMP/out" && ng "Puma started in a one-off command" || ok "Puma did not start"

# 2. Create data with runner and count it in the next task
run_task bin/rails runner 'Post.create!(title: "from a task", body: "bin/rails runner"); puts "TASK created, posts=#{Post.count}"'
# Look only at output lines (the line echoing the command also contains "posts=#{Post.count}")
created=$(sed -n 's/^TASK created, posts=\([0-9][0-9]*\).*/\1/p' "$TMP/out" | tail -1)
if [ "$STATUS" -eq 0 ] && [ -n "$created" ]; then
    ok "bin/rails runner created a post (posts=$created)"
else
    tail -40 "$TMP/out"; ng "bin/rails runner (status $STATUS)"
fi
run_task bin/rails runner 'puts "TASK count, posts=#{Post.count}, last=#{Post.last&.title}"'
if grep -q "TASK count, posts=$created, last=from a task" "$TMP/out"; then
    ok "the post is on the disk in the next task (posts=$created)"
else
    tail -40 "$TMP/out"; ng "the post was not found in the next task"
fi

# GC setting environment variables (RUBY_GC_*) take effect (ruby_main.c did not read them until 2026-12-27). RUBY_GC_OLDMALLOC_LIMIT is
# a lower bound, so setting it to 1GB keeps the limit at or above that (if it were ignored, it would not exceed the default maximum of 128MiB)
run_task -e RUBY_GC_OLDMALLOC_LIMIT=1000000000 -e RUBY_GC_OLDMALLOC_LIMIT_MAX=2000000000 \
    bin/rails runner 'puts "TASK oldmalloc_limit=#{GC.stat(:oldmalloc_increase_bytes_limit)}"'
# Look only at line starts (the line echoing the command, "--- R1 ... TASK oldmalloc_limit=#{...}", has the same string)
limit=$(tr -d '\r' < "$TMP/out" | sed -n 's/^TASK oldmalloc_limit=\([0-9][0-9]*\)$/\1/p' | tail -1)
if [ -n "$limit" ] && [ "$limit" -ge 1000000000 ]; then
    ok "RUBY_GC_* env is read (oldmalloc limit $limit)"
else
    tail -20 "$TMP/out"; ng "RUBY_GC_OLDMALLOC_LIMIT was not read (limit '$limit')"
fi

# 3. Exit status
run_task bin/rails runner 'exit 3'
[ "$STATUS" -eq 3 ] && ok "exit 3 becomes the status of akatsuki run" || { tail -20 "$TMP/out"; ng "exit 3 gave status $STATUS"; }
run_task bin/rails runner 'raise "boom from a task"'
[ "$STATUS" -eq 1 ] && grep -q "boom from a task" "$TMP/out" && ok "an exception gives status 1" ||
    { tail -20 "$TMP/out"; ng "an exception gave status $STATUS"; }

# 4. rails console from standard input (not a terminal). Input arriving before boot can lose its first few characters during
# serial driver initialisation (sDDF's uart.c discards the receive register), so send an empty line first (IRB ignores empty lines)
# shellcheck disable=SC2086
printf '\n\n\n\nputs "CONSOLE #{6 * 7}, posts=#{Post.count}"\nexit\n' |
    ruby exe/akatsuki run -o "$BLOG_OUT" integration/apps/blog bin/rails console -- $MAKE_ARGS > "$TMP/out" 2>&1
STATUS=$?
if [ "$STATUS" -eq 0 ] && grep -q "CONSOLE 42, posts=$created" "$TMP/out"; then
    ok "rails console read from a pipe (status 0)"
else
    tail -40 "$TMP/out"; ng "rails console from a pipe (status $STATUS)"
fi

# 5. Command not in the app
run_task bin/nothing
[ "$STATUS" -ne 0 ] && grep -q "is not a file in the app" "$TMP/out" && ok "a command not in the app is refused before booting" ||
    { cat "$TMP/out"; ng "bin/nothing (status $STATUS)"; }
run_task rails console
grep -q "use bin/rails" "$TMP/out" && ok "'rails' suggests bin/rails" || { cat "$TMP/out"; ng "no hint for 'rails'"; }

# 6. rails console on a terminal (pseudo-terminal)
KVM_OPTS=
KVM_GID=
[ -e /dev/kvm ] && KVM_GID=$(stat -c %g /dev/kvm) && KVM_OPTS="--device /dev/kvm --group-add $KVM_GID"
CONSOLE_RUBY=/opt/akatsuki/cruby/build/host-ruby/bin/ruby
case " $MAKE_ARGS " in
*" VMM=ch "*)
    # Cloud Hypervisor: like exe/akatsuki, set up tap and DHCP in the container, then switch back to the user's uid
    # shellcheck disable=SC2086
    docker run --rm --init -v "$AKATSUKI_ROOT:$AKATSUKI_ROOT" -w "$AKATSUKI_ROOT" -e BLOG_OUT ${AKATSUKI_LABEL:+--label "$AKATSUKI_LABEL"} $KVM_OPTS --cap-add NET_ADMIN --device /dev/net/tun \
        --sysctl net.ipv4.ip_forward=1 "$IMAGE" sh /opt/akatsuki/tools/cloud-hypervisor/ch-net.sh \
        "$(id -u)" "$(id -g)" "$KVM_GID" -- $CONSOLE_RUBY integration/task_console.rb $MAKE_ARGS > "$TMP/tty.log" 2>&1
    ;;
*)
    # shellcheck disable=SC2086
    docker run --rm -u "$(id -u):$(id -g)" -v "$AKATSUKI_ROOT:$AKATSUKI_ROOT" -w "$AKATSUKI_ROOT" -e BLOG_OUT ${AKATSUKI_LABEL:+--label "$AKATSUKI_LABEL"} $KVM_OPTS "$IMAGE" \
        $CONSOLE_RUBY integration/task_console.rb $MAKE_ARGS > "$TMP/tty.log" 2>&1
    ;;
esac
STATUS=$?
grep "^task_console:" "$TMP/tty.log"
[ "$STATUS" -eq 0 ] && ok "rails console on a terminal" || { tail -60 "$TMP/tty.log" | cat -v; ng "rails console on a terminal"; }

if [ "$FAILED" -eq 0 ]; then
    echo "task: OK (rake, runner, exit status, console from a pipe and on a terminal)"
else
    echo "task: FAILED (logs in $TMP)"
    exit 1
fi
