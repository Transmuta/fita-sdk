# frozen_string_literal: true

# Prepares the database or Redis and puts the jobs in the queue, as the app would. `good_job` or `sidekiq`.
#
#   ADAPTER=good_job bundle exec ruby enqueue.rb good_job
require_relative "config/environment"
require "erb"

case ARGV.fetch(0)
when "good_job"
  unless ActiveRecord::Base.connection.table_exists?(:good_jobs)
    # the migration that `rails g good_job:install` writes
    template = File.join(Gem.loaded_specs["good_job"].full_gem_path,
                         "lib/generators/good_job/templates/install/migrations/create_good_jobs.rb.erb")
    migration_version = "[#{ActiveRecord::Migration.current_version}]"
    eval(ERB.new(File.read(template)).result(binding)) # rubocop:disable Security/Eval
    ActiveRecord::Migration.verbose = false
    CreateGoodJobs.new.migrate(:up)
  end
  GoodJob::Job.delete_all
  GoodJob::Execution.delete_all if defined?(GoodJob::Execution) && GoodJob::Execution.table_exists?
  ChargeJob.perform_later(1)
  AddJob.perform_later(1, 2)
  RetryJob.perform_later
when "sidekiq"
  Sidekiq.redis(&:flushdb)
  ChargeWorker.perform_async(1)
  AddWorker.perform_async(1, 2)
  ChargeJob.perform_later(2)
end
puts "enqueued"
