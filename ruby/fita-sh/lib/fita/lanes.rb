# frozen_string_literal: true

module Fita
  # The way out for everything that leaves: `before_send`, redaction and the queue of each subject (logs, errors,
  # events, traces and metrics). Each queue has its own thread and its own limit, and one that Fita rejects does not
  # hold up the others.
  class Lanes
    # how many errors go together
    ERRORS_AT_ONCE = 20

    def initialize(config, guard, endpoint)
      @config = config
      @guard = guard
      @endpoint = endpoint
      @closed = false
      items = config.batch.max_items
      quarter = config.buffer_bytes / 4
      @lanes = {
        "logs" => lane("logs", "logs", config.buffer_bytes, items) { |list| endpoint.post("/v1/logs", array(list)) },
        # errors go out one per request (the Sentry envelope), right away and together
        "errors" => lane("errors", "errors", quarter, 1, interval: 0.0, at_once: ERRORS_AT_ONCE) do |list|
          endpoint.post_envelope(list.first)
        end,
        "events" => lane("events", "events", quarter, items) { |list| endpoint.post("/v1/events", array(list)) },
        "traces" => lane("traces", "traces", quarter, [items, 100].min) do |list|
          endpoint.post("/v1/traces", "{\"resourceSpans\":#{array(list)}}")
        end,
        "metrics" => lane("metrics", "metrics", quarter, [items, 20].min) do |list|
          endpoint.post("/v1/metrics", "{\"resourceMetrics\":#{array(list)}}")
        end
      }
    end

    # The queue `name` (a `Transport::Lane`).
    def [](name) = @lanes[name]

    def closed? = @closed

    # One of the app's items, from `before_send` to the queue `name`. The block receives the data already redacted
    # and writes it the way the queue sends it.
    def submit(name, type, data, priority)
      return if @closed

      clean = prepare({ type: type, data: data })
      return if clean.nil? || dry? { "#{type} #{Errors.dumps(clean)}" }

      @lanes[name].push(yield(clean), priority)
    end

    # In `development`, nothing goes out: `$stderr` says what would (the block). `true` if that was the case.
    def dry?
      return false unless @config.dry_run

      @guard.say("(development, not sent) #{yield}")
      true
    end

    # Sends everything and waits until `deadline`, a single one for all queues. `true` if they emptied.
    def flush(deadline)
      # they all start sending together, before waiting for the first one
      started = @lanes.values.map { |lane| [lane, lane.request_flush] }
      started.map { |lane, threaded| lane.wait(threaded, deadline) }.all?
    end

    # Accepts nothing more.
    def close
      @closed = true
      @lanes.each_value(&:close)
    end

    # What was in the queues belongs to the parent, which sends it.
    def after_fork
      @lanes.each_value(&:after_fork)
    end

    private

    def lane(name, label, buffer, max_items, interval: @config.batch.interval, at_once: 1, &send)
      Transport::Lane.new(
        name: name, max_items: max_items, max_bytes: @config.batch.max_bytes, max_buffer: buffer,
        interval: interval, at_once: at_once, send: send, on_refused: ->(status, code) { @endpoint.refused(label, status, code) },
        on_dropped: lambda do |count|
          @guard.notify("dropped:#{label}", "the #{label} queue is full (is Fita not responding?): #{count} items " \
                                            "dropped, lowest level first.")
        end
      )
    end

    def array(items) = "[#{items.join(",")}]"

    # The data after `before_send` and redaction, or `nil` if the app did not want to send it.
    def prepare(item)
      current = before_send(item)
      return nil unless current.is_a?(Hash)

      data = current[:data] || current["data"]
      data.is_a?(Hash) ? Redact.redact_item(item[:type], data, @config.policy) : nil
    end

    def before_send(item)
      @config.before_send ? @config.before_send.call(item) : item
    rescue *Guard::INTERNAL => e
      @guard.notify("before_send",
                    "before_send raised, and the item was sent without it: #{Errors.message_of(e)}")
      item
    end
  end
end
