# frozen_string_literal: true

require "test_helper"
require "open3"
require "rbconfig"
require "akatsuki/launcher"

# Host entry point (exe/akatsuki). Checks the arguments for docker run of the builder image
class LauncherTest < Minitest::Test
  include AkatsukiTest

  EXE = File.expand_path("../../exe/akatsuki", __dir__)
  IMAGE = "akatsuki/builder:#{Akatsuki::VERSION}".freeze

  def launcher(argv, env: {}, tty: false, kvm_gid: nil, pwd: "/home/u/app")
    Akatsuki::Launcher.new(argv, env: env, pwd: pwd, uid: 1000, gid: 1001, tty: tty, kvm_gid: kvm_gid,
                                 root: "/home/u/akatsuki")
  end

  def test_build
    assert_equal ["run", "--rm", "-v", "/home/u/app:/home/u/app", "-w", "/home/u/app",
                  "-v", "/home/u/akatsuki:/home/u/akatsuki:ro", "-u", "1000:1001", IMAGE, "akatsuki", "build", "."],
                 launcher(%w[build .]).docker_args
  end

  # When run inside the gem directory (running the tests in the repository), do not mount it twice
  def test_inside_the_gem_directory
    args = launcher(%w[build], pwd: "/home/u/akatsuki/integration").docker_args
    refute_includes args, "/home/u/akatsuki:/home/u/akatsuki:ro"
    args = launcher(%w[build], pwd: "/home/u/akatsuki-other").docker_args
    assert_includes args, "/home/u/akatsuki:/home/u/akatsuki:ro"
  end

  def test_terminal_kvm_and_image
    args = launcher(%w[build], env: { "AKATSUKI_IMAGE" => "my/builder:1" }, tty: true, kvm_gid: 993).docker_args
    assert_includes args, "-it"
    assert_equal ["--device", "/dev/kvm", "--group-add", "993"], args[args.index("--device"), 4]
    assert_equal %w[my/builder:1 akatsuki build], args.last(3)
  end

  def test_run_server_publishes_the_port
    args = launcher(%w[run . -e RAILS_MASTER_KEY=k -- KVM=1]).docker_args
    assert_includes args, "-i" # pass stdin (even if it is not a terminal)
    assert_equal ["-p", "8080:8080"], args[args.index("-p"), 2]
    args = launcher(%w[run], env: { "AKATSUKI_PORT" => "3001" }, tty: true).docker_args
    assert_includes args, "-it"
    assert_equal ["-p", "3001:8080"], args[args.index("-p"), 2]
  end

  def test_one_off_command_does_not_publish_the_port
    l = launcher(%w[run -e A=1 . bin/rails console -- KVM=1])
    assert l.task?
    refute_includes l.docker_args, "-p"
    # Values of -e and anything after -- are not the command after APP
    refute launcher(%w[run -e A=1 .]).task?
    refute launcher(%w[run . -- KVM=1]).task?
    refute launcher(%w[run --env-file secrets.env .]).task?
  end

  def test_container_name_and_label
    args = launcher(%w[build], env: { "AKATSUKI_CONTAINER" => "c1", "AKATSUKI_LABEL" => "akatsuki.test=1" }).docker_args
    assert_equal ["--name", "c1"], args[args.index("--name"), 2]
    assert_equal ["--label", "akatsuki.test=1"], args[args.index("--label"), 2]
  end

  def test_cloud_hypervisor_runs_the_network_setup_as_root
    args = launcher(%w[test . --script t.sh -- VMM=ch], kvm_gid: 993).docker_args
    refute_includes args, "-u"
    assert_equal ["--cap-add", "NET_ADMIN"], args[args.index("--cap-add"), 2]
    assert_includes args, "/dev/net/tun"
    assert_equal [IMAGE, "sh", "/opt/akatsuki/tools/cloud-hypervisor/ch-net.sh", "1000", "1001", "993", "--",
                  "akatsuki", "test", ".", "--script", "t.sh", "--", "VMM=ch"], args[args.index(IMAGE)..]
  end

  def test_host_commands
    assert launcher([]).host_command?
    assert launcher(%w[--version]).host_command?
    assert launcher(%w[init]).host_command?
    refute launcher(%w[build]).host_command?
  end

  # Run exe/akatsuki in a separate process (a fake docker records the arguments)
  def run_exe(*argv, env: {})
    Open3.capture3(env, RbConfig.ruby, EXE, *argv, stdin_data: "")
  end

  def test_exe_runs_docker
    Dir.mktmpdir do |dir|
      with_fake_command("docker") do |log|
        _, err, st = Dir.chdir(dir) { run_exe("build", "--offline", env: { "AKATSUKI_IN_BUILDER" => nil }) }
        assert st.success?, err
        call = fake_calls(log).first
        assert_equal %w[run --rm], call.first(2)
        assert_equal ["-v", "#{File.realpath(dir)}:#{File.realpath(dir)}"], call[call.index("-v"), 2]
        assert_equal [IMAGE, "akatsuki", "build", "--offline"], call.last(4)
      end
    end
  end

  def test_exe_passes_docker_failures_through
    with_fake_command("docker", status: 3) do
      _, _, st = run_exe("build", env: { "AKATSUKI_IN_BUILDER" => nil })
      assert_equal 3, st.exitstatus
    end
  end

  def test_exe_version_runs_on_the_host
    with_fake_command("docker") do |log|
      out, _, st = run_exe("--version", env: { "AKATSUKI_IN_BUILDER" => nil })
      assert st.success?
      assert_match(/\Aakatsuki #{Regexp.escape(Akatsuki::VERSION)} /, out)
      assert_empty fake_calls(log)
    end
  end

  def test_exe_in_the_builder_runs_the_command
    with_fake_command("docker") do |log|
      out, _, st = run_exe("--help", env: { "AKATSUKI_IN_BUILDER" => "1" })
      assert st.success?
      assert_match(/usage: akatsuki/, out)
      _, err, st = run_exe("deploy", env: { "AKATSUKI_IN_BUILDER" => "1" })
      assert_equal 2, st.exitstatus
      assert_match(/unknown command "deploy"/, err)
      assert_empty fake_calls(log)
    end
  end
end
