# frozen_string_literal: true
#
# Creates gemspecs for the CRuby default gems
#
# CRuby's make install (tool/rbinstall.rb) places gemspecs for the standard libraries that are versioned as gems (default gems)
# in <Gem.default_dir>/specifications/default/. Bundler finds itself through this gemspec
# (Gem.bin_path("bundler", "bundle", VERSION) in bundler/setup), so it cannot start without it.
# The ruby PD does not run make install (CRuby builds only static libraries), so the same files are created here.
#
# As in load_gemspec of rbinstall.rb, git calls in the gemspec are replaced with empty arrays before evaluation.
#
# Usage: ruby default_specs.rb <CRuby source> <output dir (specifications/default)>
# The gemspec date is CRuby's release date (revision.h in the source), as with make install

require "fileutils"
require "rubygems"

src, out = ARGV
abort "usage: default_specs.rb <ruby-src> <out>" unless out
revision = File.read(File.join(src, "revision.h"))
year, month, day = %w[YEAR MONTH DAY].map { |k| revision[/^#define RUBY_RELEASE_#{k} (\d+)/, 1].to_i }
release_date = format("%04d-%02d-%02d", year, month, day)
FileUtils.mkdir_p(out)

written = []
failed = []
Dir.glob("{lib,ext}/**/*.gemspec", base: src).sort.each do |rel|
  next if rel.start_with?("ext/win32/") # Windows only (make install also skips them outside Windows)
  path = File.join(src, rel)
  code = File.read(path, encoding: "utf-8")
  code.gsub!(/^ *#.*/, "")
  code.gsub!(/(?:`git[^`]*`|%x\[git[^\]]*\])\.split(\([^)]*\))?/m) { "[]" } or
    code.gsub!(/IO\.popen\(.*git.*?\)/) { "[] || itself" }
  spec = begin
    Dir.chdir(File.dirname(path)) { eval(code, binding, path) } # rubocop:disable Security/Eval
  rescue Errno::ENOENT
    # lib/ipaddr.gemspec assumes the gem repository layout if a gemspec is in the current directory,
    # so evaluate it again from the root of the CRuby source
    Dir.chdir(src) { eval(code, binding, path) } # rubocop:disable Security/Eval
  end
  raise TypeError, "#{rel} is not a Gem::Specification" unless spec.is_a?(Gem::Specification)

  spec.date = release_date
  File.write(File.join(out, "#{spec.full_name}.gemspec"), spec.to_ruby)
  written << spec.full_name
rescue StandardError, ScriptError => e
  failed << "#{rel} (#{e.class}: #{e.message.lines.first.strip})"
end
puts "default_specs.rb: #{written.size} default gem specs -> #{out}"
puts "  failed: #{failed.join(', ')}" unless failed.empty?
