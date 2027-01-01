# frozen_string_literal: true

require "test_helper"
require "akatsuki/cli"
require_relative "../../tools/akatsuki_disk"

# akatsuki disk create / config (the data disk image and its config area)
class DiskTest < Minitest::Test
  include AkatsukiTest

  # The disk tools (tools/mkdisk.rb, etc.) run in separate processes, so capture at the file descriptor level
  def cli(*argv)
    status = nil
    out, err = capture_subprocess_io { status = Akatsuki::CLI.run(argv) }
    [status, out, err]
  end

  # Contents of the config area (after the magic, before the NUL)
  def config_text(path)
    File.open(path, "rb") do |io|
      start, = AkatsukiDisk.partition0(io)
      io.seek(start * AkatsukiDisk::SECTOR)
      data = io.read(AkatsukiDisk::CONFIG_BLOCKS * AkatsukiDisk::BLOCK)
      assert data.start_with?(AkatsukiDisk::CONFIG_MAGIC)
      data.delete_prefix(AkatsukiDisk::CONFIG_MAGIC).sub(/\0.*\z/m, "")
    end
  end

  def test_create_and_config
    Dir.mktmpdir do |dir|
      disk = File.join(dir, "data.img")
      envfile = File.join(dir, "secrets.env")
      File.write(envfile, "# comment\nSECRET_KEY_BASE=abc\n")
      status, out, = cli("disk", "create", disk, "--size", "64", "--env-file", envfile, "-e", "RAILS_MASTER_KEY=k")
      assert_equal 0, status
      assert_match(/data\.img: 64 MiB, MBR partition 0 at LBA 2048/, out)
      # Only the names written to the config area are shown, not the values
      assert_match(/config area: SECRET_KEY_BASE, RAILS_MASTER_KEY$/, out)
      refute_includes out, "abc"
      assert_equal 64 * 1024 * 1024, File.size(disk)
      assert_equal "SECRET_KEY_BASE=abc\nRAILS_MASTER_KEY=k\n", config_text(disk)

      status, out, = cli("disk", "config", disk, "-e", "A=1")
      assert_equal 0, status
      assert_match(/config area written \(A\)/, out)
      assert_equal "A=1\n", config_text(disk)
      status, = cli("disk", "config", disk, "--clear")
      assert_equal 0, status
      assert_equal "", config_text(disk)
    end
  end

  def test_errors
    Dir.mktmpdir do |dir|
      disk = File.join(dir, "data.img")
      status, _, err = cli("disk", "create")
      assert_equal 2, status
      assert_match(/usage: akatsuki disk create PATH/, err)
      assert_equal 0, cli("disk", "create", disk, "--size", "16").first
      status, _, err = cli("disk", "create", disk)
      assert_equal 2, status
      assert_match(/exists \(use disk config to change it\)/, err)
      status, _, err = cli("disk", "config", disk)
      assert_equal 2, status
      assert_match(/give -e, --env-file or --clear/, err)
      status, _, err = cli("disk", "config", disk, "--clear", "-e", "A=1")
      assert_equal 2, status
      assert_match(/--clear cannot be used with -e/, err)
      status, _, err = cli("disk", "config", disk, "-e", "NOVALUE")
      assert_equal 2, status
      assert_match(/-e NOVALUE: expected NAME=VALUE/, err)
    end
  end

  def test_config_bytes_checks_the_format
    assert_raises(RuntimeError) { AkatsukiDisk.config_bytes("not a pair\n") }
    assert_raises(RuntimeError) { AkatsukiDisk.config_bytes("A=\0\n") }
    assert_equal AkatsukiDisk::CONFIG_BLOCKS * AkatsukiDisk::BLOCK, AkatsukiDisk.config_bytes("A=1\n").bytesize
  end
end
