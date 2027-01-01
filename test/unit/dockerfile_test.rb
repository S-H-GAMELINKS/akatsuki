# frozen_string_literal: true

require "test_helper"
require "akatsuki/dockerfile"

class DockerfileTest < Minitest::Test
  # Same shape as the Dockerfile Rails 8's rails new generates (multi-stage build, ARG, useradd, ENTRYPOINT and CMD)
  RAILS = <<~DOCKERFILE
    # syntax=docker/dockerfile:1
    ARG RUBY_VERSION=4.0.10
    FROM docker.io/library/ruby:$RUBY_VERSION-slim AS base

    WORKDIR /rails

    RUN apt-get update -qq && \\
        apt-get install --no-install-recommends -y curl libjemalloc2 sqlite3 && \\
        rm -rf /var/lib/apt/lists /var/cache/apt/archives

    ENV RAILS_ENV="production" \\
        BUNDLE_DEPLOYMENT="1" \\
        BUNDLE_PATH="/usr/local/bundle" \\
        BUNDLE_WITHOUT="development"

    FROM base AS build
    RUN bundle install && rm -rf ~/.bundle/
    RUN SECRET_KEY_BASE_DUMMY=1 ./bin/rails assets:precompile

    FROM base
    COPY --from=build /rails /rails
    RUN groupadd --system --gid 1000 rails && \\
        useradd rails --uid 1000 --gid 1000 --create-home --shell /bin/bash && \\
        chown -R rails:rails db log storage tmp
    USER 1000:1000

    ENTRYPOINT ["/rails/bin/docker-entrypoint"]
    EXPOSE 80
    CMD ["./bin/thrust", "./bin/rails", "server"]
  DOCKERFILE

  def test_rails_dockerfile
    df = Akatsuki::Dockerfile.new(RAILS)
    assert_equal "docker.io/library/ruby:4.0.10-slim", df.base_image
    assert_equal "/rails", df.workdir
    assert_equal "1000:1000", df.user
    assert_equal "/home/rails", df.home
    assert_equal ["/rails/bin/docker-entrypoint"], df.entrypoint
    assert_equal ["./bin/thrust", "./bin/rails", "server"], df.cmd
    assert_equal [80], df.expose
    # LANG and PATH of the base image (ruby), and ENV
    assert_equal "C.UTF-8", df.env["LANG"]
    assert_equal "production", df.env["RAILS_ENV"]
    assert_equal "development", df.env["BUNDLE_WITHOUT"]
    assert_empty df.warnings
  end

  def test_runs_keep_stage_env_and_workdir
    df = Akatsuki::Dockerfile.new(RAILS)
    precompile = df.runs.find { |r| r.command.include?("assets:precompile") }
    assert_equal "build", precompile.stage
    assert_equal "/rails", precompile.workdir
    assert_equal "production", precompile.env["RAILS_ENV"]
    assert_equal 4, df.runs.size
  end

  def test_old_env_form_and_expansion
    df = Akatsuki::Dockerfile.new(<<~DOCKERFILE)
      FROM ruby:4.0
      ARG APP=/srv/app
      ENV HOME_DIR /home/app
      ENV GREETING="hello world" TARGET=$HOME_DIR/x
      WORKDIR ${APP}
      WORKDIR sub
    DOCKERFILE
    assert_equal "/home/app", df.env["HOME_DIR"]
    assert_equal "hello world", df.env["GREETING"]
    assert_equal "/home/app/x", df.env["TARGET"]
    assert_equal "/srv/app/sub", df.workdir
  end

  def test_shell_form_command_warns
    df = Akatsuki::Dockerfile.new("FROM ruby:4.0\nCMD bundle exec puma -C config/puma.rb\n")
    assert_equal %w[bundle exec puma -C config/puma.rb], df.cmd
    assert_match(/shell form .* is run as words/, df.warnings.first)
  end

  def test_non_ruby_base_has_no_image_env
    df = Akatsuki::Dockerfile.new("FROM debian:trixie\nENV A=1\n")
    assert_equal({ "A" => "1" }, df.env)
  end

  def test_root_user_home
    assert_equal "/root", Akatsuki::Dockerfile.new("FROM ruby:4.0\n").home
    assert_equal "/root", Akatsuki::Dockerfile.new("FROM ruby:4.0\nUSER root\n").home
  end

  def test_errors
    e = assert_raises(Akatsuki::Dockerfile::Error) { Akatsuki::Dockerfile.new("ENV A=1\n", path: "x/Dockerfile") }
    assert_equal "x/Dockerfile: ENV before FROM", e.message
    e = assert_raises(Akatsuki::Dockerfile::Error) { Akatsuki::Dockerfile.new("# only a comment\n") }
    assert_match(/no FROM/, e.message)
    e = assert_raises(Akatsuki::Dockerfile::Error) { Akatsuki::Dockerfile.new("FROM ruby\nCMD [\"a\",\n") }
    assert_match(/cannot parse/, e.message)
  end
end
