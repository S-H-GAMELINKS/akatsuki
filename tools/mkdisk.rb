# frozen_string_literal: true
#
# Creates an Akatsuki disk image: an MBR and one partition using the whole disk (layout in akatsuki_disk.rb)
#
# The sDDF blk virtualiser reads the MBR (or GPT) and exposes partitions to clients.
# Partition start and size are multiples of the sDDF transfer unit (4096 bytes = 8 sectors of 512 bytes).
# The contents (file system) are left empty. On first boot the fs PD formats it as FAT with FatFs
# (sDDF's tools/mkvirtdisk uses fdisk and mkfs.fat, but they may not be in the build environment, so they are not used).
#
# The start of the partition is the config area (environment variables such as secrets). If an env file is given, it is written there
# (use diskconfig.rb to rewrite it later). The first line of the config area also serves as the Akatsuki data disk marker,
# so it is written even without config (Akatsuki does not use unmarked disks, so the boot disk is never mistaken for it and destroyed).
#
# Usage: ruby mkdisk.rb <output file> <size (MiB)> [env file]

require_relative "akatsuki_disk"

SECTOR = AkatsukiDisk::SECTOR
ALIGN = 4096 / SECTOR   # sDDF transfer unit
START_LBA = 2048        # conventional partition start (1MiB)
PARTITION_TYPE = 0x0C   # FAT32 (LBA). FatFs picks FAT12/16/32 by size, but the type value is not checked

path, size_mib, config = ARGV
abort "usage: mkdisk.rb <output> <size in MiB> [env file]" unless size_mib
size_mib = Integer(size_mib)
total = size_mib * 1024 * 1024 / SECTOR
count = (total - START_LBA) / ALIGN * ALIGN
abort "disk is too small" if count <= AkatsukiDisk::CONFIG_BLOCKS * AkatsukiDisk::BLOCK / SECTOR

mbr = "\0".b * SECTOR
# Partition entry (16 bytes): status, CHS start (unused), type, CHS end (unused), LBA start, sector count
entry = [0x00, "\xfe\xff\xff".b, PARTITION_TYPE, "\xfe\xff\xff".b, START_LBA, count].pack("Ca3Ca3VV")
mbr[446, 16] = entry
mbr[510, 2] = "\x55\xaa".b

File.open(path, "w+b") do |f|
  f.write(mbr)
  f.truncate(total * SECTOR) # the rest is 0 (sparse file)
  # Write even if the config is empty (the first line serves as the Akatsuki data disk marker)
  AkatsukiDisk.write_config(f, config ? File.read(config) : nil)
end
puts "#{path}: #{size_mib} MiB, MBR partition 0 at LBA #{START_LBA}, #{count} sectors (FAT formatted on first boot)"
puts "#{path}: config area: #{config ? AkatsukiDisk.names(File.read(config)).join(", ") : "empty"}"
