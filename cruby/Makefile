# Builds musl (seL4 version), the external C libraries and CRuby for the Akatsuki Ruby PD (docs/spec.md §7)
#
# Self-contained: runs in the builder image (or the seL4 build container) without CAmkES.
#   make            # builds musl, CRuby and the embedded archive into build/
#   make clean
#
# Requirements: x86_64 gcc, make, tar. The embedded archive is made by mkarchive.rb with the host Ruby (below).
# Cross building CRuby needs a host Ruby (baseruby). If ruby is not in PATH,
# a host Ruby is built first from the same sources (build/host-ruby; takes a while).
#
# Sources are in ../vendor:
#   musllibc/          seL4 musl (https://github.com/seL4/musllibc, b0005f86)
#   ruby-4.0.10.tar.gz CRuby (https://cache.ruby-lang.org/pub/ruby/4.0/; upgraded from 4.0.6 on 2026-12-23; Mastodon needs 4.0.10)

VENDOR := ../vendor
# Looks up the SHA-256 of upstream sources in ../vendor/SHA256SUMS ($(call vendor_sha256,<file path under vendor/>)).
# The same table that rake vendor (../tools/vendor.rb) checks when fetching
vendor_sha256 = $(or $(shell awk -v f='$(patsubst $(VENDOR)/%,%,$(1))' '$$2 == f { print $$1 }' $(VENDOR)/SHA256SUMS),$(error $(VENDOR)/SHA256SUMS has no entry for $(1)))
OUT := build
JOBS ?= $(shell nproc 2> /dev/null || echo 4)

MUSL_ORIG := $(VENDOR)/musllibc
RUBY_VERSION := 4.0.10
RUBY_TARBALL := $(VENDOR)/ruby-$(RUBY_VERSION).tar.gz
RUBY_SHA256 := $(call vendor_sha256,$(RUBY_TARBALL))

ifneq ($(shell command -v x86_64-linux-gnu-gcc 2> /dev/null),)
	TOOLCHAIN ?= x86_64-linux-gnu-
endif
HOST_CC := $(TOOLCHAIN)gcc

# Instruction set baseline (docs/spec.md Q-20). Only basic x86-64 instructions, so it also runs on QEMU's default CPU
ARCH_CFLAGS := -march=x86-64 -mtune=generic

MUSL_DIR := $(abspath $(OUT))/musl
MUSL_STAGE := $(MUSL_DIR)/stage
MUSL_GCC := $(MUSL_STAGE)/bin/musl-gcc

all: $(OUT)/.done

# External C libraries (zlib, libyaml, OpenSSL, libxml2, libxslt, etc.; docs/spec.md §7.2)
include native.mk

# ---- musl (seL4 version) ----
#
# Applies the same patches as seL4's CAmkES build (musllibc's CMakeLists.txt):
#   - Remove __set_thread_area.s so the C version (which calls SYS_set_thread_area) is used
#   - Replace syscall_arch.h with the seL4 version (all system calls go through __sysinfo)
#   - malloc is oldmalloc (works even with a simple mmap implementation)
#   - Add _dl_find_object (musl-extra; called by libgcc_eh for exception unwinding in YJIT and C++ gem extensions;
#     returns the ruby PD's .eh_frame_hdr from symbols in runtime/ruby/ruby.ld)
#   (oldmalloc's MMAP_THRESHOLD (224KiB) cannot be raised. It hands out chunks from the largest bin (63) without
#     checking their size, assuming they are larger than the request, so raising it hands out small chunks and corrupts
#     memory. Tried on 2026-12-24; it crashed in unbin)
# Also installs musl-gcc (a wrapper that compiles with musl's headers and libraries), used by CRuby's configure.
$(MUSL_DIR)/.built: musl-extra/_dl_find_object.c
	rm -rf $(MUSL_DIR) && mkdir -p $(MUSL_DIR)
	cp -a $(MUSL_ORIG) $(MUSL_DIR)/src
	rm -rf $(MUSL_DIR)/src/.git
	rm -f $(MUSL_DIR)/src/src/thread/x86_64/__set_thread_area.s $(MUSL_DIR)/src/src/thread/i386/__set_thread_area.s
	cp $(MUSL_DIR)/src/patches/arch/x86_64/syscall_arch.h $(MUSL_DIR)/src/arch/x86_64/syscall_arch.h
	cp musl-extra/_dl_find_object.c $(MUSL_DIR)/src/src/ldso/
	# Add MAP_UNINITIALIZED (same value as Linux) to malloc's mmap (large chunks and heap growth), and make calloc always
	# clear memory itself (__malloc_allzerop returns 0). Akatsuki's mmap zero-fills anonymous regions every time it hands
	# them out, but malloc regions need not be zero. In a server that creates a thread per connection, the memset filling
	# CRuby's VM stack (about 1MB from malloc) took half the time (2026-12-24, TCP connect microbenchmark). Stops if
	# the patch target is not found exactly
	test "$$(grep -c 'MAP_PRIVATE|MAP_ANONYMOUS, -1, 0);' $(MUSL_DIR)/src/src/malloc/oldmalloc/malloc.c)" = 2
	test "$$(grep -c 'return IS_MMAPPED(MEM_TO_CHUNK(p));' $(MUSL_DIR)/src/src/malloc/oldmalloc/malloc.c)" = 1
	sed -i -e 's/MAP_PRIVATE|MAP_ANONYMOUS, -1, 0);/MAP_PRIVATE|MAP_ANONYMOUS|0x4000000 \/* MAP_UNINITIALIZED (Akatsuki) *\/, -1, 0);/' \
		-e 's/return IS_MMAPPED(MEM_TO_CHUNK(p));/return 0; \/* Akatsuki: calloc always clears *\//' \
		$(MUSL_DIR)/src/src/malloc/oldmalloc/malloc.c
	cd $(MUSL_DIR)/src && ./configure --prefix=$(MUSL_STAGE) --syslibdir=$(MUSL_STAGE)/lib \
		--target=x86_64 --with-malloc=oldmalloc --disable-shared --enable-wrapper=gcc \
		CC=$(HOST_CC) CROSS_COMPILE=$(TOOLCHAIN) CFLAGS="$(ARCH_CFLAGS) -O2 -g"
	$(MAKE) -C $(MUSL_DIR)/src -j$(JOBS)
	$(MAKE) -C $(MUSL_DIR)/src install
	touch $@

# Single-core libc (libc-up.a). Uses lock-free versions of atomic operations (musl-extra/atomic_arch.h; makes pthread
# mutexes faster; measured 2026-12-24). The atomics header is internal to musl and not used when compiling
# CRuby etc., so only libc.a is built separately. When linking ruby.elf, libc-up.a is used for CPUS=1 (default) and
# libc.a for 2 or more (runtime.mk)
MUSL_UP_DIR := $(abspath $(OUT))/musl-up
$(MUSL_STAGE)/lib/libc-up.a: $(MUSL_DIR)/.built musl-extra/atomic_arch.h
	rm -rf $(MUSL_UP_DIR) && mkdir -p $(MUSL_UP_DIR)
	cp -a $(MUSL_DIR)/src $(MUSL_UP_DIR)/src
	$(MAKE) -C $(MUSL_UP_DIR)/src clean
	cp musl-extra/atomic_arch.h $(MUSL_UP_DIR)/src/arch/x86_64/atomic_arch.h
	$(MAKE) -C $(MUSL_UP_DIR)/src -j$(JOBS) lib/libc.a
	cp $(MUSL_UP_DIR)/src/lib/libc.a $@
	rm -rf $(MUSL_UP_DIR)

# ---- Host Ruby (baseruby) ----

BASERUBY ?= $(shell command -v ruby 2> /dev/null)
ifeq ($(strip $(BASERUBY)),)
BASERUBY := $(abspath $(OUT))/host-ruby/bin/ruby
BASERUBY_DEP := $(BASERUBY)
endif

# libyaml for the host. Used by the psych (YAML) extension of the host Ruby. When
# ../tools/bundle_install.rb reads .gem files, RubyGems reads the YAML inside the gem (checksums and gemspec). The build
# container has no libyaml development files, so it is built for the host from the same sources as the ruby PD
# (native.mk)
HOST_YAML := $(abspath $(OUT))/host-yaml/stage
$(OUT)/host-yaml/.built: $(YAML_TARBALL)
	$(call unpack,$(YAML_TARBALL),$(YAML_SHA256),$(OUT)/host-yaml/src)
	cd $(OUT)/host-yaml/src && ./configure --prefix=$(HOST_YAML) --disable-shared --enable-static \
		CC=$(HOST_CC) CFLAGS="-O2 -fPIC"
	$(MAKE) -C $(OUT)/host-yaml/src/src -j$(JOBS)
	$(MAKE) -C $(OUT)/host-yaml/src/src install
	$(MAKE) -C $(OUT)/host-yaml/src/include install
	touch $@

# The target name matches BASERUBY (the abspath above), so it also matches when OUT is relative (the default build)
$(abspath $(OUT))/host-ruby/bin/ruby: $(OUT)/.tarball-ok $(OUT)/host-yaml/.built
	rm -rf $(OUT)/host-ruby-src && mkdir -p $(OUT)/host-ruby-src
	tar xzf $(RUBY_TARBALL) -C $(OUT)/host-ruby-src --strip-components=1
	cd $(OUT)/host-ruby-src && ./configure --prefix=$(abspath $(OUT))/host-ruby --disable-install-doc --disable-shared \
		--with-libyaml-dir=$(HOST_YAML)
	$(MAKE) -C $(OUT)/host-ruby-src -j$(JOBS)
	$(MAKE) -C $(OUT)/host-ruby-src install
	@$@ -e 'require "psych"' || (echo "The host Ruby does not have psych (YAML)" && false)

# ---- CRuby ----

$(OUT)/.tarball-ok: $(RUBY_TARBALL)
	@mkdir -p $(OUT)
	echo "$(RUBY_SHA256)  $(RUBY_TARBALL)" | sha256sum -c -
	touch $@

# Akatsuki's heap uses physical memory from the start (unlike Linux, it cannot allocate only touched pages;
# runtime/ruby/mem.c), so areas CRuby reserves large but uses little of are made smaller (measured with Mastodon,
# 2026-12-26; docs/spec.md §7.3).
# Stops if the patch target is not found exactly (to notice when CRuby changes).
#   - shape table (shape.c): mmaps space for the shape ID limit (2^19 shapes, 20MiB) at startup. IDs are used in order;
#     Mastodon uses 4,419. The limit is set to 2^16 (about 2.5MiB). Beyond it CRuby creates no new shapes and keeps
#     those objects in a hash (shape_alloc returns NULL; slower but works). The lookup cache (REDBLACK_CACHE_SIZE,
#     384MiB) is refused by mem.c, so it is left as is (making it smaller would let the allocation succeed and use heap)
#   - Fiber pool (cont.c): first allocates stacks for 32 fibers at once (about 650KB each, about 20MiB total). Mastodon
#     has 7 live fibers. Set to 8, the same as CRuby's value for small address spaces (more are allocated if needed)
#   - GC heap pages (gc/default/default.c, 2026-12-26): to align to a 64KiB boundary, it mmaps 128KiB and munmaps the
#     excess before and after (64KiB in total). Akatsuki's heap hands out contiguous free space, so 64KiB holes were left
#     per page, and fragmentation prevented large allocations (with Mastodon at heap 400MiB, 65MiB free was split into
#     1,871 pieces, the largest 80KiB). Take the path that uses posix_memalign
#     (jemalloc) instead of mmap. This path also disables GC compaction (it relies on trapping reads with mprotect, but
#     Akatsuki's mprotect does nothing)
$(OUT)/ruby-src/.extracted: $(OUT)/.tarball-ok
	rm -rf $(OUT)/ruby-src && mkdir -p $(OUT)/ruby-src
	tar xzf $(RUBY_TARBALL) -C $(OUT)/ruby-src --strip-components=1
	test "$$(grep -c '^#define MAX_SHAPE_ID (SHAPE_BUFFER_SIZE - 1)$$' $(OUT)/ruby-src/shape.c)" = 1
	test "$$(grep -c 'rb_size_mul_or_raise(SHAPE_BUFFER_SIZE, sizeof(rb_shape_t), rb_eRuntimeError);' $(OUT)/ruby-src/shape.c)" = 1
	test "$$(grep -c 'xcalloc(SHAPE_BUFFER_SIZE, sizeof(rb_shape_t));' $(OUT)/ruby-src/shape.c)" = 1
	test "$$(grep -c '^#define FIBER_POOL_INITIAL_SIZE 32$$' $(OUT)/ruby-src/cont.c)" = 1
	test "$$(grep -c 'heap_page_alloc_use_mmap = INIT_HEAP_PAGE_ALLOC_USE_MMAP;' $(OUT)/ruby-src/gc/default/default.c)" = 1
	sed -i -e 's/^#define MAX_SHAPE_ID (SHAPE_BUFFER_SIZE - 1)$$/#define AKATSUKI_SHAPE_LIST_SIZE (1 << 16) \/* Akatsuki *\/\n#define MAX_SHAPE_ID (AKATSUKI_SHAPE_LIST_SIZE - 1)/' \
		-e 's/rb_size_mul_or_raise(SHAPE_BUFFER_SIZE, sizeof(rb_shape_t), rb_eRuntimeError);/rb_size_mul_or_raise(AKATSUKI_SHAPE_LIST_SIZE, sizeof(rb_shape_t), rb_eRuntimeError); \/* Akatsuki *\//' \
		-e 's/xcalloc(SHAPE_BUFFER_SIZE, sizeof(rb_shape_t));/xcalloc(AKATSUKI_SHAPE_LIST_SIZE, sizeof(rb_shape_t)); \/* Akatsuki *\//' \
		$(OUT)/ruby-src/shape.c
	sed -i -e 's/^#define FIBER_POOL_INITIAL_SIZE 32$$/#define FIBER_POOL_INITIAL_SIZE 8 \/* Akatsuki *\//' $(OUT)/ruby-src/cont.c
	sed -i -e 's/heap_page_alloc_use_mmap = INIT_HEAP_PAGE_ALLOC_USE_MMAP;/heap_page_alloc_use_mmap = false; \/* Akatsuki: posix_memalign *\//' \
		$(OUT)/ruby-src/gc/default/default.c
	touch $@

# CRuby configure options (docs/spec.md §7.3):
#   - Cross build for x86_64-linux-musl with musl-gcc; static library only, extensions linked statically
#   - No debug info (-g). acacia reads the whole debug info of the ruby PD's ELF, so a large one is slow
#   - Functions a seL4 PD does not provide (fork, vfork, popen, process groups, mremap) are disabled with ac_cv_* settings
#   - Statically linked extensions are CRUBY_EXTS below. native.mk builds the external C libraries (--with-opt-dir)
#   - Built with epoll as on Linux; the Ruby PD implements epoll. Without epoll, CRuby wakes the timer thread with a
#     pipe, so each thread handoff caused write, poll, read and a switch to the timer thread (this does not happen on
#     Linux). M:N threads are compiled in but used only with RUBY_MN_THREADS=1, which is not supported (docs/spec.md Q-17)
#   - -march=x86-64 (docs/spec.md Q-20)
#   - qsort_r: if a GNU-style qsort_r exists, CRuby uses it for Array#sort etc. (ruby_qsort becomes qsort_r).
#     Instead of musl's qsort_r (smoothsort; 16x slower than glibc sorting 300,000 elements), the Ruby PD links a merge
#     sort version like glibc's (runtime/ruby/fastsort.c). CRuby's own qsort (mmkubo, used with ac_cv_func_qsort_r=no)
#     was also 2.8x slower than glibc
#   - --enable-yjit: includes YJIT (configure does not enable YJIT automatically for cross builds, so it is explicit).
#     The Rust compiler gets the musl target (libyjit.a links with the Ruby PD's musl). Executable memory is the Ruby
#     PD's jit region (runtime/ruby/mem.c, meta.py)
# Statically linked extensions: those Puma uses (socket, stringio, etc, date, etc.) and those unmodified Rails needs at
# boot (digest, psych, zlib, openssl, cgi/escape)
CRUBY_EXTS := io/console,io/wait,io/nonblock,json,json/*,socket,stringio,etc,date,strscan,monitor,fcntl,digest,digest/*,psych,zlib,openssl,cgi/escape
# Extensions whose Ruby-side libraries (ext/<extension>/lib) go into the embedded archive. Same as CRUBY_EXTS
# (derived rather than listed by hand, so none is missed; e.g. strscan's C extension requires strscan/strscan.rb during
# initialisation). Wildcards such as json/* are expanded by the shell when copying
comma := ,
CRUBY_EXT_LIBS := $(subst $(comma), ,$(CRUBY_EXTS))

CRUBY_CONFIGURE_ARGS := \
	--host=x86_64-linux-musl \
	--build=x86_64-pc-linux-gnu \
	--disable-shared \
	--disable-install-doc \
	--with-compress-debug-sections=no \
	--without-gmp \
	--with-static-linked-ext \
	--with-ext=$(CRUBY_EXTS) \
	--with-opt-dir=$(NATIVE) \
	rb_cv_function_name_string=__func__ \
	ac_cv_lib_z_uncompress=no \
	ac_cv_func_mremap=no \
	--enable-yjit \
	RUSTC="rustc --target=x86_64-unknown-linux-musl" \
	ac_cv_func_fork=no \
	ac_cv_func_vfork=no \
	ac_cv_func_popen=no \
	ac_cv_func_getpgrp=no \
	ac_cv_func_setpgid=no \
	ac_cv_header_stdckdint_h=no

# Record the configure arguments and rerun configure only when they change
# (so changing other parts of this Makefile does not rebuild all of CRuby)
CONFIGURE_STAMP := $(OUT)/configure-args.txt
CRUBY_CONFIG_H := $(OUT)/ruby/.ext/include/x86_64-linux-musl/ruby/config.h
$(CONFIGURE_STAMP): FORCE
	@mkdir -p $(OUT)
	@printf '%s\n' '$(CRUBY_CONFIGURE_ARGS) $(ARCH_CFLAGS)' > $@.tmp
	@if cmp -s $@.tmp $@; then rm -f $@.tmp; else mv $@.tmp $@; fi

$(OUT)/ruby/Makefile: $(OUT)/ruby-src/.extracted $(MUSL_DIR)/.built $(NATIVE_DIR)/.done $(BASERUBY_DEP) $(CONFIGURE_STAMP)
	rm -rf $(OUT)/ruby && mkdir -p $(OUT)/ruby
	cd $(OUT)/ruby && ../ruby-src/configure $(CRUBY_CONFIGURE_ARGS) \
		--with-baseruby=$(BASERUBY) \
		CC=$(MUSL_GCC) CFLAGS="$(ARCH_CFLAGS) -O3 -fno-fast-math" LDFLAGS=-static
	@# CRuby must find epoll (see the configure notes above). If it does not, stop and remove the Makefile so the
	@# next make runs configure again instead of building a CRuby that hands threads off through a pipe
	@grep -q '^#define HAVE_SYS_EPOLL_H 1$$' $(CRUBY_CONFIG_H) || { \
		echo "HAVE_SYS_EPOLL_H is not defined in $(CRUBY_CONFIG_H) (CRuby must be built with epoll; docs/spec.md Q-17)"; \
		rm -f $@; false; }

# Build only the extensions, encodings and the core static library
$(OUT)/ruby/libruby-static.a: $(OUT)/ruby/Makefile
	$(MAKE) -C $(OUT)/ruby -j$(JOBS) exts
	$(MAKE) -C $(OUT)/ruby -j$(JOBS) libencs
	$(MAKE) -C $(OUT)/ruby -j$(JOBS) libruby-static.a

# ---- gem C extensions (Puma and nio4r) ----
#
# Like CRuby, gem C extensions are compiled with musl and collected into a static library (docs/spec.md Q-12).
# Unlike CRuby's extensions they are not in extinit.c, so the user (ruby PD) registers them with ruby_init_ext():
#   puma/puma_http11.so -> Init_puma_http11, nio4r_ext.so -> Init_nio4r_ext
GEMS := $(VENDOR)/gems
PUMA := $(GEMS)/puma-8.2.0
NIO4R := $(GEMS)/nio4r-2.7.5
RACK := $(GEMS)/rack-3.2.9
GEM_CFLAGS := $(ARCH_CFLAGS) -O2 -fno-strict-aliasing \
	-I$(OUT)/ruby/.ext/include/x86_64-linux-musl -I$(OUT)/ruby-src/include

# Puma's HTTP parser, without SSL (mini_ssl.c is not used: HTTPS is assumed to terminate at the load balancer; docs/spec.md Q-9)
PUMA_OBJS := $(OUT)/gems/puma/http11_parser.o $(OUT)/gems/puma/puma_http11.o
$(OUT)/gems/puma/%.o: $(PUMA)/ext/puma_http11/%.c $(OUT)/ruby/libruby-static.a
	@mkdir -p $(dir $@)
	$(MUSL_GCC) -c $(GEM_CFLAGS) -I$(PUMA)/ext/puma_http11 $< -o $@

# nio4r (including libev). libev uses only its poll and select backends (epoll and the other Linux backends are off)
NIO4R_DEFS := -DEV_STANDALONE -DHAVE_UNISTD_H -DHAVE_SYS_RESOURCE_H -DHAVE_RB_IO_DESCRIPTOR \
	-DEV_USE_SELECT=1 -DEV_USE_POLL=1 -DEV_USE_EPOLL=0 -DEV_USE_LINUXAIO=0 -DEV_USE_IOURING=0 \
	-DEV_USE_KQUEUE=0 -DEV_USE_PORT=0 -DEV_USE_INOTIFY=0 -DEV_USE_SIGNALFD=0 -DEV_USE_TIMERFD=0 \
	-DEV_USE_EVENTFD=1
NIO4R_OBJS := $(addprefix $(OUT)/gems/nio4r/, nio4r_ext.o monitor.o selector.o bytebuffer.o)
$(OUT)/gems/nio4r/%.o: $(NIO4R)/ext/nio4r/%.c $(OUT)/ruby/libruby-static.a
	@mkdir -p $(dir $@)
	$(MUSL_GCC) -c $(GEM_CFLAGS) $(NIO4R_DEFS) -I$(NIO4R)/ext/nio4r -I$(NIO4R)/ext/libev $< -o $@

$(OUT)/gems/libgemext.a: $(PUMA_OBJS) $(NIO4R_OBJS)
	rm -f $@
	$(TOOLCHAIN)ar crs $@ $^

# ---- Embedded archive ----
#
# CPIO (newc) used by the ruby PD as a read-only file system. Everything goes under /lib, and the ruby PD
# puts /lib in $LOAD_PATH (with the root / in it, //puma.rb (/ joined with puma.rb) and /puma.rb would be
# treated as different files and the same file would be loaded twice). It contains:
#   - CRuby's standard library (lib/; includes RubyGems and Bundler; unused ones such as prism are excluded)
#   - Ruby-side libraries of extensions (ext/*/lib)
#   - Ruby code of gems (Puma, nio4r, Rack)
#   - rbconfig.rb
#   - /etc/hosts (for resolving localhost; read by musl's getaddrinfo)
ARCHIVE_EXCLUDE := prism prism.rb mkmf.rb syntax_suggest syntax_suggest.rb
ARCHIVE_LIB := $(OUT)/archive-root/lib
$(OUT)/ruby_archive.o: $(OUT)/ruby/libruby-static.a mkarchive.rb Makefile $(BASERUBY_DEP)
	rm -rf $(OUT)/archive-root && mkdir -p $(ARCHIVE_LIB)
	cp -R $(OUT)/ruby-src/lib/. $(ARCHIVE_LIB)/
	cd $(ARCHIVE_LIB) && rm -rf $(ARCHIVE_EXCLUDE) && find . -name '*.gemspec' -delete
	for d in $(addprefix $(OUT)/ruby-src/ext/,$(CRUBY_EXT_LIBS)); do \
		if [ -d $$d/lib ]; then cp -R $$d/lib/. $(ARCHIVE_LIB)/; fi; \
	done
	cp -R $(PUMA)/lib/. $(NIO4R)/lib/. $(RACK)/lib/. $(ARCHIVE_LIB)/
	cp $(OUT)/ruby/rbconfig.rb $(ARCHIVE_LIB)/
	mkdir -p $(OUT)/archive-root/etc
	printf '127.0.0.1\tlocalhost\n' > $(OUT)/archive-root/etc/hosts
	$(BASERUBY) mkarchive.rb $(OUT)/archive-root $(OUT)/ruby_archive.cpio
	printf '.section ._archive_cpio,"aw"\n.globl _cpio_archive, _cpio_archive_end\n_cpio_archive:\n.incbin "%s"\n_cpio_archive_end:\n' \
		"$(abspath $(OUT))/ruby_archive.cpio" > $(OUT)/ruby_archive.S
	$(HOST_CC) -c -o $@ $(OUT)/ruby_archive.S

$(OUT)/.done: $(OUT)/ruby/libruby-static.a $(OUT)/gems/libgemext.a $(OUT)/ruby_archive.o $(NATIVE_DIR)/.done \
	$(MUSL_STAGE)/lib/libc-up.a
	touch $@

clean:
	rm -rf $(OUT)

.PHONY: all clean FORCE
FORCE:
