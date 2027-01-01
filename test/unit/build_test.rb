# frozen_string_literal: true

require "test_helper"
require "akatsuki/build"

# Creating the work directory (APP/.akatsuki) (up to just before make; does not use the builder image)
class BuildTest < Minitest::Test
  include AkatsukiTest

  # Generate with the sample app (test/fixtures/apps/rack-app) and yield [Build, output, work directory]
  def generate(yaml: nil)
    with_app("rack-app") do |app|
      File.write(File.join(app, "akatsuki.yaml"), yaml) if yaml
      gems = File.join(File.dirname(app), "gems")
      build_gem(gems, "rack", "3.2.9")
      log = StringIO.new
      b = Akatsuki::Build.new(app, gems: [gems], offline: true, log: log).generate
      yield b, log.string, File.join(app, ".akatsuki")
    end
  end

  def read(out, name) = File.read(File.join(out, name))

  def test_generates_the_work_directory
    generate do |_b, log, out|
      # Gems in Gemfile.lock to install (development is excluded via BUNDLE_WITHOUT)
      assert_equal ["rack-3.2.9.gem"], Dir.children(File.join(out, "gems"))
      env = read(out, "environment")
      assert_includes env, "RAILS_ENV=production\n"
      assert_includes env, "HOME=/home/rails\n"
      assert_includes env, "BUNDLE_PATH=/usr/local/bundle\n"
      refute_includes env, "MALLOC_CONF"
      refute_includes env, "LD_PRELOAD"
      assert_includes read(out, "entry.rb"), %(COMMAND = ["bundle", "exec", "rackup", "-o", "0.0.0.0"].freeze)
      make = read(out, "Makefile")
      assert_includes make, "AKATSUKI_ROOT := #{Akatsuki::ROOT}\n"
      assert_includes make, "APP_ROOT := rails\n"
      assert_includes make, "HEAP_MIB := 512\n"
      assert_includes make, "BUNDLE_WITHOUT := development\n"
      assert_includes make, "include $(AKATSUKI_ROOT)/runtime/runtime.mk\n"
      assert_equal "", read(out, "archive-exclude")
      assert_equal 0o600, File.stat(File.join(out, "disk-config.env")).mode & 0o777
      assert_match(/^  command:     bundle exec rackup -o 0\.0\.0\.0$/, log)
      assert_match(/^  warning:     ENV MALLOC_CONF tunes Linux's jemalloc/, log)
      assert_match(/^  warning:     ENV LD_PRELOAD is not used on Akatsuki; left out$/, log)
    end
  end

  def test_akatsuki_yaml_changes_make_vars_and_environment
    yaml = "memory:\n  heap: 1GiB\nrestart: always\nexclude: [log/]\n"
    generate(yaml: yaml) do |_b, log, out|
      assert_includes read(out, "Makefile"), "HEAP_MIB := 1024\n"
      assert_includes read(out, "environment"), "AKATSUKI_RESTART=always\n"
      assert_equal "log/\n", read(out, "archive-exclude")
      assert_match(/^  excluded:    log\/ \(akatsuki\.yaml\)$/, log)
    end
  end

  def test_malloc_env_and_gems_without
    yaml = <<~YAML
      malloc:
        allocator: jemalloc
        conf: "narenas:2"
      env:
        RUBY_GC_HEAP_FREE_SLOTS_GOAL_RATIO: "0.30"
      gems:
        without: [rack]
    YAML
    generate(yaml: yaml) do |_b, log, out|
      make = read(out, "Makefile")
      assert_includes make, "RUBY_MALLOC := jemalloc\n"
      assert_includes make, "APP_GEMFILE := #{out}/gems-without/Gemfile\n"
      env = read(out, "environment")
      # The Dockerfile's ENV MALLOC_CONF (for Linux) is dropped and malloc.conf from akatsuki.yaml is used
      assert_includes env, "MALLOC_CONF=narenas:2\n"
      refute_includes env, "background_thread"
      assert_includes env, "RUBY_GC_HEAP_FREE_SLOTS_GOAL_RATIO=0.30\n"
      assert_equal %(source "https://rubygems.org"\ngroup :development do\n  gem "debug"\nend\n),
                   read(out, "gems-without/Gemfile")
      refute_match(/rack/, read(out, "gems-without/Gemfile.lock"))
      assert_empty Dir.children(File.join(out, "gems")) # removed gems are not fetched
      assert_match(/^  left out:    rack \(akatsuki\.yaml gems\.without\)$/, log)
    end
  end

  # Secrets (-e and --env-file) go only into the file written to the disk's config area (disk-config.env, 0600)
  def test_secrets_stay_in_the_disk_config
    generate do |b, _log, out|
      Dir.mktmpdir do |tmp|
        envfile = File.join(tmp, "secrets.env")
        File.write(envfile, "# comment\nSECRET_KEY_BASE=from-file\n\n")
        names = b.set_disk_env(["RAILS_MASTER_KEY=from-flag"], [envfile])
        assert_equal %w[SECRET_KEY_BASE RAILS_MASTER_KEY], names
      end
      config = File.join(out, "disk-config.env")
      assert_equal "SECRET_KEY_BASE=from-file\nRAILS_MASTER_KEY=from-flag\n", File.read(config)
      assert_equal 0o600, File.stat(config).mode & 0o777
      %w[environment entry.rb Makefile archive-exclude].each do |f|
        refute_includes read(out, f), "from-flag", f
        refute_includes read(out, f), "from-file", f
      end
    end
  end

  def test_task_env_adds_the_command_to_the_server_secrets
    generate do |b, _log, out|
      b.set_disk_env(["RAILS_MASTER_KEY=k", "LOG_LEVEL=info"], [])
      b.set_task_env(%w[bundle exec rake db:migrate], ["LOG_LEVEL=debug"], [], tty: [24, 80], term: "xterm")
      lines = File.readlines(File.join(out, "task-config.env"), chomp: true)
      assert_equal ["RAILS_MASTER_KEY=k", "LOG_LEVEL=debug", %(AKATSUKI_COMMAND="bundle" "exec" "rake" "db:migrate"),
                    "AKATSUKI_TTY=24x80", "TERM=xterm"], lines
      assert_equal 0o600, File.stat(File.join(out, "task-config.env")).mode & 0o777
      e = assert_raises(Akatsuki::Build::Error) { b.set_task_env(%w[rake db:migrate], [], []) }
      assert_match(/command rake is not a file in the app/, e.message)
    end
  end

  def test_bad_env_pairs
    generate do |b, _log, _out|
      e = assert_raises(Akatsuki::Build::Error) { b.set_disk_env(["NOVALUE"], []) }
      assert_match(/-e NOVALUE: expected NAME=VALUE/, e.message)
      e = assert_raises(Akatsuki::Build::Error) { b.set_disk_env([], ["/nonexistent/secrets.env"]) }
      assert_match(/not found/, e.message)
    end
  end

  def test_missing_inputs
    with_files("Gemfile.lock" => "") do |app|
      e = assert_raises(Akatsuki::Build::Error) { Akatsuki::Build.new(app, offline: true, log: StringIO.new).generate }
      assert_match(/Dockerfile not found/, e.message)
    end
    with_files("Dockerfile" => "FROM ruby\n") do |app|
      e = assert_raises(Akatsuki::Build::Error) { Akatsuki::Build.new(app, offline: true, log: StringIO.new).generate }
      assert_match(/Gemfile\.lock not found/, e.message)
    end
  end

  def test_offline_without_the_gem
    with_app("rack-app") do |app|
      # Use a version not in vendor/gems either
      lock = File.join(app, "Gemfile.lock")
      File.write(lock, File.read(lock).sub("rack (3.2.9)", "rack (0.0.1)"))
      e = assert_raises(Akatsuki::Build::Error) { Akatsuki::Build.new(app, offline: true, log: StringIO.new).generate }
      assert_match(/rack-0\.0\.1\.gem is not in .* \(offline\)/, e.message)
    end
  end
end
