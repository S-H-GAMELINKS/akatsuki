# frozen_string_literal: true

# Fetches upstream sources into vendor/ (rake vendor, make -C builder image).
#
#   ruby tools/vendor.rb [--vendor DIR]
#
# What to fetch is listed in DIR/sources.yml (default vendor/sources.yml). None of it is committed to the repository (.gitignore).
#   - files and gems: fetched files are verified with SHA-256 (DIR/SHA256SUMS and the SHA256SUMS in each gems directory) before placing them.
#     If already present with a matching SHA-256, not fetched. If it does not match, fetched again
#   - unpack: extracted if the destination does not exist
#   - git: shallow-fetches only that commit. If already present, only checks that HEAD is that commit (stops if not;
#     local changes are never discarded)
# Downloads use curl, extraction uses tar and unzip, git uses git (runs on the host, outside the builder image).

require "digest"
require "fileutils"
require "open3"
require "optparse"
require "yaml"

module Vendor
  class Error < StandardError; end

  GEM_URL = "https://rubygems.org/downloads/%s"

  module_function

  def run(dir, out: $stdout)
    sources = YAML.safe_load_file(File.join(dir, "sources.yml")) || {}
    sums = read_sums(File.join(dir, "SHA256SUMS"))
    (sources["files"] || {}).each { |path, url| fetch(dir, path, url, sums.fetch(path) { missing_sum(path) }, out) }
    (sources["gems"] || []).each do |gems|
      read_sums(File.join(dir, gems, "SHA256SUMS")).each do |file, sha|
        fetch(dir, File.join(gems, file), format(GEM_URL, file), sha, out)
      end
    end
    (sources["unpack"] || []).each { |u| unpack(dir, u, out) }
    (sources["git"] || {}).each { |path, g| checkout(dir, path, g.fetch("url"), g.fetch("commit"), out) }
  end

  # "SHA-256  path" lines (lines starting with # and empty lines are skipped)
  def read_sums(path)
    File.readlines(path, chomp: true).each_with_object({}) do |line, h|
      next if line.strip.empty? || line.start_with?("#")

      sha, file = line.split(/\s+\*?/, 2)
      raise Error, "#{path}: bad line: #{line}" unless sha.match?(/\A\h{64}\z/) && file

      h[file] = sha
    end
  end

  def missing_sum(path)
    raise Error, "SHA256SUMS has no entry for #{path}"
  end

  def sha256(path)
    Digest::SHA256.file(path).hexdigest
  end

  def fetch(dir, path, url, sha, out)
    dest = File.join(dir, path)
    return if File.file?(dest) && sha256(dest) == sha

    out.puts "fetch #{path} (#{url})"
    FileUtils.mkdir_p(File.dirname(dest))
    tmp = "#{dest}.tmp"
    sh("curl", "-fsSL", "--retry", "3", "-o", tmp, url)
    got = sha256(tmp)
    if got != sha
      File.delete(tmp)
      raise Error, "#{path}: SHA-256 mismatch (expected #{sha}, got #{got})"
    end
    File.rename(tmp, dest)
  end

  def unpack(dir, spec, out)
    archive = File.join(dir, spec.fetch("archive"))
    into = File.join(dir, spec.fetch("into"))
    return if File.exist?(into)

    out.puts "unpack #{spec['archive']} -> #{spec['into']}"
    tmp = "#{into}.tmp"
    FileUtils.rm_rf(tmp)
    FileUtils.mkdir_p(tmp)
    if archive.end_with?(".zip")
      sh("unzip", "-q", archive, *(spec["only"] ? ["#{spec['only']}/*"] : []), "-d", tmp)
    elsif archive.end_with?(".gem")
      # A .gem is a tar file; its data.tar.gz holds the gem's files
      data, err, st = Open3.capture3("tar", "xOf", archive, "data.tar.gz", binmode: true)
      raise Error, "tar xOf #{archive} data.tar.gz: #{err}" unless st.success?

      _, err, st = Open3.capture3("tar", "xzf", "-", "-C", tmp, stdin_data: data, binmode: true)
      raise Error, "tar xzf (#{archive}): #{err}" unless st.success?
    else
      sh("tar", "xf", archive, "-C", tmp)
    end
    src = spec["only"] ? File.join(tmp, spec["only"]) : tmp
    raise Error, "#{spec['archive']} has no #{spec['only']}/" unless File.directory?(src)

    File.rename(src, into)
    FileUtils.rm_rf(tmp)
  end

  def checkout(dir, path, url, commit, out)
    raise Error, "#{path}: commit must be a full 40-digit hash" unless commit.match?(/\A\h{40}\z/)

    dest = File.join(dir, path)
    if File.exist?(dest)
      head, _, st = Open3.capture3("git", "-C", dest, "rev-parse", "HEAD")
      return if st.success? && head.strip == commit

      raise Error, "#{path} is not at #{commit} (HEAD #{st.success? ? head.strip : 'unknown'}). " \
                   "Move it away and run again to fetch the pinned commit"
    end

    out.puts "git #{path} (#{url} #{commit[0, 12]})"
    tmp = "#{dest}.tmp"
    FileUtils.rm_rf(tmp)
    sh("git", "init", "-q", tmp)
    sh("git", "-C", tmp, "fetch", "-q", "--depth", "1", url, commit)
    sh("git", "-C", tmp, "-c", "advice.detachedHead=false", "checkout", "-q", "--detach", "FETCH_HEAD")
    File.rename(tmp, dest)
  end

  def sh(*cmd)
    _, err, st = Open3.capture3(*cmd)
    raise Error, "#{cmd.join(' ')}: #{err.strip}" unless st.success?
  end
end

if $PROGRAM_NAME == __FILE__
  dir = File.expand_path("../vendor", __dir__)
  OptionParser.new do |p|
    p.banner = "usage: ruby tools/vendor.rb [--vendor DIR]"
    p.on("--vendor DIR", "the vendor directory (default: vendor/ of this repository)") { |v| dir = File.expand_path(v) }
  end.parse!
  begin
    Vendor.run(dir)
  rescue Vendor::Error, KeyError => e
    abort "vendor: #{e.message}"
  end
end
