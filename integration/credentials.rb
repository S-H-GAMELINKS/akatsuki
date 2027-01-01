# frozen_string_literal: true

# Regenerates the credentials of the integration test apps (config/master.key and config/credentials.yml.enc).
#
#   ruby integration/credentials.rb CONFIG_DIR...            regenerate with a new key every time (make -C builder test-all)
#   ruby integration/credentials.rb --if-missing CONFIG_DIR...  create only when master.key is missing (when running a single test)
#
# Keys go into neither the repository nor images (.gitignore and .dockerignore). Tests pass the key created by this tool each time
# through the disk's config area (RAILS_MASTER_KEY via --env-file).
#
# Same format as Rails (ActiveSupport::EncryptedFile): the key is 16 bytes of AES-128-GCM written in hex.
# credentials.yml.enc is a Marshal-serialized YAML string, encrypted and written as "ciphertext--IV--auth tag" (all Base64).
# Like what rails new generates, it contains only secret_key_base.

require "fileutils"
require "openssl"
require "securerandom"

module Credentials
  CIPHER = "aes-128-gcm"

  module_function

  def encrypt(plain, hex_key)
    cipher = OpenSSL::Cipher.new(CIPHER).encrypt
    cipher.key = [hex_key].pack("H*")
    iv = cipher.random_iv
    cipher.auth_data = ""
    data = cipher.update(Marshal.dump(plain)) + cipher.final
    [data, iv, cipher.auth_tag(16)].map { |part| [part].pack("m0") }.join("--")
  end

  def decrypt(text, hex_key)
    data, iv, tag = text.strip.split("--").map { |part| part.unpack1("m0") }
    cipher = OpenSSL::Cipher.new(CIPHER).decrypt
    cipher.key = [hex_key].pack("H*")
    cipher.iv = iv
    cipher.auth_tag = tag
    cipher.auth_data = ""
    Marshal.load(cipher.update(data) + cipher.final) # only reads files we created ourselves
  end

  def write(dir)
    key = SecureRandom.hex(16)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "credentials.yml.enc"),
               encrypt("secret_key_base: #{SecureRandom.hex(64)}\n", key))
    path = File.join(dir, "master.key")
    File.open(path, File::WRONLY | File::CREAT | File::TRUNC, 0o600) { |f| f.write(key) }
    File.chmod(0o600, path)
  end
end

if $PROGRAM_NAME == __FILE__
  if_missing = ARGV.delete("--if-missing")
  abort "usage: ruby integration/credentials.rb [--if-missing] CONFIG_DIR..." if ARGV.empty?
  ARGV.each do |dir|
    next if if_missing && File.exist?(File.join(dir, "master.key"))

    Credentials.write(dir)
    puts "credentials: #{dir}"
  end
end
