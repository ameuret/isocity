# frozen_string_literal: true

require "simplecov"
SimpleCov.start

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))

require "isocity"

RSpec.configure do |config|
  config.disable_monkey_patching!
  config.expect_with :rspec do |expectations|
    expectations.syntax = :expect
  end
end
