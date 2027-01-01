# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "uri"
require_relative "bundle"

module Akatsuki
  # Gather the gems (.gem files) in Gemfile.lock (the gem-fetching part of Docker's bundle install)
  #
  # Gems not in the cache are looked for in this order:
  #   1. Local .gem stores (sources: akatsuki build's --gems, and vendor/gems/rails in the image). Copied
  #   2. Gemfile.lock's remote (https://rubygems.org/ by default). Fetches <remote>/gems/<name>-<version>.gem
  # Both are verified by SHA-256: the value in Gemfile.lock's CHECKSUMS if present, otherwise the value from the
  # rubygems.org API.
  #
  # Fetches ruby-platform gems (which build C extensions from source). Even if Gemfile.lock only has per-platform
  # versions (x86_64-linux-gnu, etc., prebuilt for glibc), it fetches the ruby gem of the same version (bundle.rb).
  class Gems
    class Error < StandardError; end

    MAX_REDIRECTS = 5

    def initialize(gemfile:, cache:, sources: [], without: [], offline: false, log: $stdout)
      @gemfile = File.expand_path(gemfile)
      @lockfile = File.join(File.dirname(@gemfile), "Gemfile.lock")
      @cache = File.expand_path(cache)
      @sources = sources.map { |s| File.expand_path(s) }.select { |s| File.directory?(s) }.uniq - [@cache]
      @without = without
      @offline = offline
      @log = log
    end

    # Gather the missing gems and return a list of [name, version]
    def fetch
      wanted = Bundle.wanted_gems(gemfile: @gemfile, without: @without)
      sums = Bundle.lock_checksums(@lockfile)
      remote = Bundle.lock_remote(@lockfile)
      git = Bundle.lock_git_sources(@lockfile)
      FileUtils.mkdir_p(@cache)
      copied = downloaded = cloned = 0
      wanted.each do |name, version|
        file = Bundle.gem_file(name, version, git)
        dest = File.join(@cache, file)
        if git[name]
          next if File.exist?(dest)
          raise Error, "#{file} is not in #{@cache} (a git gem; offline)" if @offline

          build_git_gem(name, version, git[name], dest)
          cloned += 1
          next
        end
        expected = sums[file.delete_suffix(".gem")]
        next if File.exist?(dest) && (expected.nil? || sha256(dest) == expected)

        if (src = @sources.map { |d| File.join(d, file) }.find { |p| File.exist?(p) })
          verify!(src, expected || remote_sha(remote, name, version, quiet: true), file)
          FileUtils.cp(src, dest)
          copied += 1
        else
          raise Error, "#{file} is not in #{([@cache] + @sources).join(', ')} (offline)" if @offline

          download(remote, name, version, dest, expected)
          downloaded += 1
        end
      end
      @log.puts "akatsuki gems: #{wanted.size} gems in #{@cache} (#{copied} copied, #{downloaded} downloaded" \
                "#{", #{cloned} from git" if cloned.positive?})"
      wanted
    rescue Bundle::Error => e
      raise Error, e.message
    end

    private

    # Git gems (the GIT section of Gemfile.lock): check out remote at the revision in Gemfile.lock and build a .gem from
    # the gemspec (like bundle install checking out a git gem). gemspecs often use git ls-files, so read it while .git
    # is still there. Git gems with C extensions are not supported yet
    def build_git_gem(name, version, src, dest)
      require "open3"
      require "tmpdir"
      require "rubygems/package"
      @log.puts "akatsuki gems: git #{src.remote} at #{src.revision[0, 12]} (#{name})"
      Dir.mktmpdir("akatsuki-git-") do |tmp|
        repo = File.join(tmp, "repo")
        git = ->(*args, chdir: tmp) do
          out, st = Open3.capture2e("git", *args, chdir: chdir)
          raise Error, "git #{args.join(' ')} failed (#{name}):\n#{out}" unless st.success?
        end
        begin
          git.("init", "-q", repo)
          git.("fetch", "-q", "--depth", "1", src.remote, src.revision, chdir: repo)
          git.("checkout", "-q", src.revision, chdir: repo)
        rescue Errno::ENOENT
          raise Error, "#{name} comes from git (#{src.remote}); git is not installed"
        end
        glob = src.glob || "{,*,*/*}.gemspec" # Bundler's default
        path = Dir.glob(glob, base: repo).map { |g| File.join(repo, g) }
                  .find { |g| File.basename(g, ".gemspec") == name }
        raise Error, "#{name}: no #{name}.gemspec in #{src.remote} (#{glob})" unless path

        spec = Dir.chdir(File.dirname(path)) { Gem::Specification.load(path) }
        raise Error, "#{name}: cannot load #{path}" unless spec
        raise Error, "#{name}: Gemfile.lock has #{version}, the gemspec has #{spec.version}" unless spec.version.to_s == version
        raise Error, "#{name}: git gems with C extensions are not supported yet" unless spec.extensions.empty?

        built = Dir.chdir(File.dirname(path)) { Gem::Package.build(spec, true) }
        FileUtils.mv(File.join(File.dirname(path), built), dest)
      end
    end

    def sha256(path) = Digest::SHA256.file(path).hexdigest

    def verify!(path, expected, file)
      return if expected.nil?

      actual = sha256(path)
      raise Error, "#{file}: SHA-256 mismatch (expected #{expected}, got #{actual})" unless actual == expected
    end

    def download(remote, name, version, dest, expected)
      url = URI.join(remote.end_with?("/") ? remote : "#{remote}/", "gems/#{name}-#{version}.gem")
      expected ||= remote_sha(remote, name, version)
      @log.puts "akatsuki gems: downloading #{url}"
      tmp = "#{dest}.part"
      File.binwrite(tmp, get(url))
      if expected
        verify!(tmp, expected, File.basename(dest))
      else
        @log.puts "akatsuki gems: warning: no checksum for #{name}-#{version} (not in Gemfile.lock CHECKSUMS)"
      end
      File.rename(tmp, dest)
    ensure
      FileUtils.rm_f(tmp) if tmp
    end

    # SHA-256 from the rubygems.org API (when Gemfile.lock has no CHECKSUMS). Not used for other remotes
    def remote_sha(remote, name, version, quiet: false)
      return nil unless URI(remote).host == "rubygems.org"
      return nil if @offline

      JSON.parse(get(URI("https://rubygems.org/api/v2/rubygems/#{name}/versions/#{version}.json?platform=ruby")))["sha"]
    rescue Error, JSON::ParserError => e
      raise if !quiet && e.is_a?(Error)

      nil
    end

    def get(uri, redirects = 0)
      begin
        require "net/http"
        require "openssl" if uri.scheme == "https"
      rescue LoadError => e
        raise Error, "cannot download #{uri}: #{e.message} (this Ruby has no OpenSSL; use the builder image, " \
                     "or put the .gem files in a directory and pass --gems DIR)"
      end
      res = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https", open_timeout: 30, read_timeout: 120) do |h|
        h.request(Net::HTTP::Get.new(uri, "User-Agent" => "akatsuki"))
      end
      case res
      when Net::HTTPSuccess then res.body
      when Net::HTTPRedirection
        raise Error, "too many redirects for #{uri}" if redirects >= MAX_REDIRECTS

        get(URI.join(uri, res["location"]), redirects + 1)
      else
        raise Error, "cannot download #{uri}: HTTP #{res.code}"
      end
    rescue Error
      raise
    rescue StandardError => e # name resolution, connection, timeout, TLS, etc.
      raise Error, "cannot download #{uri}: #{e.class}: #{e.message}"
    end
  end
end
