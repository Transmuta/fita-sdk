# frozen_string_literal: true

# All the tests: bundle exec ruby -w -Itest test/run.rb
Dir[File.join(__dir__, "*_test.rb")].each { |path| require path }
