# frozen_string_literal: true

require "test_helper"
require "akatsuki/bundle"

class BundleTest < Minitest::Test
  include AkatsukiTest

  GEMFILE = <<~RUBY
    source "https://rubygems.org"
    ruby file: ".ruby-version"
    gem "rails", "~> 8.1"
    gem "puma"
    gem "tzinfo-data", platforms: %i[windows jruby]
    gem "mysite", git: "https://github.com/example/mysite.git"
    group :development, :test do
      gem "debug"
    end
    group :docs, optional: true do
      gem "yard"
    end
  RUBY

  LOCK = <<~LOCK
    GIT
      remote: https://github.com/example/mysite.git
      revision: 0123456789abcdef0123456789abcdef01234567
      specs:
        mysite (0.1.0)

    GEM
      remote: https://rubygems.org/
      specs:
        actionpack (8.1.0)
          rack
        debug (1.11.0)
        nio4r (2.7.5)
        nokogiri (1.19.7-x86_64-linux-gnu)
          racc
        nokogiri (1.19.7-aarch64-linux-gnu)
          racc
          mini_portile2
        puma (8.2.0)
          nio4r
        racc (1.8.1)
        rack (3.2.9)
        rails (8.1.0)
          actionpack
          nokogiri
        tzinfo-data (1.2026.1)
        yard (0.9.37)

    PLATFORMS
      ruby
      x86_64-linux-gnu

    DEPENDENCIES
      debug
      mysite!
      puma
      rails (~> 8.1)
      tzinfo-data
      yard

    CHECKSUMS
      puma (8.2.0) sha256=#{'a' * 64}
      nokogiri (1.19.7-x86_64-linux-gnu) sha256=#{'b' * 64}
      nokogiri (1.19.7) sha256=#{'c' * 64}

    BUNDLED WITH
       4.0.6
  LOCK

  def with_bundle
    with_files("Gemfile" => GEMFILE, "Gemfile.lock" => LOCK) { |dir| yield dir }
  end

  def test_lock_specs_merge_platforms
    with_bundle do |dir|
      specs = Akatsuki::Bundle.lock_specs(File.join(dir, "Gemfile.lock"))
      assert_equal ["1.19.7", %w[racc mini_portile2]], specs["nokogiri"]
      assert_equal ["8.2.0", ["nio4r"]], specs["puma"]
      assert_equal ["0.1.0", []], specs["mysite"]
    end
  end

  def test_different_versions_per_platform_is_an_error
    lock = LOCK.sub("nokogiri (1.19.7-aarch64-linux-gnu)", "nokogiri (1.19.6-aarch64-linux-gnu)")
    with_files("Gemfile.lock" => lock) do |dir|
      e = assert_raises(Akatsuki::Bundle::Error) { Akatsuki::Bundle.lock_specs(File.join(dir, "Gemfile.lock")) }
      assert_match(/nokogiri is locked at different versions/, e.message)
    end
  end

  def test_checksums_remote_and_git_sources
    with_bundle do |dir|
      lock = File.join(dir, "Gemfile.lock")
      assert_equal({ "puma-8.2.0" => "a" * 64, "nokogiri-1.19.7" => "c" * 64 }, Akatsuki::Bundle.lock_checksums(lock))
      assert_equal "https://rubygems.org/", Akatsuki::Bundle.lock_remote(lock)
      git = Akatsuki::Bundle.lock_git_sources(lock)
      assert_equal "mysite-0123456789ab", git["mysite"].dir_name
      assert_equal "mysite-0.1.0-git-0123456789ab.gem", Akatsuki::Bundle.gem_file("mysite", "0.1.0", git)
      assert_equal "puma-8.2.0.gem", Akatsuki::Bundle.gem_file("puma", "8.2.0", git)
    end
  end

  def test_wanted_gems_follow_groups_platforms_and_dependencies
    with_bundle do |dir|
      wanted = Akatsuki::Bundle.wanted_gems(gemfile: File.join(dir, "Gemfile"), without: %i[development test])
      names = wanted.map(&:first)
      # tzinfo-data (windows and jruby only), debug (development, test) and yard (optional) are not installed
      # mini_portile2 is not in Gemfile.lock's specs, so it is not installed (only a dependency name)
      assert_equal %w[actionpack mysite nio4r nokogiri puma racc rack rails], names
      assert_includes wanted, %w[nokogiri 1.19.7]
      refute_includes names, "tzinfo-data"
      refute_includes names, "debug"
      refute_includes names, "yard"
    end
  end

  def test_optional_group_with_bundle_with
    with_bundle do |dir|
      ENV["BUNDLE_WITH"] = "docs"
      names = Akatsuki::Bundle.wanted_gems(gemfile: File.join(dir, "Gemfile")).map(&:first)
      assert_includes names, "yard"
      assert_includes names, "debug"
    ensure
      ENV.delete("BUNDLE_WITH")
    end
  end

  def test_gemspec_in_gemfile_is_not_supported
    with_files("Gemfile" => "gemspec\n", "Gemfile.lock" => LOCK) do |dir|
      e = assert_raises(Akatsuki::Bundle::Error) { Akatsuki::Bundle.wanted_gems(gemfile: File.join(dir, "Gemfile")) }
      assert_match(/gemspec in Gemfile is not supported/, e.message)
    end
  end

  # Same shape as Mastodon's Gemfile (gem lines continued by a trailing ",", git gems, dependencies used only by removed
  # gems)
  WITHOUT_GEMFILE = <<~RUBY
    source "https://rubygems.org"
    gem "rails"
    gem "charlock_holmes", "~> 0.7.9"
    gem "nsfw-rb",
        git: "https://github.com/example/nsfw-rb.git" # image classification
    gem "puma"
  RUBY

  WITHOUT_LOCK = <<~LOCK
    GIT
      remote: https://github.com/example/nsfw-rb.git
      revision: 0123456789abcdef0123456789abcdef01234567
      specs:
        nsfw-rb (0.1.0)
          onnxruntime

    GEM
      remote: https://rubygems.org/
      specs:
        charlock_holmes (0.7.9)
        nio4r (2.7.5)
        onnxruntime (0.9.0)
          ffi
        ffi (1.17.0)
        puma (8.2.0)
          nio4r
        rails (8.1.0)
          ffi

    PLATFORMS
      ruby

    DEPENDENCIES
      charlock_holmes (~> 0.7.9)
      nsfw-rb!
      puma
      rails

    CHECKSUMS
      charlock_holmes (0.7.9) sha256=#{'a' * 64}
      onnxruntime (0.9.0) sha256=#{'b' * 64}
      ffi (1.17.0) sha256=#{'c' * 64}

    BUNDLED WITH
       4.0.6
  LOCK

  def test_remove_gems
    gemfile, lock, removed = Akatsuki::Bundle.remove_gems(WITHOUT_GEMFILE, WITHOUT_LOCK, %w[charlock_holmes nsfw-rb])
    assert_equal %(source "https://rubygems.org"\ngem "rails"\ngem "puma"\n), gemfile
    # onnxruntime was used only by nsfw-rb, so it is removed. ffi is also used by rails, so it stays
    assert_equal %w[charlock_holmes nsfw-rb onnxruntime], removed
    refute_match(/^GIT/, lock)
    refute_match(/charlock_holmes|nsfw-rb|onnxruntime/, lock)
    assert_match(/^    ffi \(1\.17\.0\)$/, lock)
    assert_match(/^  ffi \(1\.17\.0\) sha256=/, lock)
    assert_match(/^DEPENDENCIES\n  puma\n  rails\n/, lock)
    assert_match(/^BUNDLED WITH\n/, lock)
    # The Gemfile.lock after deletion is still readable
    specs = Akatsuki::Bundle.parse_specs(lock)
    assert_equal %w[nio4r ffi puma rails].sort, specs.keys.sort
  end

  def test_remove_gems_needs_names_in_the_gemfile
    e = assert_raises(Akatsuki::Bundle::Error) { Akatsuki::Bundle.remove_gems(WITHOUT_GEMFILE, WITHOUT_LOCK, %w[ffi]) }
    assert_match(/gems\.without: ffi not in the Gemfile/, e.message)
  end

  def test_ffi_compiler_library
    assert_equal "llhttp-ext", Akatsuki::Bundle.ffi_compiler_library(%(FFI::Compiler::CompileTask.new("llhttp-ext") do |t|))
    assert_nil Akatsuki::Bundle.ffi_compiler_library("require 'rake'")
  end
end
