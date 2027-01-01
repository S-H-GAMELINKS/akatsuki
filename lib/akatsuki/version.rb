# frozen_string_literal: true

module Akatsuki
  VERSION = "0.1.0"

  # Root of the repository (gem). /opt/akatsuki inside the builder image
  ROOT = File.expand_path("../..", __dir__)
end
