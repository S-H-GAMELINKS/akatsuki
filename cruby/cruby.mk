# Locations of the musl and CRuby outputs (built by cruby/Makefile), included by runtime/runtime.mk
#
# Users add $(CRUBY_DONE) as a dependency (so the ../cruby outputs are brought up to date before use).

AKATSUKI_CRUBY_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
# The location can be changed with CRUBY_OUT (e.g. to build separately on the host and in the container)
CRUBY_OUT ?= $(AKATSUKI_CRUBY_DIR)/build
CRUBY_DONE := $(CRUBY_OUT)/.done

# Ruby of the build environment (same as ../cruby's Makefile; if not in PATH, the one built by ../cruby)
CRUBY_BASERUBY ?= $(or $(shell command -v ruby 2> /dev/null),$(CRUBY_OUT)/host-ruby/bin/ruby)

# musl (seL4 version)
MUSL := $(CRUBY_OUT)/musl/stage
# musl sources (patched for seL4). Used because thread.c uses musl's internal headers
MUSL_SRC := $(CRUBY_OUT)/musl/src

# External C libraries (zlib, libyaml, OpenSSL, libxml2, libxslt)
NATIVE := $(CRUBY_OUT)/native/stage
# mimalloc (native.mk). Not linked into the Ruby PD now (2026-12-24: mimalloc v3 assumes the start of a reservation is
# aligned to a 256MiB boundary, and Akatsuki's mmap, which ignores address hints, refused the 320MiB over-allocation
# for alignment)
MIMALLOC_O := $(NATIVE)/lib/mimalloc.o
# jemalloc (native.mk). runtime.mk links it into the Ruby PD when RUBY_MALLOC=jemalloc (the default)
JEMALLOC_A := $(NATIVE)/lib/libjemalloc.a
NATIVE_LIBS := $(NATIVE)/lib/libssl.a $(NATIVE)/lib/libcrypto.a $(NATIVE)/lib/libyaml.a $(NATIVE)/lib/libz.a \
	$(NATIVE)/lib/libexslt.a $(NATIVE)/lib/libxslt.a $(NATIVE)/lib/libxml2.a

# CRuby
CRUBY_BUILD := $(CRUBY_OUT)/ruby
CRUBY_SRC := $(CRUBY_OUT)/ruby-src
CRUBY_INCLUDES := -I$(CRUBY_BUILD)/.ext/include/x86_64-linux-musl -I$(CRUBY_SRC)/include

# Put extensions and encoding initialisation first, and link mutually referencing libraries together in a group
CRUBY_OBJS := $(CRUBY_BUILD)/ext/extinit.o $(CRUBY_BUILD)/enc/encinit.o $(CRUBY_OUT)/ruby_archive.o
CRUBY_LIBS := \
	$(CRUBY_BUILD)/ext/io/console/console.a \
	$(CRUBY_BUILD)/ext/io/wait/wait.a \
	$(CRUBY_BUILD)/ext/json/parser/parser.a \
	$(CRUBY_BUILD)/ext/json/generator/generator.a \
	$(CRUBY_BUILD)/ext/socket/socket.a \
	$(CRUBY_BUILD)/ext/io/nonblock/nonblock.a \
	$(CRUBY_BUILD)/ext/stringio/stringio.a \
	$(CRUBY_BUILD)/ext/etc/etc.a \
	$(CRUBY_BUILD)/ext/date/date_core.a \
	$(CRUBY_BUILD)/ext/strscan/strscan.a \
	$(CRUBY_BUILD)/ext/monitor/monitor.a \
	$(CRUBY_BUILD)/ext/fcntl/fcntl.a \
	$(CRUBY_BUILD)/ext/digest/digest.a \
	$(CRUBY_BUILD)/ext/digest/bubblebabble/bubblebabble.a \
	$(CRUBY_BUILD)/ext/digest/md5/md5.a \
	$(CRUBY_BUILD)/ext/digest/rmd160/rmd160.a \
	$(CRUBY_BUILD)/ext/digest/sha1/sha1.a \
	$(CRUBY_BUILD)/ext/digest/sha2/sha2.a \
	$(CRUBY_BUILD)/ext/psych/psych.a \
	$(CRUBY_BUILD)/ext/zlib/zlib.a \
	$(CRUBY_BUILD)/ext/openssl/openssl.a \
	$(CRUBY_BUILD)/ext/cgi/escape/escape.a \
	$(CRUBY_OUT)/gems/libgemext.a \
	$(CRUBY_BUILD)/enc/libenc.a \
	$(CRUBY_BUILD)/enc/libtrans.a \
	$(CRUBY_BUILD)/libruby-static.a \
	$(NATIVE_LIBS)

# Call make in ../cruby every time and rebuild if anything changed (e.g. extensions or gems were added).
# If nothing changed it finishes immediately and the date of .done does not change
$(CRUBY_DONE): akatsuki-cruby-force
	$(MAKE) -C $(AKATSUKI_CRUBY_DIR) OUT=$(CRUBY_OUT)

.PHONY: akatsuki-cruby-force
akatsuki-cruby-force:
