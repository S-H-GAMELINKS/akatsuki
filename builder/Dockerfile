# syntax=docker/dockerfile:1
#
# Akatsuki builder image (docs/spec.md §10.2)
#
# The host only needs Docker. The image contains everything needed to build and check:
#   - x86_64 gcc (musl and CRuby), clang and GNU binutils (glue code and sDDF), llvm-dwarfdump and python3 (acacia)
#   - bison and flex (configure of PostgreSQL's libpq), cmake (MariaDB Connector/C)
#   - meson, ninja, pkg-config (glib and libvips), nasm (SIMD of libjpeg-turbo)
#   - libpq-dev and libmariadb-dev (for when bundle install in the build stage builds pg and mysql2 with the host Ruby;
#     corresponds to libpq-dev and default-libmysqlclient-dev in the build stage of the Dockerfile Rails generates)
#   - GRUB (for BIOS and UEFI), xorriso, mtools (the boot disk boot.img; boots on libvirt and cloud VMs without QEMU's
#     -kernel), OVMF (UEFI firmware; checked with make run-boot FIRMWARE=uefi)
#   - Microkit SDK 2.4.0, sDDF, acacia, lwIP, FatFs (../vendor)
#   - prebuilt musl, CRuby 4.0.10 and external C libraries (../cruby; built only once, here)
#   - a CRuby for the host (built by ../cruby; used to run the akatsuki command and extconf.rb)
#   - QEMU (akatsuki run / test)
#   - Cloud Hypervisor and its firmware, dnsmasq, iptables (VMM=ch for akatsuki test; docs/spec.md §12.11)
#   - the akatsuki command (../exe/akatsuki, ../lib) and the runtime (../runtime)
#
# The build context is the repository root (make image in builder/Makefile; exclusions are in ../.dockerignore). builder/Makefile
# verifies the checksum of the Microkit SDK tarball before placing it in builder/. Only apt-get uses the network (other sources are in ../vendor; make image fetches them first with ../tools/vendor.rb).

FROM debian:trixie-slim AS builder

RUN apt-get update -qq && \
    apt-get install --no-install-recommends -y \
      build-essential binutils clang-19 llvm-19 python3 perl patch xz-utils bzip2 file ca-certificates \
      qemu-system-x86 curl libssl-dev zlib1g-dev libyaml-dev bison flex cmake libpq-dev libmariadb-dev \
      meson ninja-build pkgconf nasm \
      grub-pc-bin grub-efi-amd64-bin grub-common xorriso mtools ovmf && \
    rm -rf /var/lib/apt/lists/*

# Microkit SDK (runtime.mk's default location $(AKATSUKI_ROOT)/../microkit-sdk-2.4.0 = /opt/microkit-sdk-2.4.0)
COPY builder/microkit-sdk-2.4.0.tar.gz /tmp/
# The tarball's directories are drwxr--r-- (others cannot enter them), so to make them usable with the host user's uid,
# make them readable and enterable by everyone in the same step
RUN tar xzf /tmp/microkit-sdk-2.4.0.tar.gz -C /opt && rm /tmp/microkit-sdk-2.4.0.tar.gz && \
    chmod -R a+rX /opt/microkit-sdk-2.4.0 && \
    test -x /opt/microkit-sdk-2.4.0/bin/microkit && \
    test -r /opt/microkit-sdk-2.4.0/board/x86_64_generic/debug/include/microkit.h

WORKDIR /opt/akatsuki

# Rust (to build CRuby's YJIT; YJIT is written in Rust and linked into CRuby as the static library libyjit.a).
# Pin the rustup version and SHA-256, and install only Rust 1.100.1 and the musl target (to match the Ruby PD's musl)
ARG RUSTUP_VERSION=1.29.4
ARG RUSTUP_SHA256=dd881cd289f588cae10e098b675fe77e2dc66cba7246a2ef2381f33a0f363c13
ARG RUST_VERSION=1.100.1
ENV RUSTUP_HOME=/opt/rust/rustup CARGO_HOME=/opt/rust/cargo PATH=/opt/rust/cargo/bin:$PATH
RUN curl -sSfL -o /tmp/rustup-init \
      https://static.rust-lang.org/rustup/archive/${RUSTUP_VERSION}/x86_64-unknown-linux-gnu/rustup-init && \
    echo "${RUSTUP_SHA256}  /tmp/rustup-init" | sha256sum -c - && \
    chmod +x /tmp/rustup-init && \
    /tmp/rustup-init -y --no-modify-path --profile minimal --default-toolchain ${RUST_VERSION} \
      --target x86_64-unknown-linux-musl && \
    rm /tmp/rustup-init && chmod -R a+rX /opt/rust && rustc --version

# musl, external C libraries and CRuby (these take a long time, so build them before the other files to cache the layers)
COPY vendor vendor
COPY mk mk
COPY cruby cruby
# OUT is the same absolute path that runtime.mk (../cruby/cruby.mk) passes (keeps target names identical and avoids rebuilds)
RUN make -C cruby OUT=/opt/akatsuki/cruby/build -j"$(nproc)" && \
    chmod -R a+rwX cruby/build

# Cloud Hypervisor (VMM=ch for akatsuki test; docs/spec.md §12.11). Added here to keep the CRuby layers cached.
# builder/Makefile verifies the checksums of the binary and firmware and places them. The binary runs with the host user's uid,
# so grant it CAP_NET_ADMIN to use tap (effective only when the container has --cap-add NET_ADMIN; exe/akatsuki
# adds it with VMM=ch). akatsuki-ch-net (../tools/cloud-hypervisor) sets up tap, NAT and DHCP (dnsmasq) as root.
# git: fetches gems from git: / github: in the Gemfile (only during akatsuki build; lib/akatsuki/gems.rb). Added here for the same reason
RUN apt-get update -qq && \
    apt-get install --no-install-recommends -y dnsmasq-base iptables iproute2 libcap2-bin git && \
    rm -rf /var/lib/apt/lists/*
COPY --chmod=755 builder/cloud-hypervisor/cloud-hypervisor-static builder/cloud-hypervisor/ch-remote-static \
     /opt/cloud-hypervisor/
COPY --chmod=644 builder/cloud-hypervisor/CLOUDHV.fd /opt/cloud-hypervisor/
# Once the capability is granted, it cannot run in containers without NET_ADMIN (including inside docker build) (126), so check the version first
RUN /opt/cloud-hypervisor/cloud-hypervisor-static --version && \
    setcap cap_net_admin+ep /opt/cloud-hypervisor/cloud-hypervisor-static

# Runtime, build tools and the akatsuki command (the test apps in ../integration are not included)
# Runs with the host user's uid (docker run -u in exe/akatsuki). COPYed files are readable by everyone.
# Only cruby/build is written to (cruby's make checks the record of configure arguments every time; made writable in the step above).
# Doing chmod -R in a separate step would duplicate every file into a new layer, so execute permission is set with COPY --chmod
COPY tools tools
COPY runtime runtime
COPY lib lib
COPY --chmod=755 exe exe

# Version (builder/Makefile passes the version from ../lib/akatsuki/version.rb and the git commit). Goes into akatsuki --version and the artifacts' manifest.json
ARG AKATSUKI_VERSION=dev
ARG AKATSUKI_REVISION=unknown
LABEL org.opencontainers.image.title="Akatsuki builder" \
      org.opencontainers.image.description="Builds seL4 Microkit boot images that run Ruby on Rails apps" \
      org.opencontainers.image.version="${AKATSUKI_VERSION}" \
      org.opencontainers.image.revision="${AKATSUKI_REVISION}"

# akatsuki (../exe/akatsuki) runs on the host CRuby (built by ../cruby). With AKATSUKI_IN_BUILDER=1, the command runs
# in place without starting the builder image again
ENV PATH=/opt/akatsuki/exe:/opt/akatsuki/cruby/build/host-ruby/bin:$PATH \
    AKATSUKI_IN_BUILDER=1 \
    AKATSUKI_REVISION=${AKATSUKI_REVISION} \
    HOME=/tmp
WORKDIR /work
CMD ["akatsuki", "--help"]
