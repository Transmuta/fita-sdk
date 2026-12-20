# frozen_string_literal: true

module Fita
  # The current user and the variants they got, which go in their logs, errors and events.
  Scope = Struct.new(:user, :flags) do
    def id = user["id"]

    # What the flag rules can look at.
    def flag_context = user.slice("id", "email", "company")
  end

  # Who the current user is, for a client: the one from `with_user` in the code, which wins, or the request's automatic
  # one (`People`). Both live in `Fiber[]`, and end with the block.
  class Scopes
    # A user's id as text, empty when it cannot be read: the object belongs to the app, and can be any object, even one
    # that raises on `nil?`.
    def self.id_text(id)
      text = NilClass === id ? "" : id.to_s
      String === text ? text : ""
    rescue *Guard::INTERNAL
      ""
    end

    def initialize
      # one key per client: the tests have several in the same process
      @user_key = :"__fita_sh_scope_#{object_id}"
      @request_key = :"__fita_sh_person_#{object_id}"
    end

    # Runs the block as the user `id`; without an id, it just runs.
    def with_user(id)
      user = Scopes.id_text(id)
      return yield if user.empty?

      FiberLocal.with(@user_key, Scope.new({ "id" => user }, {})) do |entered|
        Bridge.traced { |t| t.on_user(user) } if entered
        yield
      end
    end

    # Runs the request `env` with the automatic user, not known yet.
    def with_request(env)
      FiberLocal.with(@request_key, People::Request.new(env, nil, nil)) { yield }
    end

    # The user of the request `env` is `id`, or nobody anymore, with `nil`. A notice from another request does not count.
    def person_seen(env, id)
      request = Fiber[@request_key]
      return if request.nil? || (env && !request.env.equal?(env))

      request.id = id
      automatic(request)
    end

    # The current `Scope`, or `nil` without a user.
    def now
      scope = Fiber[@user_key]
      return scope if scope

      request = Fiber[@request_key]
      request ? automatic(request) : nil
    end

    private

    # The request's automatic user: the one Warden told about, or the one in `Current`. The same user keeps their flags; a
    # new user (a login in the middle of the request) takes the flags along.
    def automatic(request)
      id = request.id || People.from_current
      if id.nil? || id.empty?
        request.scope = nil
        return nil
      end
      scope = request.scope
      return scope if scope && scope.id == id

      scope = Scope.new({ "id" => id }, scope ? scope.flags : {})
      request.scope = scope
      Bridge.traced { |t| t.on_user(id) }
      scope
    end
  end
end
