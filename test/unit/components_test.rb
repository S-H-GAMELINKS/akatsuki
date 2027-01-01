# frozen_string_literal: true

require "test_helper"
require "akatsuki/components"

class ComponentsTest < Minitest::Test
  include AkatsukiTest

  def names(list) = list.map(&:name)

  def test_base_components
    list = Akatsuki::Components.list(gems: %w[rack puma])
    assert_includes names(list), "seL4 microkernel"
    assert_includes names(list), "jemalloc"
    assert_includes names(list), "GNU GRUB"
    sel4 = list.find { _1.name == "seL4 microkernel" }
    assert_equal "GPL-2.0-only", sel4.license
    assert_match(/give them this component's source/, sel4.obligation)
    # There are no AGPL components (no disclosure obligation when only used over the network)
    refute(list.any? { _1.license.include?("AGPL") })
    refute(list.any? { _1.license.include?("LGPL") })
  end

  def test_libraries_follow_the_gems
    list = Akatsuki::Components.list(gems: %w[mysql2 idn-ruby nokogiri pg], allocator: "musl", boot_disk: false)
    lgpl = list.select { _1.license.include?("LGPL") }
    assert_equal ["MariaDB Connector/C", "GNU Libidn"].sort, names(lgpl).sort
    assert(lgpl.all? { _1.obligation.include?("relink") })
    assert_includes names(list), "libxml2"
    assert_includes names(list), "libpq (PostgreSQL)"
    refute_includes names(list), "ICU"
    assert_includes names(Akatsuki::Components.list(gems: %w[charlock_holmes])), "ICU"
    vips = Akatsuki::Components.list(gems: %w[ruby-vips]).select { _1.license.include?("LGPL") }
    assert_equal ["libvips", "GLib (glib, gobject, gio)", "libexif"], names(vips)
    refute_includes names(list), "jemalloc"
    refute_includes names(list), "GNU GRUB"
    assert_equal %w[name version license where source], list.first.to_h.keys.first(5) # entries without obligation omit it
  end

  def test_libcxx_only_with_cxx_extensions
    refute_includes names(Akatsuki::Components.list(gems: [])), "libc++, libc++abi (LLVM)"
    assert_includes names(Akatsuki::Components.list(gems: [], cxx: true)), "libc++, libc++abi (LLVM)"
    Dir.mktmpdir do |dir|
      elf = File.join(dir, "ruby.elf")
      File.binwrite(elf, "\x7fELF...__gxx_personality_v0\0...")
      assert Akatsuki::Components.cxx?(elf)
      File.binwrite(elf, "\x7fELF...")
      refute Akatsuki::Components.cxx?(elf)
      refute Akatsuki::Components.cxx?(File.join(dir, "none"))
    end
  end

  def test_gem_licenses
    Dir.mktmpdir do |dir|
      path = build_gem(dir, "rack", "3.2.9")
      assert_equal [{ "name" => "rack", "version" => "3.2.9", "licenses" => ["unknown (see the gem)"] }],
                   Akatsuki::Components.gem_licenses([path])
    end
  end
end
