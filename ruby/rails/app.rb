# frozen_string_literal: true

# A minimal Rails app, like a customer's app: Rails loads first, Bundler.require brings in fita-sh (and the
# Railtie with it), and config/initializers/fita.rb calls Fita.init. It receives the requests through the whole
# Rails stack (Rack::MockRequest) and, at the end, writes what it saw as JSON.
#
#   bundle exec ruby app.rb on | propagate
require "rails"
require "action_controller/railtie"
Bundler.require(:default)
require "json"

SCENARIO = ARGV.fetch(0, "on")

class ScenarioApp < Rails::Application
  config.root = __dir__
  config.eager_load = false
  config.secret_key_base = "a" * 64
  config.hosts.clear
  # Rails.logger repeats each line on two loggers, as the development one does
  config.logger = ActiveSupport::BroadcastLogger.new(ActiveSupport::Logger.new($stdout), ActiveSupport::Logger.new($stdout))
  config.log_level = :info
  # :all is the production setting (the 500 page); :none lets the error go up to the server
  config.action_dispatch.show_exceptions = SCENARIO == "propagate" ? :none : :all
end

class OrdersController < ActionController::Base
  def log
    Rails.logger.info("charging in rails")
    render plain: "ok"
  end

  def boom
    raise ArgumentError, "crashed in the route"
  end

  def handled
    # the app's object is not sent: its `inspect` would take along what must not leave
    context = { order: 7, items: [1, { sku: "a" }], customer: Object.new, list: [Object.new] }
    Rails.error.handle(context: context) { raise IOError, "handled by rails" }
    render plain: "ok"
  end

  def sent
    raise KeyError, "sent by the app"
  rescue KeyError => e
    Fita.capture_error(e)
    raise
  end
end

Rails.application.initialize!
Rails.application.routes.draw do
  %w[log boom handled sent].each { |action| get "/#{action}", to: "orders##{action}" }
end

request = Rack::MockRequest.new(Rails.application)
statuses = %w[log boom handled sent].to_h do |action|
  [action, request.get("/#{action}").status]
rescue StandardError => e
  [action, "escaped: #{e.class}"]
end
facts = { "first_middleware" => Rails.application.middleware.first.name, "status" => statuses,
          "close" => Fita.close(5) }
puts "FACTS #{JSON.generate(facts)}"
