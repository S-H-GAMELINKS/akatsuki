# frozen_string_literal: true

require "json"
require "shellwords"

module Akatsuki
  # Read the Dockerfile and extract the settings of the last stage (the resulting image) (docs/spec.md §10)
  #
  # Interpreted: FROM (stage inheritance), ARG, ENV, WORKDIR, USER, ENTRYPOINT, CMD, EXPOSE,
  # RUN (only to see whether useradd creates a home directory).
  # Everything else (the contents of RUN, COPY, LABEL, etc.) is not executed. In Akatsuki, akatsuki build installs the
  # gems and places the app (reading Gemfile.lock and .dockerignore), and packages such as apt-get cannot be used.
  class Dockerfile
    class Error < StandardError; end

    Stage = Struct.new(:name, :base, :env, :workdir, :user, :entrypoint, :cmd, :expose, :homes, :runs,
                       keyword_init: true)
    # A RUN instruction (shell-form string) with the stage's ENV and WORKDIR at that point
    Run = Struct.new(:stage, :command, :env, :workdir, keyword_init: true)

    # Environment variables of the base image (the official docker.io/library/ruby image; only those meaningful to
    # Akatsuki)
    RUBY_IMAGE_ENV = {
      "LANG" => "C.UTF-8",
      "PATH" => "/usr/local/bundle/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    }.freeze

    attr_reader :path, :stages, :warnings

    def self.load(path) = new(File.read(path), path: path)

    def initialize(text, path: "Dockerfile")
      @path = path
      @stages = []
      @warnings = []
      @args = {} # ARGs before FROM
      parse(text)
      raise Error, "#{path}: no FROM" if @stages.empty?
    end

    def final = @stages.last
    def base_image = root_of(final).base

    # Environment variables of the last stage (including those from the base image)
    def env
      root = root_of(final)
      base_env = root.base.to_s.match?(%r{(\A|/)ruby:}) ? RUBY_IMAGE_ENV : {}
      base_env.merge(final.env)
    end

    def workdir = final.workdir || "/"

    # RUNs of all stages (in written order). build.rb's build stage (stage.rb) runs only the Ruby commands
    def runs = @stages.flat_map(&:runs)
    def user = final.user
    def entrypoint = final.entrypoint || []
    def cmd = final.cmd || []
    def expose = final.expose

    # Home of the user switched to with USER (created with RUN useradd ... --create-home). Otherwise root's home
    def home
      return "/root" if user.nil? || user.start_with?("0") || user == "root"

      name_or_id = user.split(":").first
      final.homes[name_or_id] || "/root"
    end

    private

    def parse(text)
      logical_lines(text).each do |line|
        instr, rest = line.split(/\s+/, 2)
        rest = rest.to_s.strip
        case instr.upcase
        when "FROM" then from(rest)
        when "ARG" then arg(rest)
        when "ENV" then env_instr(rest)
        when "WORKDIR" then require_stage("WORKDIR").workdir = File.expand_path(expand(rest), current.workdir || "/")
        when "USER" then require_stage("USER").user = expand(rest)
        when "ENTRYPOINT" then require_stage("ENTRYPOINT").entrypoint = command(rest)
        when "CMD" then require_stage("CMD").cmd = command(rest)
        when "EXPOSE" then require_stage("EXPOSE").expose = rest.split.map { |p| p.split("/").first.to_i }
        when "RUN" then run(rest)
        end
      end
    end

    # Handle line continuations (\) and comments, producing one line per instruction
    def logical_lines(text)
      lines = []
      buf = +""
      text.each_line do |raw|
        line = raw.chomp
        next if buf.empty? && line.strip.start_with?("#")
        next if !buf.empty? && line.strip.start_with?("#") # comment inside a continuation

        if line.end_with?("\\")
          buf << line.chomp("\\") << " "
        else
          buf << line
          lines << buf.strip unless buf.strip.empty?
          buf = +""
        end
      end
      lines << buf.strip unless buf.strip.empty?
      lines
    end

    def current = @stages.last

    def require_stage(instr)
      current or raise Error, "#{@path}: #{instr} before FROM"
    end

    def from(rest)
      words = rest.split.reject { |w| w.start_with?("--") } # ignore --platform etc.
      # FROM can use only ARGs declared before the first FROM
      image = words[0].to_s.gsub(/\$\{([A-Za-z_][A-Za-z0-9_]*)\}|\$([A-Za-z_][A-Za-z0-9_]*)/) { @args[$1 || $2].to_s }
      name = words[1]&.casecmp?("AS") ? words[2] : nil
      parent = @stages.find { |s| s.name&.casecmp?(image) }
      stage = if parent
                Stage.new(name: name, base: parent, env: parent.env.dup, workdir: parent.workdir, user: parent.user,
                          entrypoint: parent.entrypoint, cmd: parent.cmd, expose: parent.expose,
                          homes: parent.homes.dup, runs: [])
              else
                Stage.new(name: name, base: image, env: {}, workdir: nil, user: nil, entrypoint: nil, cmd: nil,
                          expose: [], homes: {}, runs: [])
              end
      @stages << stage
      @stage_args = {}
    end

    def arg(rest)
      name, value = rest.split("=", 2)
      value = unquote(value.to_s)
      if current
        @stage_args[name] = value.empty? ? @args[name].to_s : expand(value)
      else
        @args[name] = value
      end
    end

    # ENV a=b c="d e", or the legacy form ENV a b c
    def env_instr(rest)
      stage = require_stage("ENV")
      if rest.match?(/\A[A-Za-z_][A-Za-z0-9_]*=/)
        Shellwords.split(rest).each do |pair|
          k, v = pair.split("=", 2)
          stage.env[k] = expand(v.to_s)
        end
      else
        k, v = rest.split(/\s+/, 2)
        stage.env[k] = expand(unquote(v.to_s))
      end
    end

    # exec form (a JSON array) or shell form (run with /bin/sh -c)
    def command(rest)
      if rest.start_with?("[")
        JSON.parse(rest)
      else
        @warnings << "shell form #{rest.inspect} is run as words (there is no shell on Akatsuki)"
        Shellwords.split(rest)
      end
    rescue JSON::ParserError
      raise Error, "#{@path}: cannot parse #{rest.inspect}"
    end

    # Record RUN (with the ENV and WORKDIR at that point). Also look at RUN useradd NAME ... --create-home ... --uid N
    # to remember the home directory
    def run(rest)
      stage = require_stage("RUN")
      stage.runs << Run.new(stage: stage.name, command: rest, env: stage.env.dup, workdir: stage.workdir || "/")
      rest.split(/&&|;|\|\|/).each do |part|
        words = Shellwords.split(part) rescue next
        next unless words.first == "useradd"

        create = words.include?("--create-home") || words.include?("-m")
        next unless create

        opts_with_value = %w[--uid -u --gid -g --shell -s --home-dir -d --comment -c --groups -G]
        name = nil
        uid = nil
        home = nil
        i = 1
        while i < words.size
          w = words[i]
          if opts_with_value.include?(w)
            uid = words[i + 1] if %w[--uid -u].include?(w)
            home = words[i + 1] if %w[--home-dir -d].include?(w)
            i += 2
          elsif w.start_with?("-")
            i += 1
          else
            name = w
            i += 1
          end
        end
        next unless name

        home ||= "/home/#{name}"
        current.homes[name] = home
        current.homes[uid] = home if uid
      end
    end

    def root_of(stage)
      stage = stage.base while stage.base.is_a?(Stage)
      stage
    end

    def unquote(v)
      v = v.strip
      v.match?(/\A(["']).*\1\z/m) ? v[1..-2] : v
    end

    # $VAR and ${VAR} (from ARGs and this stage's ENV)
    def expand(s)
      vars = @args.merge(@stage_args || {}).merge(current&.env || {})
      s.gsub(/\$\{([A-Za-z_][A-Za-z0-9_]*)\}|\$([A-Za-z_][A-Za-z0-9_]*)/) { vars[$1 || $2].to_s }
    end
  end
end
