# frozen_string_literal: true

require "test_helper"
require "akatsuki/dockerfile"
require "akatsuki/entry"

class EntryTest < Minitest::Test
  include AkatsukiTest

  ENTRYPOINT = <<~SH
    #!/bin/bash -e
    if [ "${@: -2:1}" == "./bin/rails" ] && [ "${@: -1:1}" == "server" ]; then
      ./bin/rails db:prepare
    fi
    exec "${@}"
  SH

  def rails_app(extra = {})
    files = { "bin/docker-entrypoint" => ENTRYPOINT, "bin/rails" => "#!/usr/bin/env ruby\n",
              "bin/thrust" => "#!/usr/bin/env ruby\n", "config/puma.rb" => "" }.merge(extra)
    with_files(files) { |dir| yield dir }
  end

  def dockerfile(text) = Akatsuki::Dockerfile.new("FROM ruby:4.0\nWORKDIR /rails\n#{text}")

  def test_rails_entrypoint_and_thruster
    rails_app do |app|
      df = dockerfile(%(ENTRYPOINT ["/rails/bin/docker-entrypoint"]\nEXPOSE 80\nCMD ["./bin/thrust", "./bin/rails", "server"]\n))
      e = Akatsuki::Entry.new(df, app)
      assert_equal %w[./bin/rails server], e.command
      assert e.db_prepare
      assert_match(/bin\/thrust .* cannot run on Akatsuki/, e.warnings.first)
      ruby = e.to_ruby
      assert_includes ruby, %(COMMAND = ["./bin/rails", "server"].freeze)
      assert_includes ruby, "DB_PREPARE = true"
      assert_includes ruby, %(WORKDIR = "/rails")
    end
  end

  def test_command_from_akatsuki_yaml
    rails_app do |app|
      e = Akatsuki::Entry.new(dockerfile(""), app, cmd: %w[bundle exec puma -C config/puma.rb])
      assert_equal %w[bundle exec puma -C config/puma.rb], e.command
      refute e.db_prepare
      assert_includes e.to_ruby, "(command in akatsuki.yaml)"
    end
  end

  def test_init_is_left_out
    rails_app do |app|
      e = Akatsuki::Entry.new(dockerfile(%(ENTRYPOINT ["tini", "-g", "--"]\nCMD ["./bin/rails", "server"]\n)), app)
      assert_equal %w[./bin/rails server], e.command
      assert_match(/tini .* not needed/, e.warnings.first)
    end
  end

  def test_errors
    rails_app("bin/start.sh" => "#!/bin/sh\n") do |app|
      e = assert_raises(Akatsuki::Entry::Error) { Akatsuki::Entry.new(dockerfile(""), app) }
      assert_match(/neither ENTRYPOINT nor CMD/, e.message)
      e = assert_raises(Akatsuki::Entry::Error) { Akatsuki::Entry.new(dockerfile(%(CMD ["rails", "server"]\n)), app) }
      assert_match(/CMD rails is not a file in the app .* \(use bin\/rails\)/, e.message)
      e = assert_raises(Akatsuki::Entry::Error) { Akatsuki::Entry.new(dockerfile(%(CMD ["bin/start.sh"]\n)), app) }
      assert_match(/is not a Ruby script/, e.message)
      e = assert_raises(Akatsuki::Entry::Error) do
        Akatsuki::Entry.new(dockerfile(%(ENTRYPOINT ["bin/start.sh"]\nCMD ["./bin/rails", "server"]\n)), app)
      end
      assert_match(/shell scripts cannot run on Akatsuki/, e.message)
      e = assert_raises(Akatsuki::Entry::Error) { Akatsuki::Entry.new(dockerfile(%(CMD ["bundle", "exec"]\n)), app) }
      assert_match(/bundle exec needs a command/, e.message)
    end
  end

  def test_tasks
    rails_app do |app|
      e = Akatsuki::Entry.new(dockerfile(%(CMD ["./bin/rails", "server"]\n)), app)
      e.check_task(%w[bin/rails db:migrate])
      assert_raises(Akatsuki::Entry::Error) { e.check_task([]) }
      assert_raises(Akatsuki::Entry::Error) { e.check_task(%w[rails console]) }
      encoded = Akatsuki::Entry.encode_task(["bin/rails", "runner", %(puts "a b"\n)])
      assert_equal %("bin/rails" "runner" "puts \\"a b\\"\\n"), encoded
      # Round-trips when read the same way as entry.rb
      assert_equal ["bin/rails", "runner", %(puts "a b"\n)], encoded.scan(/"(?:[^"\\]|\\.)*"/).map(&:undump)
    end
  end
end
