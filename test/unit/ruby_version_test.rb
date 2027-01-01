# frozen_string_literal: true

require "test_helper"

# .ruby-version (the Ruby for CI and development) must be the same version as the builder image's CRuby (RUBY_VERSION in
# cruby/Makefile)
class RubyVersionTest < Minitest::Test
  ROOT = File.expand_path("../..", __dir__)

  def test_ruby_version_matches_the_builder_cruby
    cruby = File.read(File.join(ROOT, "cruby/Makefile"))[/^RUBY_VERSION := (\S+)$/, 1]
    refute_nil cruby
    assert_equal cruby, File.read(File.join(ROOT, ".ruby-version")).strip
  end
end
