# frozen_string_literal: true

require_relative "lib/isocity/version"

Gem::Specification.new do |spec|
  spec.name = "isocity"
  spec.version = Isocity::VERSION
  spec.authors = ["genghis"]
  spec.email = ["genghis@users.noreply.github.com"]

  spec.summary = "Plot OpenStreetMap building footprints inside a bounding box as an SVG file."
  spec.description = "Queries the Overpass API for the buildings inside a bounding box " \
    "(with a local response cache) and renders their footprint polygons as an SVG file."
  spec.homepage = "https://github.com/ameuret/isocity"
  spec.license = "Unlicense"
  spec.required_ruby_version = ">= 3.0"

  spec.files = Dir.glob("{lib,exe}/**/*") + %w[README.md LICENSE]
  spec.bindir = "exe"
  spec.executables = ["isocity"]
  spec.require_paths = ["lib"]

  spec.add_dependency "httpx", "~> 1.0"

  spec.add_development_dependency "rspec", "~> 3.13"
  spec.add_development_dependency "simplecov", "~> 1.0"
  spec.add_development_dependency "standard", "~> 1.0"
end
