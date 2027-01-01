# frozen_string_literal: true

# Turns microbenchmark results (MICROBENCH lines) into a table
#
#   ruby compare.rb akatsuki-yjit0.txt akatsuki-yjit1.txt docker-vm-yjit0.txt docker-vm-yjit1.txt
#
# Rather than using the first file as the baseline, prints the ratio of Akatsuki (with YJIT) to Docker (with YJIT) in the last column (below 1 means Akatsuki is faster)
require "json"

files = ARGV
abort "usage: ruby #{$PROGRAM_NAME} FILE..." if files.empty?

runs = files.map do |f|
  line = File.readlines(f).grep(/^MICROBENCH /).last or abort "#{f}: no MICROBENCH line"
  [File.basename(f, ".txt"), JSON.parse(line.delete_prefix("MICROBENCH "))]
end
names = runs.first[1]["results"].keys
# File names are LABEL-akatsuki-yjit1.txt, LABEL-docker-vm-yjit1.txt, etc. (bench/run.rb)
ak = runs.find { |n, _| n.include?("akatsuki") && n.end_with?("yjit1") }
dk = runs.find { |n, _| n.include?("docker") && n.end_with?("yjit1") }

puts "| Benchmark | #{runs.map(&:first).join(' | ')} |#{' Akatsuki / Docker (YJIT) |' if ak && dk}"
puts "|---|#{'---|' * runs.size}#{'---|' if ak && dk}"
names.each do |name|
  cells = runs.map { |_, r| (v = r["results"][name]) ? format("%.2f", v["median_ms"]) : "-" }
  ratio = if ak && dk && ak[1]["results"][name] && dk[1]["results"][name]
            format(" %.2f |", ak[1]["results"][name]["median_ms"] / dk[1]["results"][name]["median_ms"])
          end
  puts "| #{name} | #{cells.join(' | ')} |#{ratio}"
end
runs.each { |n, r| puts "- #{n}: #{r['ruby']} (YJIT #{r['yjit'] ? 'on' : 'off'})" }
