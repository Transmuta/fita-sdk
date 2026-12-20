# frozen_string_literal: true

# Traces in a real Rails app, with `Fita::Tracing.start` and no OpenTelemetry configuration: ActiveRecord (SQLite,
# in memory) without its own instrumentation becomes a span through ActiveSupport notifications, the route names
# the request's span, and Net::HTTP becomes a span through the OpenTelemetry instrumentation in the bundle, turned
# on by itself. With FITA_SAMPLE_RATE=0, only the request with an error arrives, and whole.
#
#   bundle exec ruby traces.rb
ENV["DATABASE_URL"] = "sqlite3::memory:"
require "rails"
require "action_controller/railtie"
require "active_record/railtie"
Bundler.require(:default)
require "fita/tracing"
require "json"
require "net/http"
require "socket"

class TracesApp < Rails::Application
  config.root = __dir__
  config.eager_load = false
  config.secret_key_base = "a" * 64
  config.hosts.clear
  config.logger = ActiveSupport::Logger.new($stdout)
  config.log_level = :info
  config.action_dispatch.show_exceptions = :all

  # after Fita.init (config/initializers/fita.rb), as the documentation says
  initializer "traces.tracing", after: :load_config_initializers do
    Fita::Tracing.start
  end
end

class Order < ActiveRecord::Base; end

# an outside service, on the machine itself
SERVICE = TCPServer.new("127.0.0.1", 0)
Thread.new do
  loop do
    socket = SERVICE.accept
    nil while (line = socket.gets) && line != "\r\n"
    socket.write("HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\nok")
    socket.close
  end
rescue IOError
  nil
end

class OrdersController < ActionController::Base
  def show
    Order.where(email: "ana@example.com", id: params[:id].to_i).to_a
    Net::HTTP.new("127.0.0.1", SERVICE.addr[1], nil).start { |http| http.get("/stock") }
    Rails.logger.info("order shown")
    render plain: "ok"
  end

  def crash
    Order.find_by(id: 42)
    Net::HTTP.new("127.0.0.1", SERVICE.addr[1], nil).start { |http| http.get("/stock") }
    raise ArgumentError, "crashed in the route"
  end
end

Rails.application.initialize!
ActiveRecord::Schema.verbose = false
ActiveRecord::Schema.define { create_table(:orders) { |t| t.string :email } }
Rails.application.routes.draw do
  get "/orders/:id", to: "orders#show"
  get "/crash", to: "orders#crash"
end

request = Rack::MockRequest.new(Rails.application)
statuses = ["/orders/7", "/crash"].map { |path| request.get(path).status }
puts "FACTS #{JSON.generate("status" => statuses, "close" => Fita.close(5))}"
