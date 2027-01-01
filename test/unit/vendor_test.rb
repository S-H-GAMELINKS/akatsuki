# frozen_string_literal: true

require "test_helper"
require "digest"
require "open3"
require "rbconfig"
require "yaml"

# rake vendor (tools/vendor.rb). Sources are file:// URLs and a local git repository, so no network is used
class VendorTest < Minitest::Test
  include AkatsukiTest

  ROOT = File.expand_path("../..", __dir__)
  TOOL = File.join(ROOT, "tools", "vendor.rb")

  def vendor(dir)
    Open3.capture3(RbConfig.ruby, TOOL, "--vendor", dir)
  end

  def sha(text) = Digest::SHA256.hexdigest(text)

  # Create the upstream store (upstream) and an empty vendor/ (only sources.yml and SHA256SUMS)
  def with_upstream(files, sums: nil, extra: {})
    Dir.mktmpdir("akatsuki-vendor") do |tmp|
      up = File.join(tmp, "upstream")
      dir = File.join(tmp, "vendor")
      FileUtils.mkdir_p([up, dir])
      files.each { |name, text| File.binwrite(File.join(up, name), text) }
      sources = { "files" => files.keys.to_h { |n| ["native/#{n}", "file://#{up}/#{n}"] } }.merge(extra)
      File.write(File.join(dir, "sources.yml"), sources.to_yaml)
      sums ||= files.map { |n, t| "#{sha(t)}  native/#{n}" }
      File.write(File.join(dir, "SHA256SUMS"), "# comment\n\n#{sums.join("\n")}\n")
      yield dir, up
    end
  end

  def test_fetches_and_checks_files
    with_upstream({ "a-1.tar.gz" => "aaa" }) do |dir, up|
      out, err, st = vendor(dir)
      assert st.success?, err
      assert_match(%r{fetch native/a-1\.tar\.gz}, out)
      assert_equal "aaa", File.read(File.join(dir, "native/a-1.tar.gz"))

      # Fetches nothing if everything is present (does not stop even if upstream is gone)
      File.delete(File.join(up, "a-1.tar.gz"))
      out, err, st = vendor(dir)
      assert st.success?, err
      assert_equal "", out
    end
  end

  def test_refetches_a_file_whose_checksum_does_not_match
    with_upstream({ "a-1.tar.gz" => "aaa" }) do |dir, _up|
      FileUtils.mkdir_p(File.join(dir, "native"))
      File.write(File.join(dir, "native/a-1.tar.gz"), "broken")
      _, err, st = vendor(dir)
      assert st.success?, err
      assert_equal "aaa", File.read(File.join(dir, "native/a-1.tar.gz"))
    end
  end

  def test_refuses_a_download_with_the_wrong_checksum
    with_upstream({ "a-1.tar.gz" => "tampered" }, sums: ["#{sha('aaa')}  native/a-1.tar.gz"]) do |dir, _up|
      _, err, st = vendor(dir)
      refute st.success?
      assert_match(/native\/a-1\.tar\.gz: SHA-256 mismatch/, err)
      refute File.exist?(File.join(dir, "native/a-1.tar.gz"))
      refute File.exist?(File.join(dir, "native/a-1.tar.gz.tmp"))
    end
  end

  def test_a_file_without_a_checksum_is_an_error
    with_upstream({ "a-1.tar.gz" => "aaa" }, sums: []) do |dir, _up|
      _, err, st = vendor(dir)
      refute st.success?
      assert_match(%r{SHA256SUMS has no entry for native/a-1\.tar\.gz}, err)
    end
  end

  def test_unpacks_archives_once
    Dir.mktmpdir("akatsuki-vendor-src") do |src|
      FileUtils.mkdir_p(File.join(src, "pkg/source"))
      File.write(File.join(src, "pkg/source/ff.c"), "int f;\n")
      File.write(File.join(src, "pkg/readme.txt"), "doc\n")
      tarball = File.join(src, "pkg.tar")
      system("tar", "cf", tarball, "-C", File.join(src, "pkg"), ".", exception: true)
      extra = { "unpack" => [{ "archive" => "native/pkg.tar", "into" => "pkg/source", "only" => "source" }] }
      with_upstream({ "pkg.tar" => File.binread(tarball) }, extra: extra) do |dir, _up|
        _, err, st = vendor(dir)
        assert st.success?, err
        assert_equal "int f;\n", File.read(File.join(dir, "pkg/source/ff.c"))
        refute File.exist?(File.join(dir, "pkg/readme.txt"))
        refute File.exist?(File.join(dir, "pkg/source.tmp"))

        out, err, st = vendor(dir)
        assert st.success?, err
        assert_equal "", out
      end
    end
  end

  def test_checks_out_the_pinned_commit
    Dir.mktmpdir("akatsuki-vendor-git") do |repo|
      git = ->(*args) { system("git", "-C", repo, *args, out: File::NULL, err: File::NULL, exception: true) }
      git.call("init", "-q")
      File.write(File.join(repo, "f.txt"), "v1\n")
      git.call("add", ".")
      git.call("-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "v1")
      v1 = `git -C #{repo} rev-parse HEAD`.strip
      File.write(File.join(repo, "f.txt"), "v2\n")
      git.call("-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false", "commit", "-q", "-am", "v2")

      extra = { "git" => { "lib" => { "url" => "file://#{repo}", "commit" => v1 } } }
      with_upstream({}, extra: extra) do |dir, _up|
        _, err, st = vendor(dir)
        assert st.success?, err
        assert_equal "v1\n", File.read(File.join(dir, "lib/f.txt"))

        # If it already exists, only check HEAD. Stops on a different commit (does not discard local changes)
        _, err, st = vendor(dir)
        assert st.success?, err
        system("git", "-C", File.join(dir, "lib"), "fetch", "-q", "file://#{repo}", out: File::NULL, err: File::NULL)
        system("git", "-C", File.join(dir, "lib"), "checkout", "-q", "FETCH_HEAD", out: File::NULL, err: File::NULL)
        _, err, st = vendor(dir)
        refute st.success?
        assert_match(/lib is not at #{v1}/, err)
      end
    end
  end

  def test_commit_must_be_a_full_hash
    extra = { "git" => { "lib" => { "url" => "file:///nonexistent", "commit" => "abc123" } } }
    with_upstream({}, extra: extra) do |dir, _up|
      _, err, st = vendor(dir)
      refute st.success?
      assert_match(/full 40-digit hash/, err)
    end
  end

  # The repository's vendor/sources.yml: every file has a SHA-256 and every SHA-256 has a source location.
  # All tarballs that the Makefile in cruby/ looks up are in the table too
  def test_repository_sources_are_complete
    dir = File.join(ROOT, "vendor")
    sources = YAML.safe_load_file(File.join(dir, "sources.yml"))
    sums = File.readlines(File.join(dir, "SHA256SUMS"), chomp: true).reject { |l| l.empty? || l.start_with?("#") }
                .to_h { |l| l.split(/\s+/, 2).reverse }
    assert_equal sums.keys.sort, sources["files"].keys.sort
    assert(sums.values.all? { |v| v.match?(/\A\h{64}\z/) })
    sources["gems"].each { |g| assert File.file?(File.join(dir, g, "SHA256SUMS")), g }
    sources["git"].each_value { |g| assert_match(/\A\h{40}\z/, g["commit"]) }

    mk = File.read(File.join(ROOT, "cruby/native.mk")) + File.read(File.join(ROOT, "cruby/Makefile"))
    tarballs = mk.scan(/^[A-Z0-9]+_TARBALL := \$\((?:NATIVE_SRC|VENDOR)\)\/(\S+)/).flatten
                 .map { |t| t.start_with?("ruby-") ? t.sub("$(RUBY_VERSION)", mk[/^RUBY_VERSION := (\S+)/, 1]) : "native/#{t}" }
    refute_empty tarballs
    tarballs.each { |t| assert sums.key?(t), "#{t} is not in vendor/SHA256SUMS" }
  end
end
