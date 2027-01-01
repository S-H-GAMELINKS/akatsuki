#!/usr/bin/env ruby
# frozen_string_literal: true
#
# For measurement: load memstat.rb, then start Puma with config/puma.rb (2026-12-25). Akatsuki has no RUBYOPT
# (it does not go through the ruby command's startup), so copy this into the app's config/ and run it as a one-off task of akatsuki run
# ("Memory breakdown" in the README). On the Docker side, memstat.rb is loaded with RUBYOPT=-r
require "bundler/setup"
require_relative "akatsuki_memstat"
ARGV.replace(%w[-C config/puma.rb])
$0 = "puma"
load Gem.bin_path("puma", "puma")
