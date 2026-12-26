# frozen_string_literal: true

module Fita
  # Fita's middleware for any Rack app (Sinatra, Hanami, Roda…). In Rails, the Railtie puts it at the top of the stack
  # by itself.
  #
  #   use Fita::Rack # config.ru, after Fita.init
  #
  # An error that escapes the request goes to Fita (as unhandled) and on to the server, as it would without Fita. The
  # user the app loads in the request (Warden and Devise, Rails 8's `Current.user`) becomes the request's user, only
  # with the id (`Fita::People`). The request's last logs and outgoing calls go along with its error (`Fita::Trail`). The
  # duration of the request goes to the metrics, by route, method and status (`Fita::Requests`), except for the probes and
  # the static files (`Fita::Routine`). With the `fita-sh-tracing` gem, the request also becomes the trace's server span,
  # with its logs, errors, user and flags. It does not ask for the `rack` gem: it is just an object with `call(env)`.
  class Rack
    def initialize(app, client: nil)
      @app = app
      @client = client
      People.install
    end

    def call(env)
      client = @client || Fita.client
      Requests.around(client, env) do |measure|
        client.around_request(env, measure) { Bridge.around(:around_request, env) { call_app(env) } }
      end
    end

    private

    def call_app(env)
      result = @app.call(env)
      # the user the app loaded goes on the request's span, even without a log or a flag
      (@client || Fita.client).touch_person
      result
    rescue Exception => e # rubocop:disable Lint/RescueException -- only looks: the error goes on to the server
      (@client || Fita.client).capture_unhandled(e, mechanism: "rack") if Errors.crash?(e)
      raise
    end
  end
end
