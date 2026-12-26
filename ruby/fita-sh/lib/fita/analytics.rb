# frozen_string_literal: true

module Fita
  # Analytics from the server: who the user is, the app's events and the exposures of the flags. The user's device is the
  # user, and the visit is the server.
  class Analytics
    NOBODY = { "visitor_id" => "server", "session_id" => "server" }.freeze

    def initialize(config, scopes, lanes, guard)
      @config = config
      @scopes = scopes
      @lanes = lanes
      @guard = guard
    end

    def identify(id, traits)
      if id.empty?
        @guard.notify("identify", "identify needs the user's id: nothing was sent.")
        return
      end
      scope = @scopes.now
      Person.merge(scope.user, traits) if scope && scope.id == id
      deliver({ "type" => "identify", "traits" => Person.kept(traits, @config.keep_properties) }.merge(person(id)))
    end

    def track(event, properties)
      event = event.to_s if Symbol === event
      return unless String === event && !event.empty?

      scope = @scopes.now
      data = { "type" => "event", "name" => event[0, 200], "properties" => properties }.merge(scope ? person(scope.id) : NOBODY)
      # the page is the route's template (`/orders/:id`), never the address, and none outside a request
      route = @scopes.context&.route
      data["path"] = route if route
      deliver(data)
    end

    def expose(name, variant, id)
      deliver({ "type" => "exposure", "flag" => name, "variant" => variant }.merge(person(id)), 1)
    end

    private

    def person(id)
      { "person_id" => id[0, 128], "visitor_id" => id[0, 64], "session_id" => "server" }
    end

    def deliver(data, priority = 2)
      data = data.merge("env" => @config.env, "dt" => Redact.time_text(Time.now))
      @lanes.submit("events", "event", data, priority) { |clean| Errors.dumps(clean) }
    end
  end
end
