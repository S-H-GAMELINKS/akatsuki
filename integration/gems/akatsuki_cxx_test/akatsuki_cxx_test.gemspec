# frozen_string_literal: true

# Test gem for Akatsuki C++ extensions (built with gem build by integration/cxx-test.sh; not published)
Gem::Specification.new do |s|
  s.name = "akatsuki_cxx_test"
  s.version = "0.1.0"
  s.summary = "Checks C++ extensions on Akatsuki (exceptions, threads, static initializers)"
  s.authors = ["The Akatsuki Authors"]
  s.license = "BSD-2-Clause"
  s.files = Dir["lib/**/*.rb", "ext/**/*.{rb,cpp}"]
  s.extensions = ["ext/akatsuki_cxx_test/extconf.rb"]
end
