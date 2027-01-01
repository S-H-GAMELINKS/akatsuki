# frozen_string_literal: true

# Checks the outputs of akatsuki build --output (GitHub Actions CI; works the same way locally).
#
#   ruby integration/check_build.rb OUTPUT_DIR --archive WORK/build/ruby_archive.cpio \
#     [--secret-file FILE]... [--component NAME]... [--gem NAME]...
#
# Checks:
#   - boot.img, loader.img, sel4_32.elf and manifest.json exist, and their sizes and SHA-256 match manifest.json
#   - components in manifest.json include seL4 and CRuby (and the --component names; prefix match), and gems include the --gem names
#   - No secrets in the boot image. The prefill data in the boot image (loader.img) is compressed, so check its source
#     archive (ruby_archive.cpio): no files named master.key, credentials/*.key or *.env, and neither the contents of
#     --secret-file (e.g. the RAILS_MASTER_KEY value) nor a key-shaped assignment "RAILS_MASTER_KEY=<32 hex chars>" appear anywhere
#   - No secret files (*.env such as disk-config.env) in the output directory

require "digest"
require "json"
require "optparse"

module CheckBuild
  FILES = %w[boot.img loader.img sel4_32.elf manifest.json].freeze
  SECRET_NAME = %r{(\A|/)(master\.key|[^/]*\.env)\z|(\A|/)credentials/[^/]*\.key\z}

  module_function

  # File names in a newc-format (070701) cpio archive
  def cpio_names(data)
    names = []
    pos = 0
    while pos + 110 <= data.bytesize
      raise "not a newc cpio at #{pos}" unless data.byteslice(pos, 6) == "070701"

      field = ->(i) { data.byteslice(pos + 6 + (i * 8), 8).to_i(16) }
      filesize = field.call(6)
      namesize = field.call(11)
      name = data.byteslice(pos + 110, namesize - 1)
      break if name == "TRAILER!!!"

      names << name
      pos = align4(align4(pos + 110 + namesize) + filesize)
    end
    names
  end

  def align4(n) = (n + 3) & ~3

  def check(dir, archive:, secret_files: [], components: [], gems: [])
    errors = []
    FILES.each { |f| errors << "#{f} is missing" unless File.file?(File.join(dir, f)) }
    return errors unless errors.empty?

    manifest = JSON.parse(File.read(File.join(dir, "manifest.json")))
    manifest.fetch("files").each do |name, info|
      path = File.join(dir, name)
      errors << "#{name}: size differs from manifest.json" unless File.size(path) == info["size"]
      errors << "#{name}: SHA-256 differs from manifest.json" unless Digest::SHA256.file(path).hexdigest == info["sha256"]
    end
    names = manifest.fetch("components", []).map { |c| c["name"] }
    # Prefix match ("CRuby" matches "CRuby (with YJIT)")
    (["seL4 microkernel", "CRuby"] + components).each do |c|
      errors << "manifest.json components has no #{c}" unless names.any? { |n| n.start_with?(c) }
    end
    gem_names = manifest.fetch("gems", []).map { |g| g["name"] }
    gems.each { |g| errors << "manifest.json gems has no #{g}" unless gem_names.include?(g) }

    Dir.glob("**/*", File::FNM_DOTMATCH, base: dir).each do |f|
      errors << "#{f}: a secret file in the output" if f.match?(SECRET_NAME)
    end

    data = File.binread(archive)
    cpio_names(data).each { |n| errors << "#{n}: a secret file in the archive" if n.match?(SECRET_NAME) }
    # Gem descriptions and template examples (RAILS_MASTER_KEY=$(cat config/master.key) etc.) are not secrets, so only look for key-shaped values
    errors << "a RAILS_MASTER_KEY value appears in the archive" if data.match?(/RAILS_MASTER_KEY=["']?\h{32}(?!\h)/n)
    secret_files.each do |f|
      value = File.read(f).strip
      next if value.empty?

      errors << "the contents of #{f} appear in the archive" if data.include?(value)
    end
    errors
  end
end

if $PROGRAM_NAME == __FILE__
  opts = { archive: nil, secret_files: [], components: [], gems: [] }
  OptionParser.new do |p|
    p.banner = "usage: ruby integration/check_build.rb OUTPUT_DIR --archive CPIO [options]"
    p.on("--archive CPIO", "the archive put into the boot image (WORK/build/ruby_archive.cpio)") { |v| opts[:archive] = v }
    p.on("--secret-file FILE", "a secret that must not be in the archive") { |v| opts[:secret_files] << v }
    p.on("--component NAME", "a component manifest.json must list") { |v| opts[:components] << v }
    p.on("--gem NAME", "a gem manifest.json must list") { |v| opts[:gems] << v }
  end.parse!
  dir = ARGV.shift or abort "usage: ruby integration/check_build.rb OUTPUT_DIR --archive CPIO [options]"
  abort "--archive is required" unless opts[:archive]
  errors = CheckBuild.check(dir, **opts)
  if errors.empty?
    m = JSON.parse(File.read(File.join(dir, "manifest.json")))
    puts "check-build: ok: #{dir} (#{m['files'].map { |n, i| "#{n} #{(i['size'] / 1048576.0).round(1)} MiB" }.join(', ')}; " \
         "#{m['components'].size} components, #{m['gems'].size} gems)"
  else
    errors.each { |e| warn "check-build: FAILED: #{e}" }
    exit 1
  end
end
