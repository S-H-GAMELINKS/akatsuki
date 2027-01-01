#!/bin/sh
# Checks C++ extensions in gems (libc++, exceptions, threads, global initialisation) (test-cxx in builder/Makefile)
#
# Runs gem build on integration/gems/akatsuki_cxx_test and runs integration/apps/cxx-app on Akatsuki (it loads that gem and
# sassc, charlock_holmes and ruby-vips, which use C++ libraries, and prints the results). The expected values are those from plain Ruby
# on Linux. Fetches gems from rubygems.org (sassc, ffi, charlock_holmes, ruby-vips, logger) (needs network access)
set -u
MAKE_ARGS=${MAKE_ARGS:-}
OUT=${CXX_OUT:-integration/apps/cxx-app/.akatsuki}
GEMS=$OUT/test-gems
LOG=$OUT/cxx-test.log
mkdir -p "$GEMS"
FAILED=0
ok() { echo "cxx: ok: $*"; }
ng() { echo "cxx: FAILED: $*"; FAILED=1; }

(cd integration/gems/akatsuki_cxx_test && gem build akatsuki_cxx_test.gemspec -o "$OLDPWD/$GEMS/akatsuki_cxx_test-0.1.0.gem") \
    > "$OUT/gem-build.log" 2>&1 || { cat "$OUT/gem-build.log"; echo "cxx: FAILED: gem build"; exit 1; }

# shellcheck disable=SC2086
ruby exe/akatsuki run integration/apps/cxx-app -o "$OUT" --gems "$GEMS" -- $MAKE_ARGS < /dev/null > "$LOG" 2>&1
STATUS=$?
grep -a "gemext: akatsuki_cxx_test\|gemext: sassc\|gemext: charlock" "$LOG"
expect() {
    if tr -d '\r' < "$LOG" | grep -q "^CXX $1=$2\$"; then ok "$1 = $2"; else ng "$1 (expected $2; got $(tr -d '\r' < "$LOG" | grep -a "^CXX $1=" | head -1))"; fi
}
expect static_init 42
expect exceptions "custom:deep,rethrow:inner,at,any"
expect threads "sum:10000,tls:0,flag:1"
expect containers "a1b2c3:1359"
expect raise "C++: boom"
expect urandom "16,true"
expect sass ".a{width:20px}.a .b{color:#ff0000}"
expect icu_detect Shift_JIS
expect icu_convert true
expect icu_translit "AEroskobing cafe"
tr -d '\r' < "$LOG" | grep -q "^CXX gems_done$" || ng "sassc and charlock_holmes did not finish"
expect vips_lib "true,true"
expect vips_formats ".jpg:64x48x3:jpegload_buffer,.png:64x48x3:pngload_buffer,.webp:64x48x3:webpload_buffer"
expect vips_gif "1x1:gifload_buffer"
expect vips_thumb 32x24
expect vips_exif_rotate 24x32
tr -d '\r' < "$LOG" | grep -q "^CXX vips_done$" || ng "ruby-vips did not finish"
expect link EPERM
tr -d '\r' < "$LOG" | grep -q "^CXX done$" || ng "the check did not finish (status $STATUS)"
if [ "$FAILED" -ne 0 ]; then
    tail -40 "$LOG"
    echo "cxx: FAILED (log: $LOG)"
    exit 1
fi
echo "cxx: OK (static initializers, exceptions, threads, thread_local, atomic wait, containers, C++ to Ruby errors, sassc, charlock_holmes, ruby-vips)"
