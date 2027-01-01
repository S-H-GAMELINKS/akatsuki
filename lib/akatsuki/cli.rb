# frozen_string_literal: true

require "optparse"
require_relative "build"

module Akatsuki
  # The akatsuki command (docs/spec.md §10)
  #
  #   akatsuki init [APP]                   Write a template akatsuki.yaml (runs on the host only)
  #   akatsuki build [APP]                  Build the boot image from the Dockerfile (APP/.akatsuki/build/loader.img)
  #   akatsuki run [APP] [-e K=V] [-- ...]  Boot it in QEMU (-e and --env-file are secrets for the disk's config area)
  #   akatsuki run APP COMMAND... [-- ...]  Run a command once (bin/rails console, etc.; like docker compose run)
  #   akatsuki test [APP] --script S        Run a test script (make test)
  #   akatsuki libvirt [APP] [-e K=V]       Create what is needed to run on libvirt (boot disk, data disk, domain XML)
  #   akatsuki build [APP] --output DIR     Write out the artifacts (boot.img, etc.; used by CI/CD for deployment)
  #   akatsuki disk create|config PATH      Create a data disk image, or rewrite its config area
  #   akatsuki gemext ...                   Build a gem's C extension (called by runtime.mk)
  #   akatsuki copy-app SRC DEST [EXCLUDE]  Copy the app per .dockerignore and the EXCLUDE rules (called by runtime.mk)
  #
  # Everything after -- is passed to make as is (KVM=1, BLK_DRIVER=virtio, etc.; variables of runtime.mk).
  module CLI
    USAGE = <<~TEXT
      usage: akatsuki <command> [options]

      commands:
        init [APP]        write an akatsuki.yaml template (every key commented out; --force overwrites)
        build [APP]       build a boot image from the app's Dockerfile (APP/.akatsuki/build/loader.img)
        run [APP]         run it on QEMU (-e NAME=VALUE / --env-file FILE go to the disk's config area)
        run APP COMMAND   run a one-off command with the same image and disk, then power off
                          (bin/rails console, bin/rails db:migrate, bin/rails runner ...; stop the server first)
        test [APP]        run a test script on it (--script FILE)
        libvirt [APP]     make a GRUB boot disk, a data disk and a libvirt domain XML (virsh define)
        disk create PATH  make a data disk image (--size MIB; -e / --env-file go to its config area)
        disk config PATH  rewrite a data disk's config area (-e / --env-file, or --clear); the data stays
        --version         print the version

      build --output DIR writes the artifacts for CI/CD: boot.img (GRUB boot disk), loader.img, sel4_32.elf, manifest.json.
        gemext            build the gems' C extensions for static linking (called by runtime.mk)
        copy-app SRC DEST copy the app following .dockerignore (called by runtime.mk)

      Arguments after -- are passed to make (for example KVM=1 BLK_DRIVER=virtio).
    TEXT

    module_function

    def run(argv)
      command = argv.shift
      case command
      when "init" then init(argv)
      when "build" then build(argv)
      when "run" then run_qemu(argv)
      when "test" then test(argv)
      when "libvirt" then libvirt(argv)
      when "disk" then disk(argv)
      when "-v", "--version"
        puts "akatsuki #{Build.version} (revision #{ENV.fetch('AKATSUKI_REVISION', 'unknown')})"
        0
      when "gemext" then gemext(argv)
      when "copy-app" then copy_app(argv)
      when nil, "-h", "--help"
        puts USAGE
        0
      else
        warn "akatsuki: unknown command #{command.inspect}\n\n#{USAGE}"
        2
      end
    rescue OptionParser::ParseError => e
      warn "akatsuki: #{e.message}"
      2
    end

    # Arguments common to build, run and test. Returns [options, APP, make arguments]
    # command: if true, read the non-option arguments after APP as a one-off task command and return it fourth
    # (akatsuki run APP bin/rails db:migrate --trace; options after the command belong to the command)
    def parse_app(argv, banner, extra = nil, command: false)
      make_args = (i = argv.index("--")) ? argv.slice!(i..).drop(1) : []
      o = { env: [], env_files: [], gems: [], offline: false }
      parser = OptionParser.new do |p|
        p.banner = banner
        p.on("-o", "--out DIR", "working directory (default: APP/.akatsuki)") { |v| o[:out] = v }
        p.on("--gems DIR", "local directory of .gem files to use before downloading (repeatable)") { |v| o[:gems] << v }
        p.on("--offline", "do not download gems (use only --gems and vendor/gems/rails in the builder image)") { o[:offline] = true }
        p.on("-f", "--file PATH", "Dockerfile (default: APP/Dockerfile)") { |v| o[:dockerfile] = v }
        p.on("-c", "--config PATH", "boot image configuration (default: APP/akatsuki.yaml if it exists)") { |v| o[:config] = v }
        p.on("-e", "--env NAME=VALUE", "environment variable for the disk's config area (secrets)") { |v| o[:env] << v }
        p.on("--env-file FILE", "file of NAME=VALUE lines for the disk's config area") { |v| o[:env_files] << v }
        extra&.call(p, o)
      end
      unless command
        parser.parse!(argv)
        return [o, argv.shift || ".", make_args]
      end

      parser.order!(argv) # options before APP
      app = argv.shift || "."
      parser.order!(argv) # options between APP and the command
      unless File.directory?(app)
        raise OptionParser::InvalidArgument, "#{app} is not a directory (usage: akatsuki run [options] [APP [COMMAND...]])"
      end

      [o, app, make_args, argv.dup]
    end

    def init(argv)
      require_relative "init"
      force = false
      OptionParser.new do |p|
        p.banner = "usage: akatsuki init [APP] [--force]"
        p.on("--force", "overwrite an existing akatsuki.yaml") { force = true }
      end.parse!(argv)
      path = Init.run(argv.shift || ".", force: force)
      puts "akatsuki init: wrote #{path} (every key is commented out; the defaults apply until you change them)"
      0
    rescue Init::Error => e
      warn "akatsuki init: #{e.message}"
      1
    end

    def new_build(o, app)
      Build.new(app, out: o[:out], gems: o[:gems], dockerfile: o[:dockerfile], offline: o[:offline], config: o[:config])
    end

    def build(argv)
      output = nil
      o, app, make_args = parse_app(argv, "usage: akatsuki build [APP] [options] [-- make args]",
                                    lambda { |p, _|
                                      p.on("--output DIR", "write boot.img, loader.img, sel4_32.elf and manifest.json " \
                                                           "to DIR (for CI/CD)") { |v| output = v }
                                    })
      b = new_build(o, app).generate
      b.set_disk_env(o[:env], o[:env_files]) unless o[:env].empty? && o[:env_files].empty?
      b.make(*make_args)
      puts "akatsuki build: boot image #{File.join(b.out, 'build', 'loader.img')}"
      if output
        m = b.export(File.expand_path(output), make_args)
        puts "akatsuki build: artifacts in #{File.expand_path(output)} (#{m['files'].keys.join(', ')}, manifest.json; " \
             "data disk: #{m['vm']['data_disk'].split(' ').first})"
      end
      0
    rescue Build::Error => e
      warn "akatsuki build: #{e.message}"
      1
    end

    # akatsuki run [APP]: boot as a server (like docker run).
    # akatsuki run APP COMMAND...: run a command once with the same boot image and disk (like docker compose run;
    # bin/rails console, bin/rails db:migrate, bin/rails runner, etc.). When done, it powers off and exits with the
    # command's status.
    # It uses the same disk (/rails/storage) as the server, so stop the server first (QEMU locks the disk)
    def run_qemu(argv)
      o, app, make_args, command = parse_app(argv, "usage: akatsuki run [options] [APP [COMMAND...]] [-- make args]",
                                             command: true)
      b = new_build(o, app).generate
      return run_task(b, o, command, make_args) unless command.empty?

      unless o[:env].empty? && o[:env_files].empty?
        names = b.set_disk_env(o[:env], o[:env_files])
        puts "akatsuki run: disk config area: #{names.join(', ')}"
      end
      # Always sync the config area with disk-config.env (keeping the data). Even if a one-off task was killed midway
      # and its command is still in the config area, boot as a server
      b.make("disk-config", "run", *make_args)
      0
    rescue Build::Error => e
      warn "akatsuki run: #{e.message}"
      1
    end

    def run_task(build, o, command, make_args)
      tty = nil
      if $stdin.tty? && $stdout.tty?
        require "io/console"
        rows, cols = begin
          $stdout.winsize
        rescue StandardError
          [24, 80]
        end
        tty = [rows.positive? ? rows : 24, cols.positive? ? cols : 80]
      end
      build.set_task_env(command, o[:env], o[:env_files], tty: tty, term: ENV.fetch("TERM", "xterm-256color"))
      vmm = make_args.include?("VMM=ch") ? "Cloud Hypervisor" : "QEMU"
      puts "akatsuki run: one-off command: #{command.join(' ')}" \
           "#{" (terminal: Ctrl-A X quits #{vmm}, Ctrl-A Ctrl-A sends Ctrl-A)" if tty}"
      begin
        build.make("task", *make_args)
      rescue Build::Error
        nil # QEMU exited with a non-zero status (Ctrl-A X, etc.). Whether the command finished is visible in the serial log
      end
      status = build.task_status
      if status.nil?
        warn "akatsuki run: #{command.join(' ')} did not finish (QEMU was stopped, or the boot failed; " \
             "serial log #{File.join(build.out, 'build', 'task.log')})"
        return 1
      end
      warn "akatsuki run: #{command.join(' ')} exited with status #{status}" unless status.zero?
      status
    end

    def test(argv)
      script = nil
      stop_after = 3
      o, app, make_args = parse_app(argv, "usage: akatsuki test [APP] --script FILE [options] [-- make args]",
                                    lambda { |p, _|
                                      p.on("--script FILE", "test script (runtime.mk's TEST_SCRIPT)") { |v| script = v }
                                      p.on("--stop-after N", Integer,
                                           "stop Puma after N controller actions (default 3; 0: the script stops QEMU)") do |v|
                                        stop_after = v
                                      end
                                    })
      raise OptionParser::MissingArgument, "--script" unless script

      b = new_build(o, app).generate
      stop = stop_after.positive? ? ["AKATSUKI_STOP_AFTER_REQUESTS=#{stop_after}"] : []
      b.set_disk_env(o[:env] + stop, o[:env_files])
      b.make("test", "TEST_SCRIPT=#{File.expand_path(script)}", *make_args)
      0
    rescue Build::Error => e
      warn "akatsuki test: #{e.message}"
      1
    end

    # What is needed to run on libvirt (docs/spec.md §11.8): the GRUB boot disk (build/boot.img), that VM's data disk
    # (build/libvirt/data.img; -e and --env-file are written to its config area), and the domain XML
    # (build/libvirt/domain.xml).
    # It uses virtio-blk, so it builds with BLK_DRIVER=virtio. virsh runs on the host (outside the builder)
    def libvirt(argv)
      name = nil
      o, app, make_args = parse_app(argv, "usage: akatsuki libvirt [APP] [options] [-- make args]",
                                    ->(p, _) { p.on("--name NAME", "libvirt domain name (default: akatsuki-APP)") { |v| name = v } })
      b = new_build(o, app).generate
      unless o[:env].empty? && o[:env_files].empty?
        names = b.set_disk_env(o[:env], o[:env_files])
        puts "akatsuki libvirt: disk config area: #{names.join(', ')}"
      end
      name ||= "akatsuki-#{File.basename(b.app)}"
      make_args = ["BLK_DRIVER=virtio", *make_args] unless make_args.any? { |a| a.start_with?("BLK_DRIVER=") }
      b.make("libvirt", "LIBVIRT_NAME=#{name}", *make_args)
      xml = File.join(b.out, "build", "libvirt", "domain.xml")
      puts <<~TEXT

        akatsuki libvirt: #{xml}
        On the host (libvirt, qemu:///system; the default NAT network gives the VM an address by DHCP):
          virsh -c qemu:///system define #{xml}
          virsh -c qemu:///system start #{name} --console      # serial console; Ctrl-] leaves it
          virsh -c qemu:///system shutdown #{name}             # ACPI power button (graceful stop)
        (plain "virsh" as a normal user connects to qemu:///session, which has no "default" network)
        The VM prints its address ("DHCP finished, IP address is ..."); Rails listens on port 3000.
        libvirt's QEMU must be able to read the boot disk and write the data disk (directory permissions).
      TEXT
      0
    rescue Build::Error => e
      warn "akatsuki libvirt: #{e.message}"
      1
    end

    # Data disk image (docs/spec.md §11.9; used by the deployment side to prepare a VM's data disk):
    #   akatsuki disk create PATH [--size MIB] [-e NAME=VALUE] [--env-file FILE]
    #   akatsuki disk config PATH (-e NAME=VALUE | --env-file FILE | --clear)
    # Layout is in tools/akatsuki_disk.rb (MBR, the config area at the start of the partition, FAT after it; FAT is
    # created on first boot). -e and --env-file are secrets written to the config area (docker run -e). Treat an image
    # with secrets written to it as a secret
    def disk(argv)
      action = argv.shift
      size = 1024
      clear = false
      env = []
      env_files = []
      parser = OptionParser.new do |p|
        p.banner = "usage: akatsuki disk create PATH [--size MIB] [-e NAME=VALUE] [--env-file FILE]\n" \
                   "       akatsuki disk config PATH (-e NAME=VALUE | --env-file FILE | --clear)"
        p.on("--size MIB", Integer, "disk size in MiB (create; default 1024)") { |v| size = v }
        p.on("-e", "--env NAME=VALUE", "environment variable for the config area") { |v| env << v }
        p.on("--env-file FILE", "file of NAME=VALUE lines for the config area") { |v| env_files << v }
        p.on("--clear", "empty the config area (config)") { clear = true }
      end
      parser.parse!(argv)
      path = argv.shift
      unless %w[create config].include?(action) && path
        warn parser.banner
        return 2
      end
      raise OptionParser::InvalidArgument, "--clear cannot be used with -e or --env-file" if clear && !(env.empty? && env_files.empty?)

      lines = env_files.flat_map do |f|
        raise OptionParser::InvalidArgument, "#{f} not found" unless File.exist?(f)

        File.readlines(f, chomp: true).reject { |l| l.strip.empty? || l.start_with?("#") }
      end
      env.each do |e|
        raise OptionParser::InvalidArgument, "-e #{e}: expected NAME=VALUE" unless e.include?("=")

        lines << e
      end
      tools = File.join(Akatsuki::ROOT, "tools")
      require "tmpdir"
      Dir.mktmpdir("akatsuki-disk") do |tmp|
        envfile = nil
        unless lines.empty?
          envfile = File.join(tmp, "config.env")
          File.open(envfile, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |f| f.write("#{lines.join("\n")}\n") }
        end
        cmd = if action == "create"
                raise OptionParser::InvalidArgument, "#{path} exists (use disk config to change it)" if File.exist?(path)

                [RbConfig.ruby, File.join(tools, "mkdisk.rb"), path, size.to_s, *envfile]
              else
                [RbConfig.ruby, File.join(tools, "diskconfig.rb"), path, envfile || "--clear"]
              end
        if action == "config" && !clear && !envfile
          warn "akatsuki disk config: give -e, --env-file or --clear"
          return 2
        end
        system(*cmd) ? 0 : 1
      end
    end

    def copy_app(argv)
      require_relative "dockerignore"
      src, dest, exclude = argv
      raise OptionParser::MissingArgument, "SRC DEST" unless dest

      ignore = DockerIgnore.load(src)
      # exclude in akatsuki.yaml (build.rb writes it to archive-exclude). Appended after .dockerignore
      if exclude && File.exist?(exclude) && !File.read(exclude).strip.empty?
        ignore.add(File.read(exclude), source: "#{exclude} (akatsuki.yaml exclude)")
      end
      copied, skipped = ignore.copy(File.expand_path(src), File.expand_path(dest))
      puts "akatsuki copy-app: #{copied} files -> #{dest} (#{skipped} left out by #{ignore.source})"
      0
    end

    def gemext(argv)
      require_relative "gemext"
      o = { without: [], ld: "ld", objcopy: "objcopy", ar: "ar" }
      OptionParser.new do |p|
        p.banner = "usage: akatsuki gemext --gemfile PATH --gems DIR --cruby-out DIR --out DIR [options]"
        p.on("--gemfile PATH", "the app's Gemfile (Gemfile.lock must be next to it)") { |v| o[:gemfile] = v }
        p.on("--gems DIR", "directory of the .gem files") { |v| o[:gems] = v }
        p.on("--cruby-out DIR", "the CRuby build (cruby/build of the Akatsuki tree)") { |v| o[:cruby_out] = v }
        p.on("--out DIR", "output directory") { |v| o[:out] = v }
        p.on("--without GROUPS", "groups to leave out, like BUNDLE_WITHOUT") do |v|
          o[:without] = v.split(/[:\s,]+/).reject(&:empty?).map(&:to_sym)
        end
        p.on("--ld CMD") { |v| o[:ld] = v }
        p.on("--objcopy CMD") { |v| o[:objcopy] = v }
        p.on("--ar CMD") { |v| o[:ar] = v }
      end.parse!(argv)
      missing = %i[gemfile gems cruby_out out].reject { |k| o[k] }
      raise OptionParser::MissingArgument, missing.map { |k| "--#{k.to_s.tr('_', '-')}" }.join(", ") unless missing.empty?

      GemExt.new(**o).run
      0
    rescue GemExt::Error => e
      warn "akatsuki gemext: #{e.message}"
      1
    end
  end
end
