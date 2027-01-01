# frozen_string_literal: true

require "bundler/gem_tasks" # rake build / install / release (builds the .gem in pkg/)
require "rake/testtask"

# Ruby tests (use neither the builder image nor KVM)
Rake::TestTask.new(:test) do |t|
  t.libs << "lib" << "test"
  t.test_files = FileList["test/**/*_test.rb"]
  t.warning = false
end

task default: :test

# Fetch upstream sources (tarballs, .gem files, git repositories) into vendor/ (per vendor/sources.yml; not in the
# repository)
desc "Fetch the upstream sources into vendor/ (vendor/sources.yml, checked with SHA-256)"
task :vendor do
  sh "ruby", "tools/vendor.rb"
end

# All tests that boot a VM (builds the builder image, then runs with the release kernel; TESTS=PATTERN filters them)
desc "Build the builder image and run the integration tests (release kernel)"
task :integration do
  sh "make", "-C", "builder", "image"
  sh "make", "-C", "builder", "--no-print-directory", "test-all", *(ENV["TESTS"] ? ["TESTS=#{ENV['TESTS']}"] : [])
end

namespace :bench do
  label = -> { ENV.fetch("LABEL", Time.now.strftime("%Y%m%d-%H%M")) }

  desc "Ruby micro benchmarks on Akatsuki and Docker (LABEL=name)"
  task :micro do
    sh "ruby", "bench/run.rb", "micro", label.call
  end

  desc "Mastodon's web on Akatsuki and Docker (bench/README.md; LABEL=name, REPEAT=3)"
  task :mastodon do
    sh "ruby", "bench/run.rb", "rails", label.call, "--app", "bench/mastodon/work/app",
       "--bench", "bench/mastodon/bench.yml", "--config", "bench/mastodon/akatsuki.yaml",
       "--env-file", "bench/mastodon/work/secrets.env", "--repeat", ENV.fetch("REPEAT", "3")
  end
end
