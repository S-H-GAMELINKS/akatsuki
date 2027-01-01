# frozen_string_literal: true
#
# Shared parts of the Akatsuki disk image (used by mkdisk.rb and diskconfig.rb)
#
# Layout (keep in sync with runtime/include/fs_protocol.h):
#   LBA 0                MBR (one partition)
#   start of partition 0 config area (FS_CONFIG_BLOCKS x 4096 bytes; environment variables such as secrets).
#                        The last block is the restart state (FS_RESTART_BLOCK in fs_protocol.h; written by Akatsuki).
#                        Rewriting the config area resets it to 0 (a config change counts as a fresh boot)
#   after that           FAT volume (formatted by the fs PD on first boot)

module AkatsukiDisk
  SECTOR = 512
  BLOCK = 4096                   # sDDF transfer unit
  CONFIG_BLOCKS = 64             # FS_CONFIG_BLOCKS in fs_protocol.h
  CONFIG_MAGIC = "AKATSUKI-CONFIG 1\n".b # FS_CONFIG_MAGIC in fs_protocol.h
  CONFIG_MAX = 65_536            # FS_DATA_MAX in fs_protocol.h (payload limit)

  module_function

  # Start (LBA) and size (sectors) of the first MBR partition
  def partition0(io)
    io.seek(0)
    mbr = io.read(SECTOR)
    raise "not an MBR disk" unless mbr && mbr.bytesize == SECTOR && mbr[510, 2] == "\x55\xaa".b

    start, count = mbr[446 + 8, 8].unpack("VV")
    raise "partition 0 is empty" if count.zero?

    [start, count]
  end

  # Turns an env file (NAME=VALUE; # lines and empty lines are allowed) into the contents of the config area
  def config_bytes(env_text)
    body = env_text.b
    raise "the config file must not contain NUL" if body.include?("\0")
    raise "the config file is too large (#{body.bytesize} > #{CONFIG_MAX} bytes)" if body.bytesize > CONFIG_MAX

    body.each_line.with_index(1) do |line, no|
      line = line.chomp
      next if line.empty? || line.start_with?("#")
      raise "line #{no}: expected NAME=VALUE" unless line.match?(/\A[A-Za-z_][A-Za-z0-9_]*=/)
    end
    data = CONFIG_MAGIC + body
    data + ("\0".b * (CONFIG_BLOCKS * BLOCK - data.bytesize))
  end

  # Whether QEMU is using the disk image. While in use, QEMU holds an OFD lock (fcntl) on bytes 100-299 of the image file
  # (block/file-posix.c). Checked so that the config area is not rewritten, and no one-off task is started, while the
  # server's QEMU is running. False when it cannot be checked (e.g. not Linux)
  F_OFD_GETLK = 36
  F_WRLCK = 1
  F_UNLCK = 2
  def in_use?(io)
    return false unless RUBY_PLATFORM.include?("linux")

    lock = [F_WRLCK, IO::SEEK_SET, 100, 200, 0].pack("s!s!x4q!q!i!x4")
    io.fcntl(F_OFD_GETLK, lock)
    lock.unpack1("s!") != F_UNLCK
  rescue SystemCallError, NotImplementedError, ArgumentError
    false
  end

  # Writes the config area (empty if env_text is nil). The FAT volume is not touched.
  # CONFIG_MAGIC at the start is written even when empty (the Akatsuki data disk marker; Akatsuki does not use unmarked disks)
  def write_config(io, env_text)
    raise "the disk image is in use by a running QEMU (stop the server first)" if in_use?(io)

    start, = partition0(io)
    data = config_bytes(env_text || "")
    io.seek(start * SECTOR)
    io.write(data)
  end

  # List of environment variable names (for display; values are not shown)
  def names(env_text)
    env_text.each_line.map(&:chomp).reject { |l| l.empty? || l.start_with?("#") }.map { |l| l.split("=", 2).first }
  end
end
