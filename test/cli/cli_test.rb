# frozen_string_literal: true

require "test_helper"
require "akatsuki/cli"

# Input/output of the akatsuki command (the side that runs inside the builder). make is replaced with a fake command to
# check the arguments it gets
class CLITest < Minitest::Test
  include AkatsukiTest

  def cli(*argv) = capture { Akatsuki::CLI.run(argv) }

  # Prepare the sample app and the gem store and yield [app, gem store]
  def with_rack_app
    with_app("rack-app") do |app|
      gems = File.join(File.dirname(app), "gems")
      build_gem(gems, "rack", "3.2.9")
      yield app, gems
    end
  end

  def test_help_and_version
    status, out, err = cli("--help")
    assert_equal 0, status
    assert_match(/\Ausage: akatsuki <command> \[options\]/, out)
    assert_match(/^  build \[APP\]/, out)
    assert_empty err
    assert_equal 0, cli.first # no arguments also prints usage
    status, out, = cli("--version")
    assert_equal 0, status
    assert_match(/\Aakatsuki #{Regexp.escape(Akatsuki::VERSION)} \(revision /, out)
  end

  def test_unknown_command_and_bad_options
    status, out, err = cli("deploy")
    assert_equal 2, status
    assert_empty out
    assert_match(/akatsuki: unknown command "deploy"/, err)
    status, _, err = cli("build", "--no-such-option")
    assert_equal 2, status
    assert_match(/akatsuki: invalid option: --no-such-option/, err)
  end

  def test_build_errors_are_reported_with_status_1
    with_files("Gemfile.lock" => "") do |app|
      status, _, err = cli("build", app, "--offline")
      assert_equal 1, status
      assert_match(/akatsuki build: .*Dockerfile not found/, err)
    end
  end

  def test_build_prints_the_summary_and_runs_make
    with_rack_app do |app, gems|
      with_fake_command("make") do |log|
        status, out, err = cli("build", app, "--offline", "--gems", gems, "--", "KVM=1")
        assert_equal 0, status, err
        assert_match(/^akatsuki build: #{Regexp.escape(app)}$/, out)
        assert_match(/^  config:      heap 512MiB, tmpfs 64MiB, jit 48MiB, threads 32, sockets 32, assets in the image/, out)
        assert_match(%r{^akatsuki build: boot image #{Regexp.escape(app)}/\.akatsuki/build/loader\.img$}, out)
        assert_equal [["-C", File.join(app, ".akatsuki"), "KVM=1"]], fake_calls(log)
      end
    end
  end

  def test_build_reports_a_make_failure
    with_rack_app do |app, gems|
      with_fake_command("make", status: 2) do
        status, _, err = cli("build", app, "--offline", "--gems", gems)
        assert_equal 1, status
        assert_match(/akatsuki build: make failed \(make -C .*\.akatsuki\)/, err)
      end
    end
  end

  def test_run_writes_the_disk_config_and_starts_the_server
    with_rack_app do |app, gems|
      with_fake_command("make") do |log|
        status, out, = cli("run", app, "--offline", "--gems", gems, "-e", "RAILS_MASTER_KEY=k", "--", "KVM=1")
        assert_equal 0, status
        assert_match(/^akatsuki run: disk config area: RAILS_MASTER_KEY$/, out)
        refute_includes out, "=k" # values are not shown
        assert_equal [["-C", File.join(app, ".akatsuki"), "disk-config", "run", "KVM=1"]], fake_calls(log)
        assert_equal "RAILS_MASTER_KEY=k\n", File.read(File.join(app, ".akatsuki", "disk-config.env"))
      end
    end
  end

  def test_run_a_one_off_command
    with_rack_app do |app, gems|
      with_fake_command("make") do |log|
        # The fake make does not create task.log, so whether the command finished is unknown (exit status 1)
        status, out, err = cli("run", app, "--offline", "--gems", gems, "bundle", "exec", "rake", "db:migrate")
        assert_equal 1, status
        assert_match(/^akatsuki run: one-off command: bundle exec rake db:migrate$/, out)
        assert_match(/did not finish/, err)
        assert_equal [["-C", File.join(app, ".akatsuki"), "task"]], fake_calls(log)
        assert_includes File.read(File.join(app, ".akatsuki", "task-config.env")),
                        %(AKATSUKI_COMMAND="bundle" "exec" "rake" "db:migrate")
      end
    end
  end

  def test_run_takes_the_status_from_the_serial_log
    with_rack_app do |app, gems|
      build_dir = File.join(app, ".akatsuki", "build")
      FileUtils.mkdir_p(build_dir)
      File.write(File.join(build_dir, "task.log"), "...\nakatsuki: ruby finished, status=3\n")
      with_fake_command("make") do
        status, _, err = cli("run", app, "--offline", "--gems", gems, "bundle", "exec", "rake", "x")
        assert_equal 3, status
        assert_match(/exited with status 3/, err)
      end
    end
  end

  def test_run_needs_an_app_directory
    status, _, err = cli("run", "/nonexistent-app")
    assert_equal 2, status
    assert_match(%r{/nonexistent-app is not a directory}, err)
  end

  def test_test_needs_a_script_and_passes_it_to_make
    with_rack_app do |app, gems|
      status, _, err = cli("test", app, "--offline", "--gems", gems)
      assert_equal 2, status
      assert_match(/missing argument: --script/, err)
      with_fake_command("make") do |log|
        status, = cli("test", app, "--offline", "--gems", gems, "--script", "t.sh", "--stop-after", "5")
        assert_equal 0, status
        assert_equal [["-C", File.join(app, ".akatsuki"), "test", "TEST_SCRIPT=#{File.expand_path('t.sh')}"]],
                     fake_calls(log)
        assert_equal "AKATSUKI_STOP_AFTER_REQUESTS=5\n", File.read(File.join(app, ".akatsuki", "disk-config.env"))
      end
    end
  end

  def test_init_writes_a_template_that_loads_as_the_defaults
    Dir.mktmpdir do |dir|
      status, out, = cli("init", dir)
      assert_equal 0, status
      path = File.join(dir, "akatsuki.yaml")
      assert_match(/^akatsuki init: wrote #{Regexp.escape(path)} /, out)
      require "akatsuki/config"
      c = Akatsuki::Config.load(dir)
      assert_equal Akatsuki::Config.load(File.join(dir, "none")).make_vars, c.make_vars # same as the default configuration
      # Uncommenting the template's example lines makes every setting readable (keep only lines that, with # removed,
      # are "name:" or "# description")
      example = File.readlines(path).filter_map do |line|
        rest = line.sub(/\A# ?/, "")
        rest if line.start_with?("#") && rest.match?(/\A\s*([A-Za-z_][A-Za-z0-9_]*:|#)/)
      end
      c = Akatsuki::Config.new(path, YAML.safe_load(example.join))
      assert_equal %w[charlock_holmes], c.gems_without
      assert_equal "narenas:2", c.env["MALLOC_CONF"]
      status, _, err = cli("init", dir)
      assert_equal 1, status
      assert_match(/akatsuki\.yaml exists \(use --force to overwrite\)/, err)
      assert_equal 0, cli("init", dir, "--force").first
    end
  end

  def test_copy_app_follows_dockerignore_and_exclude
    with_rack_app do |app, _gems|
      Dir.mktmpdir do |tmp|
        exclude = File.join(tmp, "exclude")
        File.write(exclude, "config.ru\n")
        dest = File.join(tmp, "out")
        status, out, = cli("copy-app", app, dest, exclude)
        assert_equal 0, status
        assert_match(/^akatsuki copy-app: \d+ files -> #{Regexp.escape(dest)} \(\d+ left out by /, out)
        assert File.exist?(File.join(dest, "Gemfile.lock"))
        refute File.exist?(File.join(dest, "config.ru"))
        refute File.exist?(File.join(dest, "config/master.key"))
      end
    end
  end
end
