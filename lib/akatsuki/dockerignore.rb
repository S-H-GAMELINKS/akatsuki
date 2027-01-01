# frozen_string_literal: true

require "fileutils"
require "find"

module Akatsuki
  # Interpret .dockerignore (files not copied by Docker's COPY . .) and copy the app to the archive's /rails
  #
  # The rules are the same as Docker's:
  #   - One pattern per line. Lines starting with # and empty lines are skipped. A leading / is stripped (relative to
  #     the app directory)
  #   - A pattern matches if it matches the file's path or the path of one of its parent directories (excluding a
  #     directory excludes its contents)
  #   - Patterns starting with ! bring back what was excluded. The last matching pattern wins
  #   - * and ? do not cross /. ** matches directories at any depth
  #
  # Without .dockerignore, only secret keys are excluded (the same as the .dockerignore Rails generates).
  # In both cases, akatsuki build's output (.akatsuki) and .git are not copied.
  class DockerIgnore
    Rule = Struct.new(:pattern, :negate)

    ALWAYS = %w[.akatsuki .git].freeze
    DEFAULT = %w[/config/master.key /config/credentials/*.key /.env*].freeze
    FLAGS = File::FNM_PATHNAME | File::FNM_DOTMATCH

    attr_reader :source

    def self.load(dir)
      path = File.join(dir, ".dockerignore")
      if File.exist?(path)
        new(File.read(path), source: path)
      else
        new(DEFAULT.join("\n"), source: "default (no .dockerignore)")
      end
    end

    def initialize(text, source: nil)
      @source = source
      @rules = parse(text)
    end

    # Append rules (exclude in akatsuki.yaml; the last match wins, so they override .dockerignore)
    def add(text, source:)
      @rules += parse(text)
      @source = "#{@source} and #{source}"
      self
    end

    def parse(text)
      text.each_line.filter_map do |line|
        line = line.strip
        next if line.empty? || line.start_with?("#")

        negate = line.start_with?("!")
        line = line[1..].strip if negate
        pattern = line.sub(%r{\A/+}, "").sub(%r{/+\z}, "")
        next if pattern.empty?

        Rule.new(pattern, negate)
      end
    end

    # Whether to exclude a path relative to the app directory ("tmp/pids/.keep", etc.)
    def excluded?(rel)
      parts = rel.split("/")
      return true if ALWAYS.include?(parts.first)

      paths = (1..parts.size).map { |n| parts.first(n).join("/") }
      excluded = false
      @rules.each do |r|
        excluded = !r.negate if paths.any? { |p| File.fnmatch?(r.pattern, p, FLAGS) }
      end
      excluded
    end

    # Relative paths of the files in src that are not excluded
    def files(src)
      list = []
      Find.find(src) do |path|
        next if path == src

        rel = path.delete_prefix("#{src}/")
        if File.directory?(path) && !File.symlink?(path)
          Find.prune if ALWAYS.include?(rel)
          next
        end
        list << rel unless excluded?(rel)
      end
      list.sort
    end

    # Copy the files in src that are not excluded to dest. Returns the number of files copied and the number excluded
    def copy(src, dest)
      copied = 0
      skipped = 0
      FileUtils.mkdir_p(dest)
      Find.find(src) do |path|
        next if path == src

        rel = path.delete_prefix("#{src}/")
        if File.directory?(path) && !File.symlink?(path)
          Find.prune if ALWAYS.include?(rel)
          next
        end
        if excluded?(rel)
          skipped += 1
          next
        end
        target = File.join(dest, rel)
        FileUtils.mkdir_p(File.dirname(target))
        FileUtils.cp(path, target, preserve: true)
        copied += 1
      end
      [copied, skipped]
    end
  end
end
