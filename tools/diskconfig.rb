# frozen_string_literal: true
#
# Rewrites the config area of an Akatsuki disk (environment variables such as secrets; the equivalent of Docker's docker run -e)
#
# The FAT volume (/rails/storage data) is not touched, so secrets can be replaced while keeping the data.
# Secrets are never put in the boot image (loader.img). The deployment tool (akatsuki deploy) is planned to use this when creating disks.
#
# Usage: ruby diskconfig.rb <disk image> <env file>   # write
#        ruby diskconfig.rb <disk image> --clear      # clear
# Both write the Akatsuki data disk marker (the first line of the config area). Old unmarked disks can get one with --clear

require_relative "akatsuki_disk"

disk, config = ARGV
abort "usage: diskconfig.rb <disk image> <env file | --clear>" unless config

begin
  File.open(disk, "r+b") do |io|
    if config == "--clear"
      AkatsukiDisk.write_config(io, nil)
      puts "#{disk}: config area cleared"
    else
      text = File.read(config)
      AkatsukiDisk.write_config(io, text)
      puts "#{disk}: config area written (#{AkatsukiDisk.names(text).join(', ')})"
    end
  end
rescue RuntimeError => e
  abort "#{disk}: #{e.message}"
end
