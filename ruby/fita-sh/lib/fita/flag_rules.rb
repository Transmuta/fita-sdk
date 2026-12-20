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

    # What the user in `context` gets from the rule `flag`: `{"variant" => ..., "value" => ...}`.
    def decide(flag, context)
      (Flags.cites_cohort?(flag) && cohort_answer(flag["key"], context)) || Flags.evaluate(flag, context)
    end

    # An exposure goes out once per flag and user every 24 h: is it this one's turn?
    def expose?(name, person)
      key = "#{name}\u0000#{person}"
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
      when 200..299 then load(body, etag)
      when 304 then nil
      when 401, 403
        @endpoint.refused("flags", status, "flags")
        return REFUSED_WAIT
      else raise "http #{status}"
      end
      @backoff = 0.0
      @loaded.set
      # randomness spreads out the processes that started together
      @interval * (0.9 + (rand * 0.2))
    rescue *Guard::INTERNAL, *Transport::NETWORK_ERRORS
      @backoff = [MAX_BACKOFF, @backoff.positive? ? @backoff * 2 : 1.0].min
    end

    def load(body, etag)
      parsed = JSON.parse(body)
      flags = parsed.is_a?(Hash) ? parsed["flags"] : nil
      @rules = (flags.is_a?(Array) ? flags : []).select { |f| Flags.flag_rules?(f) }.to_h { |f| [f["key"], f] }
      @etag = etag
    end

    # Only the API can answer a cohort rule: its answer is good for 60 s, and until it arrives the flag decides
    # without the cohort (the cohort rule does not match). Once expired, the last one applies until a new one comes.
    def cohort_answer(key, context)
      id = context["id"]
      return nil unless id.is_a?(String) && !id.empty?

      at, answers = @cohort_answers[id]
      ask_cohort(id, context) unless (at && at > Transport.monotonic - COHORT_TTL) || @stop.set?
      answers && answer(answers[key])
    end

    def answer(value)
      return nil unless value.is_a?(Hash) && value["variant"].is_a?(String)

      { "variant" => value["variant"], "value" => value["value"].is_a?(String) ? value["value"] : "" }
    end

    # Asks Fita in a separate thread, one question per user at a time.
    def ask_cohort(id, context)
      return unless @lock.synchronize do
        next false if @cohort_pending.key?(id) || @cohort_pending.size >= MAX_COHORT_PENDING

        @cohort_pending[id] = true
      end

      Transport.background("fita-cohort") do
        remember_cohort(id, *@endpoint.flags_for(context))
      rescue *Guard::INTERNAL, *Transport::NETWORK_ERRORS
        nil
      ensure
        forget_pending(id)
      end
    rescue ThreadError
      forget_pending(id)
    end

    def remember_cohort(id, status, body)
      return unless status.between?(200, 299)

      parsed = JSON.parse(body)
      flags = parsed.is_a?(Hash) ? parsed["flags"] : nil
      @cohort_answers.clear if @cohort_answers.size > MAX_COHORT_ANSWERS
      @cohort_answers[id] = [Transport.monotonic, flags.is_a?(Hash) ? flags : {}]
    end

    def forget_pending(id)
      @lock.synchronize { @cohort_pending.delete(id) }
    end
  end
end
