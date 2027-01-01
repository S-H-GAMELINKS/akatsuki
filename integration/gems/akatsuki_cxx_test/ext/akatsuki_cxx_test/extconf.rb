# frozen_string_literal: true

require "mkmf"
$CXXFLAGS << " -std=c++20"
create_makefile("akatsuki_cxx_test/akatsuki_cxx_test")
