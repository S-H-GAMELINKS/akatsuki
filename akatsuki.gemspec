# frozen_string_literal: true

require_relative "lib/akatsuki/version"

Gem::Specification.new do |s|
  s.name = "akatsuki"
  s.version = Akatsuki::VERSION
  s.summary = "Run unmodified Rails apps on seL4 Microkit instead of Docker"
  s.description = "Akatsuki builds a seL4 Microkit boot image from a Rails app's existing Dockerfile, " \
                  "Gemfile.lock and .dockerignore, and runs it on QEMU, Cloud Hypervisor or libvirt. " \
                  "The build runs inside the Akatsuki builder image (Docker)."
  s.authors = ["S.H."]
  s.homepage = "https://github.com/S-H-GAMELINKS/akatsuki"
  s.metadata = {
    "source_code_uri" => "https://github.com/S-H-GAMELINKS/akatsuki",
    "bug_tracker_uri" => "https://github.com/S-H-GAMELINKS/akatsuki/issues"
  }
  s.license = "BSD-2-Clause"
  s.required_ruby_version = ">= 3.4"

  # The gem contains only the entry point and the CLI Ruby code. The runtime, tools, the builder Dockerfile, etc.
  # go into the builder image (they are in the repository but not in the gem)
  s.files = Dir["exe/*", "lib/**/*.rb", "LICENSE", "NOTICE", "README.md"]
  s.bindir = "exe"
  s.executables = ["akatsuki"]
  s.require_paths = ["lib"]
end
