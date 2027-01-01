# frozen_string_literal: true

# Create the benchmark copy of Mastodon ("Mastodon" in bench/README.md)
#
#   ruby bench/mastodon/prepare.rb MASTODON_DIR   # git repository of Mastodon (or a fork of it)
#
# Extract MASTODON_DIR's HEAD (the committed state) into work/app with git archive, and add only the initializer file for
# load testing (config/initializers/zz_bench_rate_limit.rb). The same copy is used on both Akatsuki and Docker.
# Gems that cannot run on Akatsuki yet (charlock_holmes etc.) and the libvips initializer are excluded with gems.without and
# exclude in akatsuki.yaml, without modifying Mastodon (until 2026-12-28 they were removed from the Gemfile and Gemfile.lock here).
# The original repository is not modified.
require "fileutils"
require "open3"

abort "usage: ruby #{$PROGRAM_NAME} MASTODON_DIR" unless ARGV[0]
src = File.expand_path(ARGV[0])
work = File.expand_path("work", __dir__)
app = File.join(work, "app")

def run!(*cmd, **opts)
  out, status = Open3.capture2e(*cmd, **opts)
  abort "prepare: #{cmd.join(' ')} failed:\n#{out}" unless status.success?
  out
end

commit = run!("git", "-C", src, "rev-parse", "HEAD").strip
FileUtils.rm_rf(app)
FileUtils.mkdir_p(app)
archive, status = Open3.capture2("git", "-C", src, "archive", "--format=tar", "HEAD", binmode: true)
abort "prepare: git archive failed" unless status.success?
run!("tar", "-x", "-C", app, stdin_data: archive, binmode: true)

# Submodules (git archive does not include their contents; e.g. app/javascript/styles/twitter in the user's fork).
# Extract the recorded commit from each submodule's repository
submodules = run!("git", "-C", src, "submodule", "status", "--recursive")
submodules.each_line do |line|
  m = line.match(/\A[ +-U]?(\h{40}) (\S+)/) or next
  sha, path = m[1], m[2]
  abort "prepare: submodule #{path} is not checked out in #{src} (git submodule update --init)" if line.start_with?("-")
  dest = File.join(app, path)
  FileUtils.mkdir_p(dest)
  # If the submodule has a different owner (e.g. created by a development container), git refuses with "dubious ownership".
  # Allow it only within this command, without changing the user's git configuration (read-only)
  subdir = File.join(src, path)
  sub, st = Open3.capture2("git", "-c", "safe.directory=#{subdir}", "-C", subdir, "archive", "--format=tar", sha,
                           binmode: true)
  abort "prepare: git archive of submodule #{path} at #{sha[0, 10]} failed" unless st.success?
  run!("tar", "-x", "-C", dest, stdin_data: sub, binmode: true)
end

# The load client sends from a single IP address, so it hits Rack::Attack's limits (300 requests per 5 minutes for the API).
# Disable them only when BENCH_DISABLE_RATE_LIMIT=true (same on both sides; named so that it loads after rack_attack.rb)
File.write(File.join(app, "config/initializers/zz_bench_rate_limit.rb"), <<~RUBY)
  # frozen_string_literal: true

  # For benchmarking (added by akatsuki's bench/mastodon/prepare.rb). Disables rate limiting under load
  Rack::Attack.enabled = false if ENV['BENCH_DISABLE_RATE_LIMIT'] == 'true'

  # Rails enables YJIT at the end of boot via config.yjit (load_defaults defaults it to true). RUBY_YJIT_ENABLE=0 and
  # RUBYOPT=--disable-yjit do not stop it, so disable it here when comparing without YJIT (loaded before Rails's Finisher)
  Rails.application.config.yjit = false if ENV['BENCH_DISABLE_YJIT'] == 'true'
RUBY
File.write(File.join(work, "SOURCE"), "#{src} #{commit}\n")
puts "prepare: #{app} (from #{src} at #{commit[0, 10]}; zz_bench_rate_limit.rb added)"
