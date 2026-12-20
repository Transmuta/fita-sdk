# frozen_string_literal: true

# A Rails app with jobs, like a customer's app: ActiveJob on GoodJob or on Sidekiq (ADAPTER), and native Sidekiq
# jobs. Each one's worker (`good_job start`, `sidekiq -r ./config/environment.rb`) loads config/environment.rb, and
# config/initializers/fita.rb calls Fita.init; the rest comes through the Railtie. The jobs write to the log, and
# some of them fail.
require "rails"
require "active_record/railtie"
require "active_job/railtie"
Bundler.require(:default)

class JobsApp < Rails::Application
  config.root = __dir__
  config.eager_load = false
  config.secret_key_base = "a" * 64
  config.logger = ActiveSupport::Logger.new($stdout)
  config.log_level = :info
  config.active_job.queue_adapter = ENV.fetch("ADAPTER", "good_job").to_sym
  config.good_job.execution_mode = :external
  config.good_job.poll_interval = 1
  # the app's on_thread_error still applies
  config.good_job.on_thread_error = ->(error) { $stdout.puts "the app's on_thread_error: #{error.message}" }
end

class ChargeJob < ActiveJob::Base
  def perform(order)
    Rails.logger.info("charging #{order}")
    raise IOError, "gateway down #{order}"
  end
end

class AddJob < ActiveJob::Base
  def perform(a, b)
    Rails.logger.info("added #{a + b}")
  end
end

# tries again and works: the app handled it
class RetryJob < ActiveJob::Base
  retry_on IOError, wait: 0, attempts: 3

  def perform
    raise IOError, "not yet" if executions < 2

    Rails.logger.info("retried and worked")
  end
end

class ChargeWorker
  include Sidekiq::Job

  sidekiq_options retry: false

  def perform(order)
    Rails.logger.info("charging in sidekiq #{order}")
    raise IOError, "gateway down #{order}"
  end
end

class AddWorker
  include Sidekiq::Job

  def perform(a, b)
    Rails.logger.info("added in sidekiq #{a + b}")
  end
end
