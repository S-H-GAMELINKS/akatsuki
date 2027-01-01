#!/bin/sh
# libvirt test (docs/spec.md §11.8)
#
# Creates the boot disk (GRUB), the data disk and the domain XML for integration/apps/blog with akatsuki libvirt, and runs them on libvirt:
#   1. virsh define and virsh start. seL4 and Akatsuki boot from GRUB and Rails listens
#   2. Connects over HTTP to the VM address (libvirt default NAT; DHCP) (/up and the post index)
#   3. virsh shutdown (ACPI power button) stops Puma and powers off
#   4. After another virsh start, the data on the data disk (SQLite) is still there
# So the host does not need libvirt, libvirt runs in a container (integration/libvirt/Dockerfile; --privileged, /dev/kvm).
#
# Usage (from the repository root): SECRETS=integration/apps/blog/.akatsuki/secrets.env sh integration/libvirt-test.sh
#   (called by make -C builder test-libvirt)
set -u
cd "$(dirname "$0")/.."
AKATSUKI_ROOT=$(pwd)
SECRETS=${SECRETS:?SECRETS (the env file with RAILS_MASTER_KEY) is required}
LIBVIRT_IMAGE=${LIBVIRT_IMAGE:-akatsuki/libvirt-test:dev}
CT=akatsuki-libvirt-test
NAME=akatsuki-blog-test
WORK=integration/apps/blog/.akatsuki/libvirt-test
LOG=$AKATSUKI_ROOT/$WORK/serial.log
BOOT_TIMEOUT=${BOOT_TIMEOUT:-300}
FAILED=0

ok() { echo "libvirt: ok: $*"; }
# The serial log is created by libvirt (root in the container) and readable only by its owner, so read it inside the container
serial() { docker exec "$CT" cat "$LOG" 2> /dev/null | tr -d '\r'; }
fail() { echo "libvirt: FAILED: $*"; serial | tail -30; exit 1; }
# Restore ownership of files created by libvirt (root in the container) (the serial log), then remove the container
cleanup() {
    docker exec "$CT" chown -R "$(id -u):$(id -g)" "$AKATSUKI_ROOT/$WORK" > /dev/null 2>&1
    docker rm -f "$CT" > /dev/null 2>&1
}
trap cleanup EXIT INT TERM
mkdir -p "$WORK"
rm -f "$LOG" 2> /dev/null

# 1. Boot disk, data disk, domain XML
ruby exe/akatsuki libvirt integration/apps/blog --name "$NAME" --env-file "$SECRETS" \
    -e SOLID_QUEUE_IN_PUMA=true -e SOLID_QUEUE_MODE=async -- KVM=1 LIBVIRT_SERIAL_LOG="$LOG" ${MAKE_ARGS:-} > "$WORK/build.log" 2>&1 ||
    { tail -30 "$WORK/build.log"; fail "akatsuki libvirt"; }
XML=$(sed -n 's/^akatsuki libvirt: \(.*domain\.xml\)$/\1/p' "$WORK/build.log" | tail -1)
[ -f "$XML" ] || fail "no domain XML in the output"
ok "akatsuki libvirt: $XML"

# 2. libvirt (container)
docker build -q -t "$LIBVIRT_IMAGE" integration/libvirt > /dev/null || fail "building $LIBVIRT_IMAGE"
cleanup
# --init: libvirt hands exited QEMU processes over to PID 1 of the container. Unless PID 1 reaps exited processes,
# libvirt keeps waiting for QEMU to exit (it hangs after virsh shutdown)
docker run -d --init --name "$CT" --privileged --device /dev/kvm -v "$AKATSUKI_ROOT:$AKATSUKI_ROOT" "$LIBVIRT_IMAGE" sleep infinity > /dev/null ||
    fail "starting the libvirt container"
docker exec "$CT" sh -c 'virtlogd -d && libvirtd -d && sleep 2 && virsh -q net-start default' > "$WORK/libvirtd.log" 2>&1 ||
    { cat "$WORK/libvirtd.log"; fail "starting libvirtd"; }
ok "libvirt $(docker exec "$CT" virsh version --daemon | sed -n 's/^Running against daemon: *//p') in a container"
v() { docker exec "$CT" virsh -q "$@"; }

v define "$XML" > /dev/null || fail "virsh define"
v start "$NAME" > /dev/null || fail "virsh start"

wait_log() { # $1: string to look for, $2: which occurrence (default 1)
    i=0
    while [ "$(serial | grep -ac "$1")" -lt "${2:-1}" ]; do
        i=$((i + 1))
        [ "$i" -lt "$BOOT_TIMEOUT" ] || fail "timed out waiting for \"$1\""
        sleep 1
    done
}
wait_log "Booting .Akatsuki"
ok "GRUB booted the boot disk"
wait_log "Listening on"
IP=$(serial | sed -n 's/.*DHCP finished, IP address is \([0-9.]*\).*/\1/p' | tail -1)
[ -n "$IP" ] || fail "no address in the log"
ok "seL4 and Rails started; the VM got $IP from libvirt's network"

# 3. HTTP
code=$(docker exec "$CT" curl -s -o /dev/null -w '%{http_code}' "http://$IP:3000/up")
[ "$code" = "200" ] && ok "GET http://$IP:3000/up -> 200" || fail "GET /up returned $code"
docker exec "$CT" curl -s -o /dev/null -w '%{http_code}' "http://$IP:3000/posts" | grep -q 200 &&
    ok "GET /posts -> 200" || fail "GET /posts"
# Create one post (to check it survives the next boot). Uses the form's CSRF token and cookie
docker exec "$CT" sh -c "
    curl -s -c /tmp/c -b /tmp/c http://$IP:3000/posts/new > /tmp/new.html &&
    token=\$(sed -n 's/.*name=\"authenticity_token\" value=\"\\([^\"]*\\)\".*/\\1/p' /tmp/new.html | head -1) &&
    curl -s -o /dev/null -w '%{http_code}' -c /tmp/c -b /tmp/c --data-urlencode \"authenticity_token=\$token\" \
        --data-urlencode 'post[title]=from libvirt' --data-urlencode 'post[body]=persisted on the data disk' \
        http://$IP:3000/posts" | grep -q 302 && ok "created a post through the form" || fail "creating a post"

# 4. virsh shutdown (ACPI power button)
v shutdown "$NAME" > /dev/null || fail "virsh shutdown"
i=0
until v domstate "$NAME" | grep -q "shut off"; do
    i=$((i + 1)); [ "$i" -lt 60 ] || fail "the VM did not power off"; sleep 1
done
serial | grep -aq "stopped by the power button" && ok "virsh shutdown: Puma stopped and the VM powered off" ||
    fail "no graceful stop in the log"

# 5. Boot again; the data is still there
before=$(serial | grep -ac "Listening on")
v start "$NAME" > /dev/null || fail "virsh start (2)"
sleep 2
# libvirt recreates the log on every boot (append='off'). If it were not recreated, the previous boot's lines would be counted too
if serial | grep -aq "stopped by the power button"; then wait_log "Listening on" $((before + 1)); else wait_log "Listening on" 1; fi
IP=$(serial | sed -n 's/.*DHCP finished, IP address is \([0-9.]*\).*/\1/p' | tail -1)
docker exec "$CT" curl -s "http://$IP:3000/posts" | grep -q "from libvirt" &&
    ok "after a restart, the post is still there (data disk)" || fail "the post was not found after the restart"
v destroy "$NAME" > /dev/null 2>&1
v undefine "$NAME" > /dev/null 2>&1

echo "libvirt: OK (GRUB boot disk, libvirt network, HTTP, virsh shutdown, persistence across restarts)"
