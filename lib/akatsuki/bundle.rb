# frozen_string_literal: true

module Akatsuki
  # Decide which gems (names and versions) to install from Gemfile and Gemfile.lock (the first half of Docker's bundle
  # install)
  #
  # The gems to install are those in Gemfile.lock, minus the ones used only by excluded groups (same as BUNDLE_WITHOUT)
  # and the ones not used on this platform (limited to windows etc. with platforms:).
  #
  # Does not rely on Bundler itself (so it works even if the build environment's Ruby lacks Bundler).
  # Only the part of the Gemfile DSL used here (source, gem, group, platforms) is interpreted.
  module Bundle
    class Error < StandardError; end

    # Gemfile DSL (only the part we use)
    class GemfileDsl
      Dep = Struct.new(:name, :groups, :platforms)
      # optional: names from group :x, optional: true (Bundler does not install them unless named in BUNDLE_WITH;
      # Mastodon's pam_authentication)
      attr_reader :deps, :optional

      def initialize
        @deps = []
        @groups = [:default]
        @platforms = []
        @optional = []
      end

      def source(*)
        yield if block_given?
      end

      def ruby(*) = nil
      def git_source(*) = nil
      def gemspec(*) = raise(Error, "gemspec in Gemfile is not supported")

      def gem(name, *_versions, **o)
        groups = Array(o[:group] || o[:groups]).map(&:to_sym)
        groups = @groups if groups.empty?
        platforms = Array(o[:platforms] || o[:platform]).map(&:to_sym) + @platforms
        @deps << Dep.new(name, groups, platforms)
      end

      def group(*names, **o)
        @optional |= names.map(&:to_sym) if o[:optional]
        saved, @groups = @groups, names.map(&:to_sym)
        yield
      ensure
        @groups = saved
      end

      def platforms(*names)
        saved, @platforms = @platforms, @platforms + names.map(&:to_sym)
        yield
      ensure
        @platforms = saved
      end
      alias platform platforms
    end

    # Whether the gem is used on CRuby (MRI). Used if there is no platforms: option
    RUBY_PLATFORMS = %i[ruby mri].freeze

    module_function

    # specs in Gemfile.lock's GEM section: name => [version, list of dependency names]
    #
    # Per-platform versions (nokogiri (1.19.7-x86_64-linux-gnu), etc., prebuilt for glibc) cannot be used on Akatsuki,
    # so they are treated as the ruby-platform gem of the same version (which builds its C extension from source).
    # Dependencies are merged across all platforms
    def lock_specs(lockfile) = parse_specs(File.read(lockfile))

    # Body of lock_specs (from the Gemfile.lock string)
    def parse_specs(text)
      specs = {}
      current = nil
      in_specs = false
      text.each_line do |line|
        if line.start_with?("  specs:")
          in_specs = true
        elsif line.strip.empty? || line !~ /^ /
          in_specs = false
        elsif in_specs && line =~ /^    (\S+) \(([^)]+)\)$/
          name = $1
          version = $2.split("-", 2).first
          if specs[name] && specs[name][0] != version
            raise Error, "#{name} is locked at different versions for different platforms (#{specs[name][0]}, #{version})"
          end

          current = specs[name] ||= [version, []]
        elsif in_specs && line =~ /^      (\S+)/
          current[1] << $1 unless current[1].include?($1)
        end
      end
      specs
    end

    # CHECKSUMS in Gemfile.lock (ruby-platform gems only): "name-version" => SHA-256
    def lock_checksums(lockfile)
      sums = {}
      in_sums = false
      File.read(lockfile).each_line do |line|
        if line.start_with?("CHECKSUMS")
          in_sums = true
        elsif line !~ /^ /
          in_sums = false
        elsif in_sums && line =~ /^  (\S+) \(([^)\s-]+)\) sha256=([0-9a-f]{64})$/
          sums["#{$1}-#{$2}"] = $3
        end
      end
      sums
    end

    # remote of Gemfile.lock's GEM section (where gems are fetched from)
    def lock_remote(lockfile)
      File.read(lockfile)[/^GEM\n  remote: (\S+)/, 1] || "https://rubygems.org/"
    end

    # GIT sections of Gemfile.lock (gems installed with gem 'x', git: / github:): name => { remote:, revision:, glob: }
    GitSource = Struct.new(:remote, :revision, :glob, keyword_init: true) do
      # Name of the checkout directory Bundler looks for at run time (same as Bundler::Source::Git#base_name and
      # shortref_for_path): <BUNDLE_PATH>/ruby/<version>/bundler/gems/<repository name>-<first 12 digits of the commit>
      def dir_name
        base = File.basename(remote.sub(%r{^(\w+://)?([^/:]+:)?(//\w*/)?(\w*/)*}, ""), ".git")
        "#{base}-#{revision[0, 12]}"
      end
    end

    def lock_git_sources(lockfile)
      sources = {}
      File.read(lockfile).split(/\n(?=\S)/).each do |section|
        next unless section.start_with?("GIT\n")

        remote = section[/^  remote: (\S+)/, 1]
        revision = section[/^  revision: (\h{40})/, 1]
        raise Error, "Gemfile.lock: a GIT section without remote or revision" unless remote && revision

        src = GitSource.new(remote: remote, revision: revision, glob: section[/^  glob: (\S+)/, 1])
        section.scan(/^    (\S+) \(/) { |(name)| sources[name] = src }
      end
      sources
    end

    # Name of the library that ffi-compiler's Rakefile (FFI::Compiler::CompileTask.new("llhttp-ext")) builds. nil
    # otherwise.
    # A library the gem builds itself for ffi; akatsuki gemext links it statically (runtime/ruby/dl.c)
    def ffi_compiler_library(rakefile_text)
      rakefile_text[/FFI::Compiler::CompileTask\.new\(\s*["']([^"']+)["']/, 1]
    end

    # Name of the .gem in the gem store (gems/ of akatsuki build). Git gems get the commit appended so they
    # do not mix with the rubygems.org gem of the same name and version
    def gem_file(name, version, git_sources)
      src = git_sources[name]
      src ? "#{name}-#{version}-git-#{src.revision[0, 12]}.gem" : "#{name}-#{version}.gem"
    end

    # gems.without in akatsuki.yaml: remove gems from the contents of Gemfile and Gemfile.lock. Returns [Gemfile,
    # Gemfile.lock, names of the removed gems (including gems used only by the removed gems)].
    # In the Gemfile, delete the gem's line (gem "name" ..., including lines continued by a trailing ,). A name not in
    # the Gemfile is an error.
    # In Gemfile.lock, delete it from DEPENDENCIES, and delete gems no longer reachable from the remaining dependencies
    # from specs and CHECKSUMS.
    # GIT and PATH sections whose gems were all deleted are deleted entirely
    def remove_gems(gemfile, lock, names)
      kept = []
      found = []
      continued = false
      gemfile.each_line do |line|
        if continued
          continued = line.sub(/#.*/, "").rstrip.end_with?(",")
          next
        end
        if (m = line.match(/\A\s*gem\s*\(?\s*["']([^"']+)["']/)) && names.include?(m[1])
          found << m[1]
          continued = line.sub(/#.*/, "").rstrip.end_with?(",")
          next
        end
        kept << line
      end
      missing = names - found
      raise Error, "gems.without: #{missing.join(', ')} not in the Gemfile (list gems the Gemfile names)" unless missing.empty?

      specs = parse_specs(lock)
      deps = lock[/^DEPENDENCIES\n((?:  .*\n?)*)/, 1].to_s.scan(/^  ([^\s!(]+)/).flatten
      reachable = []
      queue = deps - names
      until queue.empty?
        n = queue.shift
        next if reachable.include?(n) || !specs.key?(n)

        reachable << n
        queue.concat(specs[n][1])
      end
      drop = (specs.keys - reachable) | names
      sections = lock.split(/\n(?=\S)/).filter_map do |section|
        head = section.lines.first.to_s.strip
        case head
        when "GIT", "PATH", "GEM"
          out = []
          skip = false
          section.each_line do |l|
            if (m = l.match(/^    (\S+) \(/))
              skip = drop.include?(m[1])
            elsif !l.start_with?("      ")
              skip = false
            end
            out << l unless skip
          end
          next nil if head != "GEM" && out.none? { |l| l.match?(/^    \S+ \(/) }

          out.join
        when "DEPENDENCIES"
          section.lines.reject { |l| (m = l.match(/^  ([^\s!(]+)/)) && drop.include?(m[1]) }.join
        when "CHECKSUMS"
          section.lines.reject { |l| (m = l.match(/^  (\S+) \(/)) && drop.include?(m[1]) }.join
        else section
        end
      end
      [kept.join, sections.join("\n"), drop.sort]
    end

    # List of [name, version] of the gems to install (sorted by name)
    def wanted_gems(gemfile:, without: [])
      dsl = GemfileDsl.new
      dsl.instance_eval(File.read(gemfile), gemfile)
      used = ->(dep) { dep.platforms.empty? || dep.platforms.intersect?(RUBY_PLATFORMS) }
      # Optional groups are excluded unless in BUNDLE_WITH (same as Bundler)
      with = ENV.fetch("BUNDLE_WITH", "").split(/[:\s,]+/).reject(&:empty?).map(&:to_sym)
      without = without + (dsl.optional - with)
      roots = dsl.deps.select { |d| used.(d) && !(d.groups - without).empty? }.map(&:name)

      specs = lock_specs(File.join(File.dirname(gemfile), "Gemfile.lock"))
      wanted = []
      queue = roots.dup
      until queue.empty?
        name = queue.shift
        next if wanted.include?(name) || !specs.key?(name)

        wanted << name
        queue.concat(specs[name][1])
      end
      wanted.sort.map { |name| [name, specs[name][0]] }
    end
  end
end
