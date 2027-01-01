# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "stringio"

Encoding.default_external = Encoding::UTF_8

module AkatsukiTest
  FIXTURES = File.expand_path("fixtures", __dir__)

  # Copy a sample app (test/fixtures/apps/NAME) to a temporary directory and yield its path
  def with_app(name)
    Dir.mktmpdir("akatsuki-test") do |dir|
      app = File.join(dir, name)
      FileUtils.cp_r(File.join(FIXTURES, "apps", name), app)
      yield app
    end
  end

  # Create an app by writing files to a temporary directory (files: { "Dockerfile" => "..." })
  def with_files(files)
    Dir.mktmpdir("akatsuki-test") do |dir|
      files.each do |path, text|
        full = File.join(dir, path)
        FileUtils.mkdir_p(File.dirname(full))
        File.write(full, text)
      end
      yield dir
    end
  end

  # Put a fake command (make, docker, etc.) that only records its arguments at the front of PATH. Yields the record file
  # to the block.
  # One line per call (arguments separated by NUL). status: exit status of the fake command
  def with_fake_command(name, status: 0)
    Dir.mktmpdir("akatsuki-fake") do |dir|
      log = File.join(dir, "#{name}.log")
      File.write(File.join(dir, name), <<~SH)
        #!/bin/sh
        for a in "$@"; do printf '%s\\0' "$a"; done >> '#{log}'
        echo >> '#{log}'
        exit #{status}
      SH
      File.chmod(0o755, File.join(dir, name))
      saved = ENV.fetch("PATH", "")
      ENV["PATH"] = "#{dir}:#{saved}"
      begin
        yield log
      ensure
        ENV["PATH"] = saved
      end
    end
  end

  # Turn with_fake_command's record into an array of arguments per call
  def fake_calls(log)
    return [] unless File.exist?(log)

    File.read(log).split("\n").map { |line| line.split("\0") }
  end

  # Create an empty .gem (name-version.gem) in dir, to exercise gem fetching without the network
  def build_gem(dir, name, version)
    require "rubygems/package"
    spec = Gem::Specification.new do |s|
      s.name = name
      s.version = version
      s.summary = "test gem"
      s.authors = ["test"]
      s.files = []
    end
    FileUtils.mkdir_p(dir)
    Dir.chdir(dir) { capture { Gem::Package.build(spec) } }
    File.join(dir, "#{name}-#{version}.gem")
  end

  # Capture stdout and stderr. Returns [block value, stdout, stderr]
  def capture
    saved = [$stdout, $stderr]
    $stdout = StringIO.new
    $stderr = StringIO.new
    value = yield
    [value, $stdout.string, $stderr.string]
  ensure
    $stdout, $stderr = saved
  end
end
