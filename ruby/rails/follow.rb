# frozen_string_literal: true

# Whose the work is, in a real Rails app that serves on a pool of threads: the jobs queued in a request (the :async
# adapter's pool is born in the first one, and the :inline one runs right there), concurrent-ruby's futures, a lazy
# relation, a line in JSON through tagged logging, and the health check of Rails.
#
#   bundle exec ruby follow.rb
ENV["DATABASE_URL"] = "sqlite3::memory:"
require "rails"
require "action_controller/railtie"
require "active_record/railtie"
require "active_job/railtie"
Bundler.require(:default)
require "fita/tracing"
require "json"

class FollowApp < Rails::Application
  config.root = __dir__
  config.eager_load = false
  config.secret_key_base = "a" * 64
  config.hosts.clear
  config.logger = ActiveSupport::TaggedLogging.new(ActiveSupport::Logger.new($stdout))
  config.log_level = :info
  config.log_tags = [:request_id]
  config.action_dispatch.show_exceptions = :all
  config.active_job.queue_adapter = :async

  initializer "follow.tracing", after: :load_config_initializers do
    Fita::Tracing.start
  end
end

class Order < ActiveRecord::Base; end

class NoteJob < ActiveJob::Base
  def perform(name) = Rails.logger.info("job #{name}")
end

class InlineJob < NoteJob
  self.queue_adapter = :inline
end

class OrdersController < ActionController::Base
  def show
    id = params[:id]
    Fita.with_user("u#{id}") do
      Fita.with_fields(order: id) do
        NoteJob.perform_later(id)
        InlineJob.perform_later("inline #{id}")
        Concurrent::Promises.future { Rails.logger.info("future #{id}") }.value!
        Rails.logger.info(JSON.generate("message" => "paid #{id}", "severity" => "WARN", "gateway" => "pix"))
      end
    end
    render plain: "ok"
  end

  def report
    relation = Fita.with_heartbeat("report") { Order.where(email: "ana@example.com") }
    render plain: relation.loaded? ? "loaded" : "lazy"
  end

  def later
    Fita.with_heartbeat("later") { Concurrent::Promises.future { sleep(0.2) && raise(IOError, "disk") } }
    render plain: "ok"
  end
end

Rails.application.initialize!
ActiveRecord::Schema.verbose = false
ActiveRecord::Schema.define { create_table(:orders) { |t| t.string :email } }
Rails.application.routes.draw do
  get "/orders/:id", to: "orders#show"
  get "/report", to: "orders#report"
  get "/later", to: "orders#later"
  get "/up", to: "rails/health#show"
end

request = Rack::MockRequest.new(Rails.application)
statuses = (1..6).map { |id| request.get("/orders/#{id}").status }
statuses << request.get("/up").status
loaded = request.get("/report").body
request.get("/later")
sleep 0.6 # the future, and the last job of the pool
puts "FACTS #{JSON.generate("status" => statuses, "loaded" => loaded, "close" => Fita.close(5))}"
