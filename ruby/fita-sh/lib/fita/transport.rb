# frozen_string_literal: true

require "net/http"
require "uri"
require "zlib"
require "json"

module Fita
  # Sending and the queue: gathers, sends and keeps what did not go out.
  #
  # Sending uses the standard library's `Net::HTTP`, with TLS verification on, a timeout and without following redirects
  # (`Net::HTTP` does not follow them by itself, and a 3xx counts as a rejection), and returns what to do: it worked, try
  # again (network, 408, 429, 5xx, with the `Retry-After` when there is one) or give up (the rest of the 4xx: key rejected,
  # plan without the product, invalid body). Giving up means warning once and dropping it: repeating a 401 does not fix it
  # and would waste the app's network.
  #
  # The queue gathers items and sends them together, on whichever comes first: 1 s, 500 items or 1 MB. Without a connection,
  # it keeps items up to the limit (10 MB on the server) and tries again in 1 s, 2 s, 4 s… up to 5 min. When full, it drops
  # the lowest priority first (`debug`, then `info`), and errors are the last to go. Each queue sends from its own thread,
  # which does not keep the process alive: in Ruby, the process ends when the main thread ends. The errors' queue sends
  # several requests at once: Fita answers an error only once it is stored, about a second later, and each error is a request
  # of its own. One at a time, a burst would still be in the queue when the process ends.
  module Transport
    MAX_BACKOFF = 5 * 60.0
    GZIP_FROM = 1024

    SendResult = Struct.new(:ok, :retry, :retry_after, :status, :code, keyword_init: true)
    SENT = SendResult.new(ok: true, retry: false, status: 0, code: "").freeze
    RETRY = SendResult.new(ok: false, retry: true, status: 0, code: "").freeze

    # What can go wrong on the network, and is not a defect in the SDK.
    NETWORK_ERRORS = [IOError, SystemCallError, SocketError, Timeout::Error, EOFError, Net::ProtocolError,
                      Zlib::Error].freeze

    # The mark on the SDK's own threads (the queue's, the flags', the cohort's). The tracing package drops any span created
    # in one of them: it is the SDK sending, even when traces turn on in the middle of a request, after the SDK has already
    # checked whether it needed to leave tracing.
    SDK_THREAD = :fita_sh_sdk

    module_function

    # Marks the current thread as the SDK's.
    def mark_sdk_thread
      Thread.current.thread_variable_set(SDK_THREAD, true)
    end

    # Is this thread the SDK's?
    def sdk_thread?
      Thread.current.thread_variable_get(SDK_THREAD) == true
    end

    # One of the SDK's threads, with the mark and without writing to the app's `$stderr` if it breaks.
    def background(name)
      thread = Thread.new do
        mark_sdk_thread
        yield
      end
      thread.name = name
      # the child of a `fork` starts its own (`ForkHook`): Puma, with `preload_app!`, warns about any other thread
      thread.thread_variable_set(:fork_safe, true)
      thread.report_on_exception = false
      thread
    end

    # The clock that never goes back, in seconds: for timeouts and intervals.
    def monotonic
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    # The headers with the key as text: only here, in the request that goes out.
    def plain(headers)
      headers.transform_values { |value| value.is_a?(Keys::Secret) ? value.reveal : value }
    end

    # The connection, with TLS verified and the timeouts, and the parsed URL.
    def open(url, timeout)
      uri = URI.parse(url)
      http = Net::HTTP.new(uri.hostname, uri.port)
      if uri.scheme == "https"
        http.use_ssl = true
        http.verify_mode = OpenSSL::SSL::VERIFY_PEER
      end
      http.open_timeout = timeout
      http.read_timeout = timeout
      http.write_timeout = timeout
      http.ssl_timeout = timeout if http.respond_to?(:ssl_timeout=)
      [http, uri]
    end

    # A request, from start to finish: the response, without following redirects. Raises the network error.
    def request(kind, url, headers, body, timeout)
      http, uri = Transport.open(url, timeout)
      request = kind.new(uri.request_uri, plain(headers))
      request.body = body if body
      http.start { |connection| connection.request(request) }
    end

    # How long the server asked to wait, in seconds (or as a date), up to 5 min. `nil` if it did not ask.
    def retry_after(header)
      return nil if header.nil? || header.empty?

      seconds = Float(header, exception: false) || seconds_until(header)
      return nil if seconds.nil? || seconds.nan? || seconds <= 0

      [seconds, MAX_BACKOFF].min
    end

    def seconds_until(http_date)
      require "time"
      Time.httpdate(http_date) - Time.now
    rescue StandardError, LoadError
      nil
    end

    # The code of the error Fita answered with, for the warning.
    def refusal_code(status, body)
      code = JSON.parse(body.to_s[0, 4096]).dig("error", "code")
      code.is_a?(String) ? code[0, 64] : "http_#{status}"
    rescue StandardError
      "http_#{status}"
    end

    # A `POST`, with a timeout and gzip from 1 KB up. Never raises.
    def http_send(url, headers, body, timeout = 10.0)
      payload = body.b
      send_headers = { "content-type" => "application/json" }.merge(headers)
      if payload.bytesize >= GZIP_FROM
        begin
          payload = Zlib.gzip(payload)
          send_headers["content-encoding"] = "gzip"
        rescue StandardError
          payload = body.b
        end
      end
      response = request(Net::HTTP::Post, url, send_headers, payload, timeout)
      status = response.code.to_i
      return SENT if status >= 200 && status < 300

      if [301, 302, 303, 307, 308].include?(status)
        # repeating does not change the destination: warn and drop, like a 4xx
        return SendResult.new(ok: false, retry: false, status: status, code: "redirect")
      end
      if status == 408 || status == 429 || (status >= 500 && status != 501)
        return SendResult.new(ok: false, retry: true, retry_after: retry_after(response["retry-after"]),
                              status: status, code: "")
      end

      SendResult.new(ok: false, retry: false, status: status, code: refusal_code(status, response.body))
    rescue StandardError
      RETRY
    end

    # A `GET` without following redirects: `[status, etag, body]`. Raises the network error, so the caller can decide how
    # long to wait.
    def http_get(url, headers, timeout = 10.0)
      response = request(Net::HTTP::Get, url, headers, nil, timeout)
      status = response.code.to_i
      body = status >= 200 && status < 300 ? response.body.to_s : ""
      [status, response["etag"], body]
    end

    # A `POST` with a response, for the cohort question: `[status, body]`.
    def http_post_json(url, headers, body, timeout = 10.0)
      response = request(Net::HTTP::Post, url, headers, body.b, timeout)
      status = response.code.to_i
      [status, status >= 200 && status < 300 ? response.body.to_s[0, 1024 * 1024] : ""]
    end

    Item = Struct.new(:data, :priority)

    # A send queue: logs, errors, events or spans, each with its own.
    class Lane
      attr_reader :name

      # `at_once` is how many requests go together; after a failure, a single one goes, to find out whether Fita is back.
      def initialize(name:, max_items:, max_bytes:, max_buffer:, interval:, send:, on_refused:, on_dropped: nil, at_once: 1)
        @name = name
        @max_items = max_items
        @max_bytes = max_bytes
        @max_buffer = max_buffer
        @interval = interval
        @send = send
        @on_refused = on_refused
        @on_dropped = on_dropped
        @at_once = at_once
        reset
      end

      # In the child of a `fork`: the thread did not come along, and what was queued belongs to the parent.
      def after_fork
        closed = @closed
        reset
        @closed = closed
      end

      def size
        @items.size
      end

      # What is in the queue, for the tests.
      def items
        @mutex.synchronize { @items.dup }
      end

      # One more item, already in JSON. `priority`: 0 debug, 1 info, 2 warning, 3 error.
      def push(data, priority)
        dropped = 0
        @mutex.synchronize do
          return if @closed

          @items << Item.new(data, priority)
          @bytes += data.bytesize
          dropped = shed if @bytes > @max_buffer
          now = Transport.monotonic
          due = @due
          if @items.size >= @max_items || @bytes >= @max_bytes
            # already due, it stays: the thread was woken for it
            @due = [due, now].compact.min
          elsif due.nil?
            @due = now + @interval
          end
          ensure_thread
          # Only when there is something for a thread to do: one that already waits for this moment would wake up at every
          # item, only to go back to waiting.
          @cond.broadcast if @due != due || @parked.positive?
        end
        @on_dropped&.call(dropped) if dropped.positive?
      end

      # Sends what there is and waits up to `timeout` seconds. `true` if the queue emptied.
      def flush(timeout)
        wait(request_flush, Transport.monotonic + timeout)
      end

      # Asks for the send now, without waiting. `false` if there is no thread to send it (one cannot be created while the
      # process is ending), and whoever waits has to send it themselves.
      def request_flush
        @mutex.synchronize do
          return true if empty?

          @wake_at = 0.0
          @due = Transport.monotonic
          started = ensure_thread
          @cond.broadcast
          started
        end
      end

      # Waits for the queue to empty until `deadline` (on the monotonic clock).
      def wait(threaded, deadline)
        return drain_here(deadline) unless threaded

        @mutex.synchronize do
          until empty?
            left = deadline - Transport.monotonic
            return false if left <= 0

            @cond.wait(@mutex, left)
          end
          true
        end
      end

      # Accepts nothing more; what is already in the queue can still go out with a `flush`.
      def close
        @mutex.synchronize do
          @closed = true
          @cond.broadcast
        end
      end

      private

      def reset
        @mutex = Thread::Mutex.new
        @cond = Thread::ConditionVariable.new
        @items = []
        @bytes = 0
        # the items on their way, and how many requests carry them
        @flying = {}.compare_by_identity
        @requests = 0
        # how many failures there were: what was already on its way with one that failed does not count again
        @failures = 0
        @closed = false
        @backoff = 0.0
        @wake_at = 0.0
        @due = nil
        @threads = []
        # how many of them wait for an item, or for a request to end
        @parked = 0
      end

      # Nothing waiting and nothing on its way.
      def empty? = @items.empty? && @requests.zero?

      # How many items wait to go.
      def waiting = @items.size - @flying.size

      # How many requests may go together now.
      def limit = @backoff.positive? ? 1 : @at_once

      # Full: the lowest priority goes first, from oldest to newest, until the queue is at 90% of the limit.
      def shed
        target = @max_buffer * 0.9
        dropped = 0
        4.times do |priority|
          break if @bytes <= target

          @items = @items.reject do |item|
            next false unless @bytes > target && item.priority == priority

            @bytes -= item.data.bytesize
            @flying.delete(item)
            dropped += 1
            true
          end
        end
        dropped
      end

      # Threads for what waits, up to the limit; the ones already waiting for work count.
      def ensure_thread
        @threads.select!(&:alive?)
        wanted = [limit - @requests, waiting].min - (@threads.size - @requests)
        wanted = 1 if @threads.empty?
        wanted.times { @threads << Transport.background("fita-#{@name}") { run } }
        true
      rescue ThreadError
        # the process is ending: whoever asked for the flush sends it themselves
        !@threads.empty?
      end

      # The next batch, marked as on its way.
      def take
        batch = []
        size = 0
        @items.each do |item|
          next if @flying.key?(item)
          break if batch.size >= @max_items
          break if !batch.empty? && size + item.data.bytesize > @max_bytes

          batch << item
          size += item.data.bytesize
        end
        batch.each { |item| @flying[item] = true }
        @requests += 1
        [batch, @failures]
      end

      def run
        loop do
          batch, failures = @mutex.synchronize { next_batch }
          return if batch.nil?

          deliver(batch, failures)
        end
      ensure
        @mutex.synchronize do
          @threads.delete(Thread.current)
          @cond.broadcast
        end
      end

      # Waits (with the lock) for the time of the next batch. `nil` when this thread is no longer needed.
      def next_batch
        loop do
          if waiting.zero?
            @due = nil if @items.empty?
            @cond.broadcast
            return leave if @closed || extra?

            park
          elsif @requests >= limit
            return leave if extra?

            park
          else
            delay = [@due || Transport.monotonic, @wake_at].max - Transport.monotonic
            return take if delay <= 0

            @cond.wait(@mutex, delay)
          end
        end
      end

      def park
        @parked += 1
        @cond.wait(@mutex, 30.0)
      ensure
        @parked -= 1
      end

      # One thread stays, for the next item; the others only live through a burst.
      def extra? = @threads.size > 1

      # Off the list at once, with the lock: an item that arrives must not count on this thread.
      def leave
        @threads.delete(Thread.current)
        nil
      end

      # Sends a batch and brings the queue up to date. `false` when it should be tried again later.
      def deliver(batch, failures)
        result = nil
        begin
          result = @send.call(batch.map(&:data))
        rescue StandardError
          nil
        ensure
          # even when the thread is killed halfway: the queue would wait for this request forever
          refused = @mutex.synchronize { settle(batch, failures, result || RETRY) }
        end
        begin
          @on_refused.call(*refused) if refused
        rescue StandardError
          nil
        end
        !result.nil? && (result.ok || !result.retry)
      end

      # The queue after the answer (with the lock). Returns what Fita refused, `[status, code]`.
      def settle(batch, failures, result)
        @requests -= 1
        batch.each { |item| @flying.delete(item) }
        now = Transport.monotonic
        if !result.ok && result.retry
          if failures == @failures
            @failures += 1
            @backoff = [MAX_BACKOFF, @backoff.positive? ? @backoff * 2 : 1.0].min
            @wake_at = now + (result.retry_after || @backoff)
          elsif result.retry_after
            @wake_at = [@wake_at, now + result.retry_after].max
          end
          @due = now
          @cond.broadcast
          return nil
        end
        if failures == @failures
          @backoff = 0.0
          @wake_at = 0.0
        end
        # by identity: two items may have the same text
        sent = {}.compare_by_identity
        batch.each { |item| sent[item] = true }
        @items = @items.reject do |item|
          next false unless sent.key?(item)

          @bytes -= item.data.bytesize
          true
        end
        # the rest goes out now, without waiting for the interval
        @due = @items.empty? ? nil : now
        ensure_thread if waiting.positive?
        @cond.broadcast
        result.ok ? nil : [result.status, result.code]
      end

      # Sends on the caller's thread, until it empties or the deadline passes (the end of the process).
      def drain_here(deadline)
        while Transport.monotonic < deadline
          batch = nil
          failures = nil
          @mutex.synchronize do
            return true if empty?

            if waiting.zero? || @requests >= limit
              @cond.wait(@mutex, [0.0, deadline - Transport.monotonic].max)
              next
            end
            batch, failures = take
          end
          next if batch.nil?
          return false unless deliver(batch, failures)
        end
        @mutex.synchronize { empty? }
      end
    end
  end
end
