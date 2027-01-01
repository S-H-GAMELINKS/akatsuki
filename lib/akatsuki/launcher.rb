# frozen_string_literal: true

require_relative "version"

module Akatsuki
  # Host entry point (exe/akatsuki). Runs the akatsuki command inside the builder image (builder/Dockerfile)
  #
  #   cd <app directory>
  #   akatsuki build
  #   akatsuki run -e RAILS_MASTER_KEY=...      # reaches Rails at http://localhost:8080
  #   akatsuki run . bin/rails console          # one-off task (stop the server first; powers off when done)
  #
  # The current directory is mounted at the same path inside the container (the Makefile in the work directory .akatsuki
  # uses absolute paths).
  # The akatsuki gem directory (ROOT) is also mounted read-only at the same path. If the app's Gemfile points to it with
  # gem "akatsuki", path:, bundle lock inside the builder (re-resolving Gemfile.lock for the ruby platform) reads it.
  # Files are created with the host user's uid. /dev/kvm is passed through if present (usable with -- KVM=1).
  #
  # Environment variables: AKATSUKI_IMAGE (default akatsuki/builder:<version>), AKATSUKI_PORT (host listening port for
  # run; default 8080),
  #           AKATSUKI_LABEL (container label NAME=VALUE), AKATSUKI_CONTAINER (container name)
  class Launcher
    DEFAULT_IMAGE = "akatsuki/builder:#{VERSION}".freeze
    # Commands that run on the host only (without Docker)
    HOST_COMMANDS = %w[-v --version -h --help init].freeze
    # Options that take a value (to identify APP in run APP COMMAND...)
    VALUE_OPTIONS = %w[-e --env --env-file -o --out --gems -f --file -c --config].freeze

    # env: environment variables, tty: whether stdin and stdout are terminals, kvm_gid: group of /dev/kvm (nil if
    # absent)
    def initialize(argv, env: ENV, pwd: Dir.pwd, uid: Process.uid, gid: Process.gid, tty: $stdin.tty? && $stdout.tty?,
                   kvm_gid: (File.stat("/dev/kvm").gid if File.exist?("/dev/kvm")), root: ROOT)
      @argv = argv
      @env = env
      @pwd = pwd
      @uid = uid
      @gid = gid
      @tty = tty
      @kvm_gid = kvm_gid
      @root = root
    end

    def host_command? = @argv.empty? || HOST_COMMANDS.include?(@argv.first)

    def image = @env.fetch("AKATSUKI_IMAGE", DEFAULT_IMAGE)

    # Arguments passed to docker (excluding docker itself)
    def docker_args
      opts = ["run", "--rm"]
      opts += ["--name", @env["AKATSUKI_CONTAINER"]] if present?("AKATSUKI_CONTAINER")
      opts += ["--label", @env["AKATSUKI_LABEL"]] if present?("AKATSUKI_LABEL")
      opts += ["-v", "#{@pwd}:#{@pwd}", "-w", @pwd]
      opts += ["-v", "#{@root}:#{@root}:ro"] unless inside?(@pwd, @root)
      if @argv.first == "run"
        # Pass stdin to the container (even if it is not a terminal; printf ... | akatsuki run . bin/rails console)
        opts << (@tty ? "-it" : "-i")
        # QEMU forwards port 8080 inside the container to port 3000 of the Ruby PD (runtime.mk). For the server, it is
        # also published on the host
        opts += ["-p", "#{@env.fetch('AKATSUKI_PORT', '8080')}:8080"] unless task?
      elsif @tty
        opts << "-it"
      end
      opts += ["--device", "/dev/kvm", "--group-add", @kvm_gid.to_s] if @kvm_gid
      if cloud_hypervisor?
        # Cloud Hypervisor (-- VMM=ch). It creates a tap, NAT and DHCP inside the container, so pass NET_ADMIN and
        # /dev/net/tun and run the entry point (tools/cloud-hypervisor/ch-net.sh) as root. When done, the entry point
        # switches back to the host user's uid and runs akatsuki (--privileged is not used)
        opts += ["--init", "--cap-add", "NET_ADMIN", "--device", "/dev/net/tun", "--sysctl", "net.ipv4.ip_forward=1",
                 image, "sh", "/opt/akatsuki/tools/cloud-hypervisor/ch-net.sh", @uid.to_s, @gid.to_s, @kvm_gid.to_s,
                 "--", "akatsuki", *@argv]
      else
        opts += ["-u", "#{@uid}:#{@gid}", image, "akatsuki", *@argv]
      end
      opts
    end

    # Whether this is run APP COMMAND... (a one-off task): skip options; true if a non-option argument follows APP
    def task?
      seen_app = false
      args = @argv.drop(1)
      until args.empty?
        a = args.shift
        return false if a == "--"

        if VALUE_OPTIONS.include?(a)
          args.shift
        elsif !a.start_with?("-")
          return true if seen_app

          seen_app = true
        end
      end
      false
    end

    def cloud_hypervisor?
      i = @argv.index("--")
      i && @argv[(i + 1)..].include?("VMM=ch")
    end

    # Exec docker (does not return). 127 if docker is missing
    def exec!
      Kernel.exec("docker", *docker_args)
    rescue Errno::ENOENT
      warn "akatsuki: docker is not installed (the build runs in the Akatsuki builder image, #{image})"
      127
    end

    private

    def present?(name) = !@env[name].to_s.empty?

    # Whether dir is root itself or inside it
    def inside?(dir, root) = dir == root || dir.start_with?("#{root}/")
  end
end
