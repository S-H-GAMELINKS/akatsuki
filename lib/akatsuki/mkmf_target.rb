# frozen_string_literal: true

# Loaded after x86_64-linux-musl-fake.rb when running a gem's extconf.rb with the target CRuby's configuration
# (gemext.rb)
#
# In the target CRuby's rbconfig, host_alias points to $(target_alias) and target_alias is empty (because --target is
# not passed to CRuby's configure). When a gem builds a bundled library with configure (libffi in ffi, etc.), it uses
# host_alias for --host, so an empty value means no cross-compilation, and configure stops trying to run programs built
# with musl-gcc on the host (Akatsuki's musl programs do not run on the host). Set the target name here.
#
# fake.rb puts the CRuby build directory at the front of the load path, so the rbconfig loaded here is the target's
require "rbconfig"

target =RbConfig::CONFIG["arch"] # "x86_64-linux-musl"
%w[host_alias target_alias].each do |key|
  [RbConfig::CONFIG, RbConfig::MAKEFILE_CONFIG].each do |config|
    config[key] = target if config[key].to_s.empty? || config[key] == "$(target_alias)"
  end
end

# AKATSUKI_CXX (gemext.rb): compiler for C++ sources (clang++ and libc++; akatsuki-c++ in cruby/native.mk).
# Used instead of the CXX found by the target CRuby's configure (the host g++, which uses glibc and libstdc++ headers)
if (cxx = ENV["AKATSUKI_CXX"]) && !cxx.empty?
  [RbConfig::CONFIG, RbConfig::MAKEFILE_CONFIG].each { |config| config["CXX"] = cxx }
end

# AKATSUKI_CC (gemext.rb): compiler for C sources (akatsuki-cc, a musl-gcc wrapper that hands off to akatsuki-c++ for
# -x c++; charlock_holmes's extconf.rb passes -x c++ to the C compiler to check ICU's C++ headers)
if (cc = ENV["AKATSUKI_CC"]) && !cc.empty?
  [RbConfig::CONFIG, RbConfig::MAKEFILE_CONFIG].each { |config| config["CC"] = cc }
end

# AKATSUKI_MKMF_LIBS (mkmf_libs in recipes.rb): external C libraries are static libraries, so their dependencies
# (-lssl -lcrypto for libpq) are added to extconf.rb's link checks (have_library, have_func).
# Shared libraries pull in their dependencies automatically, but static libraries do not, so the check link fails
# and the library is judged "not found". have_library prepends to $libs, so the order also comes out right
# (-lpq -lssl -lcrypto). Load mkmf before extconf.rb and put them in $libs after it is initialized
if (libs = ENV["AKATSUKI_MKMF_LIBS"]) && !libs.empty?
  require "mkmf"
  $libs = "#{$libs} #{libs}".strip
end
