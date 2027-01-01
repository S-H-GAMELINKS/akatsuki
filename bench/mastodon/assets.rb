# frozen_string_literal: true

# Extract the assets built in the Docker image (public/assets and public/packs) into the benchmark copy (work/app)
#
#   ruby bench/mastodon/assets.rb [IMAGE]   # default akatsuki-bench/mastodon:dev (built with the steps in bench/README.md)
#
# Mastodon's assets are built with vite (Node.js). The Akatsuki builder has no Node.js, so the assets built on the
# Docker side are used by both (they are identical assets, which also keeps the comparison fair). public/500.html etc. are
# symbolic links pointing to them
require "fileutils"
require "open3"

image = ARGV[0] || "akatsuki-bench/mastodon:dev"
app = File.expand_path("work/app", __dir__)
abort "assets: #{app} not found (run prepare.rb first)" unless File.directory?(app)

def run!(*cmd)
  out, st = Open3.capture2e(*cmd)
  abort "assets: #{cmd.join(' ')} failed:\n#{out}" unless st.success?
  out.strip
end

id = run!("docker", "create", image)
begin
  %w[assets packs].each do |d|
    dest = File.join(app, "public", d)
    FileUtils.rm_rf(dest)
    run!("docker", "cp", "#{id}:/opt/mastodon/public/#{d}", dest)
  end
ensure
  run!("docker", "rm", id)
end
size = Dir.glob("public/{assets,packs}/**/*", base: app).sum { |f| File.file?(File.join(app, f)) ? File.size(File.join(app, f)) : 0 }
puts "assets: public/assets and public/packs from #{image} (#{size / (1 << 20)} MiB) -> #{app}/public"
