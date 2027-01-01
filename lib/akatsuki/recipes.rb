# frozen_string_literal: true

module Akatsuki
  # Recipes for gems' C extensions (used by gemext.rb)
  #
  # Most gems build just by running extconf.rb with the target CRuby's configuration (the generic procedure in
  # gemext.rb).
  # This holds settings for the gems that need more:
  #
  #   skip:       Reason for not building the C extension (the gem is installed but the C extension is not registered;
  #               require raises LoadError)
  #   env:        Environment variables added when running extconf.rb
  #   args:       Arguments passed to extconf.rb ({native} is replaced with the location of the external C libraries;
  #               same for env, mkmf_libs, libs)
  #   mkmf_libs:  Libraries added to extconf.rb's link checks (external C libraries are static, so these are their
  #               dependencies; mkmf_target.rb)
  #   libs:       External static libraries put into the C extension's object (libpq, etc.; only the members used; the
  #               only externally visible name is the init function)
  #   manual:     Build without extconf.rb, specifying the sources and macros directly. Gems that build their bundled
  #               library with mini_portile (sqlite3, nokogiri) rely on the host's configure and make, so they cannot be
  #               used as is when cross-compiling. The macros are copied from the results of running each gem's
  #               extconf.rb with the host Ruby 4.0.6
  #     feature:  Name to require (without .so)
  #     init:     Init function
  #     prep:     What to do after unpacking the sources (a Proc; its argument is the gem directory)
  #     srcs:     Sources (globs relative to the gem directory)
  #     cflags:   Macros etc. ({native} is replaced with the location of the external C libraries)
  #
  # In Docker terms, this corresponds to apt-get install in the Dockerfile (providing libraries) and tweaking the gem's
  # default build procedure.
  module Recipes
    SQLITE_TARBALL = "ports/archives/sqlite-autoconf-3540100.tar.gz"
    SQLITE_SHA256 = "926ef8d3eab93fbf6e06011901273eec076b25594a4e1cdadd50c987f4f6d64e"
    SQLITE_DIR = "sqlite-autoconf-3540100"

    ALL = {
      # SQLite (the version bundled with the gem). WAL, mmap and extension loading are disabled to suit Akatsuki's fs PD
      "sqlite3" => {
        manual: {
          feature: "sqlite3/sqlite3_native",
          init: "Init_sqlite3_native",
          prep: lambda do |dir|
            require "digest"
            tarball = File.join(dir, SQLITE_TARBALL)
            actual = Digest::SHA256.file(tarball).hexdigest
            raise "sqlite3: checksum mismatch for #{SQLITE_TARBALL}" unless actual == SQLITE_SHA256

            system("tar", "xzf", tarball, chdir: dir, exception: true)
          end,
          srcs: %w[ext/sqlite3/aggregator.c ext/sqlite3/backup.c ext/sqlite3/database.c ext/sqlite3/exception.c
                   ext/sqlite3/sqlite3.c ext/sqlite3/statement.c] + ["#{SQLITE_DIR}/sqlite3.c"],
          cflags: %W[
            -Iext/sqlite3 -I#{SQLITE_DIR}
            -DHAVE_RB_ENC_INTERNED_STR_CSTR -DHAVE_RB_ENC_INTERNED_STR -DHAVE_RB_PROC_ARITY -DHAVE_RB_INTEGER_PACK
            -DHAVE_SQLITE3_INITIALIZE -DHAVE_SQLITE3_BACKUP_INIT -DHAVE_SQLITE3_OPEN_V2 -DHAVE_SQLITE3_PREPARE_V2
            -DHAVE_SQLITE3_DB_NAME -DHAVE_SQLITE3_ERROR_OFFSET -DHAVE_SQLITE3_SERIALIZE -DHAVE_SQLITE3_DESERIALIZE
            -DHAVE_TYPE_SQLITE3_INT64 -DHAVE_TYPE_SQLITE3_UINT64 -DUSING_PACKAGED_LIBRARIES
            -DSQLITE_DEFAULT_WAL_SYNCHRONOUS=1 -DSQLITE_USE_URI=1 -DSQLITE_ENABLE_DBPAGE_VTAB=1
            -DSQLITE_ENABLE_DBSTAT_VTAB=1 -DSQLITE_ENABLE_FTS5 -DSQLITE_ENABLE_MATH_FUNCTIONS -DSQLITE_ENABLE_PERCENTILE
            -DSQLITE_THREADSAFE=1 -DHAVE_FDATASYNC=1 -DHAVE_GMTIME_R=1 -DHAVE_LOCALTIME_R=1 -DHAVE_ISNAN=1
            -DHAVE_PREAD=1 -DHAVE_PWRITE=1 -DHAVE_USLEEP=1 -DHAVE_STDINT_H=1 -DHAVE_INTTYPES_H=1
            -DSQLITE_OMIT_WAL -DSQLITE_MAX_MMAP_SIZE=0 -DSQLITE_OMIT_LOAD_EXTENSION
          ]
        }
      },

      # nokogiri. libxml2 and libxslt are built by native.mk in ../cruby. gumbo (the HTML5 parser) is the source bundled
      # with the gem
      "nokogiri" => {
        manual: {
          feature: "nokogiri/nokogiri",
          init: "Init_nokogiri",
          srcs: %w[ext/nokogiri/*.c gumbo-parser/src/*.c],
          cflags: [
            "-Iext/nokogiri", "-Igumbo-parser/src", "-I{native}/include", "-I{native}/include/libxml2",
            "-DNOKOGIRI_PACKAGED_LIBRARIES", "-DHAVE_XMLCTXTSETOPTIONS", "-DHAVE_XMLSWITCHENCODINGNAME",
            "-DHAVE_XMLADDIDSAFE", "-DHAVE_RB_CATEGORY_WARNING",
            '-DNOKOGIRI_LIBXML2_PATCHES="0001-Remove-script-macro-support.patch ' \
            "0002-Update-entities-to-remove-handling-of-ssi.patch 0009-allow-wildcard-namespaces.patch " \
            "0010-update-config.guess-and-config.sub-for-libxml2.patch " \
            "0011-rip-out-libxml2-s-libc_single_threaded-support.patch " \
            '0019-xpath-Use-separate-static-hash-table-for-standard-fu.patch"',
            '-DNOKOGIRI_LIBXSLT_PATCHES="0001-update-config.guess-and-config.sub-for-libxslt.patch"',
            '-DNOKOGIRI_OTHER_LIBRARY_VERSIONS="libgumbo:1.0.0-nokogiri"'
          ]
        }
      },

      # PostgreSQL (pg). libpq is built from the PostgreSQL source by native.mk in ../cruby (TLS via OpenSSL).
      # pg_config is not used (so the host's is not picked up); the header and library locations are passed directly
      "pg" => {
        args: %w[--with-pg-config=ignore --with-pg-include={native}/include --with-pg-lib={native}/lib],
        env: { "PKG_CONFIG" => "false" },
        mkmf_libs: "-lssl -lcrypto",
        libs: %w[{native}/lib/libpq.a]
      },

      # MySQL and MariaDB (trilogy; adapter: trilogy since Rails 7.1). The client is C source bundled with the gem, and
      # the only external library is OpenSSL
      "trilogy" => {
        args: %w[--with-openssl-dir={native}],
        env: { "PKG_CONFIG" => "false" }
      },

      # MySQL and MariaDB (mysql2; the default for rails new -d mysql). Instead of libmysqlclient, uses MariaDB
      # Connector/C built by native.mk in ../cruby (it also connects to MySQL 8 servers; the authentication plugins are
      # built in statically)
      "mysql2" => {
        args: %w[--with-mysql-include={native}/include/mariadb --with-mysql-lib={native}/lib/mariadb
                 --with-openssl-dir={native}],
        env: { "PKG_CONFIG" => "false" },
        mkmf_libs: "-L{native}/lib -lssl -lcrypto -lz",
        libs: %w[{native}/lib/mariadb/libmysqlclient.a]
      },

      # hiredis-client (the C driver of redis-client; Mastodon). Builds the bundled hiredis with make static.
      # The TLS part (libhiredis_ssl.a) needs OpenSSL headers (pkg-config is not used; the location is passed directly)
      "hiredis-client" => {
        args: %w[--with-openssl-dir={native}],
        env: { "PKG_CONFIG" => "false" }
      },

      # idn-ruby (Mastodon; internationalized domain names). libidn is built by native.mk in ../cruby
      "idn-ruby" => {
        args: %w[--with-idn-dir={native}],
        env: { "PKG_CONFIG" => "false" },
        libs: %w[{native}/lib/libidn.a]
      },

      # charlock_holmes (character encoding detection and conversion; Mastodon's link cards). ICU is built by native.mk
      # in ../cruby (static libraries; the data is libicudata.a). ICU is C++, so libc++ is added to extconf.rb's link
      # checks (2026-12-28)
      "charlock_holmes" => {
        args: %w[--with-icu-dir={native}],
        env: { "PKG_CONFIG" => "false" },
        mkmf_libs: "-L{native}/lib -L{native}/libcxx/lib -lc++ -lc++abi -lz -lpthread -lm",
        libs: %w[{native}/lib/libicui18n.a {native}/lib/libicuuc.a {native}/lib/libicudata.a]
      },

      # ruby-vips (image processing for Rails' Active Storage, images in Mastodon posts). It has no C extension and
      # opens libvips and glib through ffi (ffi_lib "vips.so.42"). libvips and its dependencies built by native.mk in
      # ../cruby are statically linked as a single library vips. glib's functions are in the same library, so ruby-vips
      # uses glib from there too (Vips.unified?). 2026-12-28
      "ruby-vips" => {
        ffi_libs: {
          "vips" => {
            export: %w[{native}/lib/libvips.a {native}/lib/libgobject-2.0.a {native}/lib/libglib-2.0.a],
            libs: %w[{native}/lib/libvips.a {native}/lib/libgio-2.0.a {native}/lib/libgobject-2.0.a
                     {native}/lib/libgmodule-2.0.a {native}/lib/libglib-2.0.a {native}/lib/libffi.a
                     {native}/lib/libpcre2-8.a {native}/lib/libexpat.a {native}/lib/libexif.a {native}/lib/libjpeg.a
                     {native}/lib/libpng16.a {native}/lib/libwebpmux.a {native}/lib/libwebpdemux.a
                     {native}/lib/libwebp.a {native}/lib/libsharpyuv.a]
          }
        }
      },

      # Puma's SSL (mini_ssl.c) is not used (HTTPS is assumed to terminate at the load balancer; docs/spec.md Q-9).
      # extconf.rb enables SSL when an external OpenSSL is present, so it is disabled with Puma's environment variable
      "puma" => { env: { "PUMA_DISABLE_SSL" => "1" } }

      # ffi is built with the generic procedure (linking in the bundled libffi). Akatsuki has no dynamic linking, so
      # ffi_lib for an external library not listed here raises a LoadError saying the library cannot be opened (the same
      # as when the library is not installed in Docker)
    }.freeze

    def self.for(name) = ALL[name] || {}
  end
end
