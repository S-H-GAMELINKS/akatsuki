# frozen_string_literal: true

module Akatsuki
  # Components that go into the boot image (boot.img, loader.img, sel4_32.elf) and their licenses (components and gems
  # in manifest.json from akatsuki build --output; NOTICE; "Licenses and user obligations" in README).
  #
  # Just running it as a service (used over the network) triggers no source disclosure requirement in any component's
  # license (there are no AGPL components). When giving the boot image to others, you must provide the source of the GPL
  # components (seL4, GRUB) and the relinking materials of the statically linked LGPL components (those whose obligation
  # is distribution)
  module Components
    Component = Struct.new(:name, :version, :license, :where, :source, :obligation, keyword_init: true) do
      def to_h = super.compact.transform_keys(&:to_s)
    end

    SOURCE = "the Akatsuki repository (vendor/) or the builder image"
    DISTRIBUTION = "if you give the boot image to others, give them this component's source (or a written offer)"
    LGPL_RELINK = "statically linked; if you give the boot image to others, also let them relink it " \
                  "(give the object files of ruby.elf or the app's source and the build tools)"

    # In every boot image
    BASE = [
      Component.new(name: "seL4 microkernel", version: "Microkit SDK 2.4.0", license: "GPL-2.0-only",
                    where: "sel4_32.elf, boot.img", source: "https://github.com/seL4/seL4", obligation: DISTRIBUTION),
      Component.new(name: "seL4 Microkit (libmicrokit, loader)", version: "2.4.0", license: "BSD-2-Clause",
                    where: "loader.img", source: "https://github.com/seL4/microkit"),
      Component.new(name: "capDL initialiser (rust-sel4)", version: "Microkit SDK 2.4.0", license: "BSD-2-Clause",
                    where: "loader.img", source: "https://github.com/seL4/rust-sel4"),
      Component.new(name: "seL4 Device Driver Framework (sDDF)", version: "vendored", license: "BSD-2-Clause",
                    where: "loader.img", source: SOURCE),
      Component.new(name: "lwIP", version: "2.2.1", license: "BSD-3-Clause", where: "loader.img (ruby PD)", source: SOURCE),
      Component.new(name: "FatFs", version: "R0.16", license: "FatFs (BSD-1-Clause style)", where: "loader.img (fs PD)",
                    source: SOURCE),
      Component.new(name: "musl libc (seL4 fork)", version: "1.2.5", license: "MIT", where: "loader.img", source: SOURCE),
      Component.new(name: "CRuby (with YJIT)", version: "4.0.10", license: "Ruby OR BSD-2-Clause", where: "loader.img (ruby PD)",
                    source: SOURCE),
      Component.new(name: "OpenSSL", version: "3.5.10", license: "Apache-2.0", where: "loader.img (ruby PD)", source: SOURCE),
      Component.new(name: "zlib", version: "1.3.2", license: "Zlib", where: "loader.img (ruby PD)", source: SOURCE),
      Component.new(name: "LibYAML", version: "0.2.5", license: "MIT", where: "loader.img (ruby PD)", source: SOURCE),
      Component.new(name: "libgcc, libgcc_eh (GCC 14)", version: "Debian trixie", license: "GPL-3.0-or-later WITH GCC-exception-3.1",
                    where: "loader.img (ruby PD)", source: "https://gcc.gnu.org/ (Debian source packages gcc-14)"),
      Component.new(name: "Rust standard library (YJIT)", version: "1.100.1", license: "MIT OR Apache-2.0",
                    where: "loader.img (ruby PD)", source: "https://github.com/rust-lang/rust"),
      Component.new(name: "Akatsuki runtime", version: VERSION, license: "BSD-2-Clause", where: "loader.img", source: SOURCE)
    ].freeze

    # Only when there is a gem C++ extension (ruby.elf contains the C++ exception functions)
    LIBCXX = Component.new(name: "libc++, libc++abi (LLVM)", version: "19.1.7", license: "Apache-2.0 WITH LLVM-exception",
                           where: "loader.img (ruby PD)", source: SOURCE)
    JEMALLOC = Component.new(name: "jemalloc", version: "5.3.0", license: "BSD-2-Clause", where: "loader.img (ruby PD)",
                             source: SOURCE)
    GRUB = Component.new(name: "GNU GRUB", version: "Debian trixie", license: "GPL-3.0-or-later", where: "boot.img",
                         source: "https://www.gnu.org/software/grub/ (Debian source packages grub2)",
                         obligation: DISTRIBUTION)

    # C libraries statically linked only when a gem uses them (recipes.rb)
    BY_GEM = {
      "nokogiri" => [
        Component.new(name: "libxml2", version: "2.13.9", license: "MIT", where: "loader.img (ruby PD)",
                      source: "the nokogiri gem (ports/archives)"),
        Component.new(name: "libxslt", version: "1.1.43", license: "MIT", where: "loader.img (ruby PD)",
                      source: "the nokogiri gem (ports/archives)")
      ],
      "pg" => [Component.new(name: "libpq (PostgreSQL)", version: "19.0", license: "PostgreSQL",
                             where: "loader.img (ruby PD)", source: SOURCE)],
      "mysql2" => [Component.new(name: "MariaDB Connector/C", version: "3.4.12", license: "LGPL-2.1-or-later",
                                 where: "loader.img (ruby PD)", source: SOURCE, obligation: LGPL_RELINK)],
      "charlock_holmes" => [Component.new(name: "ICU", version: "77.1", license: "Unicode-3.0",
                                          where: "loader.img (ruby PD)", source: SOURCE)],
      "ruby-vips" => [
        Component.new(name: "libvips", version: "8.19.0", license: "LGPL-2.1-or-later", where: "loader.img (ruby PD)",
                      source: SOURCE, obligation: LGPL_RELINK),
        Component.new(name: "GLib (glib, gobject, gio)", version: "2.88.4", license: "LGPL-2.1-or-later",
                      where: "loader.img (ruby PD)", source: SOURCE, obligation: LGPL_RELINK),
        Component.new(name: "libexif", version: "0.6.26", license: "LGPL-2.1-or-later", where: "loader.img (ruby PD)",
                      source: SOURCE, obligation: LGPL_RELINK),
        Component.new(name: "libjpeg-turbo", version: "3.2.2", license: "IJG AND BSD-3-Clause AND Zlib",
                      where: "loader.img (ruby PD)", source: SOURCE),
        Component.new(name: "libpng", version: "1.6.59", license: "libpng-2.0", where: "loader.img (ruby PD)", source: SOURCE),
        Component.new(name: "libwebp", version: "1.6.0", license: "BSD-3-Clause", where: "loader.img (ruby PD)", source: SOURCE),
        Component.new(name: "Expat", version: "2.11.0", license: "MIT", where: "loader.img (ruby PD)", source: SOURCE),
        Component.new(name: "PCRE2", version: "10.50", license: "BSD-3-Clause WITH PCRE2-exception",
                      where: "loader.img (ruby PD)", source: SOURCE),
        Component.new(name: "libffi", version: "3.8.3", license: "MIT", where: "loader.img (ruby PD)", source: SOURCE)
      ],
      "idn-ruby" => [Component.new(name: "GNU Libidn", version: "1.44", license: "LGPL-3.0-or-later OR GPL-2.0-or-later",
                                   where: "loader.img (ruby PD)", source: SOURCE, obligation: LGPL_RELINK)]
    }.freeze

    module_function

    # gems: names of the installed gems, allocator: malloc type (jemalloc or musl), boot_disk: whether boot.img was
    # built, cxx: whether there is a gem C++ extension (whether libc++ is included)
    def list(gems:, allocator: "jemalloc", boot_disk: true, cxx: false)
      parts = BASE.dup
      parts << JEMALLOC if allocator == "jemalloc"
      parts << LIBCXX if cxx
      parts << GRUB if boot_disk
      gems.sort.each { |g| parts.concat(BY_GEM.fetch(g, [])) }
      parts
    end

    # Whether ruby.elf contains libc++abi (the C++ exception functions), i.e. whether there is a gem C++ extension
    def cxx?(ruby_elf) = File.exist?(ruby_elf) && File.binread(ruby_elf).include?("__gxx_personality_v0")

    # Read the names, versions and licenses (gemspec licenses) of the installed gems from the .gem files in the work
    # directory's gems/
    def gem_licenses(gem_files)
      require "rubygems/package"
      gem_files.sort.map do |path|
        spec = Gem::Package.new(path).spec
        { "name" => spec.name, "version" => spec.version.to_s,
          "licenses" => spec.licenses.empty? ? ["unknown (see the gem)"] : spec.licenses }
      end
    end
  end
end
