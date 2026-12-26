# frozen_string_literal: true

require "json"

module Fita
  # The flag rules in memory, fetched from time to time, and what is remembered about each user: the cohort answer
  # and the exposure that has already gone out. With a rule in hand, `Flags` is the one that decides.
  #
  # After `close`, the rules stop arriving, and the decision goes on with the last ones.
  class FlagRules
    COHORT_TTL = 60.0
    MAX_COHORT_ANSWERS = 10_000
    MAX_COHORT_PENDING = 100
    EXPOSURE_TTL = 24 * 60 * 60.0
    MAX_EXPOSURES = 50_000
    MAX_BACKOFF = 5 * 60.0
    # a rejected key does not fix itself: ask again only once in a while
    REFUSED_WAIT = 5 * 60.0
    # the shape of the rules this SDK reads
    SCHEMA = 1

    def initialize(config, guard, endpoint)
      @guard = guard
      @endpoint = endpoint
      @interval = config.flags_interval
      @rules = {}
      @etag = nil
      @backoff = 0.0
      @loaded = Latch.new
      @stop = Latch.new
      @poller = nil
      @lock = Thread::Mutex.new
      @cohort_answers = {}
      @cohort_pending = {}
      @exposures = {}
    end

    # The rule of the flag `name`, or `nil`.
    def [](name) = @rules[name]

    # Have the rules ever arrived?
    def loaded? = @loaded.set?

    # Waits up to `timeout` seconds for the rules.
    def wait(timeout) = @loaded.wait(timeout)

    # The thread that fetches the rules, from time to time.
    def start
      @stop = stop = Latch.new
      @poller = Transport.background("fita-flags") do
        delay = 0.0
        delay = @guard.run("flags", 30.0) { fetch } until stop.wait(delay)
      rescue *Guard::INTERNAL
        nil
      end
    end

    # Stops fetching the rules. The ones that arrived still apply.
    def close
      @stop.set
    end

    # The rules thread and the questions in progress stayed in the parent.
    def after_fork
      @lock = Thread::Mutex.new
      @cohort_pending = {}
      start if @poller && !@stop.set?
    end

    # The flags of the body of `GET /v1/flags/rules`, or `nil` when its shape is one this SDK was not written for.
    def self.read(body)
      return nil unless body.is_a?(Hash) && body.fetch("schema", SCHEMA).eql?(SCHEMA)

      flags = body["flags"]
      (flags.is_a?(Array) ? flags : []).select { |f| Flags.flag_rules?(f) }
    end

    # What the user in `context` gets from the rule `flag`: `{"variant" => ..., "value" => ...}`, and whether it is the
    # decision that stays: not yet, while Fita has not said the user's cohorts.
    def decide(flag, context)
      return [Flags.evaluate(flag, context), true] unless Flags.cites_cohort?(flag)

      known, answer = cohort_answer(flag["key"], context)
      [answer || Flags.evaluate(flag, context), known]
    end

    # Every flag decided for `context`. `browser` keeps only the ones Fita marks for the browser (`client_side`); a server
    # that does not say which ones gives none.
    def decide_all(context, browser)
      all = @rules.values
      if browser && !all.empty? && all.none? { |flag| flag.key?("client_side") }
        @guard.notify("get_browser_flags", "this Fita does not say which flags the browser may see: get_browser_flags gives " \
                                           "none, so no flag meant for the server shows in the page.")
        return {}
      end
      all.select! { |flag| flag["client_side"] == true } if browser
      all.to_h { |flag| [flag["key"], decide(flag, context).first.slice("variant", "value")] }
    end

    # An exposure goes out once per flag, user and variant every 24 h: is it this one's turn?
    def expose?(name, person, variant)
      key = "#{name}\u0000#{person}\u0000#{variant}"
      now = Transport.monotonic
      @lock.synchronize do
        last = @exposures[key]
        next false if last && last >= now - EXPOSURE_TTL

        @exposures.clear if @exposures.size > MAX_EXPOSURES
        @exposures[key] = now
        true
      end
    end

    private

    # Fetches the rules and returns how long to wait until the next fetch.
    def fetch
      status, etag, body = @endpoint.flag_rules(@etag)
      case status
      when 200..299 then return pause unless accept?(body, etag)
      when 304 then nil
      when 401, 403
        @endpoint.refused("flags", status, "flags")
        return REFUSED_WAIT
      else raise "http #{status}"
      end
      @backoff = 0.0
      @loaded.set
      pause
    rescue *Guard::INTERNAL, *Transport::NETWORK_ERRORS
      @backoff = [MAX_BACKOFF, @backoff.positive? ? @backoff * 2 : 1.0].min
    end

    # The wait until the next fetch. Randomness spreads out the processes that started together.
    def pause = @interval * (0.9 + (rand * 0.2))

    def accept?(body, etag)
      flags = FlagRules.read(JSON.parse(body))
      if flags.nil?
        # the last rules stay, and without the ETag, so that the next answer comes whole and not a 304 that keeps these out
        @guard.notify("flags:schema", "the flag rules came in a shape this SDK does not know: the last ones stay. Update the " \
                                      "fita-sh gem.")
        return false
      end
      @rules = flags.to_h { |f| [f["key"], f] }
      @etag = etag
      true
    end

    # Only the API can answer a cohort rule: its answer is good for 60 s, and until it arrives the flag decides
    # without the cohort (the cohort rule does not match). Once expired, the last one applies until a new one comes.
    # Returns whether Fita has answered, and the answer.
    def cohort_answer(key, context)
      id = context["id"]
      return [true, nil] unless id.is_a?(String) && !id.empty?

      # the answer is for the whole context: the same user on another plan or device may get another one
      who = Errors.dumps(context)
      at, answers = @cohort_answers[who]
      ask_cohort(who, context) unless (at && at > Transport.monotonic - COHORT_TTL) || @stop.set?
      [!answers.nil?, answers && answer(answers[key])]
    end

    def answer(value)
      return nil unless value.is_a?(Hash) && value["variant"].is_a?(String)

      { "variant" => value["variant"], "value" => value["value"].is_a?(String) ? value["value"] : "" }
    end

    # Asks Fita in a separate thread, one question per context at a time.
    def ask_cohort(who, context)
      return unless @lock.synchronize do
        next false if @cohort_pending.key?(who) || @cohort_pending.size >= MAX_COHORT_PENDING

        @cohort_pending[who] = true
      end

      Transport.background("fita-cohort") do
        remember_cohort(who, *@endpoint.flags_for(context))
      rescue *Guard::INTERNAL, *Transport::NETWORK_ERRORS
        nil
      ensure
        forget_pending(who)
      end
    rescue ThreadError
      forget_pending(who)
    end

    def remember_cohort(who, status, body)
      return unless status.between?(200, 299)

      parsed = JSON.parse(body)
      flags = parsed.is_a?(Hash) ? parsed["flags"] : nil
      @cohort_answers.clear if @cohort_answers.size > MAX_COHORT_ANSWERS
      @cohort_answers[who] = [Transport.monotonic, flags.is_a?(Hash) ? flags : {}]
    end

    def forget_pending(who)
      @lock.synchronize { @cohort_pending.delete(who) }
    end
  end
end
