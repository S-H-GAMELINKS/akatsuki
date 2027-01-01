# frozen_string_literal: true

module Akatsuki
  # akatsuki init: write a template akatsuki.yaml into the app directory. It lists every setting as comments; left as
  # is, it gives the default configuration (config.rb). Runs on the host only (does not use the builder image)
  module Init
    TEMPLATE = <<~YAML
      # Configuration of the Akatsuki boot image (read by akatsuki build and run). Everything is optional (commented out
      # = default).
      # App assembly, ENV and CMD come from the Dockerfile. Put here only what the Dockerfile cannot express (what
      # Docker decides with docker run or docker compose). Never put secrets here or in the Dockerfile; pass them with
      # akatsuki run -e / --env-file (they go into the disk's config area, not into the boot image)

      # memory:
      #   heap: 512MiB            # Ruby memory (malloc and GC). Restarts when exhausted (like docker run --memory)
      #   tmpfs: 64MiB            # Writable in-memory storage (/tmp, tmp/, log/)
      #   jit: 48MiB              # YJIT machine code area

      # limits:
      #   threads: 32             # Maximum threads (total of Puma, Solid Queue, etc.)
      #   sockets: 32             # Maximum sockets

      # restart: on-failure       # Restart policy (no, on-failure[:N], always, unless-stopped)
      # stop_timeout: 10s         # Deadline when it does not stop (docker stop -t)
      # watchdog_timeout: 60s     # Time before restarting when a Ruby thread cannot run (0 = no watchdog)

      # command: [bundle, exec, puma, -C, config/puma.rb]
      #                           # Replaces the Dockerfile's CMD (docker compose's command)

      # skip_build_steps: [assets:precompile]
      #                           # Dockerfile RUNs not to run in the builder (steps that need Node.js, etc.)
      # prebuilt: [public/assets]  # Paths taken from the app directory as the results of the skipped steps

      # exclude: [spec/, test/]    # What to leave out of the archive (.dockerignore syntax). The archive lives in
      #                           # memory, so excluding what is not read at run time saves memory

      # assets:
      #   include: true           # Whether to put the prebuilt assets in the boot image. If false, they are served
      #                           # from a CDN
      #   cdn_host: https://cdn.example.com
      #   paths: [public/assets]
      #   host_env: [CDN_HOST]    # Environment variables that receive cdn_host (ones the app reads itself)

      # malloc:
      #   allocator: jemalloc     # jemalloc or musl
      #   conf: "narenas:2"       # jemalloc settings (MALLOC_CONF syntax). Added to Akatsuki's default settings

      # env:                      # Default environment variables of the boot image (applied after the Dockerfile's
      #                           # ENV; no secrets)
      #   RUBY_GC_HEAP_FREE_SLOTS_GOAL_RATIO: "0.30"

      # gems:
      #   without: [charlock_holmes]
      #                           # Remove gems that cannot run on Akatsuki (the app's files are not modified)
    YAML

    module_function

    # Returns the path of the written file. Error if it already exists
    def run(dir, force: false)
      require_relative "config"
      path = File.join(File.expand_path(dir), Config::FILE)
      raise Error, "#{path} exists (use --force to overwrite)" if File.exist?(path) && !force
      raise Error, "#{dir} is not a directory" unless File.directory?(dir)

      File.write(path, TEMPLATE)
      path
    end

    class Error < StandardError; end
  end
end
