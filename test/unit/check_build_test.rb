# frozen_string_literal: true

require "test_helper"
require "digest"
require "json"
require_relative "../../integration/check_build"

# Tool CI uses to check an app's build artifacts (integration/check_build.rb)
class CheckBuildTest < Minitest::Test
  include AkatsukiTest

  # newc-format cpio ({ name => content })
  def cpio(files)
    out = +""
    entry = lambda do |name, data|
      fields = [0, 0o100644, 0, 0, 1, 0, data.bytesize, 0, 0, 0, 0, name.bytesize + 1, 0]
      out << "070701" << fields.map { |f| format("%08x", f) }.join << name << "\0"
      out << ("\0" * ((4 - (out.bytesize % 4)) % 4)) << data
      out << ("\0" * ((4 - (out.bytesize % 4)) % 4))
    end
    files.each { |n, d| entry.call(n, d) }
    entry.call("TRAILER!!!", "")
    out
  end

  def with_output(archive_files, components: ["seL4 microkernel", "CRuby (with YJIT)"], gems: ["rack"], extra: {})
    Dir.mktmpdir("akatsuki-check") do |dir|
      out = File.join(dir, "dist")
      FileUtils.mkdir_p(out)
      files = {}
      %w[boot.img loader.img sel4_32.elf].each do |f|
        File.write(File.join(out, f), "#{f} data")
        files[f] = { "size" => File.size(File.join(out, f)), "sha256" => Digest::SHA256.file(File.join(out, f)).hexdigest }
      end
      manifest = { "files" => files, "components" => components.map { |c| { "name" => c } },
                   "gems" => gems.map { |g| { "name" => g } } }
      File.write(File.join(out, "manifest.json"), JSON.generate(manifest))
      extra.each { |f, t| File.write(File.join(out, f), t) }
      archive = File.join(dir, "ruby_archive.cpio")
      File.binwrite(archive, cpio(archive_files))
      yield out, archive, dir
    end
  end

  def test_a_good_build_passes
    # Example values in a gem's description (not key-shaped values) are not secrets
    with_output({ "rails/config/credentials.yml.enc" => "enc", "rails/app.rb" => "x",
                  "gems/kamal/secrets" => "# RAILS_MASTER_KEY=$(cat config/master.key)" }) do |out, archive, _|
      assert_equal [], CheckBuild.check(out, archive: archive, components: ["CRuby"], gems: ["rack"])
    end
  end

  def test_reads_the_names_in_a_cpio
    data = cpio("a" => "1", "dir/bc" => "22", "x/y/z.rb" => "")
    assert_equal ["a", "dir/bc", "x/y/z.rb"], CheckBuild.cpio_names(data)
  end

  def test_finds_secret_files_and_values_in_the_archive
    with_output({ "rails/config/master.key" => "k", "rails/.env" => "A=1", "rails/config/credentials/production.key" => "p",
                 "rails/app.rb" => "RAILS_MASTER_KEY=00112233445566778899aabbccddeeff", "rails/b.rb" => "token 0123456789abcdef" }) do |out, archive, dir|
      secret = File.join(dir, "master.key")
      File.write(secret, "0123456789abcdef\n")
      errors = CheckBuild.check(out, archive: archive, secret_files: [secret])
      assert_includes errors, "rails/config/master.key: a secret file in the archive"
      assert_includes errors, "rails/.env: a secret file in the archive"
      assert_includes errors, "rails/config/credentials/production.key: a secret file in the archive"
      assert_includes errors, "a RAILS_MASTER_KEY value appears in the archive"
      assert_includes errors, "the contents of #{secret} appear in the archive"
    end
  end

  def test_finds_secret_files_in_the_output
    with_output({ "a" => "" }, extra: { "disk-config.env" => "RAILS_MASTER_KEY=x" }) do |out, archive, _|
      assert_includes CheckBuild.check(out, archive: archive), "disk-config.env: a secret file in the output"
    end
  end

  def test_checks_files_and_manifest
    with_output({ "a" => "" }, components: ["seL4 microkernel"], gems: []) do |out, archive, _|
      File.write(File.join(out, "loader.img"), "changed")
      errors = CheckBuild.check(out, archive: archive, components: ["ICU"], gems: ["sassc"])
      assert_includes errors, "loader.img: SHA-256 differs from manifest.json"
      assert_includes errors, "manifest.json components has no CRuby"
      assert_includes errors, "manifest.json components has no ICU"
      assert_includes errors, "manifest.json gems has no sassc"

      File.delete(File.join(out, "boot.img"))
      assert_equal ["boot.img is missing"], CheckBuild.check(out, archive: archive)
    end
  end
end
