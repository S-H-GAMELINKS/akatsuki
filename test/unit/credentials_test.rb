# frozen_string_literal: true

require "test_helper"
require "open3"
require "rbconfig"
require_relative "../../integration/credentials"

# Tool that regenerates the credentials of the integration test apps (integration/credentials.rb)
class CredentialsTest < Minitest::Test
  include AkatsukiTest

  TOOL = File.expand_path("../../integration/credentials.rb", __dir__)

  def run_tool(*args)
    Open3.capture3(RbConfig.ruby, TOOL, *args)
  end

  def test_writes_a_key_and_credentials_rails_can_read
    Dir.mktmpdir("akatsuki-cred") do |dir|
      _, err, st = run_tool(dir)
      assert st.success?, err
      key = File.read(File.join(dir, "master.key"))
      assert_match(/\A\h{32}\z/, key)
      assert_equal 0o600, File.stat(File.join(dir, "master.key")).mode & 0o777
      plain = Credentials.decrypt(File.read(File.join(dir, "credentials.yml.enc")), key)
      assert_match(/\Asecret_key_base: \h{128}\n\z/, plain)
    end
  end

  # Join ciphertext, IV and auth tag with -- (same as ActiveSupport::MessageEncryptor's aes-128-gcm)
  def test_format_matches_message_encryptor
    key = "00112233445566778899aabbccddeeff"
    parts = Credentials.encrypt("x: 1\n", key).split("--")
    assert_equal 3, parts.size
    assert_equal 12, parts[1].unpack1("m0").bytesize
    assert_equal 16, parts[2].unpack1("m0").bytesize
    assert_equal "x: 1\n", Credentials.decrypt(parts.join("--"), key)
  end

  def test_every_run_makes_a_new_key_unless_if_missing
    Dir.mktmpdir("akatsuki-cred") do |dir|
      run_tool(dir)
      first = File.read(File.join(dir, "master.key"))
      run_tool("--if-missing", dir)
      assert_equal first, File.read(File.join(dir, "master.key"))
      run_tool(dir)
      refute_equal first, File.read(File.join(dir, "master.key"))
    end
  end
end
