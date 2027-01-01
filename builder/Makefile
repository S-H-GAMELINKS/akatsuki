# Builds the Akatsuki builder image (run on the host; requires Docker)
#
#   make image          build the image ($(IMAGE))
#   make test           akatsuki build hello-rails in the image and check it with test.sh (uses KVM if available)
#   make test-blog      akatsuki build integration/apps/blog in the image and check forms and persistence (../integration/blog-test.sh)
#   make test-all       run all tests (test, test-blog, ..., test-ch, test-libvirt) in parallel (../integration/test_all.rb)
#   make shell          a shell inside the image (the repository is visible at /opt/akatsuki-src)
#   make push           push the image to a registry (PUSH_IMAGE; used by CI's .github/workflows/builder-image.yml)
#
# For the Microkit SDK tarball, ../sdk.tar.gz outside the repository is used if it exists. Otherwise (CI etc.), it is
# fetched from the seL4/microkit GitHub releases. Either way, the checksum is verified before it is copied into the build
# context (this directory). The location can be changed with MICROKIT_SDK_TARBALL.
#
# The version (../lib/akatsuki/version.rb) goes into the image label (org.opencontainers.image.version) and akatsuki --version.
# When used in CI, pin by digest (the sha256:... printed by docker push), not by tag (specification N-3, section 14.26)

AKATSUKI_ROOT := $(abspath ..)
# The version is the same as the gem's (../lib/akatsuki/version.rb). The host entry point's (../exe/akatsuki) default image is akatsuki/builder:<version>
VERSION := $(shell sed -n 's/^ *VERSION = "\(.*\)"/\1/p' $(AKATSUKI_ROOT)/lib/akatsuki/version.rb)
IMAGE ?= akatsuki/builder:$(VERSION)
MICROKIT_SDK_TARBALL ?= $(AKATSUKI_ROOT)/../sdk.tar.gz
MICROKIT_SDK_URL := https://github.com/seL4/microkit/releases/download/2.4.0/microkit-sdk-2.4.0-linux-x86-64.tar.gz
MICROKIT_SDK_SHA256 := 10bc305713965a01e52b6c7567cea4952b0cc4dde4befa2e6e72b8dce2715f6b

# --progress=plain: print each step's output in full (so the offending line is visible on failure)
DOCKER_BUILD_FLAGS ?= --progress=plain
# REVISION: source revision (the git commit in CI; label org.opencontainers.image.revision)
REVISION ?= unknown
# Cloud Hypervisor binary, control tool and firmware (fetched by cloud-hypervisor/% below)
CH_FILES := cloud-hypervisor/cloud-hypervisor-static cloud-hypervisor/ch-remote-static cloud-hypervisor/CLOUDHV.fd
# If the upstream sources (../vendor) are missing, ../tools/vendor.rb fetches them (same as rake vendor; fetched files are verified by SHA-256)
image: microkit-sdk-2.4.0.tar.gz $(CH_FILES) Dockerfile
	ruby $(AKATSUKI_ROOT)/tools/vendor.rb
	docker build $(DOCKER_BUILD_FLAGS) -f Dockerfile -t $(IMAGE) \
		--build-arg AKATSUKI_VERSION=$(VERSION) --build-arg AKATSUKI_REVISION=$(REVISION) $(AKATSUKI_ROOT)

microkit-sdk-2.4.0.tar.gz:
	if [ -f $(MICROKIT_SDK_TARBALL) ]; then cp $(MICROKIT_SDK_TARBALL) $@.tmp; \
	else echo "$(MICROKIT_SDK_TARBALL) not found; fetching $(MICROKIT_SDK_URL)"; curl -fL -o $@.tmp $(MICROKIT_SDK_URL); fi
	echo "$(MICROKIT_SDK_SHA256)  $@.tmp" | sha256sum -c -
	mv $@.tmp $@

# Cloud Hypervisor (VMM=ch for akatsuki test; docs/spec.md §12.11). Fetched from the GitHub releases and placed in
# the build context after verifying the checksum (versions match ../docs/cloud-hypervisor.md). The binary and control
# tool are statically linked; the firmware is OVMF for Cloud Hypervisor (boots the UEFI build of GRUB in boot.img)
CH_RELEASE := https://github.com/cloud-hypervisor/cloud-hypervisor/releases/download/v55.0
CH_FIRMWARE_RELEASE := https://github.com/cloud-hypervisor/edk2/releases/download/ch-97eeb7b09
CH_SHA256_cloud-hypervisor-static := ce7133bf535ed5a4e2a63ea1f26025445a5b1241f73ddfb81ff2fbcb2e803a59
CH_SHA256_ch-remote-static := 2a77651c6a628a5a0edf9ec07b79a2996104577662489ec670ae65511f17ba69
CH_SHA256_CLOUDHV.fd := dc2fc8f0e43b96712d9fccc52a3a590769606412b3e1bc911d217addd3bef624
cloud-hypervisor/%:
	@mkdir -p cloud-hypervisor
	curl -fL -o $@.tmp $(if $(filter CLOUDHV.fd,$*),$(CH_FIRMWARE_RELEASE),$(CH_RELEASE))/$*
	echo "$(CH_SHA256_$*)  $@.tmp" | sha256sum -c -
	mv $@.tmp $@

# Push to a registry. Tag PUSH_IMAGE (e.g. ghcr.io/OWNER/akatsuki-builder) with the version and REVISION.
# Print the digest after pushing (CI pins to it)
PUSH_IMAGE ?=
push:
	@test -n "$(PUSH_IMAGE)" || { echo "Specify PUSH_IMAGE (e.g. ghcr.io/OWNER/akatsuki-builder)"; false; }
	docker tag $(IMAGE) $(PUSH_IMAGE):$(VERSION)
	docker push $(PUSH_IMAGE):$(VERSION)
	$(if $(filter-out unknown,$(REVISION)),docker tag $(IMAGE) $(PUSH_IMAGE):$(REVISION) && docker push $(PUSH_IMAGE):$(REVISION))
	@echo "pushed: $$(docker image inspect --format '{{index .RepoDigests 0}}' $(PUSH_IMAGE):$(VERSION))"

# Build hello-rails with akatsuki in the image and check it with the same test.sh. The work directory is integration/apps/hello-rails/build-docker
# (it uses paths inside the container, so it is kept apart from app/.akatsuki built in the seL4 build container).
# The secret (RAILS_MASTER_KEY) is created from app/config/master.key and passed via the configuration area of the disk.
# MAKE_ARGS is passed to runtime.mk (make test MAKE_ARGS='KVM=1 BLK_DRIVER=virtio').
# With VMM=ch, tests run on Cloud Hypervisor (make test-blog VMM=ch; adds runtime.mk's VMM=ch to MAKE_ARGS.
# Requires KVM and virtio-blk. exe/akatsuki (the host entry point) sets up a tap and DHCP in the container; docs/spec.md §12.11)
VMM ?= qemu
ifeq ($(VMM),ch)
override MAKE_ARGS := VMM=ch KVM=1 $(MAKE_ARGS)
endif
HELLO := $(AKATSUKI_ROOT)/integration/apps/hello-rails
test:
	ruby $(AKATSUKI_ROOT)/integration/credentials.rb --if-missing $(HELLO)/app/config
	umask 077 && printf 'RAILS_MASTER_KEY=%s\n' "$$(cat $(HELLO)/app/config/master.key)" > $(HELLO)/.docker-secrets.env
	cd $(HELLO) && AKATSUKI_IMAGE=$(IMAGE) ruby $(AKATSUKI_ROOT)/exe/akatsuki test app -o build-docker \
		--script test.sh --env-file .docker-secrets.env -- $(MAKE_ARGS)

# Build integration/apps/blog (a Rails 8 app created with rails new on the host), create an article via the form, and check that it survives a reboot
# (../integration/blog-test.sh). make test-blog MAKE_ARGS='KVM=1'
BLOG := $(AKATSUKI_ROOT)/integration/apps/blog
# Work directory for integration/apps/blog tests (-o of akatsuki test). test-all (../integration/test_all.rb) passes a
# separate location (integration/apps/blog/.akatsuki/t/slotN) to each test it runs in parallel
BLOG_OUT ?= $(BLOG)/.akatsuki
test-blog:
	cd $(AKATSUKI_ROOT) && AKATSUKI_IMAGE=$(IMAGE) ruby exe/akatsuki test integration/apps/blog -o $(BLOG_OUT) --script integration/blog-test.sh --stop-after 0 \
		--env-file $(BLOG)/.akatsuki/secrets.env -- $(MAKE_ARGS)

# Check Active Storage, Solid Queue (async mode inside Puma) and Action Cable of integration/apps/blog
# (../integration/blog-features-test.sh). Solid Queue settings are passed as environment variables, as with env in Kamal's deploy.yml
test-blog-features: $(BLOG)/.akatsuki/secrets.env
	cd $(AKATSUKI_ROOT) && AKATSUKI_IMAGE=$(IMAGE) ruby exe/akatsuki test integration/apps/blog -o $(BLOG_OUT) --script integration/blog-features-test.sh \
		--stop-after 0 --env-file $(BLOG)/.akatsuki/secrets.env -e SOLID_QUEUE_IN_PUMA=true -e SOLID_QUEUE_MODE=async \
		-- $(MAKE_ARGS)

# Check shutdown (ACPI power button -> SIGTERM -> normal Puma exit -> power off) with integration/apps/blog (../integration/shutdown-test.sh)
test-shutdown: $(BLOG)/.akatsuki/secrets.env
	cd $(AKATSUKI_ROOT) && AKATSUKI_IMAGE=$(IMAGE) ruby exe/akatsuki test integration/apps/blog -o $(BLOG_OUT) --script integration/shutdown-test.sh \
		--stop-after 0 --env-file $(BLOG)/.akatsuki/secrets.env -e SOLID_QUEUE_IN_PUMA=true -e SOLID_QUEUE_MODE=async \
		-- $(MAKE_ARGS)

# Check the deadline when it does not stop (simulate a process that ignores SIGTERM; the power PD cuts power after 3 seconds)
test-shutdown-timeout: $(BLOG)/.akatsuki/secrets.env
	cd $(AKATSUKI_ROOT) && AKATSUKI_IMAGE=$(IMAGE) ruby exe/akatsuki test integration/apps/blog -o $(BLOG_OUT) --script integration/shutdown-test.sh \
		--stop-after 0 --env-file $(BLOG)/.akatsuki/secrets.env \
		-e AKATSUKI_TEST_IGNORE_SIGTERM=1 -e AKATSUKI_STOP_TIMEOUT=3 -- SHUTDOWN_MODE=timeout $(MAKE_ARGS)

# Check the boot image configuration (akatsuki.yaml). Run the Rails feature tests of integration/apps/blog with a configuration
# larger than the default (../integration/akatsuki-large.yaml; 2GiB heap etc.) and check that the configuration appears in the boot output.
# The work directory is shared, so later tests rebuild it with the default configuration (only the glue code and PDs)
CONFIG_YAML ?= $(AKATSUKI_ROOT)/integration/akatsuki-large.yaml
test-config: $(BLOG)/.akatsuki/secrets.env
	cd $(AKATSUKI_ROOT) && AKATSUKI_IMAGE=$(IMAGE) ruby exe/akatsuki test integration/apps/blog -o $(BLOG_OUT) --config $(CONFIG_YAML) \
		--script integration/blog-features-test.sh --stop-after 0 --env-file $(BLOG)/.akatsuki/secrets.env \
		-e SOLID_QUEUE_IN_PUMA=true -e SOLID_QUEUE_MODE=async -- $(MAKE_ARGS)
	@# The ruby PD prints names and values separately, so output from other PDs may get mixed in between (heap MiB=0100 2048, etc.).
	@# Accept it if the value is on the same line after the name
	@log=$(BLOG_OUT)/build/serial.log.1; failed=0; \
	for want in "config: heap MiB=.*2048" "config: tmpfs MiB=.*128" "config: jit MiB=.*96" "JIT memory reserved, MiB=.*96" "config: max threads=.*64" "config: max sockets=.*64" \
		"stop timeout 20 s, restart policy on-failure:3" "cannot run for 120 s"; do \
		if grep -aq "$$want" $$log; then echo "config: seen: $$want"; else echo "config: missing: $$want"; failed=1; fi; \
	done; \
	[ $$failed -eq 0 ] && echo "config: OK (akatsuki.yaml: heap 2GiB, tmpfs 128MiB, jit 96MiB, 64 threads, 64 sockets, restart/stop/watchdog defaults)"

# Leave built assets out of the boot image and reference them from a CDN (assets in akatsuki.yaml; ../integration/akatsuki-assets.yaml,
# ../integration/assets-test.sh). The work directory is shared, so later tests rebuild it with the default configuration
ASSETS_YAML ?= $(AKATSUKI_ROOT)/integration/akatsuki-assets.yaml
test-assets: $(BLOG)/.akatsuki/secrets.env
	cd $(AKATSUKI_ROOT) && AKATSUKI_IMAGE=$(IMAGE) ruby exe/akatsuki test integration/apps/blog -o $(BLOG_OUT) --config $(ASSETS_YAML) \
		--script integration/assets-test.sh --stop-after 0 --env-file $(BLOG)/.akatsuki/secrets.env -- $(MAKE_ARGS)

# Recovery from failures (../integration/restart-test.sh). For each kind in FAULTS, cause a failure on the first boot, then check that
# Rails runs after the restart. Finally, check that with AKATSUKI_RESTART=no it does not restart (skipped if RESTART_NO_TEST is empty).
# The watchdog is set to 5 seconds. test-all runs each kind of failure separately in parallel (FAULTS=segv RESTART_NO_TEST=, etc.)
FAULTS ?= segv abort hang panic exit oom
RESTART_NO_TEST ?= 1
test-restart: $(BLOG)/.akatsuki/secrets.env
	set -e; cd $(AKATSUKI_ROOT); for f in $(FAULTS); do \
		AKATSUKI_IMAGE=$(IMAGE) ruby exe/akatsuki test integration/apps/blog -o $(BLOG_OUT) --script integration/restart-test.sh \
			--stop-after 0 --env-file $(BLOG)/.akatsuki/secrets.env -e AKATSUKI_TEST_FAULT=$$f \
			-e AKATSUKI_WATCHDOG_TIMEOUT=5 -- RESTART_FAULT=$$f $(MAKE_ARGS); \
	done; \
	if [ -n "$(RESTART_NO_TEST)" ]; then \
		AKATSUKI_IMAGE=$(IMAGE) ruby exe/akatsuki test integration/apps/blog -o $(BLOG_OUT) --script integration/restart-test.sh \
			--stop-after 0 --env-file $(BLOG)/.akatsuki/secrets.env -e AKATSUKI_TEST_FAULT=exit -e AKATSUKI_RESTART=no \
			-- RESTART_FAULT=exit RESTART_POLICY=no $(MAKE_ARGS); \
	fi

# Check outbound communication (name resolution and HTTPS client) (../integration/outbound-test.sh). Requires outbound access
FETCH_URL ?= https://www.ruby-lang.org/en/
test-outbound: $(BLOG)/.akatsuki/secrets.env
	cd $(AKATSUKI_ROOT) && AKATSUKI_IMAGE=$(IMAGE) ruby exe/akatsuki test integration/apps/blog -o $(BLOG_OUT) --script integration/outbound-test.sh \
		--stop-after 0 --env-file $(BLOG)/.akatsuki/secrets.env -e AKATSUKI_TEST_FETCH=$(FETCH_URL) -- $(MAKE_ARGS)

# Check one-off tasks (akatsuki run APP COMMAND...; bin/rails db:prepare, runner, console) with integration/apps/blog
# (../integration/task-test.sh; rails console on a terminal is ../integration/task_console.rb)
test-task: $(BLOG)/.akatsuki/secrets.env
	cd $(AKATSUKI_ROOT) && AKATSUKI_IMAGE=$(IMAGE) SECRETS=$(BLOG)/.akatsuki/secrets.env MAKE_ARGS='$(MAKE_ARGS)' BLOG_OUT=$(BLOG_OUT) sh integration/task-test.sh

# Check PostgreSQL and MySQL (pg, trilogy, mysql2) (../integration/db-test.sh). Servers run in the host's Docker
# (PG_IMAGE, MYSQL_IMAGE; pulling the images requires network access). DBS selects the adapters to check. DB_TEST_ID is appended to
# the work directory and container names (test-all runs each adapter in parallel)
DBS ?= postgresql trilogy mysql2
test-db: $(BLOG)/.akatsuki/secrets.env
	cd $(AKATSUKI_ROOT) && AKATSUKI_IMAGE=$(IMAGE) SECRETS=$(BLOG)/.akatsuki/secrets.env MAKE_ARGS='$(MAKE_ARGS)' DBS='$(DBS)' DB_TEST_ID='$(DB_TEST_ID)' \
		sh integration/db-test.sh

# Check booting from the boot disk (boot.img; GRUB) on QEMU (without -kernel, as on cloud VMs).
# Run ../integration/shutdown-test.sh with UEFI (CD-ROM and disk) and BIOS (disk) (TEST_BOOT in runtime.mk)
BOOT_VARIANTS ?= FIRMWARE=uefi,BOOT_MEDIA=cdrom FIRMWARE=uefi,BOOT_MEDIA=disk FIRMWARE=bios,BOOT_MEDIA=disk
test-boot: $(BLOG)/.akatsuki/secrets.env
	@set -e; for v in $(BOOT_VARIANTS); do args=$$(echo $$v | tr , ' '); echo "==== boot disk: $$args ===="; \
		$(MAKE) --no-print-directory test-shutdown MAKE_ARGS="TEST_BOOT=1 $$args $(MAKE_ARGS)"; done

# Check data disk selection on QEMU. Also attach an unlabeled disk (boot.img) of the same kind at a lower slot than the
# data disk (QEMU_DECOY_DISK in runtime.mk), and run test-shutdown for NVMe and virtio-blk each
# (the pci PD reads both and picks the labeled data disk; this also matches VMs whose boot disk is NVMe (AWS Nitro))
DISK_CHOOSE_DRIVERS ?= nvme virtio
test-disk-choose: $(BLOG)/.akatsuki/secrets.env
	@set -e; for b in $(DISK_CHOOSE_DRIVERS); do echo "==== two disks: $$b ===="; \
		$(MAKE) --no-print-directory test-shutdown MAKE_ARGS="QEMU_DECOY_DISK=1 BLK_DRIVER=$$b $(MAKE_ARGS)"; done

# Check devices behind PCI bridges on QEMU (q35) (QEMU_PCI_TOPOLOGY in runtime.mk). Runs test-shutdown for each:
#   rootport: each device behind a PCIe root port (libvirt's q35 default). An unlabeled disk is also attached behind
#             another root port, and the data disk is picked across bridges (NVMe and virtio-blk)
#   pcibridge: everything behind a PCI bridge behind a root port (2 levels; several devices behind one bridge)
PCI_BRIDGE_VARIANTS ?= rootport,nvme,1 rootport,virtio,1 pcibridge,nvme,0 pcibridge,virtio,1
test-pci-bridge: $(BLOG)/.akatsuki/secrets.env
	@set -e; for v in $(PCI_BRIDGE_VARIANTS); do t=$${v%%,*}; r=$${v#*,}; b=$${r%%,*}; dc=$${r#*,}; \
		echo "==== PCI bridges: $$t, $$b, decoy disk $$dc ===="; \
		$(MAKE) --no-print-directory test-shutdown \
			MAKE_ARGS="QEMU_PCI_TOPOLOGY=$$t BLK_DRIVER=$$b QEMU_DECOY_DISK=$$dc $(MAKE_ARGS)"; done

# Check network setup by booting repeatedly (../integration/net-repeat-test.sh; a diagnostic tool, not run in CI).
# make test-net-repeat VMM=ch MAKE_ARGS='REPEAT=40'
test-net-repeat: $(BLOG)/.akatsuki/secrets.env
	cd $(AKATSUKI_ROOT) && AKATSUKI_IMAGE=$(IMAGE) ruby exe/akatsuki test integration/apps/blog -o $(BLOG_OUT) --script integration/net-repeat-test.sh \
		--stop-after 0 --env-file $(BLOG)/.akatsuki/secrets.env -- $(MAKE_ARGS)

# Data disk label (../integration/disk-mark-test.sh). Do not use an unlabeled disk (do not format it), power off without
# restarting, and check that the disk is unchanged
test-disk-mark: $(BLOG)/.akatsuki/secrets.env
	cd $(AKATSUKI_ROOT) && AKATSUKI_IMAGE=$(IMAGE) ruby exe/akatsuki test integration/apps/blog -o $(BLOG_OUT) --script integration/disk-mark-test.sh \
		--stop-after 0 --env-file $(BLOG)/.akatsuki/secrets.env -- $(MAKE_ARGS)

# Run the same tests as QEMU on Cloud Hypervisor (each invoked with VMM=ch; selectable with CH_TESTS).
# Cloud Hypervisor is included in the builder image (the host only needs Docker and /dev/kvm; the same in CI).
# Disks are listed with the boot disk first (CH_DISK_ORDER in runtime.mk). Finally, run test-shutdown with the data disk
# first (the pci PD picks the data disk regardless of order)
CH_TESTS ?= test-blog test-blog-features test-shutdown test-shutdown-timeout test-outbound test-restart test-disk-mark \
	test-config test-task
test-ch:
	@set -e; for t in $(CH_TESTS); do echo "==== $$t (Cloud Hypervisor) ===="; $(MAKE) --no-print-directory $$t VMM=ch; done; \
	echo "==== test-shutdown (Cloud Hypervisor, data disk first) ===="; \
	$(MAKE) --no-print-directory test-shutdown VMM=ch MAKE_ARGS='CH_DISK_ORDER=data-first $(MAKE_ARGS)'

# Check C++ extensions of gems (libc++, exceptions, threads, global initialization) (../integration/cxx-test.sh). gem build the test gem
# (../integration/gems/akatsuki_cxx_test) and run an app that loads it (../integration/apps/cxx-app)
test-cxx:
	cd $(AKATSUKI_ROOT) && AKATSUKI_IMAGE=$(IMAGE) MAKE_ARGS='$(MAKE_ARGS)' sh integration/cxx-test.sh

# Run all tests in parallel (../integration/test_all.rb; runs on the host's Ruby). Long tests are split into their individual runs, and run
# TEST_JOBS at a time (default 6), each in a separate work directory (integration/apps/blog/.akatsuki/t/slotN). Stops the rest on the first failure.
# Select by name (regular expression), e.g. make test-all TESTS='restart|boot' (list with ruby integration/test_all.rb --list)
TEST_JOBS ?= 6
# TEST_KERNEL: the Microkit kernel (KERNEL_CONFIG in runtime.mk). Default is release (2026-12-28; same as the benchmarks).
# To check with the debug kernel during development, use TEST_KERNEL=debug
TEST_KERNEL ?= release
# The test apps' credentials (master.key and credentials.yml.enc) are recreated with a new key every time (../integration/credentials.rb)
test-all:
	ruby $(AKATSUKI_ROOT)/integration/credentials.rb $(BLOG)/config $(HELLO)/app/config
	$(MAKE) --no-print-directory $(BLOG)/.akatsuki/secrets.env
	cd $(AKATSUKI_ROOT) && ruby integration/test_all.rb -j $(TEST_JOBS) --kernel $(TEST_KERNEL) $(if $(TESTS),'$(TESTS)')

# Check libvirt (GRUB boot disk, domain XML) with integration/apps/blog (../integration/libvirt-test.sh).
# libvirt runs in a --privileged container (no libvirt needed on the host; /dev/kvm is required)
test-libvirt: $(BLOG)/.akatsuki/secrets.env
	cd $(AKATSUKI_ROOT) && AKATSUKI_IMAGE=$(IMAGE) SECRETS=$(BLOG)/.akatsuki/secrets.env MAKE_ARGS='$(MAKE_ARGS)' sh integration/libvirt-test.sh

# Boot on Cloud Hypervisor (a VMM other than QEMU; docs/spec.md §12.11; ../docs/cloud-hypervisor.md).
#   make run-ch                      build integration/apps/blog and run it on Cloud Hypervisor (serial output to this terminal;
#                                    Ctrl-A P for the power button, Ctrl-A X to stop)
#   make run-ch CH_APP=apps/foo CH_SECRETS=... MAKE_ARGS='HEAP_MIB=1024'
#   make stop-ch                     press the ACPI power button from another terminal
# Same as akatsuki run APP -- VMM=ch (as in the tests, uses the builder image's Cloud Hypervisor and ch-net.sh's tap,
# DHCP and NAT. Previously a separate container (tools/cloud-hypervisor) and the host's Cloud Hypervisor were used, but
# NTP did not respond there). The data disk is APP/.akatsuki/build/disk.img (same as akatsuki run; make test
# recreates it). Secrets and environment variables (CH_ENV; a list of -e K=V) are rewritten into the configuration area every time.
# Rails is reachable at http://localhost:$(CH_PORT)/
CH_APP ?= integration/apps/blog
CH_SECRETS ?= $(AKATSUKI_ROOT)/$(CH_APP)/.akatsuki/secrets.env
CH_ENV ?=
CH_PORT ?= 8080
CH_CONTAINER ?= akatsuki-ch
run-ch: $(if $(filter integration/apps/blog,$(CH_APP)),$(BLOG)/.akatsuki/secrets.env)
	cd $(AKATSUKI_ROOT) && AKATSUKI_IMAGE=$(IMAGE) AKATSUKI_PORT=$(CH_PORT) AKATSUKI_CONTAINER=$(CH_CONTAINER) \
		ruby exe/akatsuki run $(CH_APP) --env-file $(CH_SECRETS) $(CH_ENV) -- VMM=ch KVM=1 $(MAKE_ARGS)

# The API socket is under /tmp/akatsuki-ch.XXXXXX, like serial_relay's (CH_CONSOLE in runtime.mk)
stop-ch:
	docker exec $(CH_CONTAINER) sh -c '/opt/cloud-hypervisor/ch-remote-static --api-socket /tmp/akatsuki-ch.*/api.sock power-button'

# blog's secret (RAILS_MASTER_KEY), passed via the configuration area of the disk. Placing it directly in the app directory
# would put it in the archive, so it goes in the work directory that is not copied (.akatsuki)
test-blog: $(BLOG)/.akatsuki/secrets.env
$(BLOG)/.akatsuki/secrets.env: $(BLOG)/config/master.key
	@mkdir -p $(dir $@)
	umask 077 && printf 'RAILS_MASTER_KEY=%s\n' "$$(cat $<)" > $@
# When running a single test, create the key if missing (test-all recreates it every time)
$(BLOG)/config/master.key:
	ruby $(AKATSUKI_ROOT)/integration/credentials.rb --if-missing $(BLOG)/config

shell:
	docker run --rm -it -v $(AKATSUKI_ROOT):/opt/akatsuki-src -w /opt/akatsuki $(IMAGE) bash

.PHONY: image push test test-blog test-blog-features test-shutdown test-shutdown-timeout test-outbound test-restart test-config test-assets test-cxx test-task test-db test-boot test-disk-mark test-disk-choose test-pci-bridge test-net-repeat test-ch test-libvirt test-all run-ch stop-ch shell
