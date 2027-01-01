# frozen_string_literal: true

require "digest"
require "fileutils"
require "rbconfig"
require_relative "version"
require_relative "bundle"
require_relative "components"
require_relative "config"
require_relative "dockerfile"
require_relative "entry"
require_relative "gems"
require_relative "stage"

module Akatsuki
  # akatsuki build / run / test: from the app directory (Dockerfile, Gemfile.lock, .dockerignore), create
  # the work directory for building the boot image (default <app>/.akatsuki) and build it with runtime.mk
  #
  # Created in the work directory (the files a hand-written app directory would contain):
  #   environment       The Dockerfile's ENV (including the base image's and USER's home)
  #   entry.rb          The Dockerfile's ENTRYPOINT and CMD (entry.rb)
  #   Makefile          Settings and the include of runtime.mk
  #   disk-config.env   Environment variables written to the disk's config area (secrets; -e and --env-file of akatsuki
  #                     run / test)
  #   gems/             The .gem files in Gemfile.lock (copied from local stores or fetched from the remote; gems.rb)
  #   build/            Output of runtime.mk (build/loader.img is the boot image, build/disk.img the data disk)
  class Build
    class Error < StandardError; end

    # Docker environment variables not passed through because they are meaningless in Akatsuki (name => reason)
    # MALLOC_CONF (2026-12-25): tunes jemalloc on Linux (Mastodon's Dockerfile sets narenas:2, background_thread:true,
    # dirty_decay_ms:1000, etc., assuming free pages are returned to the OS). The Akatsuki Ruby PD embeds jemalloc with
    # settings that assume memory is never returned (JEMALLOC_OPTS in ../../cruby/native.mk), so the Dockerfile's value
    # must not override them.
    # If set explicitly with akatsuki run -e MALLOC_CONF=..., it takes effect from the disk's config area
    DROP_ENV = {
      "LD_PRELOAD" => "is not used on Akatsuki",
      "MALLOC_CONF" => "tunes Linux's jemalloc; Akatsuki's built-in jemalloc keeps its own settings " \
                       "(akatsuki run -e MALLOC_CONF=... still applies)"
    }.freeze

    attr_reader :app, :out

    # gems: local .gem stores (any number; searched before fetching). offline: do not fetch from the network.
    # config: location of akatsuki.yaml (default: akatsuki.yaml in the app directory; default configuration if absent;
    # config.rb)
    def initialize(app, out: nil, gems: [], dockerfile: nil, offline: false, config: nil, log: $stdout)
      @app = File.expand_path(app)
      @out = File.expand_path(out || File.join(@app, ".akatsuki"))
      # The gem store is gems/ in the work directory (gathers the gems in Gemfile.lock; gems.rb)
      @gems = File.join(@out, "gems")
      @gem_sources = Array(gems) + [File.join(Akatsuki::ROOT, "vendor", "gems", "rails")]
      @offline = offline
      @dockerfile_path = File.expand_path(dockerfile || File.join(@app, "Dockerfile"))
      @config_path = config
      @log = log
    end

    # Create the work directory (does not run make)
    def generate
      raise Error, "#{@dockerfile_path} not found" unless File.exist?(@dockerfile_path)
      raise Error, "#{File.join(@app, 'Gemfile.lock')} not found" unless File.exist?(File.join(@app, "Gemfile.lock"))

      @config = Config.load(@app, @config_path)
      df = Dockerfile.load(@dockerfile_path)
      entry = @entry = Entry.new(df, @app, cmd: @config.command)
      env = environment(df)
      without = env.fetch("BUNDLE_WITHOUT", "").split(/[:\s,]+/).reject(&:empty?)

      FileUtils.mkdir_p(@out)
      @gemfile = ruby_platform_lock
      @gemfile, removed = without_gems(@gemfile)
      @wanted = Gems.new(gemfile: @gemfile, cache: @gems, sources: @gem_sources,
                         without: without.map(&:to_sym), offline: @offline, log: @log).fetch
      # Run the Ruby commands (assets:precompile, etc.) among the Dockerfile's RUNs inside the builder (stage.rb)
      stage = Stage.new(df, app: @app, out: @out, offline: @offline, skip: @config.skip_build_steps,
                        prebuilt: @config.prebuilt, log: @log)
      @app_src = stage.run
      write(File.join(@out, "environment"), environment_text(df, env))
      # exclude in akatsuki.yaml, plus the assets if assets.include is false (what to leave out of the archive;
      # runtime.mk's APP_EXCLUDE passes it to akatsuki copy-app)
      write(File.join(@out, "archive-exclude"), @config.archive_exclude.map { "#{_1}\n" }.join)
      asset_summary = export_assets(@app_src)
      write(File.join(@out, "entry.rb"), entry.to_ruby)
      write(File.join(@out, "Makefile"), makefile(without))
      config = File.join(@out, "disk-config.env")
      write_secret(config, "") unless File.exist?(config)

      @log.puts "akatsuki build: #{@app}"
      @log.puts "  Dockerfile:  #{@dockerfile_path} (base image #{df.base_image})"
      @log.puts "  WORKDIR:     #{df.workdir}, USER #{df.user || 'root'} (HOME #{env['HOME']})"
      @log.puts "  command:     #{entry.command.join(' ')}#{' (db:prepare first, bin/docker-entrypoint)' if entry.db_prepare}"
      @log.puts "  environment: #{env.keys.join(', ')}"
      @log.puts "  config:      #{@config.summary}"
      @log.puts "  gems:        #{@gems} (without #{without.join(', ')})"
      @log.puts "  left out:    #{removed.join(', ')} (#{Config::FILE} gems.without)" unless removed.empty?
      stage.steps.each { |s| @log.puts "  build step:  #{s.command}" }
      stage.skipped.each { |s| @log.puts "  skipped:     #{s} (not useful on Akatsuki)" }
      @log.puts "  excluded:    #{@config.exclude.join(', ')} (#{Config::FILE})" unless @config.exclude.empty?
      @log.puts "  assets:      #{asset_summary}"
      (df.warnings + entry.warnings + @warnings).each { |w| @log.puts "  warning:     #{w}" }
      @log.puts "  output:      #{@out}"
      self
    rescue Config::Error, Dockerfile::Error, Entry::Error, Bundle::Error, Gems::Error, Stage::Error => e
      raise Error, e.message
    end

    # Environment variables written to the disk's config area (like docker run -e and --env-file)
    def set_disk_env(pairs, files)
      lines = env_lines(pairs, files)
      write_secret(File.join(@out, "disk-config.env"), lines.empty? ? "" : "#{lines.join("\n")}\n")
      lines.map { |l| l.split("=", 2).first }
    end

    # Write the config area for a one-off task (akatsuki run APP COMMAND...) (task-config.env): disk-config.env
    # (the server's secrets) plus the task-only -e and --env-file, the command (AKATSUKI_COMMAND) and the terminal
    # settings (tty). make task writes it to the config area before booting and restores disk-config.env afterwards
    # (runtime.mk). Later entries win for the same name
    # tty: [rows, columns] (when run from a terminal on the host; like docker run -it) or nil
    def set_task_env(command, pairs, files, tty: nil, term: nil)
      @entry.check_task(command)
      base = File.readlines(File.join(@out, "disk-config.env"), chomp: true).reject { |l| l.strip.empty? || l.start_with?("#") }
      extra = env_lines(pairs, files)
      extra << "AKATSUKI_COMMAND=#{Entry.encode_task(command)}"
      if tty
        extra << "AKATSUKI_TTY=#{tty[0]}x#{tty[1]}"
        extra << "TERM=#{term}" if term && !term.empty?
      end
      names = extra.map { |l| l.split("=", 2).first }
      lines = base.reject { |l| names.include?(l.split("=", 2).first) } + extra
      write_secret(File.join(@out, "task-config.env"), "#{lines.join("\n")}\n")
    rescue Entry::Error => e
      raise Error, e.message
    end

    # Exit status of a one-off task ("ruby finished, status=N" in build/task.log, the QEMU serial log). nil if unknown
    def task_status
      log = File.join(@out, "build", "task.log")
      return nil unless File.exist?(log)

      File.binread(log).scan(/akatsuki: ruby finished, status=(\d+)/).last&.first&.to_i
    end

    def env_lines(pairs, files)
      lines = []
      files.each do |f|
        raise Error, "#{f} not found" unless File.exist?(f)

        File.readlines(f, chomp: true).each { |l| lines << l unless l.strip.empty? || l.start_with?("#") }
      end
      pairs.each do |p|
        name, value = p.split("=", 2)
        raise Error, "-e #{name}: expected NAME=VALUE" if value.nil?

        lines << "#{name}=#{value}"
      end
      lines
    end

    def make(*args)
      cmd = ["make", "-C", @out, *args]
      @log.puts "$ #{cmd.join(' ')}"
      system(*cmd) or raise Error, "make failed (#{cmd.join(' ')})"
    end

    # Write the artifacts to dir (akatsuki build --output; used by CI/CD for deployment; docs/spec.md §10.7, §11.9):
    #   boot.img       GRUB boot disk (MBR and ISO 9660; boots both as a disk and as a CD-ROM)
    #   loader.img     Microkit boot image (QEMU's -initrd)
    #   sel4_32.elf    seL4 kernel (QEMU's -kernel, multiboot)
    #   manifest.json  Version, configuration (disk driver, memory, etc.), VM requirements, SHA-256 of each file
    #   assets/        Assets left out of the boot image when assets.include in akatsuki.yaml is false (to upload to the
    #                  CDN)
    # Secrets (disk-config.env) and the data disk are not written out (create the data disk with akatsuki disk)
    def export(dir, make_args)
      rel = dir.delete_prefix("#{@app}/")
      if rel != dir && !rel.start_with?(".akatsuki/")
        require_relative "dockerignore"
        unless DockerIgnore.load(@app).excluded?(rel)
          @log.puts "akatsuki build: warning: #{dir} is inside the app and not in .dockerignore; the next build " \
                    "would copy the artifacts into the image (use .akatsuki/dist or add it to .dockerignore)"
        end
      end
      make("boot-image", *make_args)
      config = print_config(make_args)
      FileUtils.mkdir_p(dir)
      files = {}
      { "boot.img" => "boot.img", "loader.img" => "loader.img", "sel4_32.elf" => "sel4_32.elf" }.each do |name, src|
        path = File.join(@out, "build", src)
        FileUtils.cp(path, File.join(dir, name))
        files[name] = { "size" => File.size(path), "sha256" => Digest::SHA256.file(path).hexdigest }
      end
      manifest = {
        "akatsuki" => { "version" => Build.version, "revision" => ENV.fetch("AKATSUKI_REVISION", "unknown") },
        "app" => { "name" => File.basename(@app), "revision" => app_revision },
        "built_at" => Time.now.utc.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "config" => config,
        "vm" => {
          "arch" => "x86_64",
          "firmware" => "bios or uefi (secure boot off)",
          "boot_disk" => "boot.img (GRUB; attach on a bus Akatsuki does not drive, such as SATA, IDE or SCSI)",
          "data_disk" => "#{config['BLK_DRIVER'] == 'virtio' ? 'virtio-blk' : 'nvme'} (akatsuki disk create; " \
                         "secrets in its config area)",
          "network" => "virtio-net (DHCP)",
          "rng" => "RDRAND/RDSEED, or virtio-rng",
          "memory_mib_min" => config["MEMORY_MIB"],
          "console" => "serial COM1, 115200 baud",
          "stop" => "ACPI power button"
        },
        "files" => files,
        "assets" => asset_manifest(dir),
        # Licenses of the components and gems in the boot image (components.rb; shows what is needed when giving the
        # boot image to others)
        "components" => Components.list(gems: @wanted.map(&:first), allocator: @config.allocator || "jemalloc",
                                        cxx: Components.cxx?(File.join(@out, "build", "ruby.elf"))).map(&:to_h),
        "gems" => Components.gem_licenses(wanted_gem_files)
      }
      require "json"
      File.write(File.join(dir, "manifest.json"), "#{JSON.pretty_generate(manifest)}\n")
      manifest
    end

    # Paths of the installed gems' .gem files (git gems have the commit in the name; gem_file in bundle.rb)
    def wanted_gem_files
      git = Bundle.lock_git_sources(File.join(File.dirname(@gemfile), "Gemfile.lock"))
      @wanted.map { |n, v| File.join(@gems, Bundle.gem_file(n, v, git)) }.select { |f| File.exist?(f) }
    end

    # assets/ of akatsuki build --output, and assets in manifest.json
    def asset_manifest(dir)
      a = @config.assets
      out = File.join(dir, "assets")
      FileUtils.rm_rf(out)
      info = { "in_image" => a.include, "cdn_host" => a.cdn_host, "paths" => a.paths }
      return info if a.include

      src = File.join(@out, "assets")
      FileUtils.cp_r(src, out) if File.directory?(src)
      files = File.directory?(out) ? Dir.glob("**/*", File::FNM_DOTMATCH, base: out).select { File.file?(File.join(out, _1)) } : []
      info.merge("dir" => "assets", "files" => files.size,
                 "bytes" => files.sum { File.size(File.join(out, _1)) })
    end

    def self.version
      Akatsuki::VERSION
    end

    private

    # print-config of runtime.mk (KEY=VALUE lines). Numbers become integers
    def print_config(make_args)
      cmd = ["make", "-s", "--no-print-directory", "-C", @out, "print-config", *make_args]
      out = IO.popen(cmd, &:read)
      raise Error, "make print-config failed" unless $?.success?

      out.lines.filter_map do |l|
        k, v = l.chomp.split("=", 2)
        [k, v.match?(/\A\d+\z/) ? v.to_i : v] if v
      end.to_h
    end

    # Version of the app source (GITHUB_SHA in CI, or the git commit). nil if unknown
    def app_revision
      return ENV["GITHUB_SHA"] if ENV["GITHUB_SHA"]

      out = IO.popen(["git", "-C", @app, "rev-parse", "HEAD"], err: File::NULL, &:read).to_s.strip
      $?.success? && !out.empty? ? out : nil
    rescue SystemCallError
      nil
    end

    # Create a Gemfile.lock with only the ruby platform and return the path of its Gemfile (lock/ in the work directory)
    #
    # Rails 8's rails new writes Gemfile.lock with only the platforms used by Docker (x86_64-linux-gnu,
    # x86_64-linux-musl, etc.).
    # As is, Bundler in the Ruby PD (x86_64-linux-musl) would look for the musl versions, which ship prebuilt shared
    # libraries. Akatsuki links C extensions statically from source, so the ruby-platform versions are needed.
    # The ruby versions can have different dependencies (nokogiri's ruby version also depends on mini_portile2), so
    # re-resolve with the real Bundler (bundle lock --add-platform ruby --remove-platform ...). The app's Gemfile.lock
    # is not modified.
    # The archive's /rails/Gemfile.lock is replaced with this Gemfile.lock (APP_GEMFILE in runtime.mk)
    def ruby_platform_lock
      src_gemfile = File.join(@app, "Gemfile")
      src_lock = File.join(@app, "Gemfile.lock")
      text = File.read(src_lock)
      platforms = text[/^PLATFORMS\n((?:  \S+\n)+)/, 1].to_s.split
      return src_gemfile if platforms == ["ruby"]

      dir = File.join(@out, "lock")
      key = Digest::SHA256.hexdigest(File.read(src_gemfile) + text)
      stamp = File.join(dir, ".source-sha256")
      gemfile = File.join(dir, "Gemfile")
      return gemfile if File.exist?(stamp) && File.read(stamp) == key && File.exist?(File.join(dir, "Gemfile.lock"))
      raise Error, "Gemfile.lock has no ruby platform; converting it needs the network (drop --offline)" if @offline

      FileUtils.rm_rf(dir)
      FileUtils.mkdir_p(dir)
      FileUtils.cp(src_gemfile, gemfile)
      FileUtils.cp(src_lock, File.join(dir, "Gemfile.lock"))
      %w[.ruby-version .tool-versions].each do |f|
        FileUtils.cp(File.join(@app, f), dir) if File.exist?(File.join(@app, f))
      end
      bundle = File.join(RbConfig::CONFIG["bindir"], "bundle")
      cmd = [bundle, "lock", "--add-platform", "ruby", "--remove-platform", *(platforms - ["ruby"])]
      env = { "BUNDLE_GEMFILE" => gemfile, "BUNDLE_VERSION" => "system", "BUNDLE_FROZEN" => "false",
              "BUNDLE_DEPLOYMENT" => "false", "BUNDLE_PATH" => nil, "BUNDLE_WITHOUT" => nil, "RUBYOPT" => nil,
              "RUBYLIB" => nil, "GEM_HOME" => nil, "GEM_PATH" => nil }
      @log.puts "akatsuki build: Gemfile.lock has platforms #{platforms.join(', ')}; locking for ruby"
      @log.puts "$ #{cmd.join(' ')}"
      system(env, *cmd, chdir: dir) or raise Error, "bundle lock failed (#{dir})"
      File.write(stamp, key)
      gemfile
    end

    # gems.without in akatsuki.yaml: remove gems from copies of Gemfile and Gemfile.lock (gems-without/ in the work
    # directory).
    # The app's files are not modified. The archive's Gemfile and Gemfile.lock become these copies (APP_GEMFILE in
    # runtime.mk).
    # Returns [Gemfile to use, names of removed gems]
    def without_gems(gemfile)
      names = @config.gems_without
      return [gemfile, []] if names.empty?

      dir = File.join(@out, "gems-without")
      FileUtils.mkdir_p(dir)
      text, lock, removed = Bundle.remove_gems(File.read(gemfile), File.read(File.join(File.dirname(gemfile), "Gemfile.lock")),
                                               names)
      write(File.join(dir, "Gemfile"), text)
      write(File.join(dir, "Gemfile.lock"), lock)
      # ruby file: ".ruby-version" in the Gemfile is read next to the Gemfile
      %w[.ruby-version .tool-versions].each do |f|
        src = File.join(@app, f)
        write(File.join(dir, f), File.read(src)) if File.exist?(src)
      end
      [File.join(dir, "Gemfile"), removed]
    end

    def environment(df)
      env = df.env.dup
      @warnings = []
      DROP_ENV.each do |k, why|
        @warnings << "ENV #{k} #{why}; left out" if env.delete(k)
      end
      env["HOME"] = df.home unless env.key?("HOME")
      # RUN bundle config set [--local] without "development test" (Mastodon's Dockerfile). It means the same as ENV
      # BUNDLE_WITHOUT, so use it if ENV does not have one (decides which gem groups to install)
      if !env.key?("BUNDLE_WITHOUT") && (without = bundle_config_without(df))
        env["BUNDLE_WITHOUT"] = without
      end
      # Gem location. Akatsuki lays gems out in Bundler's BUNDLE_PATH form (/usr/local/bundle/ruby/<version>/;
      # tools/bundle_install.rb).
      # Rails' Dockerfile sets ENV BUNDLE_PATH, but for Dockerfiles that do not (Mastodon, which relies on
      # GEM_HOME=/usr/local/bundle from the ruby base image), tell Bundler the same location too
      env["BUNDLE_PATH"] = "/usr/local/bundle" unless env.key?("BUNDLE_PATH")
      # Do not create bootsnap's compile cache (tmp/cache/bootsnap/compile-cache-iseq) (2026-12-26). Akatsuki's tmp is
      # in memory (tmpfs) and cleared on every boot, so it does not help the next boot and costs write time and tmpfs
      # (3,826 files, about 20MiB for Mastodon. Disabling it makes boot about 1.3 s faster and peak heap about 15MiB
      # lower).
      # The load path cache (load-path-cache, about 0.4MiB), which helps during boot too, is kept. If the Dockerfile's
      # ENV sets it, that is used
      if !env.key?("DISABLE_BOOTSNAP_COMPILE_CACHE") && lock_has_gem?("bootsnap")
        env["DISABLE_BOOTSNAP_COMPILE_CACHE"] = "1"
      end
      # restart, stop_timeout, watchdog_timeout in akatsuki.yaml (boot image defaults; -e in the disk's config area
      # wins)
      @config.env.each do |k, v|
        @warnings << "ENV #{k} in the Dockerfile is overridden by #{Config::FILE}" if env.key?(k) && env[k] != v
        env[k] = v
      end
      env
    end

    # bundle config set [--local|--global] without "a b" in RUN (the last one). Groups are separated by :
    # (BUNDLE_WITHOUT form)
    # When assets.include in akatsuki.yaml is false, write the assets left out of the boot image to assets/ in the work
    # directory (paths relative to public/; upload as is to the CDN. Rails serves public/ at /, so they match the URL
    # paths).
    # Leftovers from the previous run (files no longer present) are removed. Returns a line to display
    def export_assets(src)
      a = @config.assets
      dest = File.join(@out, "assets")
      if a.include
        FileUtils.rm_rf(dest)
        return "in the image#{" (referenced via #{a.cdn_host})" if a.cdn_host}"
      end

      require_relative "dockerignore"
      rules = DockerIgnore.new("", source: Config::FILE)
      rules.add(@config.archive_exclude.drop(@config.exclude.size).join("\n"), source: "#{Config::FILE} assets")
      wanted = {}
      a.paths.each do |path|
        dir = File.join(src, path)
        next unless File.directory?(dir)

        Find.find(dir) do |f|
          next unless File.file?(f)

          rel = f.delete_prefix("#{src}/")
          wanted[rel.delete_prefix("public/")] = f if rules.excluded?(rel)
        end
      end
      bytes = 0
      wanted.each do |rel, f|
        target = File.join(dest, rel)
        st = File.stat(f)
        bytes += st.size
        next if File.exist?(target) && File.size(target) == st.size && File.mtime(target) == st.mtime

        FileUtils.mkdir_p(File.dirname(target))
        FileUtils.cp(f, target, preserve: true)
      end
      if File.directory?(dest)
        Find.find(dest) do |f|
          next unless File.file?(f)

          FileUtils.rm_f(f) unless wanted.key?(f.delete_prefix("#{dest}/"))
        end
      end
      format("not in the image; %<n>d files (%<mib>.1f MiB) in %<dest>s to upload to %<cdn>s",
             n: wanted.size, mib: bytes / 1048576.0, dest: dest, cdn: a.cdn_host)
    end

    # Whether the app's Gemfile.lock has the gem (a "    name (version)" line in specs)
    def lock_has_gem?(name)
      File.read(File.join(@app, "Gemfile.lock")).match?(/^    #{Regexp.escape(name)} \(/)
    end

    def bundle_config_without(df)
      found = nil
      df.runs.each do |run|
        run.command.scan(/\bbundle\s+config\s+(?:set\s+)?(?:--(?:local|global)\s+)?without\s+("[^"]*"|'[^']*'|\S+)/) do |(v)|
          found = v.delete("\"'").split(/[\s:,]+/).reject(&:empty?).join(":")
        end
      end
      found
    end

    def environment_text(df, env)
      lines = ["# Generated by akatsuki build (the Dockerfile's ENV; #{df.path}). Becomes /akatsuki/environment in the archive",
               "# Never put secrets here. Pass them through the disk's config area (akatsuki run -e, --env-file)"]
      env.each { |k, v| lines << "#{k}=#{v}" }
      "#{lines.join("\n")}\n"
    end

    # Location of the app in the archive (no leading /). The Dockerfile's WORKDIR (/rails for Rails, /opt/mastodon for
    # Mastodon)
    def app_root
      root = @entry.workdir.to_s.sub(%r{\A/+}, "").sub(%r{/+\z}, "")
      raise Error, "WORKDIR #{@entry.workdir.inspect}: the app needs a directory of its own (like /rails)" if root.empty?
      raise Error, "WORKDIR #{@entry.workdir}: spaces and quotes are not supported" if root.match?(/[\s"'\\]/)

      root
    end

    def makefile(without)
      <<~MAKE
        # Generated by akatsuki build (lib/akatsuki/build.rb). Regenerated every time akatsuki build runs
        #
        #   make           Build build/loader.img (the boot image)
        #   make run       Boot it in QEMU (KVM=1, BLK_DRIVER=virtio, etc. as in runtime.mk)
        AKATSUKI_ROOT := #{Akatsuki::ROOT}
        APP_DIR := $(CURDIR)
        APP_SRC := #{@app_src}
        APP_GEMFILE := #{@gemfile}
        APP_ENTRY := $(CURDIR)/entry.rb
        APP_ENVIRONMENT := $(CURDIR)/environment
        APP_EXCLUDE := $(CURDIR)/archive-exclude
        APP_ROOTFS := $(AKATSUKI_ROOT)/runtime/rootfs
        GEMS := #{@gems}
        BUNDLE_WITHOUT := #{without.join(':')}
        DISK_CONFIG := $(CURDIR)/disk-config.env
        # Location of the app in the archive (the Dockerfile's WORKDIR)
        APP_ROOT := #{app_root}
        # Boot image configuration (#{@config.path || "no akatsuki.yaml; defaults"})
        #{@config.make_vars.map { |k, v| "#{k} := #{v}" }.join("\n")}

        include $(AKATSUKI_ROOT)/runtime/runtime.mk
      MAKE
    end

    # Do not write if the content is the same (so make does not rebuild)
    def write(path, text)
      File.write(path, text) unless File.exist?(path) && File.read(path) == text
    end

    def write_secret(path, text)
      return if File.exist?(path) && File.read(path) == text

      File.open(path, File::WRONLY | File::CREAT | File::TRUNC, 0o600) { |f| f.write(text) }
      File.chmod(0o600, path)
    end
  end
end
