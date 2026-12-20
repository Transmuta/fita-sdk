# frozen_string_literal: true

# The duration of requests in a real Rails app, without traces: the route is the template, even when the app's
# error page (`config.exceptions_app`) goes through the routes again, and in the route of a mounted engine. No URL
# becomes a label.
#
#   bundle exec ruby metrics.rb
require "rails"
require "action_controller/railtie"
Bundler.require(:default)
require "json"

class MetricsApp < Rails::Application
  config.root = __dir__
  config.eager_load = false
  config.secret_key_base = "a" * 64
  config.hosts.clear
  config.logger = ActiveSupport::Logger.new(IO::NULL)
  config.action_dispatch.show_exceptions = :all
  config.exceptions_app = ->(env) { Rails.application.routes.call(env) }
end

class OrdersController < ActionController::Base
  def show = render(plain: "ok")
  def crash = raise(ArgumentError, "crashed")
  def error = render(plain: "the app's error page", status: params[:code].to_i)
end

class Shop < Rails::Engine
  isolate_namespace Shop

  class TillController < ActionController::Base
    def show = render(plain: "till")
  end
end

Rails.application.initialize!
Shop.routes.draw { get "/till/:id", to: "till#show" }
Rails.application.routes.draw do
  get "/orders/:id", to: "orders#show"
  get "/crash/:id", to: "orders#crash"
  mount Shop => "/shop"
  match "/:code", to: "orders#error", via: :all, constraints: { code: /\d{3}/ }
end

request = Rack::MockRequest.new(Rails.application)
statuses = ["/orders/88231", "/orders/88232.json", "/crash/88233", "/nothing/88234", "/shop/till/88235"].map do |path|
  request.get(path).status
end
puts "FACTS #{JSON.generate({ "status" => statuses, "close" => Fita.close(5) })}"
