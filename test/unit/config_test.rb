# frozen_string_literal: true

require "test_helper"
require "akatsuki/config"

class ConfigTest < Minitest::Test
  include AkatsukiTest

  def load_yaml(text)
    with_files("akatsuki.yaml" => text) { |dir| return Akatsuki::Config.load(dir) }
  end

  def assert_config_error(text, pattern)
    e = assert_raises(Akatsuki::Config::Error) { load_yaml(text) }
    assert_match pattern, e.message
  end

  def test_defaults_without_a_file
    Dir.mktmpdir do |dir|
      c = Akatsuki::Config.load(dir)
      assert_nil c.path
      assert_equal({ "HEAP_MIB" => 512, "TMPFS_MIB" => 64, "JIT_MIB" => 48, "MAX_THREADS" => 32, "MAX_SOCKETS" => 32 },
                   c.make_vars)
      assert_empty c.env
      assert_nil c.command
      assert_empty c.archive_exclude
      assert c.assets.include
      assert_match(/defaults; no akatsuki\.yaml/, c.summary)
    end
  end

  def test_explicit_path_must_exist
    Dir.mktmpdir do |dir|
      e = assert_raises(Akatsuki::Config::Error) { Akatsuki::Config.load(dir, File.join(dir, "missing.yaml")) }
      assert_match(/missing\.yaml not found/, e.message)
    end
  end

  def test_memory_sizes_and_units
    c = load_yaml(<<~YAML)
      memory:
        heap: 1GiB
        tmpfs: 16m
        jit: 32MiB
      limits:
        threads: 64
        sockets: 128
    YAML
    assert_equal({ "HEAP_MIB" => 1024, "TMPFS_MIB" => 16, "JIT_MIB" => 32, "MAX_THREADS" => 64, "MAX_SOCKETS" => 128 },
                 c.make_vars)
  end

  def test_size_errors
    assert_config_error("memory:\n  heap: 512\n", /memory\.heap: 512 \(write a size with a unit/)
    assert_config_error("memory:\n  heap: 64MiB\n", /must be between 128MiB and 65536MiB/)
    assert_config_error("memory:\n  tmpfs: 1000KiB\n", /must be a whole number of MiB/)
    assert_config_error("memory:\n  jit: 4GiB\n", /memory\.jit: "4GiB" must be between 8MiB and 2048MiB/)
    assert_config_error("limits:\n  threads: many\n", /limits\.threads: "many" is not a number/)
  end

  def test_unknown_keys
    assert_config_error("heap: 1GiB\n", /unknown key heap; known keys are memory, limits/)
    assert_config_error("memory:\n  swap: 1GiB\n", /unknown key memory\.swap/)
    assert_config_error("- a\n", /expected a mapping at the top level/)
    assert_config_error("memory: [1]\n", /memory: expected a mapping/)
  end

  def test_restart_and_timeouts_become_env
    c = load_yaml(<<~YAML)
      restart: no
      stop_timeout: 2m
      watchdog_timeout: 0
    YAML
    assert_equal({ "AKATSUKI_RESTART" => "no", "AKATSUKI_STOP_TIMEOUT" => "120", "AKATSUKI_WATCHDOG_TIMEOUT" => "0" },
                 c.env)
    assert_equal "on-failure:3", load_yaml("restart: on-failure:3\n").env["AKATSUKI_RESTART"]
    assert_config_error("restart: sometimes\n", /restart: "sometimes" \(use no, on-failure\[:N\]/)
    assert_config_error("stop_timeout: 1h\n", /stop_timeout: "1h"/)
  end

  def test_command_as_list_or_string
    assert_equal %w[bundle exec puma -C config/puma.rb],
                 load_yaml("command: [bundle, exec, puma, -C, config/puma.rb]\n").command
    assert_equal %w[bundle exec sidekiq], load_yaml("command: bundle exec sidekiq\n").command
    assert_config_error("command: []\n", /command: is empty/)
    assert_config_error("command: 1\n", /command: expected a list or a string/)
  end

  def test_build_steps_and_prebuilt
    c = load_yaml("skip_build_steps: [assets:precompile]\nprebuilt: [public/assets]\n")
    assert_equal ["assets:precompile"], c.skip_build_steps
    assert_equal ["public/assets"], c.prebuilt
    assert_config_error("prebuilt: [../secret]\n", /prebuilt: expected a list of paths in the app/)
    assert_config_error("prebuilt: [/etc]\n", /prebuilt: expected a list of paths in the app/)
  end

  def test_exclude
    assert_equal ["spec/", "public/packs/**/*.map"], load_yaml("exclude: [spec/, \"public/packs/**/*.map\"]\n").archive_exclude
    assert_config_error("exclude: spec/\n", /exclude: expected a list of patterns/)
  end

  def test_assets_not_in_the_image
    c = load_yaml(<<~YAML)
      assets:
        include: false
        cdn_host: https://cdn.example.com/
        paths: [public/packs]
        host_env: [CDN_HOST]
    YAML
    refute c.assets.include
    assert_equal "https://cdn.example.com", c.assets.cdn_host
    assert_equal({ "AKATSUKI_ASSET_HOST" => "https://cdn.example.com", "CDN_HOST" => "https://cdn.example.com" }, c.env)
    # Assets are excluded, but the manifest the app reads at run time is kept
    assert_equal "public/packs", c.archive_exclude.first
    assert_includes c.archive_exclude, "!public/packs/**/manifest*.json"
    assert_match(%r{assets not in the image \(public/packs\) via https://cdn\.example\.com}, c.summary)
  end

  def test_malloc
    c = load_yaml("malloc:\n  allocator: jemalloc\n  conf: \"narenas:2,dirty_decay_ms:1000\"\n")
    assert_equal "jemalloc", c.make_vars["RUBY_MALLOC"]
    assert_equal "narenas:2,dirty_decay_ms:1000", c.env["MALLOC_CONF"]
    assert_match(/malloc jemalloc/, c.summary)
    refute load_yaml("memory:\n  heap: 1GiB\n").make_vars.key?("RUBY_MALLOC") # if not set, runtime.mk's default
    assert_equal "musl", load_yaml("malloc:\n  allocator: musl\n").make_vars["RUBY_MALLOC"]
    assert_config_error("malloc:\n  allocator: tcmalloc\n", /malloc\.allocator: "tcmalloc" \(use jemalloc or musl\)/)
    assert_config_error("malloc:\n  conf: \"narenas 2\"\n", /malloc\.conf: .*write jemalloc's MALLOC_CONF/)
    assert_config_error("malloc:\n  allocator: musl\n  conf: \"narenas:2\"\n", /malloc\.conf is for jemalloc/)
  end

  def test_env
    c = load_yaml(<<~YAML)
      restart: always
      env:
        RUBY_GC_HEAP_FREE_SLOTS_GOAL_RATIO: "0.30"
        AKATSUKI_ACK_DELAY_US: 2000
        RUBY_YJIT_ENABLE: true
    YAML
    assert_equal({ "AKATSUKI_RESTART" => "always", "RUBY_GC_HEAP_FREE_SLOTS_GOAL_RATIO" => "0.30",
                   "AKATSUKI_ACK_DELAY_US" => "2000", "RUBY_YJIT_ENABLE" => "true" }, c.env)
    assert_config_error("env: [A]\n", /env: expected a mapping/)
    assert_config_error("env:\n  9X: 1\n", /"9X" is not an environment variable name/)
    assert_config_error("env:\n  A: \"x\\ny\"\n", /env: A: expected a single-line value/)
    assert_config_error("env:\n  A: [1]\n", /env: A: expected a single-line value/)
    assert_config_error("restart: no\nenv:\n  AKATSUKI_RESTART: always\n", /AKATSUKI_RESTART is set by .* other keys too/)
    assert_config_error("malloc:\n  conf: \"narenas:2\"\nenv:\n  MALLOC_CONF: \"narenas:1\"\n", /MALLOC_CONF is set by malloc\.conf too/)
  end

  # Secrets do not go into the boot image (not allowed in env; must be passed with -e)
  def test_env_refuses_secret_like_names
    %w[SECRET_KEY_BASE RAILS_MASTER_KEY DB_PASSWORD GITHUB_TOKEN AWS_SECRET_ACCESS_KEY KEY API_KEY_ID
       OTP_SECRET VAPID_PRIVATE_KEY].each do |name|
      assert_config_error("env:\n  #{name}: x\n", /env: #{name} looks like a secret; pass secrets with akatsuki run -e/)
    end
    assert_equal "1", load_yaml("env:\n  KEYBOARD_LAYOUT_DEBUG: 1\n").env["KEYBOARD_LAYOUT_DEBUG"]
  end

  def test_gems_without
    c = load_yaml("gems:\n  without: [charlock_holmes, sassc, sassc]\n")
    assert_equal %w[charlock_holmes sassc], c.gems_without
    assert_match(/gems without charlock_holmes sassc/, c.summary)
    assert_empty load_yaml("restart: no\n").gems_without
    assert_config_error("gems:\n  without: charlock_holmes\n", /gems\.without: expected a list of gem names/)
    assert_config_error("gems:\n  only: [x]\n", /unknown key gems\.only/)
  end

  def test_asset_errors
    assert_config_error("assets:\n  include: false\n", /include: false needs assets\.cdn_host/)
    assert_config_error("assets:\n  cdn_host: cdn.example.com\n", /write a URL like/)
    assert_config_error("assets:\n  paths: [app/assets]\n", /directories under public/)
    assert_config_error("assets:\n  host_env: [cdn-host]\n", /environment variable names/)
    assert_config_error("assets:\n  include: maybe\n", /expected true or false/)
  end
end
