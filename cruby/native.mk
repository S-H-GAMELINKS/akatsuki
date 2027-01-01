# External C libraries used by CRuby extensions and gem C extensions
#
# Included by cruby/Makefile. Each is built as a static library with the seL4 musl's musl-gcc and
# installed into $(NATIVE) (build/native/stage). Passed to CRuby's configure with --with-opt-dir.
#
#   Library             Used by                      Source
#   zlib 1.3.2          CRuby zlib extension         ../vendor/native/zlib-1.3.2.tar.gz
#   libyaml 0.2.5       CRuby psych extension (YAML) ../vendor/native/yaml-0.2.5.tar.gz
#   OpenSSL 3.5.10      CRuby openssl extension      ../vendor/native/openssl-3.5.10.tar.gz
#   libxml2 2.13.9      nokogiri                    bundled in the nokogiri gem (ports/archives)
#   libxslt 1.1.43      nokogiri                    same as above
#   libpq (PostgreSQL 19.0) pg (PostgreSQL)          ../vendor/native/postgresql-19.0.tar.bz2
#   MariaDB Connector/C 3.4.12  mysql2 (MySQL, MariaDB) ../vendor/native/mariadb-connector-c-3.4.12-src.tar.gz
#   libidn 1.44         idn-ruby (Mastodon; internationalised domain names)  ../vendor/native/libidn-1.44.tar.gz
#   mimalloc 3.6.1      Ruby PD malloc (instead of musl's oldmalloc; not used)  ../vendor/native/mimalloc-3.6.1.tar.gz
#   jemalloc 5.3.0      Ruby PD malloc (instead of musl's oldmalloc)  ../vendor/native/jemalloc-5.3.0.tar.bz2
#   libc++, libc++abi (LLVM 19.1.7)  gem C++ extensions (2026-12-28)  ../vendor/native/llvm-project-19.1.7.src.tar.xz
#   ICU 77.1            charlock_holmes (2026-12-28)  ../vendor/native/icu4c-77_1-src.tgz
#   libvips 8.19.0 and dependencies (glib 2.88.4, libffi 3.8.3, PCRE2 10.50, expat 2.11.0, libjpeg-turbo 3.2.2, libpng 1.6.59,
#                       libwebp 1.6.0, libexif 0.6.26)  ruby-vips (2026-12-28)  ../vendor/native
#
# Unmodified Rails loads all of these during boot (psych: rails/application.rb,
# openssl: active_support/key_generator.rb, zlib: action_view's asset_url_helper.rb,
# nokogiri: rails-html-sanitizer via load_defaults). libpq and MariaDB Connector/C go into the C extension of pg or
# mysql2 only when the app's Gemfile has that gem (lib/akatsuki/recipes.rb; trilogy needs no external library).
#
# Requirements (present in the builder image; install them when building in the seL4 build container): perl (OpenSSL's
# Configure), xz and patch (libxml2 and libxslt), bison and flex (PostgreSQL's configure), cmake (MariaDB Connector/C)

NATIVE_DIR := $(abspath $(OUT))/native
NATIVE := $(NATIVE_DIR)/stage
NATIVE_SRC := $(VENDOR)/native
NATIVE_CFLAGS := $(ARCH_CFLAGS) -O2
# Keep configure from picking up host libraries (pkg-config)
NATIVE_ENV := PKG_CONFIG=false PKG_CONFIG_PATH= PKG_CONFIG_LIBDIR=
# Programs linked with the seL4 musl do not run on the host, so configure as a cross build
NATIVE_HOST := --host=x86_64-linux-musl --build=x86_64-pc-linux-gnu

ZLIB_TARBALL := $(NATIVE_SRC)/zlib-1.3.2.tar.gz
ZLIB_SHA256 := $(call vendor_sha256,$(ZLIB_TARBALL))
YAML_TARBALL := $(NATIVE_SRC)/yaml-0.2.5.tar.gz
YAML_SHA256 := $(call vendor_sha256,$(YAML_TARBALL))
OPENSSL_TARBALL := $(NATIVE_SRC)/openssl-3.5.10.tar.gz
OPENSSL_SHA256 := $(call vendor_sha256,$(OPENSSL_TARBALL))
# https://ftp.postgresql.org/pub/source/v19.0/postgresql-19.0.tar.bz2 (verified against .sha256)
POSTGRESQL_TARBALL := $(NATIVE_SRC)/postgresql-19.0.tar.bz2
POSTGRESQL_SHA256 := $(call vendor_sha256,$(POSTGRESQL_TARBALL))
# https://archive.mariadb.org/connector-c-3.4.12/mariadb-connector-c-3.4.12-src.tar.gz (verified against sha256sums.txt)
MARIADB_TARBALL := $(NATIVE_SRC)/mariadb-connector-c-3.4.12-src.tar.gz
MARIADB_SHA256 := $(call vendor_sha256,$(MARIADB_TARBALL))
# https://ftp.gnu.org/gnu/libidn/libidn-1.44.tar.gz (SHA-512 verified against the APKBUILD in Alpine Linux aports)
LIBIDN_TARBALL := $(NATIVE_SRC)/libidn-1.44.tar.gz
LIBIDN_SHA256 := $(call vendor_sha256,$(LIBIDN_TARBALL))
# https://github.com/microsoft/mimalloc/archive/v3.6.1.tar.gz (SHA-512 verified against vcpkg's ports/mimalloc/portfile.cmake)
MIMALLOC_TARBALL := $(NATIVE_SRC)/mimalloc-3.6.1.tar.gz
MIMALLOC_SHA256 := $(call vendor_sha256,$(MIMALLOC_TARBALL))
# https://github.com/jemalloc/jemalloc/releases/download/5.3.0/jemalloc-5.3.0.tar.bz2
JEMALLOC_TARBALL := $(NATIVE_SRC)/jemalloc-5.3.0.tar.bz2
JEMALLOC_SHA256 := $(call vendor_sha256,$(JEMALLOC_TARBALL))

NATIVE_LIBS := $(NATIVE)/lib/libz.a $(NATIVE)/lib/libyaml.a $(NATIVE)/lib/libssl.a $(NATIVE)/lib/libcrypto.a \
	$(NATIVE)/lib/libxslt.a $(NATIVE)/lib/libexslt.a $(NATIVE)/lib/libxml2.a

native: $(NATIVE_DIR)/.done

# $(call unpack,<tarball>,<sha256>,<destination>)
define unpack
	echo "$(2)  $(1)" | sha256sum -c -
	rm -rf $(3) && mkdir -p $(3)
	tar xf $(1) -C $(3) --strip-components=1
endef

# ---- zlib ----
$(NATIVE_DIR)/.zlib: $(ZLIB_TARBALL) $(MUSL_DIR)/.built
	$(call unpack,$(ZLIB_TARBALL),$(ZLIB_SHA256),$(NATIVE_DIR)/zlib)
	cd $(NATIVE_DIR)/zlib && $(NATIVE_ENV) CC=$(MUSL_GCC) CFLAGS="$(NATIVE_CFLAGS)" ./configure --static --prefix=$(NATIVE)
	$(MAKE) -C $(NATIVE_DIR)/zlib -j$(JOBS) libz.a
	$(MAKE) -C $(NATIVE_DIR)/zlib install
	touch $@

# ---- libyaml ----
$(NATIVE_DIR)/.yaml: $(YAML_TARBALL) $(MUSL_DIR)/.built
	$(call unpack,$(YAML_TARBALL),$(YAML_SHA256),$(NATIVE_DIR)/yaml)
	cd $(NATIVE_DIR)/yaml && $(NATIVE_ENV) ./configure $(NATIVE_HOST) --prefix=$(NATIVE) --disable-shared --enable-static \
		CC=$(MUSL_GCC) CFLAGS="$(NATIVE_CFLAGS)"
	$(MAKE) -C $(NATIVE_DIR)/yaml/src -j$(JOBS)
	$(MAKE) -C $(NATIVE_DIR)/yaml/src install
	$(MAKE) -C $(NATIVE_DIR)/yaml/include install
	touch $@

# ---- OpenSSL ----
#
# Build only static libraries. Features unusable in a seL4 PD (dynamic loading, engines, async using makecontext,
# password input from a terminal) are removed. CPU features (AES-NI etc.) are detected at run time with cpuid, so
# the assembly implementations are used as is. The random seed comes from getrandom (vsyscall.c).
# The secure heap (memory protected with mmap and mlock) is also removed (because it uses Linux kernel headers).
OPENSSL_OPTS := linux-x86_64 no-shared no-module no-dso no-engine no-async no-ui-console no-secure-memory \
	no-tests no-docs no-apps
$(NATIVE_DIR)/.openssl: $(OPENSSL_TARBALL) $(MUSL_DIR)/.built
	$(call unpack,$(OPENSSL_TARBALL),$(OPENSSL_SHA256),$(NATIVE_DIR)/openssl)
	cd $(NATIVE_DIR)/openssl && $(NATIVE_ENV) ./Configure $(OPENSSL_OPTS) \
		--prefix=$(NATIVE) --libdir=lib --openssldir=/etc/ssl \
		CC=$(MUSL_GCC) CFLAGS="$(NATIVE_CFLAGS)"
	$(MAKE) -C $(NATIVE_DIR)/openssl -j$(JOBS) build_libs
	$(MAKE) -C $(NATIVE_DIR)/openssl install_dev
	touch $@

# ---- libxml2 and libxslt (nokogiri) ----
#
# Uses the sources and patches bundled in the nokogiri gem (the ruby platform one) and configures with the same options
# as nokogiri's extconf.rb (--without-python --without-readline --with-c14n --with-debug --with-threads).
# In addition, unused compression (zlib, lzma) and loading over the network (HTTP) are removed.
NOKOGIRI_VERSION := 1.19.7
NOKOGIRI_GEM := $(VENDOR)/gems/rails/nokogiri-$(NOKOGIRI_VERSION).gem
# SHA256SUMS was made from CHECKSUMS in integration/apps/hello-rails/app/Gemfile.lock
NOKOGIRI_SHA256 := $(shell awk '$$2 == "nokogiri-$(NOKOGIRI_VERSION).gem" { print $$1 }' $(VENDOR)/gems/rails/SHA256SUMS)
NOKOGIRI := $(abspath $(OUT))/gemsrc/nokogiri-$(NOKOGIRI_VERSION)

$(NOKOGIRI)/.extracted: $(NOKOGIRI_GEM)
	echo "$(NOKOGIRI_SHA256)  $(NOKOGIRI_GEM)" | sha256sum -c -
	rm -rf $(NOKOGIRI) && mkdir -p $(NOKOGIRI)
	tar xOf $(NOKOGIRI_GEM) data.tar.gz | tar xz -C $(NOKOGIRI)
	touch $@

$(NATIVE_DIR)/.libxml2: $(NOKOGIRI)/.extracted $(MUSL_DIR)/.built
	rm -rf $(NATIVE_DIR)/libxml2 && mkdir -p $(NATIVE_DIR)/libxml2
	tar xJf $(NOKOGIRI)/ports/archives/libxml2-2.13.9.tar.xz -C $(NATIVE_DIR)/libxml2 --strip-components=1
	for p in $(NOKOGIRI)/patches/libxml2/*.patch; do patch -d $(NATIVE_DIR)/libxml2 -p1 -s < $$p || exit 1; done
	cd $(NATIVE_DIR)/libxml2 && $(NATIVE_ENV) ./configure $(NATIVE_HOST) --prefix=$(NATIVE) --disable-shared --enable-static \
		--disable-dependency-tracking --without-python --without-readline --with-c14n --with-debug --with-threads \
		--without-zlib --without-lzma --without-http \
		CC=$(MUSL_GCC) CFLAGS="$(NATIVE_CFLAGS) -U_FORTIFY_SOURCE -g0"
	$(MAKE) -C $(NATIVE_DIR)/libxml2 -j$(JOBS) libxml2.la
	$(MAKE) -C $(NATIVE_DIR)/libxml2 install-libLTLIBRARIES install-data install-binSCRIPTS
	touch $@

$(NATIVE_DIR)/.libxslt: $(NATIVE_DIR)/.libxml2
	rm -rf $(NATIVE_DIR)/libxslt && mkdir -p $(NATIVE_DIR)/libxslt
	tar xJf $(NOKOGIRI)/ports/archives/libxslt-1.1.43.tar.xz -C $(NATIVE_DIR)/libxslt --strip-components=1
	for p in $(NOKOGIRI)/patches/libxslt/*.patch; do patch -d $(NATIVE_DIR)/libxslt -p1 -s < $$p || exit 1; done
	cd $(NATIVE_DIR)/libxslt && $(NATIVE_ENV) ./configure $(NATIVE_HOST) --prefix=$(NATIVE) --disable-shared --enable-static \
		--disable-dependency-tracking --without-python --without-crypto --with-debug \
		--with-libxml-prefix=$(NATIVE) \
		CC=$(MUSL_GCC) CFLAGS="$(NATIVE_CFLAGS) -U_FORTIFY_SOURCE -g0"
	$(MAKE) -C $(NATIVE_DIR)/libxslt/libxslt -j$(JOBS)
	$(MAKE) -C $(NATIVE_DIR)/libxslt/libexslt -j$(JOBS)
	$(MAKE) -C $(NATIVE_DIR)/libxslt/libxslt install
	$(MAKE) -C $(NATIVE_DIR)/libxslt/libexslt install
	touch $@

# ---- libpq (PostgreSQL client; the pg gem) ----
#
# Builds only libpq's static library from the PostgreSQL sources (no server). TLS is OpenSSL (above).
# Unused features (readline, ICU, compression, GSSAPI, libcurl for OAuth, NUMA, io_uring) are removed.
# libpq uses src/common and src/port (libpgcommon_shlib, libpgport_shlib), so they are combined into one libpq.a
# (it goes whole into pg's C extension, with only the init function visible from outside; link in gemext.rb).
# Headers: libpq-fe.h etc. (pg's extconf.rb also looks for libpq/libpq-fs.h and pg_config_manual.h)
POSTGRESQL_OPTS := --without-readline --without-icu --without-zlib --without-zstd --without-lz4 --with-openssl \
	--without-gssapi --without-libcurl --without-libnuma --without-liburing
$(NATIVE_DIR)/.libpq: $(POSTGRESQL_TARBALL) $(NATIVE_DIR)/.openssl
	$(call unpack,$(POSTGRESQL_TARBALL),$(POSTGRESQL_SHA256),$(NATIVE_DIR)/postgresql)
	cd $(NATIVE_DIR)/postgresql && $(NATIVE_ENV) ./configure $(NATIVE_HOST) --prefix=$(NATIVE) $(POSTGRESQL_OPTS) \
		CC=$(MUSL_GCC) CFLAGS="$(NATIVE_CFLAGS)" CPPFLAGS="-I$(NATIVE)/include" LDFLAGS="-L$(NATIVE)/lib"
	$(MAKE) -C $(NATIVE_DIR)/postgresql/src/backend generated-headers
	$(MAKE) -C $(NATIVE_DIR)/postgresql/src/include install
	# In parallel, another job may compile a header that is still being generated (src/port/pg_config_paths.h), so
	# build it first, then build libpq sequentially (it is small, so it does not take long)
	$(MAKE) -C $(NATIVE_DIR)/postgresql/src/port -j1 pg_config_paths.h
	$(MAKE) -C $(NATIVE_DIR)/postgresql/src/interfaces/libpq -j1 all-static-lib
	cd $(NATIVE_DIR)/postgresql && printf 'create %s\naddlib %s\naddlib %s\naddlib %s\nsave\nend\n' \
		$(NATIVE)/lib/libpq.a src/interfaces/libpq/libpq.a src/common/libpgcommon_shlib.a src/port/libpgport_shlib.a | ar -M
	cp $(NATIVE_DIR)/postgresql/src/interfaces/libpq/libpq-fe.h \
		$(NATIVE_DIR)/postgresql/src/interfaces/libpq/libpq-events.h $(NATIVE)/include/
	touch $@

# ---- MariaDB Connector/C (MySQL and MariaDB client; the mysql2 gem) ----
#
# Build only static libraries. Authentication plugins cannot be loaded dynamically, so they are built in statically
# (MySQL 8's default caching_sha2_password, sha256_password, MariaDB's ed25519 and parsec, mysql_clear_password).
# Kerberos (GSSAPI), dialog (terminal input) and remote_io (libcurl) are removed. TLS is OpenSSL, compression is zlib
# (above). mysql2's extconf.rb looks for libmysqlclient, so it is installed under that name
# ($(NATIVE)/lib/mariadb/libmysqlclient.a)
MARIADB_OPTS := -DCMAKE_SYSTEM_NAME=Linux -DCMAKE_BUILD_TYPE=Release -DCMAKE_C_COMPILER=$(MUSL_GCC) \
	-DCMAKE_C_FLAGS="$(NATIVE_CFLAGS)" -DCMAKE_INSTALL_PREFIX=$(NATIVE) \
	-DWITH_SSL=OPENSSL -DOPENSSL_ROOT_DIR=$(NATIVE) -DOPENSSL_USE_STATIC_LIBS=ON \
	-DWITH_EXTERNAL_ZLIB=ON -DZLIB_INCLUDE_DIR=$(NATIVE)/include -DZLIB_LIBRARY=$(NATIVE)/lib/libz.a \
	-DWITH_UNIT_TESTS=OFF -DWITH_CURL=OFF \
	-DCLIENT_PLUGIN_DIALOG=OFF -DCLIENT_PLUGIN_AUTH_GSSAPI_CLIENT=OFF -DCLIENT_PLUGIN_REMOTE_IO=OFF \
	-DCLIENT_PLUGIN_CACHING_SHA2_PASSWORD=STATIC -DCLIENT_PLUGIN_SHA256_PASSWORD=STATIC \
	-DCLIENT_PLUGIN_MYSQL_CLEAR_PASSWORD=STATIC -DCLIENT_PLUGIN_CLIENT_ED25519=STATIC -DCLIENT_PLUGIN_PARSEC=STATIC
$(NATIVE_DIR)/.mariadb: $(MARIADB_TARBALL) $(NATIVE_DIR)/.openssl $(NATIVE_DIR)/.zlib
	$(call unpack,$(MARIADB_TARBALL),$(MARIADB_SHA256),$(NATIVE_DIR)/mariadb)
	rm -rf $(NATIVE_DIR)/mariadb-build && mkdir -p $(NATIVE_DIR)/mariadb-build
	cd $(NATIVE_DIR)/mariadb-build && $(NATIVE_ENV) cmake $(NATIVE_DIR)/mariadb $(MARIADB_OPTS)
	$(MAKE) -C $(NATIVE_DIR)/mariadb-build -j$(JOBS) mariadbclient
	# Install only the headers (a full install also tries to install the shared libraries we did not build)
	cd $(NATIVE_DIR)/mariadb-build && cmake --install include
	mkdir -p $(NATIVE)/lib/mariadb
	cp $(NATIVE_DIR)/mariadb-build/libmariadb/libmariadbclient.a $(NATIVE)/lib/mariadb/libmysqlclient.a
	test -f $(NATIVE)/include/mariadb/mysql.h
	touch $@

# ---- libidn (the idn-ruby gem; Mastodon uses it to convert domain names) ----
#
# Build only the library (no idn command, docs, or Java and C# bindings). Character conversion uses musl's iconv.
# idn-ruby goes whole into the C extension (libs in lib/akatsuki/recipes.rb)
LIBIDN_OPTS := --disable-shared --enable-static --disable-doc --disable-nls --disable-valgrind-tests \
	--disable-java --disable-csharp --without-libiconv-prefix --without-libintl-prefix
$(NATIVE_DIR)/.libidn: $(LIBIDN_TARBALL) $(MUSL_DIR)/.built
	$(call unpack,$(LIBIDN_TARBALL),$(LIBIDN_SHA256),$(NATIVE_DIR)/libidn)
	cd $(NATIVE_DIR)/libidn && $(NATIVE_ENV) ./configure $(NATIVE_HOST) --prefix=$(NATIVE) $(LIBIDN_OPTS) \
		CC=$(MUSL_GCC) CFLAGS="$(NATIVE_CFLAGS)"
	# The header lib generates (idn-int.h) is made from lib/gl's stdint.h, so build lib/gl first
	$(MAKE) -C $(NATIVE_DIR)/libidn/lib/gl -j$(JOBS)
	$(MAKE) -C $(NATIVE_DIR)/libidn/lib -j$(JOBS)
	$(MAKE) -C $(NATIVE_DIR)/libidn/lib install
	test -f $(NATIVE)/lib/libidn.a && test -f $(NATIVE)/include/idna.h
	touch $@

# ---- mimalloc (Ruby PD malloc) ----
#
# musl's oldmalloc is slow (in microbenchmarks, strings, JSON and hashes were 1.5-2.3x slower than with glibc). mimalloc is built as
# one object (src/static.c) and replaces malloc, free, realloc, calloc, posix_memalign, malloc_usable_size, etc.
# (MI_MALLOC_OVERRIDE). runtime.mk places it before libc.a when linking the Ruby PD. Allocations inside musl (locale,
# atexit, etc.) use __libc_malloc and stay on musl's oldmalloc (musl 1.2's malloc replacement mechanism).
# Akatsuki's mmap uses real memory (heap pages) even for reservations (PROT_NONE), so the reservation unit is set to 32MiB
# (default 1GiB), and reservations are made usable immediately (arena_eager_commit)
MIMALLOC_CFLAGS := $(NATIVE_CFLAGS) -O3 -DNDEBUG -DMI_MALLOC_OVERRIDE=1 -DMI_LIBC_MUSL=1 -fno-builtin-malloc \
	-DMI_DEFAULT_ARENA_RESERVE='(32L*1024L)' -DMI_DEFAULT_ARENA_EAGER_COMMIT=1 -DMI_DEFAULT_ALLOW_THP=0
$(NATIVE_DIR)/.mimalloc: $(MIMALLOC_TARBALL) $(MUSL_DIR)/.built
	$(call unpack,$(MIMALLOC_TARBALL),$(MIMALLOC_SHA256),$(NATIVE_DIR)/mimalloc)
	mkdir -p $(NATIVE)/lib
	$(MUSL_GCC) -c $(MIMALLOC_CFLAGS) -I$(NATIVE_DIR)/mimalloc/include $(NATIVE_DIR)/mimalloc/src/static.c \
		-o $(NATIVE)/lib/mimalloc.o
	touch $@

# ---- jemalloc (Ruby PD malloc) ----
#
# musl's oldmalloc is slow (2026-12-25, Mastodon benchmark: about 6.6% of the public timeline time was in malloc
# functions. Docker's Mastodon image uses jemalloc, which was 4-10% faster than glibc's malloc). runtime.mk places
# libjemalloc.a before libc.a when linking the Ruby PD, replacing malloc, free, realloc, calloc, posix_memalign,
# malloc_usable_size, etc. (no name prefix). Allocations inside musl (locale, atexit, etc.) use __libc_malloc and stay
# on oldmalloc.
# Settings for Akatsuki:
#   - Assume overcommit (patch pages.c). Akatsuki has no /proc/sys/vm/overcommit_memory, and when it cannot read it
#     jemalloc reserves with PROT_NONE and remaps with mmap(MAP_FIXED) on use. Akatsuki's mmap refuses MAP_FIXED,
#     and reservations are usable as is (mem.c)
#   - Do not return unused pages to the OS (dirty_decay_ms and muzzy_decay_ms are -1). Akatsuki's madvise does nothing,
#     and returning them does not shrink the heap
#   - Split large free extents for small allocations too (lg_extent_max_active_fit is 32; the default 6 does not use
#     free extents larger than 64x the request). With the default, unreturned free extents (8-50MB chunks) stayed unused
#     and new allocations kept growing (2026-12-25, microbenchmark: 433MB allocated for 76MB in use exhausted the
#     heap; with 32 it was 148MB)
#   - Do not reserve virtual addresses ahead (retain:false; 2026-12-26). With the default retain:true, it mmaps growing
#     chunks (8, 10, ..., 48, 56MiB) at once and uses the excess for later allocations. Akatsuki's heap hands out
#     contiguous ranges (mem.c), so when free space fragments, large chunks cannot be allocated (Mastodon benchmark:
#     with heap 640MiB, 56MiB could not be allocated despite 155MiB free, and it restarted as out of memory). With
#     retain:false it allocates per extent as needed, with the same amount and speed
#   - One arena (single core; two arenas make Mastodon's /about 4-8% faster but add about 60MiB of heap),
#     no background thread
#   - Keep the per-thread cache (tcache) at its default. tcache:false removes setup on each thread creation and
#     return on exit, and a TCP connect microbenchmark went from 7.86 to 6.22 ms, but Mastodon under Puma got 2-8%
#     slower (2026-12-25; an in-process benchmark measured with one thread was faster instead)
#   - Do not add cache padding (one page) to large allocations (--disable-cache-oblivious; 2026-12-26). CRuby's GC pages
#     (64KiB aligned to 64KiB) became 68KiB allocations, which are not multiples of 64KiB, so Akatsuki's mmap did not
#     align them, and jemalloc reallocated larger and returned the excess before and after. The heap fragmented.
#     Akatsuki's mmap hands out allocations of multiples of 64KiB from 64KiB boundaries (run_align in runtime/ruby/mem.c)
#   - No debug info (acacia reads the whole debug info of the ruby PD's ELF)
JEMALLOC_OPTS := --disable-shared --enable-static --disable-cxx --disable-stats --disable-prof --disable-libdl \
	--disable-lazy-lock --disable-fill --disable-utrace --disable-xmalloc --disable-zone-allocator --disable-cache-oblivious \
	--with-lg-page=12 --with-lg-hugepage=21 --with-lg-vaddr=48 --with-jemalloc-prefix= \
	--with-malloc-conf="narenas:1,background_thread:false,retain:false,dirty_decay_ms:-1,muzzy_decay_ms:-1,lg_extent_max_active_fit:32,abort_conf:true"
$(NATIVE_DIR)/.jemalloc: $(JEMALLOC_TARBALL) $(MUSL_DIR)/.built
	$(call unpack,$(JEMALLOC_TARBALL),$(JEMALLOC_SHA256),$(NATIVE_DIR)/jemalloc)
	test "$$(grep -c 'os_overcommits = os_overcommits_proc();' $(NATIVE_DIR)/jemalloc/src/pages.c)" = 1
	sed -i 's|os_overcommits = os_overcommits_proc();|os_overcommits = true; /* Akatsuki */|' \
		$(NATIVE_DIR)/jemalloc/src/pages.c
	cd $(NATIVE_DIR)/jemalloc && $(NATIVE_ENV) ./configure $(NATIVE_HOST) --prefix=$(NATIVE) $(JEMALLOC_OPTS) \
		CC=$(MUSL_GCC) CFLAGS="$(ARCH_CFLAGS)"
	$(MAKE) -C $(NATIVE_DIR)/jemalloc -j$(JOBS) build_lib_static EXTRA_CFLAGS=-g0
	mkdir -p $(NATIVE)/lib
	cp $(NATIVE_DIR)/jemalloc/lib/libjemalloc.a $(NATIVE)/lib/libjemalloc.a
	touch $@

# ---- libc++ and libc++abi (gem C++ extensions; 2026-12-28) ----
# Building GCC's libstdc++ for musl requires building a whole GCC cross compiler. LLVM's libc++ can be built for the
# seL4 musl headers with only the builder's clang (Debian's clang 19.1.7; versions matched) and cmake:
#   - Static libraries only (libc++.a and libc++abi.a). clang gets --target=x86_64-linux-musl and the musl headers
#     (same as ruby PD files in runtime.mk. CMake checks only compile; musl programs do not run on the host)
#   - Exception unwinding uses gcc's libgcc_eh, already linked into the ruby PD (LLVM's libunwind is not built; linking
#     both makes _Unwind_* clash). For unwind tables, musl-extra/_dl_find_object.c returns the ruby PD's .eh_frame_hdr
#   - std::atomic wait and notify (src/atomic.cpp) use futex. libcxx-include/ is passed instead of kernel headers
#   - musl has no __cxa_thread_atexit_impl, so libc++abi's own (thread_local destructors) is used
# gem C++ sources are compiled with $(NATIVE)/bin/akatsuki-c++ (a wrapper around clang++ with libc++ and musl headers)
# (lib/akatsuki/gemext.rb sets it as mkmf's CXX)
LLVM_TARBALL := $(NATIVE_SRC)/llvm-project-19.1.7.src.tar.xz
LLVM_SHA256 := $(call vendor_sha256,$(LLVM_TARBALL))
CLANG_CC ?= $(firstword $(foreach n,clang-19 clang,$(shell command -v $(n) 2> /dev/null)))
CLANG_CXX ?= $(firstword $(foreach n,clang++-19 clang++,$(shell command -v $(n) 2> /dev/null)))
LIBCXX := $(NATIVE)/libcxx
# See only clang's built-in headers (stddef.h, unwind.h, etc.) and musl headers (not the host glibc headers)
LIBCXX_C_INCLUDES = -nostdinc -isystem $(MUSL_STAGE)/include -isystem $(shell $(CLANG_CC) -print-resource-dir)/include
LIBCXX_CFLAGS = --target=x86_64-linux-musl $(ARCH_CFLAGS) -O2 $(LIBCXX_C_INCLUDES)
$(NATIVE_DIR)/.libcxx: $(LLVM_TARBALL) $(MUSL_DIR)/.built libcxx-include/linux/futex.h
	echo "$(LLVM_SHA256)  $(LLVM_TARBALL)" | sha256sum -c -
	test -n "$(CLANG_CC)" && test -n "$(CLANG_CXX)"
	rm -rf $(NATIVE_DIR)/llvm $(NATIVE_DIR)/llvm-build && mkdir -p $(NATIVE_DIR)/llvm
	tar xJf $(LLVM_TARBALL) -C $(NATIVE_DIR)/llvm --strip-components=1 \
		llvm-project-19.1.7.src/runtimes llvm-project-19.1.7.src/libcxx llvm-project-19.1.7.src/libcxxabi \
		llvm-project-19.1.7.src/libunwind/include llvm-project-19.1.7.src/cmake llvm-project-19.1.7.src/llvm/cmake \
		llvm-project-19.1.7.src/llvm/utils/llvm-lit llvm-project-19.1.7.src/third-party
	cmake -S $(NATIVE_DIR)/llvm/runtimes -B $(NATIVE_DIR)/llvm-build -G "Unix Makefiles" \
		-DLLVM_ENABLE_RUNTIMES="libcxx;libcxxabi" \
		-DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=$(LIBCXX) \
		-DCMAKE_C_COMPILER=$(CLANG_CC) -DCMAKE_CXX_COMPILER=$(CLANG_CXX) \
		-DCMAKE_C_FLAGS="$(LIBCXX_CFLAGS)" -DCMAKE_CXX_FLAGS="$(LIBCXX_CFLAGS) -isystem $(CURDIR)/libcxx-include" \
		-DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY \
		-DLIBCXX_HAS_MUSL_LIBC=ON -DLIBCXX_ENABLE_SHARED=OFF -DLIBCXX_ENABLE_STATIC=ON \
		-DLIBCXX_CXX_ABI=libcxxabi -DLIBCXX_USE_COMPILER_RT=OFF -DLIBCXX_HAS_ATOMIC_LIB=OFF \
		-DLIBCXX_INCLUDE_TESTS=OFF -DLIBCXX_INCLUDE_BENCHMARKS=OFF -DLIBCXX_INCLUDE_DOCS=OFF \
		-DLIBCXX_ENABLE_STATIC_ABI_LIBRARY=OFF \
		-DLIBCXXABI_ENABLE_SHARED=OFF -DLIBCXXABI_ENABLE_STATIC=ON -DLIBCXXABI_USE_LLVM_UNWINDER=OFF \
		-DLIBCXXABI_USE_COMPILER_RT=OFF -DLIBCXXABI_HAS_CXA_THREAD_ATEXIT_IMPL=OFF -DLIBCXXABI_INCLUDE_TESTS=OFF \
		> $(NATIVE_DIR)/libcxx-cmake.log 2>&1 || { tail -40 $(NATIVE_DIR)/libcxx-cmake.log; false; }
	$(MAKE) -C $(NATIVE_DIR)/llvm-build -j$(JOBS) install-cxx install-cxxabi
	test -f $(LIBCXX)/lib/libc++.a && test -f $(LIBCXX)/lib/libc++abi.a && test -f $(LIBCXX)/include/c++/v1/__config_site
	mkdir -p $(NATIVE)/bin
	printf '%s\n' '#!/bin/sh' \
		'# Compiler for gem C++ sources (generated by cruby/native.mk). Uses libc++ and the seL4 musl headers' \
		'# libc++ headers are searched before C headers (<cmath> etc. wrap musl <math.h>)' \
		'exec $(CLANG_CXX) --target=x86_64-linux-musl $(ARCH_CFLAGS) -nostdinc++ -isystem $(LIBCXX)/include/c++/v1 $(LIBCXX_C_INCLUDES) "$$@"' \
		> $(NATIVE)/bin/akatsuki-c++
	chmod +x $(NATIVE)/bin/akatsuki-c++
	# Compiler for gem C sources (CC in lib/akatsuki/gemext.rb). Normally musl-gcc. When extconf.rb passes -x c++ to
	# the C compiler to check C++ headers (charlock_holmes), it forwards to akatsuki-c++ (musl-gcc's g++
	# headers target glibc)
	printf '%s\n' '#!/bin/sh' \
		'# Compiler for gem C sources (generated by cruby/native.mk). Forwards to akatsuki-c++ for -x c++' \
		'prev=' 'for a in "$$@"; do' '  if [ "$$prev" = -x ] && [ "$$a" = c++ ]; then exec $(NATIVE)/bin/akatsuki-c++ "$$@"; fi' \
		'  prev=$$a' 'done' 'exec $(MUSL_GCC) "$$@"' > $(NATIVE)/bin/akatsuki-cc
	chmod +x $(NATIVE)/bin/akatsuki-cc
	rm -rf $(NATIVE_DIR)/llvm $(NATIVE_DIR)/llvm-build
	touch $@

# ---- ICU (charlock_holmes; 2026-12-28) ----
# ICU cross build procedure (--with-cross-build): first build for the host (tools that make the data), then use those
# tools to build for the Ruby PD.
#   - Static libraries only (libicuuc.a, libicui18n.a, libicuio.a). Data goes into libicudata.a
#     (--with-data-packaging=static; about 30MiB. Akatsuki has a way to open data from files, but static linking needs
#     nothing)
#   - C uses musl-gcc, C++ uses akatsuki-c++ (libc++). configure checks the compilers by linking, so flags for linking
#     with musl startup files and libc++ are passed (the resulting programs are not run on the host)
#   - There is no dlopen, so data and plugins are not opened dynamically (--disable-dyload)
ICU_TARBALL := $(NATIVE_SRC)/icu4c-77_1-src.tgz
ICU_SHA256 := $(call vendor_sha256,$(ICU_TARBALL))
ICU_TARGET_LDFLAGS = -static -nostdlib -L$(MUSL_STAGE)/lib -L$(LIBCXX)/lib $(MUSL_STAGE)/lib/crt1.o $(MUSL_STAGE)/lib/crti.o
ICU_TARGET_LIBS = -lc++ -lc++abi -lc $(shell gcc -print-libgcc-file-name) $(shell gcc -print-file-name=libgcc_eh.a) \
	$(MUSL_STAGE)/lib/crtn.o
$(NATIVE_DIR)/.icu: $(ICU_TARBALL) $(MUSL_DIR)/.built $(NATIVE_DIR)/.libcxx
	echo "$(ICU_SHA256)  $(ICU_TARBALL)" | sha256sum -c -
	rm -rf $(NATIVE_DIR)/icu-host $(NATIVE_DIR)/icu && mkdir -p $(NATIVE_DIR)/icu-host $(NATIVE_DIR)/icu
	tar xzf $(ICU_TARBALL) -C $(NATIVE_DIR)/icu-host --strip-components=1
	tar xzf $(ICU_TARBALL) -C $(NATIVE_DIR)/icu --strip-components=1
	cd $(NATIVE_DIR)/icu-host/source && $(NATIVE_ENV) CC=gcc CXX=g++ ./runConfigureICU Linux --disable-shared --enable-static \
		--disable-tests --disable-samples > ../configure.log 2>&1 || { tail -30 ../configure.log; false; }
	$(MAKE) -C $(NATIVE_DIR)/icu-host/source -j$(JOBS) > $(NATIVE_DIR)/icu-host/make.log 2>&1 || \
		{ tail -30 $(NATIVE_DIR)/icu-host/make.log; false; }
	cd $(NATIVE_DIR)/icu/source && $(NATIVE_ENV) CC=$(MUSL_GCC) CXX=$(NATIVE)/bin/akatsuki-c++ \
		CFLAGS="$(NATIVE_CFLAGS)" CXXFLAGS="-O2 -std=c++17" CPPFLAGS="-DU_STATIC_IMPLEMENTATION" \
		LDFLAGS="$(ICU_TARGET_LDFLAGS)" LIBS="$(ICU_TARGET_LIBS)" \
		./configure $(NATIVE_HOST) --prefix=$(NATIVE) --with-cross-build=$(NATIVE_DIR)/icu-host/source \
		--enable-static --disable-shared --with-data-packaging=static --disable-dyload \
		--disable-tests --disable-samples --disable-extras --disable-tools --disable-layoutex \
		> ../configure.log 2>&1 || { tail -40 ../configure.log; false; }
	$(MAKE) -C $(NATIVE_DIR)/icu/source -j$(JOBS) > $(NATIVE_DIR)/icu/make.log 2>&1 || { tail -40 $(NATIVE_DIR)/icu/make.log; false; }
	$(MAKE) -C $(NATIVE_DIR)/icu/source install > $(NATIVE_DIR)/icu/install.log 2>&1 || { tail -30 $(NATIVE_DIR)/icu/install.log; false; }
	test -f $(NATIVE)/lib/libicuuc.a && test -f $(NATIVE)/lib/libicui18n.a && test -f $(NATIVE)/lib/libicudata.a
	rm -rf $(NATIVE_DIR)/icu-host $(NATIVE_DIR)/icu
	touch $@

# ---- libvips and dependencies (ruby-vips; 2026-12-28) ----
# ruby-vips opens libvips and glib via ffi (ffi_lib "vips.so.42"; if glib functions are there too, glib is used from
# there). Here they are built as static libraries, and ruby-vips's ffi_libs in lib/akatsuki/recipes.rb statically links
# them into the ruby PD as a single library vips (runtime/ruby/dl.c looks up the symbol table).
#   - Image formats: only reading and writing JPEG, PNG and WebP, which Mastodon uses, and reading GIF (nsgif in
#     libvips). EXIF (image orientation) is libexif. Other optional dependencies (libheif, lcms2, libtiff, etc.) are not
#     used (--auto-features=disabled)
#   - glib and libvips use meson (cross config meson-cross.ini), the rest cmake or autotools. All static libraries only
#   - libffi is used by glib's gobject (separate from the libffi bundled in the ffi gem; the ffi gem extension's names
#     become local)
#   - PCRE2 JIT is not used (executable memory cannot be obtained from outside the Ruby PD). libjpeg-turbo's SIMD is
#     built with nasm
VIPS_DEPS_CMAKE := -DCMAKE_SYSTEM_NAME=Linux -DCMAKE_SYSTEM_PROCESSOR=x86_64 -DCMAKE_BUILD_TYPE=Release \
	-DCMAKE_C_COMPILER=$(MUSL_GCC) -DCMAKE_C_FLAGS="$(NATIVE_CFLAGS)" -DCMAKE_INSTALL_PREFIX=$(NATIVE) \
	-DCMAKE_INSTALL_LIBDIR=lib -DBUILD_SHARED_LIBS=OFF -DCMAKE_FIND_ROOT_PATH=$(NATIVE) \
	-DCMAKE_FIND_ROOT_PATH_MODE_LIBRARY=ONLY -DCMAKE_FIND_ROOT_PATH_MODE_INCLUDE=ONLY -DCMAKE_FIND_ROOT_PATH_MODE_PACKAGE=ONLY
# meson and pkg-config see only the .pc files in $(NATIVE) (not host libraries)
VIPS_MESON_ENV := PKG_CONFIG=pkg-config PKG_CONFIG_LIBDIR=$(NATIVE)/lib/pkgconfig PKG_CONFIG_PATH=
LIBFFI_TARBALL := $(NATIVE_SRC)/libffi-3.8.3.tar.gz
LIBFFI_SHA256 := $(call vendor_sha256,$(LIBFFI_TARBALL))
PCRE2_TARBALL := $(NATIVE_SRC)/pcre2-10.50.tar.bz2
PCRE2_SHA256 := $(call vendor_sha256,$(PCRE2_TARBALL))
EXPAT_TARBALL := $(NATIVE_SRC)/expat-2.11.0.tar.bz2
EXPAT_SHA256 := $(call vendor_sha256,$(EXPAT_TARBALL))
LIBJPEG_TARBALL := $(NATIVE_SRC)/libjpeg-turbo-3.2.2.tar.gz
LIBJPEG_SHA256 := $(call vendor_sha256,$(LIBJPEG_TARBALL))
LIBPNG_TARBALL := $(NATIVE_SRC)/libpng-1.6.59.tar.xz
LIBPNG_SHA256 := $(call vendor_sha256,$(LIBPNG_TARBALL))
LIBWEBP_TARBALL := $(NATIVE_SRC)/libwebp-1.6.0.tar.gz
LIBWEBP_SHA256 := $(call vendor_sha256,$(LIBWEBP_TARBALL))
LIBEXIF_TARBALL := $(NATIVE_SRC)/libexif-0.6.26.tar.bz2
LIBEXIF_SHA256 := $(call vendor_sha256,$(LIBEXIF_TARBALL))
GLIB_TARBALL := $(NATIVE_SRC)/glib-2.88.4.tar.xz
GLIB_SHA256 := $(call vendor_sha256,$(GLIB_TARBALL))
VIPS_TARBALL := $(NATIVE_SRC)/vips-8.19.0.tar.xz
VIPS_SHA256 := $(call vendor_sha256,$(VIPS_TARBALL))

$(NATIVE_DIR)/.libffi: $(LIBFFI_TARBALL) $(MUSL_DIR)/.built
	$(call unpack,$(LIBFFI_TARBALL),$(LIBFFI_SHA256),$(NATIVE_DIR)/libffi)
	cd $(NATIVE_DIR)/libffi && $(NATIVE_ENV) CC=$(MUSL_GCC) CFLAGS="$(NATIVE_CFLAGS)" ./configure $(NATIVE_HOST) \
		--prefix=$(NATIVE) --libdir=$(NATIVE)/lib --disable-shared --enable-static --disable-docs \
		--disable-exec-static-tramp > configure.log 2>&1 || { tail -30 configure.log; false; }
	$(MAKE) -C $(NATIVE_DIR)/libffi -j$(JOBS) install > $(NATIVE_DIR)/libffi/make.log 2>&1 || { tail -30 $(NATIVE_DIR)/libffi/make.log; false; }
	touch $@

$(NATIVE_DIR)/.pcre2: $(PCRE2_TARBALL) $(MUSL_DIR)/.built
	$(call unpack,$(PCRE2_TARBALL),$(PCRE2_SHA256),$(NATIVE_DIR)/pcre2)
	cmake -S $(NATIVE_DIR)/pcre2 -B $(NATIVE_DIR)/pcre2/build $(VIPS_DEPS_CMAKE) -DPCRE2_BUILD_PCRE2_8=ON \
		-DPCRE2_BUILD_PCRE2_16=OFF -DPCRE2_BUILD_PCRE2_32=OFF -DPCRE2_BUILD_TESTS=OFF -DPCRE2_BUILD_PCRE2GREP=OFF \
		-DPCRE2_SUPPORT_JIT=OFF -DPCRE2_SUPPORT_UNICODE=ON > $(NATIVE_DIR)/pcre2/cmake.log 2>&1 || { tail -30 $(NATIVE_DIR)/pcre2/cmake.log; false; }
	$(MAKE) -C $(NATIVE_DIR)/pcre2/build -j$(JOBS) install > $(NATIVE_DIR)/pcre2/make.log 2>&1 || { tail -30 $(NATIVE_DIR)/pcre2/make.log; false; }
	touch $@

$(NATIVE_DIR)/.expat: $(EXPAT_TARBALL) $(MUSL_DIR)/.built
	$(call unpack,$(EXPAT_TARBALL),$(EXPAT_SHA256),$(NATIVE_DIR)/expat)
	cmake -S $(NATIVE_DIR)/expat -B $(NATIVE_DIR)/expat/build $(VIPS_DEPS_CMAKE) -DEXPAT_SHARED_LIBS=OFF \
		-DEXPAT_BUILD_TOOLS=OFF -DEXPAT_BUILD_EXAMPLES=OFF -DEXPAT_BUILD_TESTS=OFF -DEXPAT_BUILD_DOCS=OFF \
		> $(NATIVE_DIR)/expat/cmake.log 2>&1 || { tail -30 $(NATIVE_DIR)/expat/cmake.log; false; }
	$(MAKE) -C $(NATIVE_DIR)/expat/build -j$(JOBS) install > $(NATIVE_DIR)/expat/make.log 2>&1 || { tail -30 $(NATIVE_DIR)/expat/make.log; false; }
	touch $@

$(NATIVE_DIR)/.libjpeg: $(LIBJPEG_TARBALL) $(MUSL_DIR)/.built
	$(call unpack,$(LIBJPEG_TARBALL),$(LIBJPEG_SHA256),$(NATIVE_DIR)/libjpeg)
	cmake -S $(NATIVE_DIR)/libjpeg -B $(NATIVE_DIR)/libjpeg/build $(VIPS_DEPS_CMAKE) -DENABLE_SHARED=OFF -DENABLE_STATIC=ON \
		-DWITH_TURBOJPEG=OFF -DWITH_TOOLS=OFF -DWITH_TESTS=OFF -DWITH_SIMD=ON -DCMAKE_ASM_NASM_COMPILER=nasm \
		> $(NATIVE_DIR)/libjpeg/cmake.log 2>&1 || { tail -30 $(NATIVE_DIR)/libjpeg/cmake.log; false; }
	$(MAKE) -C $(NATIVE_DIR)/libjpeg/build -j$(JOBS) install > $(NATIVE_DIR)/libjpeg/make.log 2>&1 || { tail -30 $(NATIVE_DIR)/libjpeg/make.log; false; }
	touch $@

$(NATIVE_DIR)/.libpng: $(LIBPNG_TARBALL) $(NATIVE_DIR)/.zlib
	$(call unpack,$(LIBPNG_TARBALL),$(LIBPNG_SHA256),$(NATIVE_DIR)/libpng)
	cmake -S $(NATIVE_DIR)/libpng -B $(NATIVE_DIR)/libpng/build $(VIPS_DEPS_CMAKE) -DPNG_SHARED=OFF -DPNG_STATIC=ON \
		-DPNG_TESTS=OFF -DPNG_TOOLS=OFF -DPNG_FRAMEWORK=OFF -DZLIB_ROOT=$(NATIVE) -DZLIB_USE_STATIC_LIBS=ON \
		> $(NATIVE_DIR)/libpng/cmake.log 2>&1 || { tail -30 $(NATIVE_DIR)/libpng/cmake.log; false; }
	$(MAKE) -C $(NATIVE_DIR)/libpng/build -j$(JOBS) install > $(NATIVE_DIR)/libpng/make.log 2>&1 || { tail -30 $(NATIVE_DIR)/libpng/make.log; false; }
	touch $@

$(NATIVE_DIR)/.libwebp: $(LIBWEBP_TARBALL) $(MUSL_DIR)/.built
	$(call unpack,$(LIBWEBP_TARBALL),$(LIBWEBP_SHA256),$(NATIVE_DIR)/libwebp)
	cmake -S $(NATIVE_DIR)/libwebp -B $(NATIVE_DIR)/libwebp/build $(VIPS_DEPS_CMAKE) -DWEBP_BUILD_ANIM_UTILS=OFF \
		-DWEBP_BUILD_CWEBP=OFF -DWEBP_BUILD_DWEBP=OFF -DWEBP_BUILD_GIF2WEBP=OFF -DWEBP_BUILD_IMG2WEBP=OFF \
		-DWEBP_BUILD_VWEBP=OFF -DWEBP_BUILD_WEBPINFO=OFF -DWEBP_BUILD_WEBPMUX=OFF -DWEBP_BUILD_EXTRAS=OFF \
		> $(NATIVE_DIR)/libwebp/cmake.log 2>&1 || { tail -30 $(NATIVE_DIR)/libwebp/cmake.log; false; }
	$(MAKE) -C $(NATIVE_DIR)/libwebp/build -j$(JOBS) install > $(NATIVE_DIR)/libwebp/make.log 2>&1 || { tail -30 $(NATIVE_DIR)/libwebp/make.log; false; }
	touch $@

$(NATIVE_DIR)/.libexif: $(LIBEXIF_TARBALL) $(MUSL_DIR)/.built
	$(call unpack,$(LIBEXIF_TARBALL),$(LIBEXIF_SHA256),$(NATIVE_DIR)/libexif)
	cd $(NATIVE_DIR)/libexif && $(NATIVE_ENV) CC=$(MUSL_GCC) CFLAGS="$(NATIVE_CFLAGS)" ./configure $(NATIVE_HOST) \
		--prefix=$(NATIVE) --disable-shared --enable-static --disable-docs --disable-nls \
		> configure.log 2>&1 || { tail -30 configure.log; false; }
	$(MAKE) -C $(NATIVE_DIR)/libexif -j$(JOBS) install > $(NATIVE_DIR)/libexif/make.log 2>&1 || { tail -30 $(NATIVE_DIR)/libexif/make.log; false; }
	touch $@

# meson cross config. Items checked by running programs (glib's printf etc.) are given musl's behaviour in properties
$(NATIVE_DIR)/meson-cross.ini: $(MUSL_DIR)/.built
	mkdir -p $(NATIVE_DIR)
	printf '%s\n' "[binaries]" "c = '$(MUSL_GCC)'" "cpp = '$(NATIVE)/bin/akatsuki-c++'" "ar = 'ar'" "strip = 'strip'" \
		"pkg-config = 'pkg-config'" "" "[host_machine]" "system = 'linux'" "cpu_family = 'x86_64'" "cpu = 'x86_64'" \
		"endian = 'little'" "" "[properties]" "needs_exe_wrapper = true" "growing_stack = false" \
		"have_c99_vsnprintf = true" "have_c99_snprintf = true" "have_unix98_printf = true" "va_val_copy = true" \
		"have_proc_self_cmdline = false" "" "[built-in options]" "c_args = ['-march=x86-64', '-mtune=generic']" > $@

$(NATIVE_DIR)/.glib: $(GLIB_TARBALL) $(NATIVE_DIR)/meson-cross.ini $(NATIVE_DIR)/.libffi $(NATIVE_DIR)/.pcre2 $(NATIVE_DIR)/.zlib
	$(call unpack,$(GLIB_TARBALL),$(GLIB_SHA256),$(NATIVE_DIR)/glib)
	cd $(NATIVE_DIR)/glib && $(VIPS_MESON_ENV) meson setup build --cross-file $(NATIVE_DIR)/meson-cross.ini \
		--prefix=$(NATIVE) --libdir=lib --buildtype=release --default-library=static --wrap-mode=nofallback \
		--auto-features=disabled -Dtests=false -Dinstalled_tests=false -Dxattr=false -Ddocumentation=false \
		-Dbsymbolic_functions=false > meson.log 2>&1 || { tail -40 meson.log; false; }
	ninja -C $(NATIVE_DIR)/glib/build -j$(JOBS) install > $(NATIVE_DIR)/glib/ninja.log 2>&1 || { tail -40 $(NATIVE_DIR)/glib/ninja.log; false; }
	touch $@

$(NATIVE_DIR)/.vips: $(VIPS_TARBALL) $(NATIVE_DIR)/.glib $(NATIVE_DIR)/.expat $(NATIVE_DIR)/.libjpeg $(NATIVE_DIR)/.libpng \
		$(NATIVE_DIR)/.libwebp $(NATIVE_DIR)/.libexif $(NATIVE_DIR)/.libcxx
	$(call unpack,$(VIPS_TARBALL),$(VIPS_SHA256),$(NATIVE_DIR)/vips)
	cd $(NATIVE_DIR)/vips && $(VIPS_MESON_ENV) meson setup build --cross-file $(NATIVE_DIR)/meson-cross.ini \
		--prefix=$(NATIVE) --libdir=lib --buildtype=release --default-library=static --wrap-mode=nofallback \
		--auto-features=disabled -Djpeg=enabled -Dpng=enabled -Dwebp=enabled -Dexif=enabled -Dmodules=disabled \
		-Dcplusplus=false -Ddeprecated=false -Dexamples=false > meson.log 2>&1 || { tail -40 meson.log; false; }
	# Build only the libraries and install only the development files (libvips.a, headers, .pc) (the vips command and test
	# programs are not needed. Linking them would also need parts unused in the Ruby PD, such as glib name resolution)
	ninja -C $(NATIVE_DIR)/vips/build -j$(JOBS) libvips/libvips.a > $(NATIVE_DIR)/vips/ninja.log 2>&1 || { tail -40 $(NATIVE_DIR)/vips/ninja.log; false; }
	cd $(NATIVE_DIR)/vips && meson install -C build --no-rebuild --tags devel > install.log 2>&1 || { tail -40 install.log; false; }
	test -f $(NATIVE)/lib/libvips.a && test -f $(NATIVE)/lib/libglib-2.0.a
	rm -rf $(NATIVE_DIR)/libffi $(NATIVE_DIR)/pcre2 $(NATIVE_DIR)/expat $(NATIVE_DIR)/libjpeg $(NATIVE_DIR)/libpng \
		$(NATIVE_DIR)/libwebp $(NATIVE_DIR)/libexif $(NATIVE_DIR)/glib $(NATIVE_DIR)/vips
	touch $@

$(NATIVE_DIR)/.done: $(NATIVE_DIR)/.zlib $(NATIVE_DIR)/.yaml $(NATIVE_DIR)/.openssl $(NATIVE_DIR)/.libxslt \
	$(NATIVE_DIR)/.libpq $(NATIVE_DIR)/.mariadb $(NATIVE_DIR)/.libidn $(NATIVE_DIR)/.mimalloc $(NATIVE_DIR)/.jemalloc \
	$(NATIVE_DIR)/.libcxx $(NATIVE_DIR)/.icu $(NATIVE_DIR)/.vips
	touch $@

.PHONY: native
