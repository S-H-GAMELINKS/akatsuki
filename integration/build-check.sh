#!/bin/sh
# Runs akatsuki build on the test apps with the builder image and checks the outputs (GitHub Actions CI; same locally).
# No VM is booted, so KVM is not needed. Like users do, builds via docker run from the host entry point (exe/akatsuki).
#
# Usage (from the repository root; build the builder image first with make -C builder image):
#   sh integration/build-check.sh [blog] [cxx-app]      (default: both)
#
# Work directory is APP/.akatsuki/ci, outputs go to APP/.akatsuki/ci/dist (boot.img, loader.img, sel4_32.elf, manifest.json).
# Checks (integration/check_build.rb): outputs match manifest.json, manifest.json lists components and gems,
# secrets (master.key and its value, *.env) are in neither the boot image's source archive nor the outputs
set -eu

build_blog() {
    APP=integration/apps/blog
    W=$APP/.akatsuki/ci
    # Secrets are not put into the boot image (not needed for the build). Create a key so we can check it is absent
    ruby integration/credentials.rb --if-missing "$APP/config"
    ruby exe/akatsuki build "$APP" -o "$W" --output "$W/dist"
    ruby integration/check_build.rb "$W/dist" --archive "$W/build/ruby_archive.cpio" \
        --secret-file "$APP/config/master.key" \
        --component jemalloc --component "GNU GRUB" \
        --gem rails --gem puma --gem sqlite3
}

build_cxx_app() {
    APP=integration/apps/cxx-app
    W=$APP/.akatsuki/ci
    mkdir -p "$W/test-gems"
    (cd integration/gems/akatsuki_cxx_test && gem build akatsuki_cxx_test.gemspec -o "$OLDPWD/$W/test-gems/akatsuki_cxx_test-0.1.0.gem")
    ruby exe/akatsuki build "$APP" -o "$W" --gems "$W/test-gems" --output "$W/dist"
    ruby integration/check_build.rb "$W/dist" --archive "$W/build/ruby_archive.cpio" \
        --component "libc++" --component ICU --component libvips --component GLib --component libexif \
        --gem akatsuki_cxx_test --gem sassc --gem charlock_holmes --gem ruby-vips --gem ffi
}

[ $# -gt 0 ] || set -- blog cxx-app
for app in "$@"; do
    echo "== build-check: $app"
    case $app in
    blog) build_blog ;;
    cxx-app) build_cxx_app ;;
    *) echo "build-check: unknown app $app (blog or cxx-app)" >&2; exit 2 ;;
    esac
done
echo "build-check: OK"
