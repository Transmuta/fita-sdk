# frozen_string_literal: true

require "rbconfig"

module Fita
  # The error event: the exception with its chain of causes, who the user was, the flags, the steps and the span. The same
  # error goes only once, wherever it comes from.
  class ErrorEvents
    def initialize(config, scopes, lanes)
      @config = config
      @scopes = scopes
      @lanes = lanes
    end

    # Sends the error and returns the event id. One already sent returns the earlier id: the app that sends and raises
    # again, Rails that reports and lets it escape, `Fita::Rack` that sees the same error going up. One the app chose to
    # ignore returns `nil`. `framework`: the error comes from whoever serves the request, and carries it.
    def capture(error, fields, handled:, mechanism:, framework: false)
      before = Errors.reported_id(error)
      return before if before

      values = Errors.exception_values(error, @config.policy)
      seen = values.last
      return nil if Ignore.match?(@config.ignore_errors, seen["type"], seen["value"])

      id = Errors.event_id
      Errors.mark_reported(error, id)
      seen["mechanism"] = { "type" => mechanism, "handled" => handled }
      event = event(id, error, values, fields, framework)
      Bridge.traced { |t| t.on_error(error) }
      @lanes.submit("errors", "error", event, 3) { |clean| Errors.envelope(clean.merge("event_id" => id), Endpoint::SDK) }
      id
    end

    private

    # The Sentry event, with the current user, flags, job and trace.
    def event(id, error, values, fields, framework)
      c = @config
      # an error sent outside the block it left: what was around it there is what counts
      left = @scopes.left_by(error)
      scope = @scopes.now || left&.scope
      context = left&.context || @scopes.context
      event = {
        "event_id" => id,
        "timestamp" => Time.now.to_f,
        "platform" => "ruby",
        "level" => "error",
        "environment" => c.env,
        "server_name" => c.server_name,
        "exception" => { "values" => values },
        "tags" => { "service" => c.service }.merge(scope ? scope.fields : {}),
        "extra" => (context ? context.fields : {}).merge(details(error)).merge(fields),
        "contexts" => {
          "runtime" => { "name" => RUBY_ENGINE, "version" => RUBY_VERSION },
          "os" => { "name" => RbConfig::CONFIG["host_os"] }
        },
        "sdk" => Endpoint::SDK
      }
      event["release"] = c.release if c.release
      event["user"] = scope.user.slice("id", "email") if scope
      add_job(event)
      add_context(event, context, framework) if context
      span = Bridge.traced(&:current)
      event["contexts"]["trace"] = { "trace_id" => span[0], "span_id" => span[1] } if span
      event
    end

    def add_job(event)
      job = Jobs.current
      return unless job&.name

      event["transaction"] = event["tags"]["job"] = job.name
      event["extra"] = Jobs.describe(job).merge(event["extra"])
    end

    # The steps and, in the error of a framework, the request: the route's template, never the address.
    def add_context(event, context, framework)
      steps = @config.breadcrumbs ? context.trail.values : []
      event["breadcrumbs"] = { "values" => steps } unless steps.empty?
      return unless framework && (env = context.request&.env)

      request = { "method" => Redact.utf8(env["REQUEST_METHOD"])[0, 16] }
      route = context.route
      request["url"] = route if route
      event["request"] = request
    end

    # The error's code and what else its driver says of it, as fields.
    def details(error)
      ErrorDetails.of(error).transform_keys { |name| "error.#{name}" }
    end
  end
end
