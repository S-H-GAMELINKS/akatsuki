#!/bin/sh
# Test of assets in akatsuki.yaml (precompiled assets left out of the boot image and referenced from a CDN) (--script for akatsuki test).
# Used on integration/apps/blog built with integration/akatsuki-assets.yaml (assets.include: false, cdn_host: https://cdn.akatsuki.test):
#   - public/assets in the archive (build/rootfs) has no assets, only the manifest (.manifest.json)
#   - the removed assets are written to assets/ in the work directory, with paths relative to public/
#   - the boot image's environment variables contain cdn_host (AKATSUKI_ASSET_HOST and AKATSUKI_TEST_CDN from host_env)
#   - asset URLs in the HTML of GET / point to the CDN, and boot prints that asset_host was set
#   - GET /assets/<CSS> to Puma inside the VM returns 404, since the asset is not in the archive
# Usage (from the repository root):
#   make -C builder test-assets
set -u
. "$(dirname "$0")/lib/vm.sh"

LOG=${LOG:-build/serial.log}
BOOT_TIMEOUT=${BOOT_TIMEOUT:-900}
BASE=$VM_URL
BUILD=$(dirname "$LOG")
OUT=$(cd "$BUILD/.." && pwd)
TMP=$BUILD/assets-test
CDN=https://cdn.akatsuki.test

TAIL_PID=
cleanup() {
    vm_stop
    [ -n "$TAIL_PID" ] && kill "$TAIL_PID" 2> /dev/null
    TAIL_PID=
}
trap cleanup EXIT INT TERM

fail() {
    echo "assets-test: $*"
    cleanup
    echo "assets-test: FAILED (serial log: $LOG.1)"
    exit 1
}

mkdir -p "$TMP"
rm -f "$TMP"/*

# ---- Build results (before booting the VM) ----
assets_in_image=$(find "$BUILD/rootfs/rails/public/assets" -type f ! -name '.manifest.json' 2> /dev/null | wc -l)
[ -f "$BUILD/rootfs/rails/public/assets/.manifest.json" ] || fail "the image has no public/assets/.manifest.json"
[ "$assets_in_image" -eq 0 ] || fail "the image still has $assets_in_image asset files in public/assets"
css=$(cd "$OUT/assets" 2> /dev/null && find assets -name '*.css' | head -1)
[ -n "$css" ] || fail "no CSS in $OUT/assets (the assets to upload to the CDN)"
echo "assets-test: the image has only the manifest; $(find "$OUT/assets" -type f | wc -l) files exported to $OUT/assets"
grep -q "^AKATSUKI_ASSET_HOST=$CDN$" "$OUT/environment" || fail "AKATSUKI_ASSET_HOST is not $CDN in the image environment"
grep -q "^AKATSUKI_TEST_CDN=$CDN$" "$OUT/environment" || fail "host_env (AKATSUKI_TEST_CDN) is not $CDN in the image environment"

# ---- VM ----
log="$LOG.1"
rm -f "$log"
vm_start "$log"
tail -n +1 -f "$log" &
TAIL_PID=$!
i=0
until grep -q "Listening on" "$log" 2> /dev/null; do
    vm_running || fail "the VM ($VMM) exited before 'Listening on'"
    [ "$i" -lt "$BOOT_TIMEOUT" ] || fail "timed out waiting for 'Listening on'"
    sleep 1
    i=$((i + 1))
done
sleep 1

code=$(curl -s --max-time 60 -o "$TMP/index.html" -w '%{http_code}' "$BASE/")
echo "assets-test: GET / -> HTTP $code"
[ "$code" = "200" ] || fail "GET / returned $code"
grep -q "$CDN/assets/" "$TMP/index.html" || { grep -o '<link[^>]*>' "$TMP/index.html" | head -5; fail "the page does not refer to assets on $CDN"; }
grep -q "asset_host: $CDN" "$log" || fail "no 'asset_host: $CDN' at startup"
echo "assets-test: the page refers to $(grep -o "$CDN/assets/[^\"']*" "$TMP/index.html" | head -1)"

code=$(curl -s --max-time 60 -o /dev/null -w '%{http_code}' "$BASE/$css")
echo "assets-test: GET /$css from the VM -> HTTP $code"
[ "$code" = "404" ] || fail "GET /$css returned $code (expected 404: the asset is not in the image)"

cleanup
echo "assets-test: OK (assets are served from $CDN, not from the image)"
