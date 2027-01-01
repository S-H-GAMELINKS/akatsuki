# frozen_string_literal: true
#
# The equivalent of `bundle install` when building a Docker image
#
# From the app's Gemfile and Gemfile.lock and pre-fetched .gem files, creates the install layout that Bundler
# reads at run time:
#
#   <out>/ruby/4.0.0/gems/<name-version>/                 gem files (excluding C sources and tests)
#   <out>/ruby/4.0.0/specifications/<name-version>.gemspec
#   <out>/ruby/4.0.0/extensions/<platform>/<api>/<name-version>/gem.build_complete   only for gems with C extensions
#
# C extensions are not built here. They are statically linked into the ruby PD (akatsuki gemext; ../lib/akatsuki/gemext.rb),
# so only the "built" marker (gem.build_complete) is placed. RubyGems and Bundler refuse to use a gem without this marker,
# treating its extensions as "not built".
#
# Which gems to install is decided by ../lib/akatsuki/bundle.rb (shared with akatsuki gemext).
#
# Usage:
#   ruby bundle_install.rb --gemfile app/Gemfile --gems ../vendor/gems/rails --out build/rootfs/usr/local/bundle \
#     --platform x86_64-linux-musl --api 4.0.0-static --ruby-version 4.0.0 --without development:test

require "fileutils"
require "optparse"
require "rubygems/package"
require_relative "../lib/akatsuki/bundle"

opts = { without: [] }
OptionParser.new do |o|
  o.on("--gemfile PATH") { |v| opts[:gemfile] = v }
  o.on("--gems DIR") { |v| opts[:gems] = v }
  o.on("--out DIR") { |v| opts[:out] = v }
  o.on("--platform NAME") { |v| opts[:platform] = v }
  o.on("--api VERSION") { |v| opts[:api] = v }
  o.on("--ruby-version VERSION") { |v| opts[:ruby_version] = v }
  o.on("--without GROUPS") { |v| opts[:without] = v.split(/[:\s,]+/).map(&:to_sym) }
end.parse!
%i[gemfile gems out platform api ruby_version].each { |k| abort "missing --#{k.to_s.tr('_', '-')}" unless opts[k] }

# Directories in a gem (directly under the gem root) that are not installed because they are not used at run time
EXCLUDE_DIRS = %w[ext ports patches gumbo-parser src include test tests spec sig rbi doc docs exe bin].freeze
# Documents in a gem that are not installed because they are not used at run time (2026-12-26; Akatsuki puts the whole
# archive in memory; about 5.6MiB for Mastodon):
# README, CHANGELOG etc. directly under the gem root, and .md, .rdoc, .markdown anywhere. License documents (LICENSE, COPYING, etc.)
# are kept, since they must accompany a distributed gem. Data (.json, .yml, .txt, certificates, etc.) is kept too
DOC_FILES_AT_ROOT = /\A(README|CHANGELOG|CHANGES|HISTORY|NEWS|CONTRIBUTING|CONTRIBUTORS|CODE_OF_CONDUCT|SECURITY|UPGRADING|
                       Rakefile|Gemfile)([.\-_].*)?\z/xi
DOC_EXTENSIONS = %w[.md .rdoc .markdown].freeze
LICENSE_FILES = /\A(LICEN[CS]E|COPYING|MIT-LICENSE|NOTICE|LEGAL|BSDL|GPL|COPYRIGHT)/i

# Deletes documents in a gem and returns the bytes removed. A .gemspec directly under the gem root is deleted unless keep_gemspec
# (Bundler reads the one in specifications/; git gems read the gemspec in the checkout, so it is kept)
def strip_docs(dir, keep_gemspec:)
  freed = 0
  Dir.glob("**/*", File::FNM_DOTMATCH, base: dir).each do |rel|
    path = File.join(dir, rel)
    next unless File.file?(path) && !File.symlink?(path)

    name = File.basename(rel)
    next if name.match?(LICENSE_FILES) || name.end_with?(".rb") # never delete Ruby files (readme_helper.rb etc.)

    at_root = !rel.include?("/")
    doc = DOC_EXTENSIONS.include?(File.extname(name).downcase) ||
          (at_root && name.match?(DOC_FILES_AT_ROOT)) ||
          (at_root && !keep_gemspec && name.end_with?(".gemspec"))
    next unless doc

    freed += File.size(path)
    File.delete(path)
  end
  freed
end

begin
  wanted = Akatsuki::Bundle.wanted_gems(gemfile: opts[:gemfile], without: opts[:without])
  lockfile = File.join(File.dirname(opts[:gemfile]), "Gemfile.lock")
  all = Akatsuki::Bundle.lock_specs(lockfile).keys
  git = Akatsuki::Bundle.lock_git_sources(lockfile)
rescue Akatsuki::Bundle::Error => e
  abort "bundle_install.rb: #{e.message}"
end

# ---- Install ----

base = File.join(opts[:out], "ruby", opts[:ruby_version])
FileUtils.rm_rf(opts[:out])
%w[gems specifications].each { |d| FileUtils.mkdir_p(File.join(base, d)) }
ext_base = File.join(base, "extensions", opts[:platform], opts[:api])

with_ext = []
docs_freed = 0
from_git = []
ffi_libs = []
wanted.each do |name, version|
  path = File.join(opts[:gems], Akatsuki::Bundle.gem_file(name, version, git))
  abort "bundle_install.rb: #{path} not found" unless File.exist?(path)
  package = Gem::Package.new(path)
  spec = package.spec
  if (src = git[name])
    # git gems: placed at the checkout location Bundler looks for at run time (bundler/gems/<repo>-<commit>), with a gemspec
    # that is already evaluated and fixed (no git ls-files etc.). git is not needed at run time
    dir = File.join(base, "bundler", "gems", src.dir_name)
    package.extract_files(dir)
    docs_freed += strip_docs(dir, keep_gemspec: true)
    File.write(File.join(dir, "#{name}.gemspec"), spec.to_ruby)
    from_git << "#{spec.full_name} (#{src.dir_name})"
    next
  end
  dir = File.join(base, "gems", spec.full_name)
  package.extract_files(dir)
  # Library name from the ffi-compiler Rakefile (read before ext/ is removed)
  libs = spec.extensions.select { |e| File.basename(e) == "Rakefile" && File.file?(File.join(dir, e)) }
                        .filter_map { |e| Akatsuki::Bundle.ffi_compiler_library(File.read(File.join(dir, e))) }
  # Keep the gem's executables directory (spec.bindir; e.g. puma's bin/puma). bundle exec <command> loads it
  # (Mastodon's CMD is bundle exec puma)
  (EXCLUDE_DIRS - [spec.bindir.to_s]).each { |d| FileUtils.rm_rf(File.join(dir, d)) }
  docs_freed += strip_docs(dir, keep_gemspec: false)
  File.write(File.join(base, "specifications", "#{spec.full_name}.gemspec"), spec.to_ruby_for_cache)
  next if spec.extensions.empty?

  with_ext << spec.full_name
  FileUtils.mkdir_p(File.join(ext_base, spec.full_name))
  File.write(File.join(ext_base, spec.full_name, "gem.build_complete"), "")
  # Library from the ffi-compiler Rakefile (llhttp-ext of llhttp-ffi): statically linked into the Ruby PD (akatsuki gemext).
  # ffi-compiler's Loader.find looks for lib<name>.so in the extension directory (spec.extension_dir) before passing it to ffi_lib,
  # so place a marker file. dlopen (runtime/ruby/dl.c) looks only at the name and does not read the contents
  libs.each do |lib|
    File.write(File.join(ext_base, spec.full_name, "lib#{lib}.so"),
               "akatsuki: #{lib} is linked into the Ruby PD statically (runtime/ruby/dl.c)\n")
    ffi_libs << "#{lib} (#{spec.full_name})"
  end
end

files = Dir.glob("**/*", File::FNM_DOTMATCH, base: base).count { |f| File.file?(File.join(base, f)) }
puts "bundle_install.rb: #{wanted.size} gems (#{with_ext.size} with C extensions), #{files} files -> #{opts[:out]}"
puts format("  documents left out (README, CHANGELOG, *.md, ...): %.1f MiB", docs_freed / 1048576.0)
puts "  without groups #{opts[:without].join(', ')}: #{(all - wanted.map(&:first)).sort.join(', ')}"
puts "  C extensions (linked statically): #{with_ext.join(', ')}"
puts "  from git: #{from_git.join(', ')}" unless from_git.empty?
puts "  ffi libraries (linked statically): #{ffi_libs.join(', ')}" unless ffi_libs.empty?
