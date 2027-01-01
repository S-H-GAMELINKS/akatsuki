# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "rbconfig"
require "shellwords"
require_relative "dockerignore"

module Akatsuki
  # Of the Docker build stage (the RUNs after COPY . .), run only the Ruby commands inside the builder (docs/spec.md Q-14)
  #
  # Rails' Dockerfile runs RUN SECRET_KEY_BASE_DUMMY=1 ./bin/rails assets:precompile in the build stage to create
  # public/assets. Akatsuki does not run RUN, so public/assets would be missing. This does the same thing:
  #
  #   1. Copy the app to stage/rails in the work directory according to .dockerignore (COPY . .). The developer's
  #      directory is not modified
  #   2. bundle install with the host Ruby, keeping the app's Gemfile.lock as is (RUN bundle install; gems go in
  #      stage/bundle).
  #      Prebuilt gems for the host (x86_64-linux) can be used, so the result matches the Docker build stage
  #   3. Split RUN at && etc. and run only the Ruby commands (./bin/rails ..., bundle exec ..., rake ...) in
  #      stage/rails, with the ENV at that point and the leading variables (SECRET_KEY_BASE_DUMMY=1, etc.)
  #   4. Make stage/rails the archive's /rails (Docker's COPY --from=build /rails /rails)
  #
  # Not run: packages such as apt-get, bundle install (done in step 2), bootsnap precompile (the cache is tied to paths
  # and the platform, so it is useless in Akatsuki), and any other shell commands.
  class Stage
    class Error < StandardError; end

    # Leading words that count as Ruby commands
    RUBY_COMMAND = %r{\A(?:\./bin/rails|bin/rails|\./bin/rake|bin/rake|rails|rake|bundle\s+exec)\b}
    SKIP = [/\bbootsnap\b/].freeze
    # Docker ENV entries not used inside the builder (because the host tools are used)
    DROP_ENV = %w[LD_PRELOAD PATH BUNDLE_PATH BUNDLE_APP_CONFIG GEM_HOME GEM_PATH HOME].freeze

    Step = Struct.new(:command, :env, :workdir, keyword_init: true)

    attr_reader :steps, :skipped

    # skip: skip_build_steps in akatsuki.yaml (steps containing this string are not run)
    # prebuilt: prebuilt in akatsuki.yaml (paths to take from the app directory)
    def initialize(dockerfile, app:, out:, offline: false, skip: [], prebuilt: [], log: $stdout)
      @dockerfile = dockerfile
      @app = app
      @out = out
      @offline = offline
      @skip_by_config = skip
      @prebuilt = prebuilt
      @log = log
      @steps = []
      @skipped = []
      collect
    end

    # If there is nothing to run, return the app directory as is. Otherwise return the stage/rails it ran in
    def run
      return @app if @steps.empty? && @prebuilt.empty?
      if @offline && !@steps.empty? && !File.directory?(bundle_dir)
        raise Error, "running the Dockerfile's RUN steps (#{@steps.map(&:command).join('; ')}) needs the network (drop --offline)"
      end

      rails = File.join(@out, "stage", "rails")
      ignore = DockerIgnore.load(@app)
      prebuilt = prebuilt_files
      # If the app's files (path, size, mtime) and the steps are the same as last time, reuse the last result (like
      # Docker's layer cache)
      key = Digest::SHA256.hexdigest([@steps.map(&:to_h).inspect, @prebuilt.inspect,
                                      *(ignore.files(@app) | prebuilt).map { |f| st = File.lstat(File.join(@app, f)); "#{f}\0#{st.size}\0#{st.mtime.to_f}" }].join("\n"))
      stamp = File.join(@out, "stage", ".source-sha256")
      if File.exist?(stamp) && File.read(stamp) == key && File.directory?(rails)
        @log.puts "akatsuki build: the Dockerfile's build steps are up to date (#{rails})"
        return rails
      end
      FileUtils.rm_f(stamp)
      FileUtils.rm_rf(rails)
      ignore.copy(@app, rails)
      # .dockerignore is not copied (.dockerignore excludes itself). As in Docker, .dockerignore applies only to the
      # first
      # COPY . ., and what the build stage creates (public/assets, etc.; Rails' .dockerignore excludes /public/assets)
      # goes into the image as is via COPY --from=build /rails /rails. Copying to the archive uses the default rules
      # (exclude only secret keys)

      # For apps whose .dockerignore does not exclude itself (Mastodon), it ends up in the copy. It would apply again
      # when copying to the archive (copy-app) and drop build-stage results (public/packs, etc.), so remove it (it is
      # meaningless inside the image)
      FileUtils.rm_f(File.join(rails, ".dockerignore"))
      # prebuilt in akatsuki.yaml: put the results in the app directory in place of the skipped steps (regardless of
      # .dockerignore)
      prebuilt.each do |f|
        dest = File.join(rails, f)
        FileUtils.mkdir_p(File.dirname(dest))
        FileUtils.cp(File.join(@app, f), dest, preserve: true)
      end
      @log.puts "akatsuki build: #{prebuilt.size} prebuilt files (#{@prebuilt.join(', ')})" unless @prebuilt.empty?

      unless @steps.empty?
        @log.puts "akatsuki build: running the Dockerfile's build steps in #{rails}"
        env = base_env(rails)
        # bundle install also gets the Dockerfile's ENV (BUNDLE_WITHOUT, BUNDLE_DEPLOYMENT, etc.)
        install_env = env.merge(step_env(@steps.first.env))
        check = system(install_env, bundle, "check", chdir: rails, out: File::NULL, err: File::NULL)
        sh!(install_env, "#{bundle} install", rails) unless check
        @steps.each do |s|
          sh!(env.merge(step_env(s.env)), s.command, rails)
        end
      end
      clean_tmp(rails)
      File.write(stamp, key)
      rails
    end

    private

    # Remove what the build stage left in tmp/ (the assets:precompile cache, etc.). .keep files are kept, so the
    # directory layout matches a copy made with Rails' .dockerignore. The Ruby PD copies the contents of /rails/tmp into
    # the fs PD (memory) at boot, so leaving them would waste both the boot image and the fs PD's memory
    def clean_tmp(rails)
      tmp = File.join(rails, "tmp")
      return unless File.directory?(tmp)

      removed = 0
      Dir.glob("**/*", File::FNM_DOTMATCH, base: tmp).sort.reverse_each do |rel|
        path = File.join(tmp, rel)
        next if File.basename(rel) == "." || File.basename(rel) == ".keep"

        if File.directory?(path) && !File.symlink?(path)
          Dir.rmdir(path) if Dir.empty?(path) && !File.exist?(File.join(path, ".keep"))
        else
          File.delete(path)
          removed += 1
        end
      end
      @log.puts "akatsuki build: removed #{removed} files from tmp/ (kept .keep)"
    end

    # Files under the prebuilt: paths (relative to the app, including hidden files; public/packs/.vite/manifest.json)
    def prebuilt_files
      @prebuilt.flat_map do |p|
        path = File.join(@app, p)
        raise Error, "prebuilt: #{p} not found in #{@app}" unless File.exist?(path)

        if File.directory?(path)
          Dir.glob("**/*", File::FNM_DOTMATCH, base: path).reject { |f| File.basename(f) == "." }
             .select { |f| File.file?(File.join(path, f)) }.map { |f| File.join(p, f) }
        else
          [p]
        end
      end.uniq
    end

    def bundle_dir = File.join(@out, "stage", "bundle")
    def bundle = File.join(RbConfig::CONFIG["bindir"], "bundle")

    # Split RUN and keep only the Ruby commands
    def collect
      @dockerfile.runs.each do |run|
        text = run.command.start_with?("[") ? (JSON.parse(run.command).join(" ") rescue run.command) : run.command
        text.split(/\s*(?:&&|;|\|\|)\s*/).each do |part|
          part = part.strip
          next if part.empty?

          assigns, command = split_assignments(part)
          next unless command.match?(RUBY_COMMAND)

          if SKIP.any? { |re| command.match?(re) }
            @skipped << command
            next
          end
          if @skip_by_config.any? { |s| command.include?(s) }
            @skipped << "#{command} (skip_build_steps in akatsuki.yaml)"
            next
          end
          @steps << Step.new(command: part, env: run.env.merge(assigns), workdir: run.workdir)
        end
      end
    end

    # Extract leading NAME=VALUE pairs
    def split_assignments(part)
      words = Shellwords.split(part)
      assigns = {}
      while words.first&.match?(/\A[A-Za-z_][A-Za-z0-9_]*=/)
        k, v = words.shift.split("=", 2)
        assigns[k] = v
      end
      [assigns, words.join(" ")]
    rescue ArgumentError
      [{}, part]
    end

    # Use the tools inside the builder (host Ruby, gcc) and the gems in the work directory
    def base_env(rails)
      { "PATH" => "#{RbConfig::CONFIG['bindir']}:#{ENV.fetch('PATH', '/usr/bin:/bin')}",
        "BUNDLE_PATH" => bundle_dir, "BUNDLE_GEMFILE" => File.join(rails, "Gemfile"), "BUNDLE_VERSION" => "system",
        "BUNDLE_APP_CONFIG" => File.join(@out, "stage", "bundle-config"),
        "RUBYOPT" => nil, "RUBYLIB" => nil, "GEM_HOME" => nil, "GEM_PATH" => nil,
        "MAKEFLAGS" => nil, "MFLAGS" => nil, "MAKELEVEL" => nil, "CC" => nil, "CONFIG_SITE" => nil }
    end

    def step_env(env)
      env.reject { |k, _| DROP_ENV.include?(k) }
    end

    def sh!(env, command, dir)
      shown = env.slice("RAILS_ENV", "BUNDLE_WITHOUT", "SECRET_KEY_BASE_DUMMY").map { |k, v| "#{k}=#{v}" }.join(" ")
      @log.puts "$ #{shown} #{command}"
      system(env, "sh", "-c", command, chdir: dir) or raise Error, "build step failed: #{command}"
    end
  end
end
