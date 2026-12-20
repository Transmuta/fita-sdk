# frozen_string_literal: true

# The automatic user in a real Rails app: Warden (Devise's `current_user` is `warden.authenticate`) and the
# `Current.session` of the Rails 8 authentication generator. Each request goes through the whole Rails stack
# (Rack::MockRequest), with the session cookie from one to the next, and at the end the app writes what it saw
# as JSON.
#
#   bundle exec ruby user.rb
require "rails"
require "action_controller/railtie"
require "warden"
Bundler.require(:default)
require "json"

User = Struct.new(:id, :email, :name)
Session = Struct.new(:user_id)

# The `Current` of the Rails 8 authentication generator (the `user` comes from the session).
class Current < ActiveSupport::CurrentAttributes
  attribute :session
end

Warden::Manager.serialize_into_session(&:id)
Warden::Manager.serialize_from_session { |id| User.new(id, "ana@example.com", "Ana") }

class UserApp < Rails::Application
  config.root = __dir__
  config.eager_load = false
  config.secret_key_base = "a" * 64
  config.hosts.clear
  config.logger = ActiveSupport::Logger.new($stdout)
  config.log_level = :info
  config.action_dispatch.show_exceptions = :all
  config.middleware.use Warden::Manager do |manager|
    manager.default_scope = :user
  end
end

class AccountController < ActionController::Base
  # Devise's current_user
  def current_user
    @current_user ||= request.env["warden"].authenticate(scope: :user)
  end

  def log_in
    request.env["warden"].set_user(User.new(params[:id], "ana@example.com", "Ana"), scope: :user)
    Rails.logger.info("logged in")
    render plain: "ok"
  end

  def account
    current_user
    Rails.logger.info("in the account")
    render plain: "ok"
  end

  # the app did not load the user: the SDK does not go after it
  def open_page
    Rails.logger.info("open page")
    render plain: "ok"
  end

  def code
    current_user
    Fita.with_user("from-code") { Rails.logger.info("using with_user") }
    render plain: "ok"
  end

  def error
    current_user
    raise ArgumentError, "crashed while logged in"
  end

  def log_out
    current_user
    request.env["warden"].logout
    Rails.logger.info("logged out")
    render plain: "ok"
  end

  # Rails 8's Authentication puts the session in Current
  def rails8
    Current.session = Session.new(77)
    Rails.logger.info("through current")
    render plain: "ok"
  end
end

Rails.application.initialize!
Rails.application.routes.draw do
  %w[log_in account open_page code error log_out rails8].each { |action| get "/#{action}", to: "account##{action}" }
end

request = Rack::MockRequest.new(Rails.application)
cookie = nil
visit = lambda do |path, with_cookie: true|
  headers = with_cookie && cookie ? { "HTTP_COOKIE" => cookie } : {}
  response = request.get(path, headers)
  cookie = response.headers["set-cookie"].to_s.split(";").first if response.headers["set-cookie"]
  response.status
end
statuses = [
  visit.call("/open_page", with_cookie: false),
  visit.call("/log_in?id=5"),
  visit.call("/account"),
  visit.call("/open_page"),
  visit.call("/code"),
  visit.call("/error"),
  visit.call("/log_out"),
  visit.call("/account"),
  visit.call("/rails8", with_cookie: false),
  visit.call("/open_page", with_cookie: false)
]
puts "FACTS #{JSON.generate("status" => statuses, "close" => Fita.close(5))}"
