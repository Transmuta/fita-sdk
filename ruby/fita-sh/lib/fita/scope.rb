# frozen_string_literal: true

module Fita
  # What applies inside a block, and is over with it. A thread that outlives the block (the worker of a pool that was born
  # inside a request, and then serves everybody's) goes back to what was around: it would put one user on another's work.
  # When the block gave back the thread or the future itself, it applies until that ends.
  module Ending
    # The work the block gave back, still going on.
    attr_writer :work
    attr_accessor :outer, :thread

    def finish = @finished = true

    def over?
      return false unless @finished

      @work = nil unless Following.pending?(@work)
      @work.nil?
    end

    # This one, or the closest around it that still applies.
    def current
      found = self
      found = found.outer while found&.over?
      found
    end
  end

  # The current user and the variants they got, which go in their logs, errors and events.
  Scope = Struct.new(:user, :flags) do
    include Ending

    def id = user["id"]

    # The variants, as they go in a log and in an error.
    def fields = flags.transform_keys { |name| "flag.#{name}" }

    # What the flag rules can look at.
    def flag_context(device = nil) = Person.context_of(user, device)
  end

  # A request the app is answering: its Rack `env` (the route is read there) and the automatic user (`People`), if the
  # app loads one.
  Request = Struct.new(:env, :device, :automatic, :id, :scope)

  # The context of a request, a job or a function's invocation: the breadcrumbs, the fields of `with_fields` and the
  # request.
  Context = Struct.new(:trail, :fields, :request) do
    include Ending

    def device = request&.device
    def route = request&.env ? Requests.route(request.env) : nil
  end

  # Whose the current work is, for a client: the user from `with_user` in the code, which wins, or the request's automatic
  # one, and the context. Everything lives in `Fiber[]`, and ends with the block.
  class Scopes
    # What was around an error that left a block, for whoever sends it outside.
    Left = Struct.new(:error, :scope, :context)

    def initialize
      # one key per client: the tests have several in the same process
      @user_key = :"__fita_sh_scope_#{object_id}"
      @context_key = :"__fita_sh_context_#{object_id}"
      @left_key = :"__fita_sh_left_#{object_id}"
    end

    # Runs the block as the user `id`; without an id, it just runs.
    def with_user(id, traits, &)
      user = Person.id_text(id)
      return yield if user.empty?

      scope = Scope.new(Person.read(traits).merge("id" => user), {})
      run = lambda do
        enter(@user_key, scope) do |entered|
          Bridge.traced { |t| t.on_user(user) } if entered
          yield
        end
      end
      # a user outside any request (a script) gets a context too, for the breadcrumbs
      context ? run.call : with_context(&run)
    end

    # Runs the block with `fields` added to the context's; the inner ones win. The steps stay together.
    def with_fields(fields, &)
      around = context
      added = Hash === fields ? fields.to_h { |name, value| [Redact.text_of(name), value] } : {}
      inner = Context.new(around ? around.trail : Trail.new, (around ? around.fields : {}).merge(added), around&.request)
      enter(@context_key, inner) { yield }
    end

    # Runs the block in a context of its own: a request (`env`), a job, a function's invocation. `automatic`: the user the
    # app loads becomes the request's. `ending` receives how to finish the context, when something else does it (a
    # response still going out).
    def with_context(env: nil, automatic: false, ending: nil, &)
      request = env && Request.new(env, Device.of(env["HTTP_USER_AGENT"]), automatic, nil, nil)
      fresh = Context.new(Trail.new, {}, request)
      ending&.call(-> { fresh.finish })
      run = -> { enter(@context_key, fresh, finish: ending.nil?, outer: false) { yield } }
      # this thread was born inside somebody's block, and what it runs now is not theirs
      born_inside = Fiber[@user_key] && !here?(Fiber[@user_key])
      born_inside ? FiberLocal.with(@user_key, nil) { run.call } : run.call
    ensure
      Thread.current[@left_key] = nil if env
    end

    # Runs a job in a context of its own. One that runs inside the request that queued it, on the same thread, stays in the
    # request's; on another thread, it does not take its user.
    def with_job(&)
      here?(context) ? yield : with_context(&)
    end

    # The user and the context of whoever hands work to another thread, for `with_entries`.
    def entries = [Fiber[@user_key], Fiber[@context_key]]

    # Runs the block with the `entries` of another thread.
    def with_entries(entries)
      FiberLocal.with(@user_key, entries[0]) { FiberLocal.with(@context_key, entries[1]) { yield } }
    end

    # The user of the request `env` is `id`, or nobody anymore, with `nil`. A notice from another request does not count.
    def person_seen(env, id)
      request = context&.request
      return if request.nil? || !request.automatic || (env && !request.env.equal?(env))

      request.id = id
      automatic(request)
    end

    # The current `Scope`, or `nil` without a user.
    def now
      scope = Fiber[@user_key]&.current
      return scope if scope

      request = context&.request
      request&.automatic ? automatic(request) : nil
    end

    # The current `Context`, or `nil` outside one.
    def context = Fiber[@context_key]&.current

    # The `Left` of this error (or of what caused it), or `nil`.
    def left_by(error)
      left = Thread.current[@left_key]
      5.times do
        return nil if left.nil? || !(Exception === error)
        return left if left.error.equal?(error)

        error = Errors.cause_of(error)
      end
      nil
    end

    private

    def here?(entry) = !entry.nil? && entry.thread.equal?(Thread.current)

    # Runs the block with `entry` in `key`. `outer: false`: what is around does not apply after it is over.
    def enter(key, entry, finish: true, outer: true)
      entry.thread = Thread.current
      entry.outer = Fiber[key] if outer
      result = nil
      FiberLocal.with(key, entry) do |entered|
        result = yield(entered)
      rescue Exception => e # rubocop:disable Lint/RescueException -- only looks: the error goes on to the app
        keep(e)
        raise
      end
      entry.work = result if Following.pending?(result)
      result
    ensure
      entry.finish if finish
    end

    def keep(error)
      return if Thread.current[@left_key]&.error.equal?(error)

      Thread.current[@left_key] = Left.new(error, now, context)
    rescue *Guard::INTERNAL
      nil
    end

    # The request's automatic user: the one Warden told about, or the one in `Current`. The same user keeps their flags; a
    # new user (a login in the middle of the request) takes the flags along.
    def automatic(request)
      id = Person.id_text(request.id || People.from_current)
      if id.empty?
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
