# frozen_string_literal: true
#
# Packs the files in a directory into a CPIO archive (newc format)
#
# Same format that fs.c in the ruby PD reads: entries are files only, and names have no leading /.
# Names are sorted (fs.c's directory listing relies on files under the same directory being contiguous).
# Written in Ruby so it works without the cpio command (runs with the build environment's Ruby).
#
# Usage: ruby mkarchive.rb <directory> <output file>

root, output = ARGV
abort "usage: mkarchive.rb <directory> <output>" unless output

def pad4(n) = (4 - n % 4) % 4

def entry(name, data, ino, mode)
  encoded = name.b + "\0".b
  fields = [
    ino,          # ino
    mode,         # mode
    0, 0,         # uid, gid
    1,            # nlink
    0,            # mtime (0 for reproducibility)
    data.bytesize, # filesize
    0, 0, 0, 0,   # devmajor, devminor, rdevmajor, rdevminor
    encoded.bytesize, # namesize
    0             # check
  ]
  out = "070701".b + fields.map { |f| format("%08x", f) }.join.b + encoded
  out << ("\0" * pad4(out.bytesize))
  out << data
  out << ("\0" * pad4(data.bytesize))
  out
end

names = Dir.glob("**/*", File::FNM_DOTMATCH, base: root)
           .select { |n| File.file?(File.join(root, n)) }
           .map { |n| n.b }
           .sort

blob = +"".b
names.each.with_index(1) do |name, ino|
  blob << entry(name, File.binread(File.join(root, name)), ino, 0o100644)
end
blob << entry("TRAILER!!!", "".b, 0, 0)
File.binwrite(output, blob)
puts "#{output}: #{names.size} files, #{blob.bytesize} bytes"
