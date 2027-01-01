# Build rules for the Akatsuki runtime (the app-independent part)
#
# The app's Makefile (written by akatsuki build into the work directory, default <app>/.akatsuki) sets its
# configuration and then includes this file. The build is split into an app-independent part (this directory) and an
# app part.
#
# Defined by the app's Makefile (those with ? have defaults):
#   AKATSUKI_ROOT    Root of the Akatsuki repository (/opt/akatsuki in the builder image)
#   APP_DIR?         App directory (default: the current directory)
#   APP_SRC?         Rails app (default $(APP_DIR)/app. Placed at /rails in the archive; like COPY . . in a Dockerfile)
#   APP_GEMFILE?     Gemfile that determines the gems (default $(APP_SRC)/Gemfile). The Gemfile.lock next to it is used,
#                    and /rails/Gemfile.lock in the archive is replaced with it (re-resolved by akatsuki build for the ruby platform)
#   APP_ENTRY?       Startup procedure (default $(APP_DIR)/entry.rb. /akatsuki/entry.rb in the archive; docker-entrypoint and CMD)
#   APP_ENVIRONMENT? Environment variables (default $(APP_DIR)/environment. /akatsuki/environment in the archive; ENV in a Dockerfile)
#   APP_ROOTFS?      Files overlaid on the archive (default $(APP_DIR)/rootfs. Like a base image; zoneinfo etc.)
#   GEMEXT_MODE?     How gem C extensions are built (auto: akatsuki gemext builds them automatically with extconf.rb; default.
#                    manual: use the app's hand-written table APP_GEMEXT)
#   APP_GEMEXT?      Hand-written table of gem C extensions (for GEMEXT_MODE=manual; default $(APP_DIR)/gemext.mk)
#   GEMS             Location of .gem files (gems in Gemfile.lock)
#   BUNDLE_WITHOUT?  Groups excluded by bundle install (default development; BUNDLE_WITHOUT in a Dockerfile)
#   NTP_SERVER?      NTP server (default pool.ntp.org)
#   BLK_DRIVER?      Disk driver (nvme or virtio; default nvme. Cloud VMs often use virtio-blk)
#   NET_SLOT?, BLK_SLOT?  QEMU PCI slots (default 0x5 and 0x7; arbitrary since the pci PD enumerates. NVME_SLOT is the old name of BLK_SLOT)
#   KVM?             1 runs QEMU with KVM (default 0: TCG). Needs /dev/kvm
#   TEST_BOOT?       1 boots make test's QEMU from the boot disk (boot.img) (FIRMWARE=bios|uefi,
#                    BOOT_MEDIA=cdrom|disk. Default 0: -kernel / -initrd)
#   VMM?             VMM for make test (qemu or ch; default qemu). ch is Cloud Hypervisor, which boots boot.img with UEFI
#                    firmware (KVM and virtio-blk. tap and DHCP are set up by exe/akatsuki (the host entry point))
#   KERNEL_CONFIG?   Microkit kernel configuration: debug (default; development) or release (benchmarks; PD output goes to sDDF serial)
#   RUBY_MALLOC?     Ruby PD malloc: jemalloc (default) or musl (musl's oldmalloc; for comparison)
#   RNG?, RNG_SLOT?  1 attaches virtio-rng to QEMU (default 1, slot 0x6)
#   DISK_SIZE_MIB?   Disk size
#   DISK_CONFIG?     File of environment variables written to the disk config area (secrets etc.; like docker run -e; default empty).
#                    Written when the disk is created. To rewrite it later, use make disk-config (data is kept)
#   TEST_SCRIPT?     Script called by make test (default $(APP_DIR)/test.sh)
#   TEST_RTC_BASE?   QEMU RTC time for make test (shifted to confirm NTP corrects it)
#   CA_BUNDLE?       CA certificate bundle for HTTPS clients (default /etc/ssl/certs/ca-certificates.crt; the builder's ca-certificates)
#
# Boot image configuration (akatsuki build sets these from the app's akatsuki.yaml; docs/spec.md §10.4):
#   HEAP_MIB?        Ruby PD memory (malloc and CRuby's GC; default 512). Restarts when exhausted (mem.c)
#   TMPFS_MIB?       In-memory writable area (/tmp, /rails/tmp, /rails/log, etc.; fs PD; default 64)
#   JIT_MIB?         YJIT machine code region (default 48; like YJIT's --yjit-exec-mem-size; include/jit.h)
#   MAX_THREADS?     Max Ruby PD threads (total of Puma, Solid Queue, Action Cable, etc.; default 32)
#   MAX_SOCKETS?     Max sockets (TCP and UDP; default 32). The file descriptor limit is this plus 32
#   QEMU_MEMORY_MIB? Memory given to the VM (QEMU for make run / test, Cloud Hypervisor, libvirt). By default computed from
#                    the build result (../tools/vm_memory.rb: regions + boot image + .bss + kernel + 64MiB margin, at least 800)
#
# Requirements: x86_64 clang (or gcc) and GNU binutils, python3 and llvm-dwarfdump (acacia),
# musl and CRuby outputs (../cruby; built by the first make if missing). All present in the seL4 build container

RUNTIME := $(abspath $(AKATSUKI_ROOT)/runtime)
RT_RUBY := $(RUNTIME)/ruby
RT_PD := $(RUNTIME)/pd
RT_INC := $(RUNTIME)/include
RT_MK := $(RUNTIME)/runtime.mk

APP_DIR ?= $(CURDIR)
APP_SRC ?= $(APP_DIR)/app
# Patterns excluded from the archive (.dockerignore syntax; akatsuki build writes them from exclude in akatsuki.yaml).
# Empty means none
APP_EXCLUDE ?=
APP_GEMFILE ?= $(APP_SRC)/Gemfile
APP_LOCKFILE = $(dir $(APP_GEMFILE))Gemfile.lock
APP_ENTRY ?= $(APP_DIR)/entry.rb
APP_ENVIRONMENT ?= $(APP_DIR)/environment
APP_ROOTFS ?= $(APP_DIR)/rootfs
APP_GEMEXT ?= $(APP_DIR)/gemext.mk
GEMEXT_MODE ?= auto
ifneq ($(filter-out auto manual,$(GEMEXT_MODE)),)
$(error GEMEXT_MODE must be auto or manual (currently $(GEMEXT_MODE)))
endif
# Location of the registration function (gemext_init.c). Made by akatsuki gemext for auto, by gemext-rules.mk for manual
GEMEXT_AUTO_DIR = $(BUILD_DIR)/gemext-auto
GEMEXT_INIT_C_auto = $(GEMEXT_AUTO_DIR)/gemext_init.c
GEMEXT_INIT_C_manual = $(BUILD_DIR)/gemext_init.c
GEMEXT_INIT_C = $(GEMEXT_INIT_C_$(GEMEXT_MODE))
GEMEXT_STAMP = $(BUILD_DIR)/.gemext-$(GEMEXT_MODE)
BUNDLE_WITHOUT ?= development
NTP_SERVER ?= pool.ntp.org
NET_SLOT ?= 0x5
# VMM for make run / test (qemu or ch. ch is Cloud Hypervisor; see "Cloud Hypervisor" below)
VMM ?= qemu
ifneq ($(filter-out qemu ch,$(VMM)),)
$(error VMM must be qemu or ch (currently $(VMM)))
endif
# Cloud Hypervisor has no NVMe, so the default for VMM=ch is virtio
BLK_DRIVER ?= $(if $(filter ch,$(VMM)),virtio,nvme)
ifneq ($(filter-out nvme virtio,$(BLK_DRIVER)),)
$(error BLK_DRIVER must be nvme or virtio (currently $(BLK_DRIVER)))
endif
ifeq ($(VMM)-$(BLK_DRIVER),ch-nvme)
$(error Cloud Hypervisor (VMM=ch) has no NVMe. Use BLK_DRIVER=virtio)
endif
# How device interrupts are received (docs/spec.md §12.3, §12.2): msix (default; MSI-X; does not rely on chipset interrupt
# routing) or intx (PCI INTx; the pci PD routes it to the IOAPIC following the rules of chipsets it knows (ICH9, PIIX))
IRQ_MODE ?= msix
ifneq ($(filter-out msix intx,$(IRQ_MODE)),)
$(error IRQ_MODE must be msix or intx (currently $(IRQ_MODE)))
endif
NVME_SLOT ?= 0x7
BLK_SLOT ?= $(NVME_SLOT)
KVM ?= 0
RNG ?= 1
RNG_SLOT ?= 0x6
DISK_SIZE_MIB ?= 64
TEST_SCRIPT ?= $(APP_DIR)/test.sh
# 2 hours before now (so the amount NTP corrects is visible). Shifting too far makes Rails stop when NTP does not answer
# (Rails stops if a migration timestamp is more than a day ahead of "now", leaving the first schema load half done. With
# the previous fixed 2026-01-01, boots where NTP did not answer for 30 seconds kept restarting)
TEST_RTC_BASE ?= $(shell date -u -d '-2 hours' +%Y-%m-%dT%H:%M:%S)
# CA certificate bundle used by HTTPS clients (like ca-certificates in a Docker base image). Placed at /etc/ssl/cert.pem
# (the default for Ruby's OpenSSL; OPENSSLDIR is /etc/ssl) and /etc/ssl/certs/ca-certificates.crt in the archive
CA_BUNDLE ?= /etc/ssl/certs/ca-certificates.crt

MICROKIT_SDK ?= $(AKATSUKI_ROOT)/../microkit-sdk-2.4.0
SDDF ?= $(AKATSUKI_ROOT)/vendor/sddf
ACACIA ?= $(AKATSUKI_ROOT)/vendor/acacia
# Locations of the musl and CRuby outputs (MUSL, MUSL_SRC, CRUBY_INCLUDES, CRUBY_OBJS, CRUBY_LIBS, CRUBY_DONE, NATIVE)
include $(AKATSUKI_ROOT)/cruby/cruby.mk

BOARD := x86_64_generic
# Number of cores (2026-12-24). With 1 (default), the single-core kernel (debug) and the single-core libc (libc-up.a;
# lock-free atomics) are used, and no fences are used when entering and leaving no-switch sections (sched.c). With 2 or
# more, the multi-core kernel (smp-debug) and the original libc.a are used, fences are used, and the preemptor stops the
# ruby PD before reading whether switching is disabled. acacia has no setting for which core a PD runs on, so for now
# all PDs run on core 0 even with 2 or more
CPUS ?= 1
# Kernel configuration (2026-12-24): debug (default; for development) or release (for benchmarks). Both come from the
# official Microkit SDK. release has no kernel character output and no debugger features (CONFIG_HARDWARE_DEBUG_API).
# The debug kernel writes the debug register (DR7) every time it returns to a PD, causing a VM exit each time on KVM
# (about 8 per Mastodon request). With release, line-by-line PD output (pd/dbg_line.c) goes to sDDF serial (meta.py
# makes the PDs serial clients)
KERNEL_CONFIG ?= debug
ifeq ($(filter debug release,$(KERNEL_CONFIG)),)
$(error KERNEL_CONFIG must be debug or release (got $(KERNEL_CONFIG)))
endif
MICROKIT_CONFIG := $(if $(filter 1,$(CPUS)),,smp-)$(KERNEL_CONFIG)
MUSL_LIBC := $(if $(filter 1,$(CPUS)),$(MUSL)/lib/libc-up.a,$(MUSL)/lib/libc.a)
BUILD_DIR := build
# When the kernel configuration changes, rebuild what was built with it (board includes and libmicrokit) (so debug and
# release can be switched in the same work directory). gem extensions, CRuby, disks etc. do not depend on it and are
# kept
KERNEL_CONFIG_STAMP := $(BUILD_DIR)/.kernel-config
ifneq ($(shell cat $(KERNEL_CONFIG_STAMP) 2>/dev/null),$(MICROKIT_CONFIG))
$(shell rm -rf $(addprefix $(BUILD_DIR)/,pd sddf ruby lwip fatfs loader.img report.txt akatsuki.system) \
	$(wildcard $(BUILD_DIR)/*.elf $(BUILD_DIR)/*.a $(BUILD_DIR)/*.data) && mkdir -p $(BUILD_DIR) && \
	echo $(MICROKIT_CONFIG) > $(KERNEL_CONFIG_STAMP))
endif
# Ruby PD malloc (2026-12-25): jemalloc (default; ../cruby/native.mk) or musl (musl's oldmalloc; for comparison).
# Placing libjemalloc.a before libc makes malloc, free, etc. resolve to it. Changing it relinks ruby.elf
RUBY_MALLOC ?= jemalloc
ifeq ($(filter jemalloc musl,$(RUBY_MALLOC)),)
$(error RUBY_MALLOC must be jemalloc or musl (got $(RUBY_MALLOC)))
endif
RUBY_MALLOC_LIBS := $(if $(filter jemalloc,$(RUBY_MALLOC)),$(JEMALLOC_A))
RUBY_MALLOC_STAMP := $(BUILD_DIR)/.ruby-malloc
ifneq ($(shell cat $(RUBY_MALLOC_STAMP) 2>/dev/null),$(RUBY_MALLOC))
$(shell rm -f $(BUILD_DIR)/ruby.elf && mkdir -p $(BUILD_DIR) && echo $(RUBY_MALLOC) > $(RUBY_MALLOC_STAMP))
endif
BOARD_DIR := $(abspath $(MICROKIT_SDK))/board/$(BOARD)/$(MICROKIT_CONFIG)
MICROKIT_TOOL ?= $(abspath $(MICROKIT_SDK))/bin/microkit
SYSTEM_FILE := akatsuki.system
IMAGE_FILE := $(BUILD_DIR)/loader.img

# CC (clang), LD / AR / OBJCOPY (GNU binutils), TARGET_SDDF / TARGET_RUBY (clang --target), LIBGCC
include $(AKATSUKI_ROOT)/mk/toolchain.mk
PYTHON ?= python3
# acacia calls llvm-dwarfdump by that name. For environments that only have versioned names, an alias is made in
# build/bin
DWARFDUMP ?= $(firstword $(foreach n,llvm-dwarfdump llvm-dwarfdump-20 llvm-dwarfdump-19 llvm-dwarfdump-18,$(shell command -v $(n) 2> /dev/null)))
# acacia imports pylibfdt, but it is not used on x86_64, so a stub is used instead
ACACIA_PYTHONPATH := $(abspath $(ACACIA)):$(abspath $(SDDF)):$(abspath $(AKATSUKI_ROOT)/tools/pystub)

# ---- Boot image configuration (akatsuki.yaml) ----
#
# C constants are passed through a generated header (build/config/akatsuki_config.h). It is rewritten only when values
# change, so following the dependencies (.d), only what uses it is rebuilt
HEAP_MIB ?= 512
TMPFS_MIB ?= 64
JIT_MIB ?= 48
# Location of the app inside the archive (no leading /). WORKDIR in the Dockerfile (set by akatsuki build; rails for
# Rails, opt/mastodon for Mastodon). The writable locations (<app>/tmp, log) and the persistent location (<app>/storage)
# are under it
APP_ROOT ?= rails
MAX_THREADS ?= 32
MAX_SOCKETS ?= 32
# Computed when used (after the boot image is built) (?= so it is expanded each time it is used). Before the build it is
# estimated from heap and tmpfs
QEMU_MEMORY_MIB ?= $(shell HEAP_MIB=$(HEAP_MIB) TMPFS_MIB=$(TMPFS_MIB) $(CRUBY_BASERUBY) $(AKATSUKI_ROOT)/tools/vm_memory.rb \
	$(BUILD_DIR)/$(SYSTEM_FILE) $(IMAGE_FILE) $(BUILD_DIR))
CONFIG_DIR := $(BUILD_DIR)/config
CONFIG_H := $(CONFIG_DIR)/akatsuki_config.h
define CONFIG_H_TEXT
/* Generated by runtime.mk (from make variables such as HEAP_MIB; akatsuki build sets them from the app's akatsuki.yaml) */
#pragma once
#define AKATSUKI_HEAP_SIZE ($(HEAP_MIB)ULL * 1024 * 1024)
#define AKATSUKI_TMPFS_SIZE ($(TMPFS_MIB)ULL * 1024 * 1024)
#define AKATSUKI_TMPFS_MIB_STR "$(TMPFS_MIB)"
#define AKATSUKI_JIT_SIZE ($(JIT_MIB)ULL * 1024 * 1024)
#define SCHED_MAX_THREADS $(MAX_THREADS)
#define AKATSUKI_MAX_SOCKETS $(MAX_SOCKETS)
#define AKATSUKI_APP_ROOT "$(APP_ROOT)"
#define AKATSUKI_CPUS $(CPUS)
endef
ifneq ($(file <$(CONFIG_H)),$(CONFIG_H_TEXT))
$(shell mkdir -p $(CONFIG_DIR))
$(file >$(CONFIG_H),$(CONFIG_H_TEXT))
endif
CONFIG_CFLAGS := -I$(abspath $(CONFIG_DIR))

# ---- Configuration stamps ----
#
# Stamps so that changing BLK_DRIVER or IRQ_MODE rebuilds only what is affected (disk driver, pci PD, system
# description). The value is put in the stamp file name; when it changes, the old stamp is removed and things are
# rebuilt
BLK_STAMP := $(BUILD_DIR)/.blk-$(BLK_DRIVER)-$(IRQ_MODE)
$(BLK_STAMP):
	@mkdir -p $(dir $@)
	rm -f $(BUILD_DIR)/.blk-*
	touch $@

# ---- sDDF components (using sDDF's own small libc) ----

SDDF_CFLAGS := $(TARGET_SDDF) -march=x86-64 -mtune=generic -fno-pie -fno-stack-protector -ffreestanding -std=gnu17 \
	-g -O2 -Wall -Wno-unused-function -MD -MP \
	-I$(BOARD_DIR)/include -I$(SDDF)/include -I$(SDDF)/include/microkit \
	-I$(SDDF)/include/sddf/util/custom_libc -I$(RT_INC) $(CONFIG_CFLAGS)
SDDF_LDFLAGS := -L$(BOARD_DIR)/lib
# Line-by-line debug output (pd/dbg_line.c). Placed first in every PD instead of libmicrokit's microkit_dbg_* (writing
# one character at a time mixes other PDs' output into the middle of a line). Made a prerequisite of
# libsddf_util_debug.a so it is built first
DBG_LINE_O := $(BUILD_DIR)/pd/dbg_line.o
# The ruby PD uses a build without debug info (-g0). The ruby PD also uses serial_client_config_t in services.c, so
# acacia would see "a different type with the same name" and stop (.dbg_serial_config for release; pd/dbg_line.c)
DBG_LINE_RUBY_O := $(BUILD_DIR)/pd/dbg_line_nodebug.o
$(DBG_LINE_RUBY_O): $(RT_PD)/dbg_line.c $(RT_MK)
	@mkdir -p $(dir $@)
	$(CC) -c $(filter-out -g,$(SDDF_CFLAGS)) -g0 $< -o $@
SDDF_LIBS := $(DBG_LINE_O) --start-group -lmicrokit -Tmicrokit.ld $(BUILD_DIR)/libsddf_util_debug.a --end-group

# For arch_timestamp_counter.c (TSC reading and frequency), a wrapped version that also checks the VMM's CPUID
# 0x40000010 is used (pd/tsc_freq.c)
UTIL_SRCS := cache.c printf.c assert.c bitarray.c fsmalloc.c putchar_debug.c \
	custom_libc/libc.c
UTIL_ARCH_SRCS := memcmp.c memcpy.S memset.S strcmp.c strcpy.c strlen.c strncmp.c memmove.c
UTIL_OBJS := $(addprefix $(BUILD_DIR)/sddf/util/, $(UTIL_SRCS:.c=.o)) $(BUILD_DIR)/sddf/util/tsc_freq.o \
	$(addprefix $(BUILD_DIR)/sddf/util/arch/, $(patsubst %.S,%.o,$(UTIL_ARCH_SRCS:.c=.o)))
SDDF_TSC_C := '-DSDDF_TSC_C="$(SDDF)/util/arch_timestamp_counter.c"'

$(BUILD_DIR)/sddf/util/tsc_freq.o: $(RT_PD)/tsc_freq.c $(SDDF)/util/arch_timestamp_counter.c
	@mkdir -p $(dir $@)
	$(CC) -c $(SDDF_CFLAGS) $(SDDF_TSC_C) $< -o $@
$(BUILD_DIR)/sddf/util/%.o: $(SDDF)/util/%.c
	@mkdir -p $(dir $@)
	$(CC) -c $(SDDF_CFLAGS) $< -o $@
$(BUILD_DIR)/sddf/util/arch/%.o: $(SDDF)/util/custom_libc/x86_64/%.c
	@mkdir -p $(dir $@)
	$(CC) -c $(SDDF_CFLAGS) $< -o $@
$(BUILD_DIR)/sddf/util/arch/%.o: $(SDDF)/util/custom_libc/x86_64/%.S
	@mkdir -p $(dir $@)
	$(CC) -c $(SDDF_CFLAGS) $< -o $@
$(BUILD_DIR)/libsddf_util_debug.a: $(UTIL_OBJS) $(DBG_LINE_O)
	rm -f $@
	$(AR) crs $@ $(UTIL_OBJS)

$(BUILD_DIR)/sddf/serial_driver.o: $(SDDF)/drivers/serial/pc99/uart.c
	@mkdir -p $(dir $@)
	$(CC) -c $(SDDF_CFLAGS) -I$(SDDF)/drivers/serial/pc99/include $< -o $@
$(BUILD_DIR)/sddf/serial_virt_%.o: $(SDDF)/serial/components/virt_%.c
	@mkdir -p $(dir $@)
	$(CC) -c $(SDDF_CFLAGS) -I$(SDDF)/serial/components/include $< -o $@
# The timer driver is based on sDDF's tsc_hpet, changed to also work on VMs without HPET (pd/timer.c; paired with the
# ticker PD)
$(BUILD_DIR)/sddf/timer_driver.o: $(RT_PD)/timer.c $(RT_INC)/ticker.h
	@mkdir -p $(dir $@)
	$(CC) -c $(SDDF_CFLAGS) $< -o $@

# Replace PCI configuration space I/O port accesses with PPCs to the pci PD (pd/pci_redirect.h; Microkit cannot give the
# same I/O port to two PDs)
PCI_REDIRECT := -include $(RT_PD)/pci_redirect.h
# DMA regions with fixed physical addresses (include/dma_layout.h). Passed to the patched sDDF drivers (the driver
# sources use these address names, but no include is added to them)
DMA_LAYOUT := -include $(RT_INC)/dma_layout.h

# Network: virtio-net (PCI) driver, virtualisers, and the copier for the client
# The virtio-net driver is a copy of sDDF's, patched to also work with virtio 1.x devices (Cloud Hypervisor)
# (../tools/sddf_virtio_net.rb: how feature bits are passed, the 12-byte VERSION_1 header, header table size)
VIRTIO_NET_SRC := $(BUILD_DIR)/sddf/virtio_net
$(VIRTIO_NET_SRC)/ethernet.c: $(SDDF)/drivers/network/virtio/common/ethernet.c \
		$(SDDF)/drivers/network/virtio/common/ethernet.h $(AKATSUKI_ROOT)/tools/sddf_virtio_net.rb
	@mkdir -p $(dir $@)
	$(CRUBY_BASERUBY) $(AKATSUKI_ROOT)/tools/sddf_virtio_net.rb $(SDDF)/drivers/network/virtio/common $(VIRTIO_NET_SRC)
$(BUILD_DIR)/sddf/eth_driver.o: $(VIRTIO_NET_SRC)/ethernet.c $(RT_MK)
	@mkdir -p $(dir $@)
	$(CC) -c $(SDDF_CFLAGS) $(DMA_LAYOUT) -Dnotified=sddf_real_notified -I$(SDDF)/drivers/network/virtio/pci $< -o $@
# No debug info, because the config types overlap with ethernet.c and acacia may see "a different type with the same
# name" and stop
# For the virtio PCI transport, instead of sDDF's virtio/transport/pci.c (which hard-codes QEMU's BAR layout),
# a version that reads structure locations from capabilities (pd/virtio_pci.c; also supports MSI-X) is used. Shared by
# virtio-net, virtio-blk and virtio-rng
# (renamed because the dependency files of the old name virtio_pci_transport.o point to a deleted source)
VIRTIO_PCI_O := $(BUILD_DIR)/pd/virtio_pci.o
$(VIRTIO_PCI_O): $(RT_PD)/virtio_pci.c $(RT_PD)/pci_redirect.h
	@mkdir -p $(dir $@)
	$(CC) -c $(filter-out -g,$(SDDF_CFLAGS)) -g0 $(PCI_REDIRECT) $< -o $@
# The network PDs' notified is called from a wrapper that records timestamps (pd/net_trace_wrap.c; for measurement,
# AKATSUKI_NET_TRACE=1). The sDDF sources are unchanged; notified is compiled under the name sddf_real_notified
NET_TRACE_RENAME := -Dnotified=sddf_real_notified
$(BUILD_DIR)/pd/net_trace_wrap_%.o: $(RT_PD)/net_trace_wrap.c $(RT_INC)/net_trace.h $(RT_MK)
	@mkdir -p $(dir $@)
	$(CC) -c $(SDDF_CFLAGS) -DNET_TRACE_PD=$(NET_TRACE_PD_$*) $< -o $@
NET_TRACE_PD_virt_tx := NET_TRACE_VIRT_TX
NET_TRACE_PD_driver := NET_TRACE_DRIVER
NET_TRACE_PD_virt_rx := NET_TRACE_VIRT_RX
NET_TRACE_PD_copy := NET_TRACE_COPY
$(BUILD_DIR)/eth_driver.elf: $(BUILD_DIR)/sddf/eth_driver.o $(VIRTIO_PCI_O) $(BUILD_DIR)/pd/net_trace_wrap_driver.o \
		$(BUILD_DIR)/libsddf_util_debug.a
	$(LD) $(SDDF_LDFLAGS) $(BUILD_DIR)/sddf/eth_driver.o $(VIRTIO_PCI_O) $(BUILD_DIR)/pd/net_trace_wrap_driver.o \
		$(SDDF_LIBS) -o $@
$(BUILD_DIR)/sddf/network_virt_%.o: $(SDDF)/network/components/virt_%.c $(RT_MK)
	@mkdir -p $(dir $@)
	$(CC) -c $(SDDF_CFLAGS) $(NET_TRACE_RENAME) $< -o $@
# virt_rx and virt_tx are copies of sDDF's, changed to send fewer notifications for returned buffers
# (../tools/sddf_net_virt.rb)
NET_VIRT_SRC := $(BUILD_DIR)/sddf/net_virt
$(NET_VIRT_SRC)/virt_rx.c $(NET_VIRT_SRC)/virt_tx.c: $(SDDF)/network/components/virt_rx.c \
		$(SDDF)/network/components/virt_tx.c $(AKATSUKI_ROOT)/tools/sddf_net_virt.rb
	@mkdir -p $(dir $@)
	$(CRUBY_BASERUBY) $(AKATSUKI_ROOT)/tools/sddf_net_virt.rb $(SDDF)/network/components $(NET_VIRT_SRC)
$(BUILD_DIR)/sddf/network_virt_rx.o: $(NET_VIRT_SRC)/virt_rx.c $(RT_MK)
	@mkdir -p $(dir $@)
	$(CC) -c $(SDDF_CFLAGS) $(NET_TRACE_RENAME) $< -o $@
$(BUILD_DIR)/sddf/network_virt_tx.o: $(NET_VIRT_SRC)/virt_tx.c $(RT_MK)
	@mkdir -p $(dir $@)
	$(CC) -c $(SDDF_CFLAGS) $(NET_TRACE_RENAME) $< -o $@
$(BUILD_DIR)/sddf/network_copy.o: $(SDDF)/network/components/copy.c $(RT_MK)
	@mkdir -p $(dir $@)
	$(CC) -c $(SDDF_CFLAGS) $(NET_TRACE_RENAME) $< -o $@
$(BUILD_DIR)/network_virt_tx.elf: $(BUILD_DIR)/sddf/network_virt_tx.o $(BUILD_DIR)/pd/net_trace_wrap_virt_tx.o \
		$(BUILD_DIR)/libsddf_util_debug.a
	$(LD) $(SDDF_LDFLAGS) $(filter %.o,$^) $(SDDF_LIBS) -o $@
$(BUILD_DIR)/network_virt_rx.elf: $(BUILD_DIR)/sddf/network_virt_rx.o $(BUILD_DIR)/pd/net_trace_wrap_virt_rx.o \
		$(BUILD_DIR)/libsddf_util_debug.a
	$(LD) $(SDDF_LDFLAGS) $(filter %.o,$^) $(SDDF_LIBS) -o $@
$(BUILD_DIR)/network_copy.elf: $(BUILD_DIR)/sddf/network_copy.o $(BUILD_DIR)/pd/net_trace_wrap_copy.o \
		$(BUILD_DIR)/libsddf_util_debug.a
	$(LD) $(SDDF_LDFLAGS) $(filter %.o,$^) $(SDDF_LIBS) -o $@

# Disk driver (BLK_DRIVER). On x86 the addresses are hard-coded in the sources (matching add_x86_nvme and
# add_x86_virtio_blk in meta.py)
#   nvme:   NVMe driver
#   virtio: virtio-blk driver and the virtio PCI transport (same as for virtio-net)
# The NVMe driver is a copy of sDDF's with the DMA region physical addresses patched (../tools/sddf_nvme.rb)
NVME_SRC := $(BUILD_DIR)/sddf/nvme
$(NVME_SRC)/nvme.c: $(wildcard $(SDDF)/drivers/blk/nvme/*.c $(SDDF)/drivers/blk/nvme/*.h) $(AKATSUKI_ROOT)/tools/sddf_nvme.rb
	@mkdir -p $(dir $@)
	$(CRUBY_BASERUBY) $(AKATSUKI_ROOT)/tools/sddf_nvme.rb $(SDDF)/drivers/blk/nvme $(NVME_SRC)
$(BUILD_DIR)/sddf/blk_driver_nvme.o: $(NVME_SRC)/nvme.c $(RT_PD)/pci_redirect.h
	@mkdir -p $(dir $@)
	$(CC) -c $(SDDF_CFLAGS) $(PCI_REDIRECT) $(DMA_LAYOUT) -I$(NVME_SRC) $< -o $@
# The virtio-blk driver is a copy of sDDF's patched to accept VIRTIO_F_VERSION_1
# (../tools/sddf_virtio_blk.rb)
VIRTIO_BLK_SRC := $(BUILD_DIR)/sddf/virtio_blk
$(VIRTIO_BLK_SRC)/block.c: $(SDDF)/drivers/blk/virtio/block.c $(AKATSUKI_ROOT)/tools/sddf_virtio_blk.rb
	@mkdir -p $(dir $@)
	$(CRUBY_BASERUBY) $(AKATSUKI_ROOT)/tools/sddf_virtio_blk.rb $(SDDF)/drivers/blk/virtio $(VIRTIO_BLK_SRC)
$(BUILD_DIR)/sddf/blk_driver_virtio.o: $(VIRTIO_BLK_SRC)/block.c $(RT_PD)/pci_redirect.h
	@mkdir -p $(dir $@)
	$(CC) -c $(SDDF_CFLAGS) $(PCI_REDIRECT) $(DMA_LAYOUT) -I$(SDDF)/drivers/blk/virtio $< -o $@
BLK_DRIVER_OBJS_nvme := $(BUILD_DIR)/sddf/blk_driver_nvme.o
BLK_DRIVER_OBJS_virtio := $(BUILD_DIR)/sddf/blk_driver_virtio.o $(VIRTIO_PCI_O)
BLK_DRIVER_OBJS := $(BLK_DRIVER_OBJS_$(BLK_DRIVER))
$(BUILD_DIR)/blk_driver.elf: $(BLK_DRIVER_OBJS) $(BLK_STAMP) $(BUILD_DIR)/libsddf_util_debug.a
	$(LD) $(SDDF_LDFLAGS) $(BLK_DRIVER_OBJS) $(SDDF_LIBS) -o $@
# blk virtualiser (including partition handling). partitioning.c is built without debug info (same reason as above)
$(BUILD_DIR)/sddf/blk_virt.o: $(SDDF)/blk/components/virt.c
	@mkdir -p $(dir $@)
	$(CC) -c $(SDDF_CFLAGS) -I$(SDDF)/blk/components $< -o $@
$(BUILD_DIR)/sddf/blk_partitioning.o: $(SDDF)/blk/components/partitioning.c
	@mkdir -p $(dir $@)
	$(CC) -c $(filter-out -g,$(SDDF_CFLAGS)) -g0 -I$(SDDF)/blk/components $< -o $@
$(BUILD_DIR)/blk_virt.elf: $(BUILD_DIR)/sddf/blk_virt.o $(BUILD_DIR)/sddf/blk_partitioning.o $(BUILD_DIR)/libsddf_util_debug.a
	$(LD) $(SDDF_LDFLAGS) $(BUILD_DIR)/sddf/blk_virt.o $(BUILD_DIR)/sddf/blk_partitioning.o $(SDDF_LIBS) -o $@

SDDF_IMAGES := serial_driver.elf serial_virt_tx.elf serial_virt_rx.elf timer_driver.elf \
	network_virt_rx.elf network_virt_tx.elf network_copy.elf
$(BUILD_DIR)/%.elf: $(BUILD_DIR)/sddf/%.o $(BUILD_DIR)/libsddf_util_debug.a
	$(LD) $(SDDF_LDFLAGS) $< $(SDDF_LIBS) -o $@

# ---- Akatsuki PDs (preemptor, fs, rtc, pci; using sDDF's own small libc) ----

# PDs made of a single file
$(BUILD_DIR)/pd/%.o: $(RT_PD)/%.c $(RT_MK)
	@mkdir -p $(dir $@)
	$(CC) -c $(SDDF_CFLAGS) $< -o $@
$(BUILD_DIR)/preemptor.elf: $(BUILD_DIR)/pd/preemptor.o $(BUILD_DIR)/libsddf_util_debug.a
	$(LD) $(SDDF_LDFLAGS) $< $(SDDF_LIBS) -o $@
$(BUILD_DIR)/rtc.elf: $(BUILD_DIR)/pd/rtc.o $(BUILD_DIR)/libsddf_util_debug.a
	$(LD) $(SDDF_LDFLAGS) $< $(SDDF_LIBS) -o $@
# ticker PD: on VMs without HPET, checks the timer driver's deadlines every MCS period (include/ticker.h)
$(BUILD_DIR)/pd/ticker.o: $(RT_INC)/ticker.h
$(BUILD_DIR)/ticker.elf: $(BUILD_DIR)/pd/ticker.o $(BUILD_DIR)/libsddf_util_debug.a
	$(LD) $(SDDF_LDFLAGS) $< $(SDDF_LIBS) -o $@
# power PD: ACPI power button (SIGTERM) and power off (S5)
$(BUILD_DIR)/power.elf: $(BUILD_DIR)/pd/power.o $(BUILD_DIR)/libsddf_util_debug.a
	$(LD) $(SDDF_LDFLAGS) $< $(SDDF_LIBS) -o $@
# The pci PD's device table changes with BLK_DRIVER (DEVICES in pcipd.c)
PCIPD_CFLAGS_nvme :=
PCIPD_CFLAGS_virtio := -DAKATSUKI_BLK_VIRTIO
PCIPD_CFLAGS_msix := -DAKATSUKI_IRQ_MSIX
PCIPD_CFLAGS_intx :=
$(BUILD_DIR)/pd/pcipd.o: $(RT_PD)/pcipd.c $(BLK_STAMP) $(RT_MK)
	@mkdir -p $(dir $@)
	$(CC) -c $(SDDF_CFLAGS) $(PCIPD_CFLAGS_$(BLK_DRIVER)) $(PCIPD_CFLAGS_$(IRQ_MODE)) $< -o $@
$(BUILD_DIR)/pcipd.elf: $(BUILD_DIR)/pd/pcipd.o $(BUILD_DIR)/libsddf_util_debug.a
	$(LD) $(SDDF_LDFLAGS) $< $(SDDF_LIBS) -o $@
# rng PD: virtio-rng driver. Uses the virtio PCI transport (same as virtio-net and virtio-blk)
$(BUILD_DIR)/rngpd.elf: $(BUILD_DIR)/pd/rngpd.o $(VIRTIO_PCI_O) $(BUILD_DIR)/libsddf_util_debug.a
	$(LD) $(SDDF_LDFLAGS) $(BUILD_DIR)/pd/rngpd.o $(VIRTIO_PCI_O) $(SDDF_LIBS) -o $@

# fs PD: in-memory file system and the FAT volume for /rails/storage (fsfat.c and FatFs). FatFs reads akatsuki_ffconf.h
# first for its configuration. FatFs is built without debug info or warnings (used as distributed). FatFs uses strchr,
# which sDDF's small libc lacks, so it is directed to the compiler builtin, with the body in fsfat.c
FATFS := $(AKATSUKI_ROOT)/vendor/fatfs/source
FATFS_CFLAGS := $(SDDF_CFLAGS) -include $(RT_PD)/akatsuki_ffconf.h -I$(FATFS)
$(BUILD_DIR)/fatfs/%.o: $(FATFS)/%.c $(RT_PD)/akatsuki_ffconf.h
	@mkdir -p $(dir $@)
	$(CC) -c $(filter-out -g -MD,$(FATFS_CFLAGS)) -g0 -w -Dstrchr=__builtin_strchr $< -o $@
$(BUILD_DIR)/pd/fsfat.o: $(RT_PD)/fsfat.c $(RT_PD)/akatsuki_ffconf.h $(RT_MK) $(CONFIG_H)
	@mkdir -p $(dir $@)
	$(CC) -c $(FATFS_CFLAGS) $< -o $@
FS_OBJS := $(BUILD_DIR)/pd/fsserver.o $(BUILD_DIR)/pd/fsfat.o $(BUILD_DIR)/fatfs/ff.o $(BUILD_DIR)/fatfs/ffunicode.o
$(BUILD_DIR)/fsserver.elf: $(FS_OBJS) $(BUILD_DIR)/libsddf_util_debug.a
	$(LD) $(SDDF_LDFLAGS) $(FS_OBJS) $(SDDF_LIBS) -o $@

# ---- Ruby PD (musl and CRuby, glue code) ----

# Compile with musl headers only (do not mix in the host glibc headers)
GLUE_CFLAGS := $(TARGET_RUBY) -nostdinc -isystem $(MUSL)/include -march=x86-64 -mtune=generic -fno-pie \
	-fno-stack-protector -ffreestanding -g -O2 -Wall -MD -I$(RT_INC) $(CONFIG_CFLAGS)
# Files that use sDDF and Microkit headers
SERVICES_CFLAGS := $(GLUE_CFLAGS) -I$(BOARD_DIR)/include -I$(SDDF)/include -I$(SDDF)/include/microkit
RUBY_CFLAGS := $(GLUE_CFLAGS) $(CRUBY_INCLUDES) -Wno-unused-parameter

GLUE := crt.o services.o vsyscall.o fs.o mem.o fdev.o ruby_main.o sddf_timestamp.o sched.o fpu.o thread.o net.o \
	exts.o gemext_init.o fsclient.o random.o rngclient.o tty.o dl.o fastmem.o fastsort.o
GLUE_OBJS := $(addprefix $(BUILD_DIR)/ruby/, $(GLUE))

# lwIP (runs inside the Ruby PD; uses DHCP, DNS, SNTP). The server is NTP_SERVER (ruby/lwip/lwipopts.h)
LWIPDIR := $(SDDF)/network/ipstacks/lwip/src
include $(LWIPDIR)/Filelists.mk
LWIP_SRCS := $(COREFILES) $(CORE4FILES) $(LWIPDIR)/netif/ethernet.c $(LWIPDIR)/api/err.c $(LWIPDIR)/apps/sntp/sntp.c
LWIP_OBJS := $(patsubst $(LWIPDIR)/%.c,$(BUILD_DIR)/lwip/%.o,$(LWIP_SRCS)) $(BUILD_DIR)/lwip/lib_sddf_lwip.o \
	$(BUILD_DIR)/lwip/lwip_init_glue.o
LWIP_INCLUDES := -I$(RT_RUBY)/lwip -I$(LWIPDIR)/include '-DAKATSUKI_NTP_SERVER="$(NTP_SERVER)"'
# lwIP is built without debug info (acacia stops when config types appear in several files; the config variables are in
# services.c and net.c)
LWIP_CFLAGS := $(filter-out -g,$(SERVICES_CFLAGS)) -g0 $(LWIP_INCLUDES)

$(BUILD_DIR)/lwip/%.o: $(LWIPDIR)/%.c $(RT_RUBY)/lwip/lwipopts.h | $(CRUBY_DONE)
	@mkdir -p $(dir $@)
	$(CC) -c $(LWIP_CFLAGS) $< -o $@
# sDDF's sys_now (lwIP timer time; does rdtscp, lfence and a division every time) is renamed, and lwIP uses the fast
# version in services.c (measured 2026-12-24: reading the time took 7% of a 64KB TCP round trip)
$(BUILD_DIR)/lwip/lib_sddf_lwip.o: $(SDDF)/network/lib_sddf_lwip/lib_sddf_lwip.c $(RT_RUBY)/lwip/lwipopts.h $(RT_MK) | $(CRUBY_DONE)
	@mkdir -p $(dir $@)
	$(CC) -c $(LWIP_CFLAGS) -Dsys_now=sddf_lib_sys_now $< -o $@
$(BUILD_DIR)/lwip/lwip_init_glue.o: $(RT_RUBY)/lwip_init_glue.c $(RT_RUBY)/lwip/lwipopts.h | $(CRUBY_DONE)
	@mkdir -p $(dir $@)
	$(CC) -c $(LWIP_CFLAGS) $< -o $@

# musl internal headers (sources patched for seL4 by ../cruby). Used by thread.c to handle struct pthread etc.
MUSL_INTERNAL_CFLAGS := $(TARGET_RUBY) -nostdinc -std=c99 -D_XOPEN_SOURCE=700 -march=x86-64 -mtune=generic -fno-pie \
	-fno-stack-protector -ffreestanding -g -O2 -Wall -Wno-parentheses -Wno-unused-value -MD \
	-I$(MUSL_SRC)/arch/x86_64 -I$(MUSL_SRC)/arch/generic \
	-I$(MUSL_SRC)/src/include -I$(MUSL_SRC)/src/internal -isystem $(MUSL)/include -I$(RT_RUBY) -I$(RT_INC) \
	$(CONFIG_CFLAGS)

$(BUILD_DIR)/ruby/thread.o: $(RT_RUBY)/thread.c $(RT_MK)
	@mkdir -p $(dir $@)
	$(CC) -c $(MUSL_INTERNAL_CFLAGS) $< -o $@
# The trampoline and scheduler do not touch FPU/SSE registers
$(BUILD_DIR)/ruby/sched.o: $(RT_RUBY)/sched.c $(RT_MK)
	@mkdir -p $(dir $@)
	$(CC) -c $(SERVICES_CFLAGS) -mgeneral-regs-only $< -o $@
# memcpy and memmove (instead of musl's versions). -fno-builtin so loops are not turned back into memcpy calls
$(BUILD_DIR)/ruby/fastmem.o: $(RT_RUBY)/fastmem.c $(RT_MK)
	@mkdir -p $(dir $@)
	$(CC) -c $(GLUE_CFLAGS) -O2 -fno-builtin $< -o $@
$(BUILD_DIR)/ruby/fpu.o: $(RT_RUBY)/fpu_x86_64.S $(RT_MK)
	@mkdir -p $(dir $@)
	$(CC) $(TARGET_RUBY) -c $< -o $@
# Files that use sDDF and Microkit headers (sDDF clients, PPC)
$(BUILD_DIR)/ruby/services.o $(BUILD_DIR)/ruby/fsclient.o $(BUILD_DIR)/ruby/rngclient.o: $(BUILD_DIR)/ruby/%.o: $(RT_RUBY)/%.c $(RT_MK)
	@mkdir -p $(dir $@)
	$(CC) -c $(SERVICES_CFLAGS) $< -o $@
$(BUILD_DIR)/ruby/net.o: $(RT_RUBY)/net.c $(RT_RUBY)/lwip/lwipopts.h $(RT_MK) | $(CRUBY_DONE)
	@mkdir -p $(dir $@)
	$(CC) -c $(SERVICES_CFLAGS) $(LWIP_INCLUDES) $< -o $@
# Used by the sDDF timer client to read the TSC frequency (x86_64; also checks the VMM's CPUID 0x40000010;
# pd/tsc_freq.c)
$(BUILD_DIR)/ruby/sddf_timestamp.o: $(RT_PD)/tsc_freq.c $(SDDF)/util/arch_timestamp_counter.c $(RT_MK)
	@mkdir -p $(dir $@)
	$(CC) -c $(SERVICES_CFLAGS) $(SDDF_TSC_C) $< -o $@
$(BUILD_DIR)/ruby/ruby_main.o: $(RT_RUBY)/ruby_main.c $(RT_MK)
	@mkdir -p $(dir $@)
	$(CC) -c $(RUBY_CFLAGS) $< -o $@
$(BUILD_DIR)/ruby/gemext_init.o: $(GEMEXT_INIT_C) $(GEMEXT_STAMP)
	@mkdir -p $(dir $@)
	$(CC) -c $(GLUE_CFLAGS) $< -o $@
$(BUILD_DIR)/ruby/%.o: $(RT_RUBY)/%.c $(RT_MK)
	@mkdir -p $(dir $@)
	$(CC) -c $(GLUE_CFLAGS) $< -o $@

# Ruby PD files use musl and CRuby headers, so build ../cruby first
$(GLUE_OBJS): | $(CRUBY_DONE)

# ---- gem C extensions (versions in the app's Gemfile.lock) ----
#
# GEMEXT_MODE=auto (default): akatsuki gemext (../lib/akatsuki) builds them by running each gem's extconf.rb with the
#                             target CRuby's configuration
# GEMEXT_MODE=manual:         built with the app's hand-written table (APP_GEMEXT) and gemext-rules.mk (the old way)

# Run inside the builder (AKATSUKI_IN_BUILDER=1; do not restart the builder image like the host entry point does)
AKATSUKI := AKATSUKI_IN_BUILDER=1 $(CRUBY_BASERUBY) $(AKATSUKI_ROOT)/exe/akatsuki
ifeq ($(GEMEXT_MODE),manual)
include $(APP_GEMEXT)
include $(RUNTIME)/gemext-rules.mk
else
GEMEXT_OBJS := $(GEMEXT_AUTO_DIR)/libgemext.a
$(GEMEXT_AUTO_DIR)/.done: $(APP_GEMFILE) $(APP_LOCKFILE) $(wildcard $(AKATSUKI_ROOT)/lib/akatsuki/*.rb) $(RT_MK) \
		| $(CRUBY_DONE)
	$(AKATSUKI) gemext --gemfile $(APP_GEMFILE) --gems $(GEMS) --without '$(BUNDLE_WITHOUT)' \
		--cruby-out $(CRUBY_OUT) --out $(GEMEXT_AUTO_DIR) --ld $(LD) --objcopy $(OBJCOPY) --ar $(AR)
	touch $@
# Give it an empty recipe. Without a recipe, make does not recheck the dates of gemext_init.c etc. after rebuilding
# .done, and does not rebuild gemext_init.o from a gemext_init.c whose contents changed
$(GEMEXT_INIT_C) $(GEMEXT_OBJS): $(GEMEXT_AUTO_DIR)/.done
	@true
endif

# Stamp to rebuild the registration function and the Ruby PD ELF when GEMEXT_MODE changes (same as BLK_STAMP)
$(GEMEXT_STAMP):
	@mkdir -p $(dir $@)
	rm -f $(BUILD_DIR)/.gemext-*
	touch $@

# ---- Embedded archive (same layout as a Docker image) ----
#
#   /lib                 CRuby standard library (built by ../cruby). Excludes what is replaced by the Bundler gem versions
#   /usr/local/bundle    gems in Gemfile.lock (like bundle install in a Dockerfile; ../tools/bundle_install.rb)
#   /usr/local/lib/ruby/gems/4.0.0/specifications/default
#                        gemspecs of CRuby default gems (as placed by make install; ../tools/default_specs.rb)
#   /$(APP_ROOT)         The app (APP_SRC; WORKDIR and COPY . . in a Dockerfile. /rails for Rails, /opt/mastodon for Mastodon)
#   /akatsuki/entry.rb   Startup procedure (APP_ENTRY; docker-entrypoint and CMD)
#   /akatsuki/environment Environment variables (APP_ENVIRONMENT; ENV in a Dockerfile)
#   /usr/share/zoneinfo etc.  APP_ROOTFS (like a base image)
#   /etc/hosts           Built by ../cruby
#
# The Bundler install layout (ruby/4.0.0/extensions/<platform>/<api>) matches the Ruby PD's CRuby: platform is
# RbConfig::CONFIG["arch"], and api is "4.0.0-static" because CRuby is statically linked (Gem.extension_api_version)
ROOTFS := $(BUILD_DIR)/rootfs
# Excluded from /lib: those for which the gem versions (Gemfile.lock) are used (so old versions are not loaded
# alongside)
ROOTFS_LIB_EXCLUDE := json json.rb date.rb erb erb.rb io/console io/console.rb puma puma.rb nio.rb nio rack rack.rb \
	rack-session rackup rackup.rb
# The app is copied following .dockerignore, like Docker's COPY . . (akatsuki copy-app; without a .dockerignore, only
# secret keys are excluded). akatsuki build's work directory (.akatsuki) and .git are not copied. Patterns in
# APP_EXCLUDE (exclude in akatsuki.yaml) are excluded too
APP_FILES := $(shell find $(APP_SRC) \( -name .akatsuki -o -name .git \) -prune -o -type f -print 2> /dev/null) \
	$(shell find $(APP_ROOTFS) -type f 2> /dev/null) $(APP_ENTRY) $(APP_ENVIRONMENT) $(APP_GEMFILE) $(APP_LOCKFILE)
# The archive is not embedded into ruby.elf; it is a memory region that Microkit fills from this file (ARCHIVE_VADDR in
# meta.py, include/archive.h. Embedding it in the ELF, at hundreds of MiB, exhausts the capDL initialiser's slots)
ARCHIVE := $(BUILD_DIR)/ruby_archive.cpio
$(ARCHIVE): $(CRUBY_DONE) $(APP_FILES) $(AKATSUKI_ROOT)/tools/bundle_install.rb $(AKATSUKI_ROOT)/tools/default_specs.rb \
		$(AKATSUKI_ROOT)/cruby/mkarchive.rb $(AKATSUKI_ROOT)/lib/akatsuki/dockerignore.rb $(RT_MK) $(APP_EXCLUDE)
	rm -rf $(ROOTFS) && mkdir -p $(ROOTFS)/akatsuki
	cp -R $(CRUBY_OUT)/archive-root/. $(ROOTFS)/
	# Keep the files of gems not in Gemfile.lock (so apps that use no gems can still require standard json etc.)
	cd $(ROOTFS)/lib && for g in json:"json json.rb" date:"date.rb" erb:"erb erb.rb" io-console:"io/console io/console.rb"; do \
		name=$${g%%:*}; files=$${g#*:}; files=$${files#\"}; files=$${files%\"}; \
		if grep -q "^    $$name (" $(APP_LOCKFILE); then rm -rf $$files; fi; \
	done; rm -rf $(filter-out json json.rb date.rb erb erb.rb io/console io/console.rb,$(ROOTFS_LIB_EXCLUDE))
	$(AKATSUKI) copy-app $(APP_SRC) $(ROOTFS)/$(APP_ROOT) $(APP_EXCLUDE)
	if [ "$(APP_LOCKFILE)" != "$(APP_SRC)/Gemfile.lock" ]; then cp $(APP_LOCKFILE) $(ROOTFS)/$(APP_ROOT)/Gemfile.lock; fi
	if [ "$(APP_GEMFILE)" != "$(APP_SRC)/Gemfile" ]; then cp $(APP_GEMFILE) $(ROOTFS)/$(APP_ROOT)/Gemfile; fi
	cp $(APP_ENTRY) $(ROOTFS)/akatsuki/entry.rb
	cp $(APP_ENVIRONMENT) $(ROOTFS)/akatsuki/environment
	$(CRUBY_BASERUBY) $(AKATSUKI_ROOT)/tools/bundle_install.rb --gemfile $(APP_GEMFILE) --gems $(GEMS) \
		--out $(ROOTFS)/usr/local/bundle --platform x86_64-linux-musl --api 4.0.0-static --ruby-version 4.0.0 \
		--without '$(BUNDLE_WITHOUT)'
	if [ -d $(APP_ROOTFS) ]; then cp -R $(APP_ROOTFS)/. $(ROOTFS)/; fi
	if [ -f "$(CA_BUNDLE)" ]; then mkdir -p $(ROOTFS)/etc/ssl/certs && cp "$(CA_BUNDLE)" $(ROOTFS)/etc/ssl/cert.pem && \
		cp "$(CA_BUNDLE)" $(ROOTFS)/etc/ssl/certs/ca-certificates.crt; \
	else echo "warning: no CA bundle ($(CA_BUNDLE)); HTTPS clients cannot verify servers"; fi
	$(CRUBY_BASERUBY) -W0 $(AKATSUKI_ROOT)/tools/default_specs.rb $(CRUBY_SRC) \
		$(ROOTFS)/usr/local/lib/ruby/gems/4.0.0/specifications/default
	$(CRUBY_BASERUBY) $(AKATSUKI_ROOT)/cruby/mkarchive.rb $(ROOTFS) $@

# CRuby's extinit.o (extension registration) is the one here (exts.c). ../cruby's embedded archive (ruby_archive.o) is
# not used (the archive is $(ARCHIVE) above).
# --wrap=Init_Prism: replaces CRuby's own prism registration with the gem version's registration (exts.c)
# --wrap=mmap: wraps mmap calls from CRuby, jemalloc, etc. to record the caller address (__wrap_mmap in ruby/mem.c;
#   AKATSUKI_MEMSTAT=1)
# --eh-frame-hdr: builds the unwind table index (.eh_frame_hdr). Used for C++ gem extension exceptions and YJIT
# unwinding (cruby/musl-extra/_dl_find_object.c)
# libc++ and libc++abi (cruby/native.mk): used by C++ gem extensions. They are static libraries, so nothing is pulled in
# without C++ extensions
RUBY_OBJS := $(filter-out %/extinit.o %/ruby_archive.o, $(CRUBY_OBJS)) $(GEMEXT_OBJS)
LIBCXX_LIBS := $(NATIVE)/libcxx/lib/libc++.a $(NATIVE)/libcxx/lib/libc++abi.a
$(BUILD_DIR)/ruby.elf: $(GLUE_OBJS) $(LWIP_OBJS) $(RUBY_OBJS) $(DBG_LINE_RUBY_O) $(RT_RUBY)/ruby.ld $(CRUBY_DONE) $(GEMEXT_STAMP)
	$(LD) -T $(RT_RUBY)/ruby.ld -nostdlib --eh-frame-hdr --wrap=Init_Prism --wrap=mmap -o $@ \
		$(GLUE_OBJS) $(LWIP_OBJS) $(RUBY_OBJS) $(DBG_LINE_RUBY_O) \
		--start-group $(RUBY_MALLOC_LIBS) $(CRUBY_LIBS) $(LIBCXX_LIBS) $(MUSL_LIBC) $(LIBGCC) $(LIBGCC_EH) \
		$(BOARD_DIR)/lib/libmicrokit.a --end-group

# ---- System description and configuration (acacia), images ----

ELFS := $(addprefix $(BUILD_DIR)/, $(SDDF_IMAGES) eth_driver.elf blk_driver.elf blk_virt.elf preemptor.elf fsserver.elf rtc.elf \
	pcipd.elf rngpd.elf power.elf ticker.elf ruby.elf)

elfs: $(ELFS)

# acacia reads the layout of config structs from each ELF's debug info and writes .data files (named after the ELF).
# DBG_SERIAL_ELFS: PDs whose line-by-line output goes to sDDF serial with the release kernel (meta.py, pd/dbg_line.c)
DBG_SERIAL_ELFS := preemptor power fsserver rtc rngpd pcipd
# They are written into each ELF's config section with objcopy
$(BUILD_DIR)/$(SYSTEM_FILE): $(RUNTIME)/meta.py $(RT_INC)/dma_layout.h $(ELFS) $(BLK_STAMP) $(CONFIG_H) $(ARCHIVE)
	@test -n "$(DWARFDUMP)" || (echo "llvm-dwarfdump not found" && false)
	mkdir -p $(BUILD_DIR)/bin && ln -sf $(DWARFDUMP) $(BUILD_DIR)/bin/llvm-dwarfdump
	cd $(BUILD_DIR) && PATH=$(abspath $(BUILD_DIR))/bin:$$PATH PYTHONPATH=$(ACACIA_PYTHONPATH) \
		$(PYTHON) $(RUNTIME)/meta.py --board $(BOARD) --output . --sdf $(SYSTEM_FILE) --blk $(BLK_DRIVER) \
		--irq $(IRQ_MODE) --heap-mib $(HEAP_MIB) --tmpfs-mib $(TMPFS_MIB) --jit-mib $(JIT_MIB) --archive $(abspath $(ARCHIVE))
	cd $(BUILD_DIR) && \
	$(OBJCOPY) --update-section .device_resources=serial_driver_device_resources.data serial_driver.elf && \
	$(OBJCOPY) --update-section .serial_driver_config=serial_driver_serial_driver_config.data serial_driver.elf && \
	$(OBJCOPY) --update-section .serial_virt_tx_config=serial_virt_tx_serial_virt_tx_config.data serial_virt_tx.elf && \
	$(OBJCOPY) --update-section .serial_virt_rx_config=serial_virt_rx_serial_virt_rx_config.data serial_virt_rx.elf && \
	$(OBJCOPY) --update-section .device_resources=timer_driver_device_resources.data timer_driver.elf && \
	$(OBJCOPY) --update-section .timer_client_config=preemptor_timer_client_config.data preemptor.elf && \
	$(OBJCOPY) --update-section .timer_client_config=power_timer_client_config.data power.elf && \
	$(OBJCOPY) --update-section .device_resources=eth_driver_device_resources.data eth_driver.elf && \
	$(OBJCOPY) --update-section .net_driver_config=eth_driver_net_driver_config.data eth_driver.elf && \
	$(OBJCOPY) --update-section .net_virt_rx_config=network_virt_rx_net_virt_rx_config.data network_virt_rx.elf && \
	$(OBJCOPY) --update-section .net_virt_tx_config=network_virt_tx_net_virt_tx_config.data network_virt_tx.elf && \
	$(OBJCOPY) --update-section .net_copy_config=network_copy_net_copy_config.data network_copy.elf && \
	$(OBJCOPY) --update-section .net_client_config=ruby_net_client_config.data ruby.elf && \
	$(OBJCOPY) --update-section .lib_sddf_lwip_config=ruby_lib_sddf_lwip_config.data ruby.elf && \
	$(OBJCOPY) --update-section .serial_client_config=ruby_serial_client_config.data ruby.elf && \
	$(OBJCOPY) --update-section .timer_client_config=ruby_timer_client_config.data ruby.elf && \
	$(OBJCOPY) --update-section .device_resources=blk_driver_device_resources.data blk_driver.elf && \
	$(OBJCOPY) --update-section .blk_driver_config=blk_driver_blk_driver_config.data blk_driver.elf && \
	$(if $(filter nvme,$(BLK_DRIVER)),$(OBJCOPY) --update-section .timer_client_config=blk_driver_timer_client_config.data blk_driver.elf && )\
	$(OBJCOPY) --update-section .blk_virt_config=blk_virt_blk_virt_config.data blk_virt.elf && \
	$(OBJCOPY) --update-section .blk_client_config=fsserver_blk_client_config.data fsserver.elf && \
	$(OBJCOPY) --update-section .timer_client_config=fsserver_timer_client_config.data fsserver.elf && \
	for e in $(DBG_SERIAL_ELFS); do \
		$(OBJCOPY) --update-section .dbg_serial_config=$${e}_serial_client_config.data $$e.elf || exit 1; \
	done

# The Microkit build tool (`microkit`) also copies the kernel (sel4_32.elf) into the build directory. A fix for booting
# on VMMs other than QEMU (Cloud Hypervisor) is applied to that copy (../tools/sel4_patch.rb: the CPU flags check in the
# ACPI MADT; docs/spec.md §12.10). It also checks that the boot image does not reach the DMA regions with fixed physical
# addresses (include/dma_layout.h) (../tools/check_boot_layout.rb; docs/spec.md §4.4). It writes under another name and renames to
# loader.img after checking (if it reaches them, it stops without making loader.img)
$(IMAGE_FILE): $(BUILD_DIR)/$(SYSTEM_FILE) $(AKATSUKI_ROOT)/tools/sel4_patch.rb $(AKATSUKI_ROOT)/tools/check_boot_layout.rb
	cd $(BUILD_DIR) && MICROKIT_SDK=$(abspath $(MICROKIT_SDK)) $(MICROKIT_TOOL) $(SYSTEM_FILE) \
		--search-path . --board $(BOARD) --config $(MICROKIT_CONFIG) -o loader.new.img -r report.txt
	$(CRUBY_BASERUBY) $(AKATSUKI_ROOT)/tools/sel4_patch.rb $(BUILD_DIR)/sel4_32.elf
	$(CRUBY_BASERUBY) $(AKATSUKI_ROOT)/tools/check_boot_layout.rb $(BUILD_DIR)/sel4_32.elf $(BUILD_DIR)/loader.new.img \
		$(BUILD_DIR)/$(SYSTEM_FILE)
	mv $(BUILD_DIR)/loader.new.img $@

all: $(IMAGE_FILE)

# ---- QEMU ----
#
# musl and CRuby are built with -march=x86-64, so QEMU boots with its basic CPU plus the features the Microkit kernel
# needs (xsave, fsgsbase, etc.) (same as the sDDF settings). The default QEMU memory (QEMU_MEMORY_MIB) is computed from
# the build result (../tools/vm_memory.rb; until 2026-12-26 it was HEAP_MIB + TMPFS_MIB + 768, at least 1024). The DMA
# regions with fixed physical addresses (include/dma_layout.h and the sDDF regions acacia places) are a little below
# 768MiB, so at least 800MiB (until 2026-12-25 they were fixed at 0x7A000000 and at least 2G was needed). QEMU user-mode
# networking (10.0.2.15 by DHCP) forwards host port 8080 to Ruby PD port 3000. PCI slots are arbitrary (the pci PD
# enumerates). However, the two devices must be in slots that do not share a PIRQ (on QEMU q35, INTA of slot s is
# PIRQ[(s % 4) + 4])
QEMU_HOSTFWD = ,hostfwd=tcp::8080-10.0.2.15:3000
# Device placement (QEMU_PCI_TOPOLOGY; the pci PD also searches behind bridges; enumerate_bus and bridge_update in
# pcipd.c):
#   flat:      all on bus 0 at fixed slots (default)
#   rootport:  each behind a PCIe root port (pcie-root-port) (q35 only; libvirt's default placement for q35).
#              The root port of the unmarked disk (QEMU_DECOY_DISK) is placed at an address found before the data disk
#              (to check that a candidate behind another bridge is skipped and the search moves on)
#   pcibridge: all on a plain PCI bus behind a PCI bridge (pcie-pci-bridge) behind a PCIe root port
#              (two levels of bridges; several devices behind one bridge; q35 only)
# Devices behind bridges use MSI-X interrupts only (IRQ_MODE=msix; INTx routing changes across bridges)
QEMU_PCI_TOPOLOGY ?= flat
ifneq ($(filter-out flat rootport pcibridge,$(QEMU_PCI_TOPOLOGY)),)
$(error QEMU_PCI_TOPOLOGY must be flat, rootport or pcibridge (currently $(QEMU_PCI_TOPOLOGY)))
endif
# $(call PCI_AT,name,slot): placement arguments added to the device's -device
PCI_AT_flat = addr=$(2).0
PCI_AT_rootport = bus=rp_$(1),addr=0x0
PCI_AT_pcibridge = bus=akatsuki_pci,addr=$(2).0
PCI_AT = $(call PCI_AT_$(QEMU_PCI_TOPOLOGY),$(1),$(2))
QEMU_TOPOLOGY_ARGS_flat =
QEMU_TOPOLOGY_ARGS_rootport = -device pcie-root-port,id=rp_net,bus=pcie.0,chassis=1,slot=1,addr=0x10 \
	-device pcie-root-port,id=rp_blk,bus=pcie.0,chassis=2,slot=2,addr=0x11 \
	-device pcie-root-port,id=rp_rng,bus=pcie.0,chassis=3,slot=3,addr=0x12 \
	-device pcie-root-port,id=rp_decoy,bus=pcie.0,chassis=4,slot=4,addr=0x0f
QEMU_TOPOLOGY_ARGS_pcibridge = -device pcie-root-port,id=rp_bridge,bus=pcie.0,chassis=1,slot=1,addr=0x10 \
	-device pcie-pci-bridge,id=akatsuki_pci,bus=rp_bridge,addr=0x0
QEMU_TOPOLOGY_ARGS = $(QEMU_TOPOLOGY_ARGS_$(QEMU_PCI_TOPOLOGY))
# QEMU_NET_DUMP=FILE: writes packets entering and leaving the VM to pcap (for debugging; QEMU's filter-dump)
QEMU_NET_DUMP ?=
QEMU_NET_DUMP_ARGS = -object filter-dump,id=netdump0,netdev=netdev0,file=$(QEMU_NET_DUMP)
QEMU_NET_ARGS = -device virtio-net-pci,netdev=netdev0,$(call PCI_AT,net,$(NET_SLOT)) \
	-netdev user,id=netdev0$(QEMU_HOSTFWD) \
	$(if $(QEMU_NET_DUMP),$(QEMU_NET_DUMP_ARGS))
DISK := $(BUILD_DIR)/disk.img
QEMU_BLK_DEVICE_nvme = -device nvme,drive=hd,serial=AKATSUKI0001,$(call PCI_AT,blk,$(BLK_SLOT))
QEMU_BLK_DEVICE_virtio = -device virtio-blk-pci,drive=hd,$(call PCI_AT,blk,$(BLK_SLOT))
# QEMU_DECOY_DISK=1: also attaches a disk without the Akatsuki mark (the boot disk boot.img; writes are discarded) of
# the same type, at a lower slot than the data disk (DECOY_SLOT) (like VMs whose boot disk is the same type as the data
# disk; on AWS Nitro both are NVMe. Checks that the pci PD reads each and picks the marked data disk; choose_data_disk
# in pcipd.c)
QEMU_DECOY_DISK ?= 0
DECOY_SLOT ?= 0x4
QEMU_DECOY_DEVICE_nvme = -device nvme,drive=decoy,serial=DECOY0001,$(call PCI_AT,decoy,$(DECOY_SLOT))
QEMU_DECOY_DEVICE_virtio = -device virtio-blk-pci,drive=decoy,$(call PCI_AT,decoy,$(DECOY_SLOT))
QEMU_DECOY_ARGS_0 =
QEMU_DECOY_ARGS_1 = -drive file=$(BOOT_IMAGE),if=none,format=raw,id=decoy,snapshot=on $(QEMU_DECOY_DEVICE_$(BLK_DRIVER))
QEMU_BLK_ARGS = -drive file=$(DISK),if=none,format=raw,id=hd $(QEMU_BLK_DEVICE_$(BLK_DRIVER)) \
	$(QEMU_DECOY_ARGS_$(QEMU_DECOY_DISK))
# virtio-rng (passes the host's /dev/urandom. RNG=0 removes it; it still boots if the CPU instructions exist)
QEMU_RNG_ARGS_1 = -device virtio-rng-pci,$(call PCI_AT,rng,$(RNG_SLOT))
QEMU_RNG_ARGS_0 =
QEMU_RNG_ARGS = $(QEMU_RNG_ARGS_$(RNG))
# CPU. With TCG, the features the Microkit kernel needs are added to the basic CPU.
# With KVM, the host CPU is exposed as is, plus invtsc (TSC frequency does not change). sDDF reads the TSC frequency
# from CPUID only on Intel CPUs with invtsc, which removes the timer driver error (unknown TSC frequency)
# rdrand and rdseed seed the random numbers (random.c; it does not boot without them). TCG implements both
QEMU_CPU_ARGS_0 = -cpu qemu64,+fsgsbase,+pdpe1gb,+pcid,+invpcid,+xsave,+xsaves,+xsaveopt,+rdrand,+rdseed
QEMU_CPU_ARGS_1 = -accel kvm -cpu host,+invtsc
QEMU_CPU_ARGS = $(QEMU_CPU_ARGS_$(KVM))
# QEMU RTC time. Empty means the host time
RTC_BASE ?=
QEMU_RTC_ARGS = $(if $(RTC_BASE),-rtc base=$(RTC_BASE))
# Machine type: q35 (ICH9; default) or pc (i440FX and PIIX; a chipset also used by cloud VMs). The pci PD detects it at
# boot
QEMU_MACHINE ?= q35
# QEMU_EXTRA_ARGS: extra QEMU arguments (for debugging. Example: -monitor unix:/path/mon.sock,server,nowait to read KVM
# counters)
QEMU_EXTRA_ARGS ?=
QEMU_ARGS = $(QEMU_EXTRA_ARGS) -machine $(QEMU_MACHINE) \
	$(QEMU_CPU_ARGS) \
	-smp $(CPUS) \
	-m $(QEMU_MEMORY_MIB)M \
	-display none \
	-kernel $(BUILD_DIR)/sel4_32.elf \
	-initrd $(IMAGE_FILE) \
	$(QEMU_TOPOLOGY_ARGS) \
	$(QEMU_NET_ARGS) \
	$(QEMU_BLK_ARGS) \
	$(QEMU_RNG_ARGS) \
	$(QEMU_RTC_ARGS)

# Disk image. Created if missing (contents are an empty partition; the fs PD formats it on first boot)
# If DISK_CONFIG is set, it is written to the config area (secrets; not put in the boot image)
$(DISK):
	@mkdir -p $(dir $@)
	$(CRUBY_BASERUBY) $(AKATSUKI_ROOT)/tools/mkdisk.rb $@ $(DISK_SIZE_MIB) $(DISK_CONFIG)

# Recreate the disk (erases /rails/storage)
disk-reset: $(DISK_CONFIG)
	rm -f $(DISK)
	$(MAKE) $(DISK)

# Rewrite only the config area (/rails/storage data is kept; when secrets are replaced)
WRITE_DISK_CONFIG = $(if $(DISK_CONFIG),$(CRUBY_BASERUBY) $(AKATSUKI_ROOT)/tools/diskconfig.rb $(DISK) $(DISK_CONFIG),$(CRUBY_BASERUBY) $(AKATSUKI_ROOT)/tools/diskconfig.rb $(DISK) --clear)
disk-config: $(DISK) $(DISK_CONFIG)
	$(WRITE_DISK_CONFIG)

# With KVM=1, check that /dev/kvm is usable before starting QEMU (a container needs --device /dev/kvm)
check-accel:
ifeq ($(KVM),1)
	@test -r /dev/kvm -a -w /dev/kvm || { echo "KVM=1 but /dev/kvm is not readable and writable. Start the container with --device /dev/kvm"; \
		echo "and check the permissions of /dev/kvm (kvm group). On WSL2, nested virtualisation must be enabled"; false; }
	@echo "QEMU: KVM ($(QEMU_CPU_ARGS)), disk: $(BLK_DRIVER) (slot $(BLK_SLOT))"
else
	@echo "QEMU: TCG, disk: $(BLK_DRIVER) (slot $(BLK_SLOT))"
endif

# Connect the Cloud Hypervisor (VMM=ch) serial to the terminal (../tools/cloud-hypervisor/serial_relay.rb; see
# "Cloud Hypervisor" below). $(1) is extra arguments to the relay (--log FILE). The exit status is Cloud Hypervisor's
CH_CONSOLE = d=$$(mktemp -d /tmp/akatsuki-ch.XXXXXX); \
	$(CH_BIN) $(CH_ARGS) --serial socket=$$d/serial.sock --api-socket $$d/api.sock > $(BUILD_DIR)/ch.log 2>&1 & ch=$$!; \
	$(CRUBY_BASERUBY) $(AKATSUKI_ROOT)/tools/cloud-hypervisor/serial_relay.rb --socket $$d/serial.sock --api $$d/api.sock \
		--remote $(CH_REMOTE) --pid $$ch $(1); \
	wait $$ch; s=$$?; rm -rf $$d

# Run interactively (QEMU exits with Ctrl-A X. Cloud Hypervisor stops with Ctrl-A X; Ctrl-A P is the power button). The
# disk contents continue from last time. Per-VMM prerequisites (check-accel, check-ch, etc.) are added in "run task:"
# below
run: $(DISK_CONFIG) $(DISK)
ifeq ($(VMM),ch)
	@$(call CH_CONSOLE,); exit $$s
else
	qemu-system-x86_64 $(QEMU_ARGS) -serial mon:stdio
endif

# One-off task (akatsuki run APP COMMAND...; like docker compose run; docs/spec.md §11.6). Writes TASK_CONFIG
# (DISK_CONFIG plus AKATSUKI_COMMAND etc.; made by akatsuki run) to the config area, boots, and when done (even on
# failure) restores DISK_CONFIG. The disk contents (/rails/storage) are the same as the server's. It cannot run at the
# same time as the server (the VMM locks the disk image). Host port 8080 is not forwarded. The serial port is connected
# to the terminal (Ctrl-C is Ruby's SIGINT. Ctrl-A X ends the VMM. Ctrl-A Ctrl-A sends Ctrl-A) and copied to TASK_LOG
# (akatsuki run reads the command's exit status)
TASK_CONFIG ?= $(APP_DIR)/task-config.env
TASK_LOG ?= $(BUILD_DIR)/task.log
task: QEMU_HOSTFWD =
task: $(DISK) $(TASK_CONFIG)
	@$(CRUBY_BASERUBY) $(AKATSUKI_ROOT)/tools/diskconfig.rb $(DISK) $(TASK_CONFIG) > /dev/null
ifeq ($(VMM),ch)
	@rm -f $(TASK_LOG); \
	$(call CH_CONSOLE,--log $(TASK_LOG) --hold-input-until '--- R1 one-off command:'); \
	$(WRITE_DISK_CONFIG) > /dev/null; exit $$s
else
	@rm -f $(TASK_LOG); \
	qemu-system-x86_64 $(QEMU_ARGS) -chardev stdio,id=con,mux=on,signal=off,logfile=$(TASK_LOG) \
		-serial chardev:con -mon chardev=con,mode=readline; s=$$?; \
	$(WRITE_DISK_CONFIG) > /dev/null; exit $$s
endif

# ---- Boot disk and libvirt (docs/spec.md §11.8) ----
#
# libvirt and cloud VMs have no QEMU -kernel / -initrd. Build a GRUB boot disk (boot.img) and have GRUB load the seL4
# kernel and loader.img (runtime/boot/grub.cfg). The output of grub-mkrescue boots both as a CD-ROM and as a disk (MBR).
# It contains only the boot image, no secrets or data (like a container image. Data and secrets go on the data disk;
# like volumes and docker run -e). It boots with both BIOS and UEFI (both GRUB i386-pc and x86_64-efi are included. UEFI
# boots from the EFI partition in the disk's MBR, or from the EFI entry of the CD-ROM's El Torito. grub.cfg uses
# multiboot2 on UEFI). Requirements: grub-mkrescue and GRUB i386-pc (grub-pc-bin) and x86_64-efi (grub-efi-amd64-bin),
# xorriso, mtools (present in the builder image)
BOOT_IMAGE := $(BUILD_DIR)/boot.img
GRUB_PC_DIR ?= /usr/lib/grub/i386-pc
GRUB_EFI_DIR ?= /usr/lib/grub/x86_64-efi
$(BOOT_IMAGE): $(IMAGE_FILE) $(RUNTIME)/boot/grub.cfg
	@test -d $(GRUB_PC_DIR) || { echo "GRUB i386-pc ($(GRUB_PC_DIR)) not found (grub-pc-bin)"; false; }
	@test -d $(GRUB_EFI_DIR) || { echo "GRUB x86_64-efi ($(GRUB_EFI_DIR)) not found (grub-efi-amd64-bin)"; false; }
	rm -rf $(BUILD_DIR)/boot-root && mkdir -p $(BUILD_DIR)/boot-root/boot/grub
	cp $(BUILD_DIR)/sel4_32.elf $(IMAGE_FILE) $(BUILD_DIR)/boot-root/boot/
	cp $(RUNTIME)/boot/grub.cfg $(BUILD_DIR)/boot-root/boot/grub/grub.cfg
	grub-mkrescue -o $@ $(BUILD_DIR)/boot-root -- -volid AKATSUKI
	rm -rf $(BUILD_DIR)/boot-root

boot-image: $(BOOT_IMAGE)

# Boot image configuration (akatsuki build --output writes it to manifest.json, so the deploying side can match the VM
# configuration)
print-config:
	@echo "BLK_DRIVER=$(BLK_DRIVER)"; echo "IRQ_MODE=$(IRQ_MODE)"; echo "HEAP_MIB=$(HEAP_MIB)"; echo "TMPFS_MIB=$(TMPFS_MIB)"; echo "JIT_MIB=$(JIT_MIB)"; \
	echo "MAX_THREADS=$(MAX_THREADS)"; echo "MAX_SOCKETS=$(MAX_SOCKETS)"; echo "MEMORY_MIB=$(QEMU_MEMORY_MIB)"; \
	echo "NTP_SERVER=$(NTP_SERVER)"; echo "DISK_SIZE_MIB=$(DISK_SIZE_MIB)"

# Boot from the boot disk (checks with QEMU the same boot method as libvirt and cloud VMs). The boot disk is a SATA
# CD-ROM, and Akatsuki does not use that disk (the pci PD does not enumerate SATA)
# With FIRMWARE=uefi, boots with OVMF (UEFI firmware) (the variable store is copied into build/)
FIRMWARE ?= bios
OVMF_CODE ?= /usr/share/OVMF/OVMF_CODE_4M.fd
OVMF_VARS ?= /usr/share/OVMF/OVMF_VARS_4M.fd
QEMU_FIRMWARE_ARGS_bios =
QEMU_FIRMWARE_ARGS_uefi = -drive if=pflash,format=raw,readonly=on,file=$(OVMF_CODE) \
	-drive if=pflash,format=raw,file=$(BUILD_DIR)/OVMF_VARS.fd
# With BOOT_MEDIA=disk, the boot disk is attached as a disk instead of a CD-ROM (like cloud VMs; boots from the MBR, and
# on UEFI from the EFI partition in the MBR)
BOOT_MEDIA ?= cdrom
# bootindex=0: boot order (both OVMF and SeaBIOS read it from fw_cfg; -boot has no effect on OVMF)
QEMU_BOOT_DEVICE_cdrom = -drive file=$(BOOT_IMAGE),if=none,format=raw,id=boot,readonly=on \
	-device ide-cd,drive=boot,bus=ide.0,bootindex=0
QEMU_BOOT_DEVICE_disk = -drive file=$(BOOT_IMAGE),if=none,format=raw,id=boot,snapshot=on \
	-device ide-hd,drive=boot,bus=ide.0,bootindex=0
QEMU_BOOT_ARGS = $(filter-out -kernel $(BUILD_DIR)/sel4_32.elf -initrd $(IMAGE_FILE),$(QEMU_ARGS)) \
	$(QEMU_FIRMWARE_ARGS_$(FIRMWARE)) $(QEMU_BOOT_DEVICE_$(BOOT_MEDIA))
boot-firmware:
ifeq ($(FIRMWARE),uefi)
	@test -f $(OVMF_CODE) || { echo "OVMF ($(OVMF_CODE)) not found (ovmf)"; false; }
	@test -f $(BUILD_DIR)/OVMF_VARS.fd || cp $(OVMF_VARS) $(BUILD_DIR)/OVMF_VARS.fd
endif
run-boot: check-accel $(BOOT_IMAGE) $(DISK_CONFIG) $(DISK) boot-firmware
	qemu-system-x86_64 $(QEMU_BOOT_ARGS) -serial mon:stdio

# Create the libvirt domain (build/libvirt/domain.xml) and that VM's data disk (build/libvirt/data.img). The data disk
# is separate from make run's (build/disk.img) and is created if missing. The config area is synced to DISK_CONFIG every
# time (diskconfig.rb refuses while the VM is running). libvirt's virtio-blk is used, so build with BLK_DRIVER=virtio
LIBVIRT_DIR := $(BUILD_DIR)/libvirt
LIBVIRT_NAME ?= akatsuki
LIBVIRT_NETWORK ?= default
LIBVIRT_DISK := $(LIBVIRT_DIR)/data.img
LIBVIRT_SERIAL_LOG ?=
libvirt: $(BOOT_IMAGE) $(DISK_CONFIG)
ifneq ($(BLK_DRIVER),virtio)
	@echo "The libvirt VM uses virtio-blk. Build with BLK_DRIVER=virtio (currently $(BLK_DRIVER))"; false
endif
	@mkdir -p $(LIBVIRT_DIR)
	@test -f $(LIBVIRT_DISK) || $(CRUBY_BASERUBY) $(AKATSUKI_ROOT)/tools/mkdisk.rb $(LIBVIRT_DISK) $(DISK_SIZE_MIB)
	$(CRUBY_BASERUBY) $(AKATSUKI_ROOT)/tools/diskconfig.rb $(LIBVIRT_DISK) $(if $(DISK_CONFIG),$(DISK_CONFIG),--clear)
	$(CRUBY_BASERUBY) $(AKATSUKI_ROOT)/tools/libvirt_xml.rb --name $(LIBVIRT_NAME) --memory $(QEMU_MEMORY_MIB) \
		--boot $(BOOT_IMAGE) --disk $(LIBVIRT_DISK) --network $(LIBVIRT_NETWORK) --kvm $(KVM) \
		--net-slot $(NET_SLOT) --blk-slot $(BLK_SLOT) --rng-slot $(RNG_SLOT) --firmware $(FIRMWARE) \
		$(if $(LIBVIRT_SERIAL_LOG),--serial-log $(LIBVIRT_SERIAL_LOG)) > $(LIBVIRT_DIR)/domain.xml
	@echo "libvirt: $(abspath $(LIBVIRT_DIR))/domain.xml (boot disk $(abspath $(BOOT_IMAGE)), data $(abspath $(LIBVIRT_DISK)))"

# ---- Cloud Hypervisor (VMM=ch; docs/spec.md §12.11) ----
#
# There is no direct boot like QEMU's -kernel (Cloud Hypervisor can directly load PVH ELFs etc., but not seL4's
# multiboot), so the boot disk (boot.img) is booted with UEFI firmware (CLOUDHV.fd) (same as cloud VMs). Both disks are
# virtio-blk. The boot disk comes first (the usual VM order; the pci PD reads each and picks the data disk with the
# Akatsuki mark). CH_DISK_ORDER=data-first puts the data disk first (to check that the order does not matter).
# Networking is a tap (CH_TAP). The tap, DHCP (the VM gets CH_VM_IP) and NAT are set up by exe/akatsuki (the host entry
# point) via the container entry point (../tools/cloud-hypervisor/ch-net.sh). Tests connect directly to the VM's port
# 3000 (VM_URL). The RTC time cannot be shifted (host time). Cloud Hypervisor attaches virtio-rng by default
CH_DIR ?= /opt/cloud-hypervisor
CH_BIN ?= $(CH_DIR)/cloud-hypervisor-static
CH_REMOTE ?= $(CH_DIR)/ch-remote-static
CH_FIRMWARE ?= $(CH_DIR)/CLOUDHV.fd
CH_TAP ?= akatsuki0
CH_VM_IP ?= 192.168.249.10
CH_DISK_ORDER ?= boot-first
CH_DATA_DISK = path=$(DISK),image_type=raw
CH_BOOT_DISK = path=$(BOOT_IMAGE),readonly=on,image_type=raw
CH_DISKS_boot-first = $(CH_BOOT_DISK) $(CH_DATA_DISK)
CH_DISKS_data-first = $(CH_DATA_DISK) $(CH_BOOT_DISK)
CH_ARGS = --firmware $(CH_FIRMWARE) --cpus boot=$(CPUS) --memory size=$(QEMU_MEMORY_MIB)M \
	--disk $(CH_DISKS_$(CH_DISK_ORDER)) \
	--net tap=$(CH_TAP) --console off
check-ch:
	@test -x $(CH_BIN) || { echo "Cloud Hypervisor ($(CH_BIN)) not found (it is in the builder image)"; false; }
	@test -f $(CH_FIRMWARE) || { echo "Cloud Hypervisor firmware ($(CH_FIRMWARE)) not found"; false; }
	@test -r /dev/kvm -a -w /dev/kvm || { echo "Cloud Hypervisor needs /dev/kvm (start the container with --device /dev/kvm)"; false; }
	@test -e /sys/class/net/$(CH_TAP) || { echo "tap ($(CH_TAP)) not found. Run it via exe/akatsuki (the host entry point) with VMM=ch as an argument"; false; }
	@echo "Cloud Hypervisor: $$($(CH_BIN) --version), disk: $(BLK_DRIVER), VM address $(CH_VM_IP)"

# With TEST_BOOT=1, make test's QEMU boots from the boot disk (boot.img) instead of -kernel / -initrd
# (like cloud VMs. FIRMWARE=bios or uefi, BOOT_MEDIA=cdrom or disk; same configuration as run-boot above)
TEST_BOOT ?= 0
TEST_QEMU_ARGS_0 = $(QEMU_ARGS)
TEST_QEMU_ARGS_1 = $(QEMU_BOOT_ARGS)
# Used by test scripts to run the VM (read by ../integration/lib/vm.sh)
TEST_VM_ENV_qemu = VMM=qemu QEMU_ARGS='$(TEST_QEMU_ARGS_$(TEST_BOOT))' VM_URL=http://localhost:8080
TEST_VM_ENV_ch = VMM=ch CH_BIN='$(CH_BIN)' CH_REMOTE='$(CH_REMOTE)' CH_ARGS='$(CH_ARGS)' VM_URL=http://$(CH_VM_IP):3000
TEST_DEPS_qemu = check-accel $(IMAGE_FILE) $(if $(filter 1,$(TEST_BOOT)),$(BOOT_IMAGE) boot-firmware) \
	$(if $(filter 1,$(QEMU_DECOY_DISK)),$(BOOT_IMAGE))
TEST_DEPS_ch = check-ch $(BOOT_IMAGE)
# Per-VMM prerequisites for make run and make task (akatsuki run). Cloud Hypervisor boots from the boot disk
run task: $(if $(filter ch,$(VMM)),check-ch $(BOOT_IMAGE),check-accel $(IMAGE_FILE))

# Test: recreate the disk, shift the RTC (to confirm NTP corrects it; QEMU only), and call the app's test script
test: RTC_BASE = $(TEST_RTC_BASE)
test: $(TEST_DEPS_$(VMM)) $(DISK_CONFIG)
	rm -f $(DISK)
	$(MAKE) $(DISK)
	$(TEST_VM_ENV_$(VMM)) LOG=$(BUILD_DIR)/serial.log DISK=$(DISK) sh $(TEST_SCRIPT)

clean:
	rm -rf $(BUILD_DIR)

.PHONY: all elfs run task test clean disk-reset disk-config check-accel check-ch boot-image boot-firmware run-boot libvirt print-config
.DEFAULT_GOAL := all
# Dependency files (-MD). Files named .d inside the unpacked gem sources (gemsrc, rootfs) are excluded. make tries to
# rebuild files it includes, so state that there is no rule to make .d files (without it, the built-in %: %.o and
# net_trace_wrap_%.o combine, and make tried to build net_trace_wrap_copy.d from net_trace_wrap_copy.d.o, growing into
# .d.d, .d.d.d, and compiling with an empty NET_TRACE_PD until it stopped. 2026-12-24)
%.d: ;
-include $(shell find $(BUILD_DIR) -path $(BUILD_DIR)/gemsrc -prune -o -path $(BUILD_DIR)/rootfs -prune -o -path $(BUILD_DIR)/gemext-auto -prune -o -name '*.d' -type f -print 2>/dev/null)
