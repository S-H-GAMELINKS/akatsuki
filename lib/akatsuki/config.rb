# frozen_string_literal: true

module Akatsuki
  # akatsuki.yaml: configuration of the boot image (docs/spec.md §10.4). Placed in the app directory. Optional (all defaults)
  #
  # Put here only what the Dockerfile cannot express (what Docker decides with docker run or docker compose).
  # App assembly, ENV and CMD come from the Dockerfile. Secrets are passed through the disk's config area (akatsuki run
  # -e).
  #
  #   memory:
  #     heap: 1GiB              # Ruby PD memory (malloc and GC). Restarts when exhausted. Default 512MiB
  #                             # (docker run --memory)
  #     tmpfs: 64MiB            # Writable in-memory storage (/tmp, /rails/tmp, /rails/log, etc.). Default 64MiB
  #                             # (--tmpfs)
  #     jit: 48MiB              # YJIT machine code area (ruby --yjit-exec-mem-size). Uses physical memory from
  #                             # the start. Default 48MiB
  #   limits:
  #     threads: 32             # Maximum Ruby PD threads (total of Puma, Solid Queue, Action Cable, etc.). Default 32
  #     sockets: 32             # Maximum sockets (TCP and UDP). Default 32
  #   restart: on-failure       # Restart policy (docker run --restart). no, on-failure[:N], always, unless-stopped
  #   stop_timeout: 10s         # Deadline when it does not stop (docker stop -t, compose's stop_grace_period).
  #                             # Default 10s
  #   watchdog_timeout: 60s     # Time before restarting when a Ruby thread cannot run. 0 = no watchdog. Default 60s
  #   command: [bundle, exec, puma, -C, config/puma.rb]
  #                             # Replaces the Dockerfile's CMD (docker compose's command). An array or a
  #                             # space-separated string. Used by apps whose Dockerfile has no CMD (Mastodon, which
  #                             # splits web and sidekiq in compose)
  #   skip_build_steps: [assets:precompile]
  #                             # Ruby commands in the Dockerfile's RUNs not to run in the builder (steps containing
  #                             # this string). Used for steps that need tools the builder lacks (vite on Node.js,
  #                             # etc.); put their results in the app directory
  #   prebuilt: [public/assets, public/packs]
  #                             # Paths taken from the app directory as the results of the skipped steps (included
  #                             # even if .dockerignore excludes them; in Docker the build stage creates them, so
  #                             # .dockerignore usually excludes them)
  #   exclude: [spec/, "public/packs/**/*.map"]
  #                             # What to leave out of the archive (same syntax as .dockerignore; appended after
  #                             # .dockerignore). Akatsuki keeps the whole archive in memory, so excluding what is
  #                             # not read at run time (tests, front-end sources, source maps, etc.) saves memory
  #                             # (docs/spec.md §14.7)
  #   assets:                   # Prebuilt assets (CSS, JavaScript, images, etc.)
  #     include: false          # Whether to include them in the boot image. Default true. If false, the contents of
  #                             # paths are left out of the archive (the manifest the app reads at run time is kept)
  #                             # and written to assets/ in the work directory (to upload to the CDN)
  #     cdn_host: https://cdn.example.com
  #                             # CDN that serves the assets. Becomes Rails' asset_host (unless the app sets it itself).
  #                             # Required if include: false. Also usable with true (the CDN pulls from Rails)
  #     paths: [public/assets, public/packs]
  #                             # Asset locations (under public/). Default: public/assets (Propshaft, Sprockets),
  #                             # public/packs (vite_ruby, Webpacker), public/vite (vite_ruby)
  #     host_env: [CDN_HOST]    # Environment variables that receive cdn_host (ones the app reads itself, e.g.
  #                             # Mastodon's CDN_HOST)
  #   malloc:                   # malloc of the Ruby PD
  #     allocator: jemalloc     # jemalloc (default) or musl (musl's malloc, for comparison). Requires a rebuild
  #                             # (RUBY_MALLOC in runtime.mk)
  #     conf: "narenas:2"       # jemalloc settings (MALLOC_CONF syntax). Added to Akatsuki's default settings
  #                             # (JEMALLOC_OPTS in cruby/native.mk), overriding the same keys.
  #                             # akatsuki run -e MALLOC_CONF=... wins
  #   env:                      # Default environment variables of the boot image (applied after the Dockerfile's
  #                             # ENV; -e wins). Put what you want to change only on Akatsuki (GC tuning,
  #     RUBY_GC_HEAP_FREE_SLOTS_GOAL_RATIO: "0.30"   # AKATSUKI_* settings, etc.). No secrets (names containing
  #                             # SECRET, PASSWORD, TOKEN, KEY, etc. are rejected; pass them with -e)
  #   gems:
  #     without: [charlock_holmes]
  #                             # Remove gems that cannot run on Akatsuki (names of gems in the Gemfile). Removed
  #                             # from the copies of Gemfile and Gemfile.lock in the work directory (the app's files
  #                             # are not modified). Gems used only by the removed gems are removed too. Code that
  #                             # requires a removed gem raises LoadError at run time
  #
  # memory and limits become C constants and the PD configuration (HEAP_MIB etc. in runtime.mk; requires a rebuild).
  # restart, stop_timeout and watchdog_timeout become defaults of the boot image's environment variables
  # (AKATSUKI_RESTART, etc.; -e in the disk's config area wins, so they can be changed without rebuilding the boot
  # image)
  class Config
    class Error < StandardError; end

    FILE = "akatsuki.yaml"
    DEFAULTS = { heap_mib: 512, tmpfs_mib: 64, jit_mib: 48, threads: 32, sockets: 32 }.freeze
    KEYS = %w[memory limits restart stop_timeout watchdog_timeout command skip_build_steps prebuilt exclude assets malloc env
              gems].freeze
    MALLOC_KEYS = %w[allocator conf].freeze
    ALLOCATORS = %w[jemalloc musl].freeze
    GEMS_KEYS = %w[without].freeze
    ENV_NAME_RE = /\A[A-Za-z_][A-Za-z0-9_]*\z/
    # Names that look like secrets (not allowed in env; must be passed via -e in the disk's config area)
    SECRET_NAME_RE = /SECRET|PASSWORD|PASSWD|TOKEN|CREDENTIAL|PRIVATE|(\A|_)KEY(\z|_)|_KEY\z/i
    ASSET_KEYS = %w[include cdn_host paths host_env].freeze
    DEFAULT_ASSET_PATHS = %w[public/assets public/packs public/vite].freeze
    # Files within the asset locations that stay in the boot image because the app reads them at run time (manifest)
    ASSET_MANIFESTS = %w[**/.manifest.json **/.sprockets-manifest-*.json **/manifest*.json .vite/].freeze
    # Environment variable for making cdn_host Rails' asset_host (read by entry.rb)
    ASSET_HOST_ENV = "AKATSUKI_ASSET_HOST"
    Assets = Struct.new(:include, :cdn_host, :paths, :host_env, keyword_init: true)
    MEMORY_KEYS = %w[heap tmpfs jit].freeze
    LIMIT_KEYS = %w[threads sockets].freeze
    # Ranges (the heap minimum is a rough size at which Rails can boot; the maximum stays close to what was verified
    # with QEMU and the PD configuration)
    HEAP_RANGE = (128..65_536).freeze
    TMPFS_RANGE = (8..16_384).freeze
    JIT_RANGE = (8..2048).freeze # YJIT's --yjit-exec-mem-size is capped at 2048MiB
    THREADS_RANGE = (8..1024).freeze
    SOCKETS_RANGE = (8..1024).freeze
    RESTART_RE = /\A(no|always|unless-stopped|on-failure(:\d+)?)\z/

    # command: replaces CMD (array of strings). nil if absent (the Dockerfile's CMD is used)
    # skip_build_steps: RUN steps not to run (array of strings; empty runs all)
    # prebuilt: paths taken from the app directory (array of paths relative to the app)
    attr_reader :path, :heap_mib, :tmpfs_mib, :jit_mib, :threads, :sockets, :env, :command, :skip_build_steps, :prebuilt,
                :exclude, :assets, :allocator, :gems_without

    # path: location of akatsuki.yaml (nil = akatsuki.yaml in the app directory; defaults if absent)
    def self.load(app, path = nil)
      explicit = !path.nil?
      path = File.expand_path(path || File.join(app, FILE))
      unless File.exist?(path)
        raise Error, "#{path} not found" if explicit

        return new(nil, {})
      end

      begin
        require "yaml"
      rescue LoadError
        raise Error, "reading #{path} needs Ruby's yaml (psych and libyaml)"
      end
      data = begin
        YAML.safe_load(File.read(path), aliases: false) || {}
      rescue Psych::SyntaxError => e
        raise Error, "#{path}: #{e.message}"
      end
      raise Error, "#{path}: expected a mapping at the top level" unless data.is_a?(Hash)

      new(path, data)
    end

    def initialize(path, data)
      @path = path
      check_keys(data, KEYS, "")
      memory = section(data, "memory", MEMORY_KEYS)
      limits = section(data, "limits", LIMIT_KEYS)
      @heap_mib = memory.key?("heap") ? size_mib(memory["heap"], "memory.heap", HEAP_RANGE) : DEFAULTS[:heap_mib]
      @tmpfs_mib = memory.key?("tmpfs") ? size_mib(memory["tmpfs"], "memory.tmpfs", TMPFS_RANGE) : DEFAULTS[:tmpfs_mib]
      @jit_mib = memory.key?("jit") ? size_mib(memory["jit"], "memory.jit", JIT_RANGE) : DEFAULTS[:jit_mib]
      @threads = limits.key?("threads") ? int_in(limits["threads"], "limits.threads", THREADS_RANGE) : DEFAULTS[:threads]
      @sockets = limits.key?("sockets") ? int_in(limits["sockets"], "limits.sockets", SOCKETS_RANGE) : DEFAULTS[:sockets]
      @env = {}
      if data.key?("restart")
        # In YAML 1.1, an unquoted no becomes false (also accepts the same form as docker compose's restart: "no")
        v = data["restart"] == false ? "no" : data["restart"].to_s
        raise error("restart: #{v.inspect} (use no, on-failure[:N], always or unless-stopped)") unless v.match?(RESTART_RE)

        @env["AKATSUKI_RESTART"] = v
      end
      @env["AKATSUKI_STOP_TIMEOUT"] = seconds(data["stop_timeout"], "stop_timeout").to_s if data.key?("stop_timeout")
      if data.key?("watchdog_timeout")
        @env["AKATSUKI_WATCHDOG_TIMEOUT"] = seconds(data["watchdog_timeout"], "watchdog_timeout").to_s
      end
      @command = data.key?("command") ? command_list(data["command"]) : nil
      skip = data.fetch("skip_build_steps", [])
      raise error("skip_build_steps: expected a list of strings") unless skip.is_a?(Array) && skip.all?(String)

      @skip_build_steps = skip
      prebuilt = data.fetch("prebuilt", [])
      unless prebuilt.is_a?(Array) && prebuilt.all? { |p| p.is_a?(String) && !p.start_with?("/") && !p.split("/").include?("..") }
        raise error("prebuilt: expected a list of paths in the app (like public/assets)")
      end

      @prebuilt = prebuilt
      exclude = data.fetch("exclude", [])
      unless exclude.is_a?(Array) && exclude.all? { |p| p.is_a?(String) && !p.strip.empty? && !p.include?("\n") }
        raise error("exclude: expected a list of patterns (like spec/ or public/packs/**/*.map)")
      end

      @exclude = exclude
      @assets = assets_config(data.fetch("assets", {}))
      if @assets.cdn_host
        ([ASSET_HOST_ENV] + @assets.host_env).each { |k| @env[k] = @assets.cdn_host }
      end
      malloc_config(section(data, "malloc", MALLOC_KEYS))
      env_config(data.fetch("env", {}))
      @gems_without = gems_config(section(data, "gems", GEMS_KEYS))
    end

    # What to leave out of the archive (.dockerignore syntax): exclude, plus the assets if assets.include is false (the
    # manifest is kept)
    def archive_exclude
      rules = @exclude.dup
      unless @assets.include
        @assets.paths.each do |path|
          rules << path
          ASSET_MANIFESTS.each { |m| rules << "!#{path}/#{m}" }
        end
      end
      rules
    end

    def assets_config(raw)
      raise error("assets: expected a mapping (include, cdn_host, paths, host_env)") unless raw.is_a?(Hash)

      check_keys(raw, ASSET_KEYS, "assets.")
      include = raw.fetch("include", true)
      raise error("assets.include: expected true or false") unless [true, false].include?(include)

      cdn = raw["cdn_host"]
      unless cdn.nil? || (cdn.is_a?(String) && cdn.match?(%r{\Ahttps?://[^/\s]+(/\S*)?\z}))
        raise error("assets.cdn_host: #{cdn.inspect} (write a URL like https://cdn.example.com)")
      end
      raise error("assets.include: false needs assets.cdn_host (where browsers fetch the assets)") if !include && cdn.nil?

      paths = raw.fetch("paths", DEFAULT_ASSET_PATHS)
      unless paths.is_a?(Array) && paths.all? { |p| p.is_a?(String) && p.match?(%r{\Apublic/[^\s]+\z}) && !p.split("/").include?("..") }
        raise error("assets.paths: expected a list of directories under public/ (like public/assets)")
      end

      host_env = raw.fetch("host_env", [])
      unless host_env.is_a?(Array) && host_env.all? { |e| e.is_a?(String) && e.match?(/\A[A-Z_][A-Z0-9_]*\z/) }
        raise error("assets.host_env: expected a list of environment variable names (like CDN_HOST)")
      end

      Assets.new(include: include, cdn_host: cdn&.chomp("/"), paths: paths.map { _1.chomp("/") }, host_env: host_env)
    end

    # Variables for runtime.mk (malloc.allocator only when set; runtime.mk defaults to jemalloc)
    def make_vars
      vars = { "HEAP_MIB" => @heap_mib, "TMPFS_MIB" => @tmpfs_mib, "JIT_MIB" => @jit_mib, "MAX_THREADS" => @threads,
               "MAX_SOCKETS" => @sockets }
      vars["RUBY_MALLOC"] = @allocator if @allocator
      vars
    end

    def summary
      s = "heap #{@heap_mib}MiB, tmpfs #{@tmpfs_mib}MiB, jit #{@jit_mib}MiB, threads #{@threads}, sockets #{@sockets}"
      s += ", command #{@command.join(' ')}" if @command
      s += ", assets #{@assets.include ? 'in the image' : "not in the image (#{@assets.paths.join(', ')})"}" \
           "#{" via #{@assets.cdn_host}" if @assets.cdn_host}"
      s += ", malloc #{@allocator}" if @allocator
      s += ", gems without #{@gems_without.join(' ')}" unless @gems_without.empty?
      s += ", #{@env.map { |k, v| "#{k}=#{v}" }.join(', ')}" unless @env.empty?
      "#{s} (#{@path || "defaults; no #{FILE}"})"
    end

    private

    def error(message)
      Error.new("#{@path}: #{message}")
    end

    def check_keys(hash, allowed, prefix)
      unknown = hash.keys.map(&:to_s) - allowed
      return if unknown.empty?

      raise error("unknown key #{unknown.map { |k| prefix + k }.join(', ')}; known keys are " \
                  "#{allowed.map { |k| prefix + k }.join(', ')}")
    end

    def malloc_config(raw)
      if raw.key?("allocator")
        @allocator = raw["allocator"].to_s
        raise error("malloc.allocator: #{@allocator.inspect} (use #{ALLOCATORS.join(' or ')})") unless ALLOCATORS.include?(@allocator)
      end
      return unless raw.key?("conf")

      conf = raw["conf"]
      unless conf.is_a?(String) && conf.match?(/\A[a-z_]+:[^,\s]+(,[a-z_]+:[^,\s]+)*\z/)
        raise error("malloc.conf: #{conf.inspect} (write jemalloc's MALLOC_CONF, like narenas:2,dirty_decay_ms:1000)")
      end
      raise error("malloc.conf is for jemalloc (malloc.allocator is musl)") if @allocator == "musl"

      @env["MALLOC_CONF"] = conf
    end

    def env_config(raw)
      raise error("env: expected a mapping of NAME: value") unless raw.is_a?(Hash)

      raw.each do |name, value|
        name = name.to_s
        raise error("env: #{name.inspect} is not an environment variable name") unless name.match?(ENV_NAME_RE)
        if name.match?(SECRET_NAME_RE)
          raise error("env: #{name} looks like a secret; pass secrets with akatsuki run -e or --env-file " \
                      "(they go to the disk's config area, not the boot image)")
        end
        unless [String, Integer, Float, TrueClass, FalseClass].any? { value.is_a?(_1) } && !value.to_s.include?("\n")
          raise error("env: #{name}: expected a single-line value")
        end
        raise error("env: #{name} is set by malloc.conf too") if name == "MALLOC_CONF" && @env.key?(name)
        raise error("env: #{name} is set by #{FILE}'s other keys too (#{@env[name]})") if @env.key?(name)

        @env[name] = value.to_s
      end
    end

    def gems_config(raw)
      list = raw.fetch("without", [])
      unless list.is_a?(Array) && list.all? { |g| g.is_a?(String) && g.match?(/\A[A-Za-z0-9][A-Za-z0-9_.-]*\z/) }
        raise error("gems.without: expected a list of gem names (like charlock_holmes)")
      end

      list.uniq
    end

    def section(data, name, keys)
      v = data[name]
      return {} if v.nil?
      raise error("#{name}: expected a mapping") unless v.is_a?(Hash)

      check_keys(v, keys, "#{name}.")
      v
    end

    # "512MiB", "1GiB", "512m", "2g", etc. (like Docker's --memory, the units k, m and g are accepted; powers of 1024)
    def size_mib(value, name, range)
      m = value.to_s.strip.match(/\A(\d+)\s*(KiB|MiB|GiB|TiB|[KMGT]B?|[kmgt])\z/)
      raise error("#{name}: #{value.inspect} (write a size with a unit, like 512MiB or 1GiB)") unless m

      n = Integer(m[1], 10)
      mib = case m[2][0].upcase
            when "K" then n % 1024 == 0 ? n / 1024 : nil
            when "M" then n
            when "G" then n * 1024
            when "T" then n * 1024 * 1024
            end
      raise error("#{name}: #{value.inspect} must be a whole number of MiB") if mib.nil?
      raise error("#{name}: #{value.inspect} must be between #{range.min}MiB and #{range.max}MiB") unless range.cover?(mib)

      mib
    end

    def int_in(value, name, range)
      n = Integer(value.to_s, 10)
      raise error("#{name}: #{value} must be between #{range.min} and #{range.max}") unless range.cover?(n)

      n
    rescue ArgumentError
      raise error("#{name}: #{value.inspect} is not a number")
    end

    # ["bundle", "exec", "puma"] or "bundle exec puma" (same as docker compose's command; strings are split on
    # whitespace)
    def command_list(value)
      list = case value
             when Array then value.map(&:to_s)
             when String
               require "shellwords"
               Shellwords.split(value)
             else raise error("command: expected a list or a string")
             end
      raise error("command: is empty") if list.empty?

      list
    end

    # 10, "10s", "2m" (seconds, minutes)
    def seconds(value, name)
      m = value.to_s.strip.match(/\A(\d+)\s*(s|m)?\z/)
      raise error("#{name}: #{value.inspect} (write seconds, like 10 or 10s, or minutes, like 2m)") unless m

      Integer(m[1], 10) * (m[2] == "m" ? 60 : 1)
    end
  end
end
