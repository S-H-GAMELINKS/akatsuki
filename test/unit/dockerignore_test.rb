# frozen_string_literal: true

require "test_helper"
require "akatsuki/dockerignore"

class DockerIgnoreTest < Minitest::Test
  include AkatsukiTest

  def ignore(text) = Akatsuki::DockerIgnore.new(text)

  def test_patterns_match_files_and_parent_directories
    i = ignore("/log/*\n/tmp/*\n!/tmp/pids/\n!/tmp/pids/.keep\nnode_modules\n*.md\n")
    assert i.excluded?("log/development.log")
    assert i.excluded?("tmp/cache/x")
    refute i.excluded?("tmp/pids/.keep")
    assert i.excluded?("node_modules/a/b.js")
    assert i.excluded?("README.md")
    refute i.excluded?("docs/guide.md") # * does not cross /
    refute i.excluded?("app/models/user.rb")
  end

  def test_double_star_and_last_rule_wins
    i = ignore("**/*.map\n!public/keep.map\n")
    assert i.excluded?("public/packs/js/app.js.map")
    refute i.excluded?("public/keep.map")
  end

  def test_always_excluded
    i = ignore("")
    assert i.excluded?(".akatsuki/build/loader.img")
    assert i.excluded?(".git/HEAD")
  end

  def test_default_without_a_dockerignore_drops_secrets
    Dir.mktmpdir do |dir|
      i = Akatsuki::DockerIgnore.load(dir)
      assert_equal "default (no .dockerignore)", i.source
      assert i.excluded?("config/master.key")
      assert i.excluded?("config/credentials/production.key")
      assert i.excluded?(".env.production")
      refute i.excluded?("config/credentials/production.yml.enc")
    end
  end

  def test_add_rules_after_the_dockerignore
    i = ignore("!spec/keep\n").add("spec/\n", source: "akatsuki.yaml")
    assert i.excluded?("spec/keep") # rules appended later win
    assert_match(/and akatsuki\.yaml/, i.source)
  end

  def test_files_and_copy
    with_files(".dockerignore" => "log/\n", "app/a.rb" => "1", "log/x.log" => "2", ".git/HEAD" => "3",
               "config/master.key" => "secret") do |src|
      i = Akatsuki::DockerIgnore.load(src)
      assert_equal %w[.dockerignore app/a.rb config/master.key], i.files(src)
      Dir.mktmpdir do |dest|
        copied, skipped = i.copy(src, dest)
        assert_equal [3, 1], [copied, skipped]
        assert File.exist?(File.join(dest, "app/a.rb"))
        refute File.exist?(File.join(dest, "log/x.log"))
        refute File.exist?(File.join(dest, ".git"))
      end
    end
  end
end
