# frozen_string_literal: true

# ActiveJob in a real Rails app, on the :async adapter (Rails' default outside production): a job that fails
# becomes a single error, with its name, even with the Rails executor reporting the same error (`Rails.error`);
# `retry_on` and `discard_on` belong to the app; a `perform_now` called by the app returns to the app. And the
# worker that forks per job (like Resque): the child runs the job on the main thread and leaves with `exit!`, and
# what the job wrote arrives anyway.
#
#   bundle exec ruby jobs.rb
require "rails"
require "active_job/railtie"
Bundler.require(:default)
require "json"

TRIES = Hash.new(0)
LOCK = Mutex.new

def tried(name)
  LOCK.synchronize { TRIES[name] += 1 }
end

class JobsApp < Rails::Application
  config.root = __dir__
  config.eager_load = false
  config.secret_key_base = "a" * 64
  config.logger = ActiveSupport::Logger.new($stdout)
  config.log_level = :info
  config.active_job.queue_adapter = :async
end

class ChargeJob < ActiveJob::Base
  queue_as :payments

  def perform(order)
    tried("charge")
    Rails.logger.info("charging #{order}")
    raise IOError, "gateway down #{order}"
  end
end

class AddJob < ActiveJob::Base
  def perform(a, b)
    tried("add")
    a + b
  end
end

# tries again and works: the app handled it
class RetryJob < ActiveJob::Base
  retry_on IOError, wait: 0, attempts: 3

  def perform
    raise IOError, "not yet" if tried("retry") < 2
  end
end

# runs out of attempts: then it goes up, and it is an error (once)
class ExhaustJob < ActiveJob::Base
  retry_on KeyError, wait: 0, attempts: 2

  def perform
    tried("exhaust")
    raise KeyError, "exhausted"
  end
end

class DiscardJob < ActiveJob::Base
  discard_on ArgumentError

  def perform
    tried("discard")
    raise ArgumentError, "discarded"
  end
end

Rails.application.initialize!

def wait_for(deadline = 10)
  stop = Process.clock_gettime(Process::CLOCK_MONOTONIC) + deadline
  sleep 0.05 until yield || Process.clock_gettime(Process::CLOCK_MONOTONIC) > stop
end

ChargeJob.perform_later(1)
AddJob.perform_later(1, 2)
RetryJob.perform_later
ExhaustJob.perform_later
DiscardJob.perform_later
wait_for { LOCK.synchronize { TRIES.values_at("charge", "add", "retry", "exhaust", "discard") == [1, 1, 2, 2, 1] } }
sleep 0.3 # the end of the last job (what it reports) comes after the counter

# the app calls the job right away and handles the error: the app is the one that decides
handled = begin
  ChargeJob.perform_now(2)
  "did not go up"
rescue IOError => e
  "the app handled it: #{e.message}"
end

# the error Rails sees with the job in the context, outside the job Fita is following
Rails.error.report(TypeError.new("seen by rails"), handled: false, context: { job: AddJob.new(4, 5) })

# the worker that forks per job
fork_status = nil
if Process.respond_to?(:fork)
  job = ChargeJob.new(3)
  pid = fork do
    ActiveJob::Base.execute(job.serialize)
  rescue IOError
    exit!(0)
  end
  Process.wait(pid)
  fork_status = $?.exitstatus
end

puts "FACTS #{JSON.generate("tries" => TRIES, "handled" => handled, "fork" => fork_status, "close" => Fita.close(5))}"
