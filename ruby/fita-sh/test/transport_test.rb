# frozen_string_literal: true

require_relative "test_helper"
require "time"

Transport = Fita::Transport

class Recorder
  attr_reader :batches, :times, :refused, :dropped

  def initialize(results = [])
    @batches = []
    @times = []
    @results = results
    @refused = []
    @dropped = []
    @lock = Thread::Mutex.new
  end

  def send_items(items)
    @lock.synchronize do
      @batches << items.dup
      @times << Transport.monotonic
      @results.shift || Transport::SENT
    end
  end

  def lane(**)
    settings = { name: "test", max_items: 3, max_bytes: 1024, max_buffer: 10_000, interval: 0.05,
                 send: method(:send_items), on_refused: ->(status, code) { @refused << [status, code] },
                 on_dropped: ->(n) { @dropped << n } }
    Transport::Lane.new(**settings, **)
  end
end

class QueueTest < Minitest::Test
  def wait_until(seconds = 2)
    deadline = Transport.monotonic + seconds
    sleep 0.01 until yield || Transport.monotonic > deadline
  end

  def test_joins_up_to_the_item_limit_and_sends_the_rest_later
    r = Recorder.new
    lane = r.lane
    5.times { |i| lane.push("\"#{i}\"", 1) }
    assert lane.flush(2)
    assert_equal [3, 2], r.batches.map(&:size)
  end

  def test_waits_the_interval_before_sending_little
    r = Recorder.new
    lane = r.lane(interval: 0.3)
    lane.push("1", 1)
    sleep 0.1
    assert_empty r.batches
    wait_until { !r.batches.empty? }
    assert_equal 1, r.batches.size
  end

  def test_what_arrives_while_it_waits_does_not_wake_the_thread
    r = Recorder.new
    lane = r.lane(max_items: 500, interval: 0.3)
    looked = 0
    lane.define_singleton_method(:waiting) do
      looked += 1 if @threads.include?(Thread.current)
      super()
    end
    200.times do |i|
      lane.push("\"#{i}\"", 1)
      # lets the thread run, if something woke it up
      sleep 0.0005
    end
    wait_until { r.batches.any? }
    assert_equal [200], r.batches.map(&:size)
    # when it starts, when the interval ends and after the batch, and never one per item
    assert_operator looked, :<, 20
  end

  def test_a_full_batch_goes_without_waiting_for_the_interval
    r = Recorder.new
    lane = r.lane(interval: 30.0)
    3.times do |i|
      lane.push("\"#{i}\"", 1)
      sleep 0.01
    end
    wait_until { r.batches.any? }
    assert_equal ["0,1,2"], r.batches.map { |batch| batch.join(",").delete("\"") }
  end

  def test_the_byte_limit_splits_the_batch
    r = Recorder.new
    lane = r.lane(max_items: 100, max_bytes: 10)
    3.times { lane.push("12345678", 1) }
    assert lane.flush(2)
    assert_equal [1, 1, 1], r.batches.map(&:size)
  end

  def test_without_connection_keeps_and_retries_with_growing_wait
    r = Recorder.new([Transport::RETRY, Transport::RETRY])
    lane = r.lane(interval: 0.0)
    lane.push("1", 1)
    wait_until(5) { r.batches.size >= 3 }
    assert_equal 3, r.batches.size
    first, second = r.times.each_cons(2).map { |a, b| b - a }
    assert_operator first, :>=, 0.9
    assert_operator second, :>=, 1.9
  end

  def test_respects_retry_after
    r = Recorder.new([Transport::SendResult.new(ok: false, retry: true, retry_after: 0.3, status: 429, code: "")])
    lane = r.lane(interval: 0.0)
    lane.push("1", 1)
    wait_until { r.batches.size >= 2 }
    assert_equal 2, r.batches.size
    assert_operator r.times[1] - r.times[0], :<, 0.9
    assert_operator r.times[1] - r.times[0], :>=, 0.25
  end

  def test_flush_retries_right_away_instead_of_waiting_the_backoff
    r = Recorder.new([Transport::RETRY])
    lane = r.lane(interval: 0.0)
    lane.push("1", 1)
    wait_until { r.batches.size >= 1 }
    started = Transport.monotonic
    assert lane.flush(2)
    assert_operator Transport.monotonic - started, :<, 0.9
  end

  def test_a_refusal_warns_and_drops_without_repeating
    r = Recorder.new([Transport::SendResult.new(ok: false, retry: false, status: 403, code: "plan")])
    lane = r.lane
    lane.push("1", 1)
    assert lane.flush(2)
    sleep 0.1
    assert_equal 1, r.batches.size
    assert_equal [[403, "plan"]], r.refused
  end

  def test_full_drops_the_lowest_priority_first_and_the_error_stays
    r = Recorder.new
    lane = r.lane(max_buffer: 100, max_items: 1000, max_bytes: 100_000, interval: 60)
    4.times { lane.push("d" * 20, 0) }
    2.times { lane.push("i" * 20, 1) }
    lane.push("e" * 20, 3)
    kept = lane.items.map { |item| item.data[0] }
    # cuts down to 90% of the limit, and only debug left: the info and the error stayed
    assert_equal %w[d d i i e], kept
    assert_equal 2, r.dropped.sum
    assert_operator lane.items.sum { |item| item.data.bytesize }, :<=, 100
  end

  def test_flush_gives_up_on_time_without_hanging
    lane = Recorder.new.lane(send: lambda { |_items|
      sleep 1
      Transport::SENT
    })
    lane.push("1", 1)
    started = Transport.monotonic
    refute lane.flush(0.2)
    assert_operator Transport.monotonic - started, :<, 0.6
  end

  def test_after_closing_it_takes_nothing_more
    lane = Recorder.new.lane
    lane.close
    lane.push("1", 1)
    assert_equal 0, lane.size
    assert lane.flush(0.1)
  end

  def test_without_a_thread_the_flush_sends_by_itself
    # no thread can be created while the process is ending: whoever waits sends by themselves
    r = Recorder.new
    lane = r.lane(interval: 60)
    lane.push("1", 1)
    lane.instance_variable_get(:@threads).first.kill.join
    lane.define_singleton_method(:ensure_thread) { false }
    assert lane.wait(lane.request_flush, Transport.monotonic + 2)
    assert_equal ["1"], r.batches.last
  end

  def test_without_a_thread_the_flush_respects_the_deadline_and_does_not_insist
    r = Recorder.new([Transport::RETRY] * 5)
    lane = r.lane(interval: 60)
    lane.define_singleton_method(:ensure_thread) { false }
    lane.push("1", 1)
    # Fita did not answer: at the end of the process there is no time to wait for the retry
    refute lane.wait(lane.request_flush, Transport.monotonic + 2)
    assert_equal 1, r.batches.size
    # the deadline has already passed: it does not even try
    refute lane.wait(lane.request_flush, Transport.monotonic - 1)
    assert_equal 1, r.batches.size
    assert_equal 1, lane.size
  end

  def test_a_send_that_breaks_is_retried_and_a_warning_that_breaks_does_not_stop_the_queue
    tries = 0
    lane = Recorder.new.lane(
      send: lambda { |_items|
        tries += 1
        raise "defect in the send" if tries == 1

        Transport::SendResult.new(ok: false, retry: false, status: 400, code: "x")
      },
      on_refused: ->(*) { raise "defect in the warning" }
    )
    lane.push("1", 1)
    assert lane.flush(3)
    lane.push("2", 1)
    assert lane.flush(3)
    assert_operator tries, :>=, 3
  end

  # What a lane sends together: each call says it began, and waits for the answer the test gives.
  class Together
    attr_reader :most, :total, :lane

    def initialize(lane_options = {}, &answer)
      @lock = Thread::Mutex.new
      @now = @most = @total = 0
      @answer = answer || ->(_n) { Transport::SENT }
      @lane = Recorder.new.lane(interval: 0.0, max_items: 1, at_once: 5, send: method(:send_one), **lane_options)
    end

    def send_one(_items)
      number = @lock.synchronize do
        @now += 1
        @most = [@most, @now].max
        @total += 1
      end
      sleep 0.05
      @answer.call(number)
    ensure
      @lock.synchronize { @now -= 1 }
    end

    def threads = @lane.instance_variable_get(:@threads)
    def backoff = @lane.instance_variable_get(:@backoff)
  end

  def test_a_lane_of_several_requests_sends_up_to_its_limit_together
    r = Together.new
    20.times { |i| r.lane.push(i.to_s, 1) }
    assert r.lane.flush(3)
    assert_equal [5, 20, 0], [r.most, r.total, r.lane.size]
    wait_until { r.threads.size <= 1 }
    assert_operator r.threads.size, :<=, 1, "the threads of the burst stay behind"
  end

  def test_the_failures_of_requests_that_went_together_count_once_and_one_goes_to_see_if_it_is_back
    r = Together.new { |n| n <= 5 ? Transport::RETRY : Transport::SENT }
    10.times { |i| r.lane.push(i.to_s, 1) }
    wait_until { r.total == 5 && r.backoff.positive? }
    sleep 0.1
    assert_equal [5, 1.0], [r.total, r.backoff]
    wait_until(3) { r.total == 6 }
    assert_equal 6, r.total, "only one goes while Fita has not answered"
    assert r.lane.flush(3)
    assert_equal 15, r.total
  end

  def test_a_thread_killed_halfway_leaves_its_item_for_the_next
    calls = 0
    r = Together.new { (calls += 1) == 1 ? Thread.current.kill : Transport::SENT }
    r.lane.push("1", 1)
    wait_until { calls == 1 }
    assert r.lane.flush(3)
    assert_equal [2, 0], [calls, r.lane.size]
  end

  def test_two_items_with_the_same_text_both_go
    r = Recorder.new
    lane = r.lane(max_items: 1)
    2.times { lane.push("same", 1) }
    assert lane.flush(2)
    assert_equal [["same"], ["same"]], r.batches
  end

  def test_the_thread_does_not_report_on_the_app_stderr
    lane = Recorder.new.lane
    lane.push("1", 1)
    thread = lane.instance_variable_get(:@threads).first
    assert_equal "fita-test", thread.name
    refute thread.report_on_exception
    assert thread.thread_variable_get(:fork_safe), "Puma warns about the thread at every start"
    # the mark the tracing package uses to drop the span of the SDK's own request
    sleep 0.01 until thread.thread_variable_get(:fita_sh_sdk) || !thread.alive?
    assert thread.thread_variable_get(:fita_sh_sdk)
  end
end

class SendTest < Minitest::Test
  def setup
    @ingest = FakeIngest.new.start
  end

  def teardown
    @ingest.close
  end

  def test_202_is_success_and_the_big_body_goes_in_gzip
    assert_equal Transport::SENT, Transport.http_send("#{@ingest.url}/v1/logs", { "x-a" => "1" }, "[1]")
    big = "[#{Array.new(200, '"abcdefgh"').join(",")}]"
    assert_equal Transport::SENT, Transport.http_send("#{@ingest.url}/v1/logs", {}, big)
    small, large = @ingest.at("/v1/logs")
    refute small.headers.key?("content-encoding")
    assert_equal "1", small.headers["x-a"]
    assert_equal "gzip", large.headers["content-encoding"]
    assert_equal big, large.body
  end

  def test_redirect_is_refused
    @ingest.status["/v1/logs"] = 302
    @ingest.headers["/v1/logs"] = { "location" => "#{@ingest.url}/other" }
    result = Transport.http_send("#{@ingest.url}/v1/logs", {}, "[]")
    # a rejection, not a network failure: repeating does not change the destination
    assert_equal Transport::SendResult.new(ok: false, retry: false, status: 302, code: "redirect"), result
    assert_empty @ingest.at("/other")
  end

  def test_429_and_503_retry_with_retry_after
    @ingest.status["/v1/logs"] = 429
    @ingest.headers["/v1/logs"] = { "retry-after" => "7" }
    result = Transport.http_send("#{@ingest.url}/v1/logs", {}, "[]")
    assert result.retry
    assert_in_delta 7.0, result.retry_after
    @ingest.status["/v1/logs"] = 503
    @ingest.headers["/v1/logs"] = { "retry-after" => "100000" }
    assert_in_delta 300.0, Transport.http_send("#{@ingest.url}/v1/logs", {}, "[]").retry_after
  end

  def test_retry_after_is_a_number_or_a_date_and_anything_else_is_ignored
    assert_in_delta 60.0, Transport.retry_after((Time.now + 60).httpdate), 2
    assert_in_delta 1.5, Transport.retry_after("1.5")
    [nil, "", "0", "-3", "NaN", "tomorrow", (Time.now - 60).httpdate].each do |header|
      assert_nil Transport.retry_after(header), header.inspect
    end
  end

  def test_each_status_is_sent_retried_or_dropped
    { 200 => :sent, 400 => :dropped, 404 => :dropped, 408 => :retried, 413 => :dropped, 429 => :retried,
      500 => :retried, 501 => :dropped, 502 => :retried, 307 => :dropped }.each do |status, expected|
      @ingest.status["/v1/logs"] = status
      result = Transport.http_send("#{@ingest.url}/v1/logs", {}, "[]")
      got = if result.ok then :sent
            elsif result.retry then :retried
            else :dropped
            end
      assert_equal expected, got, status.to_s
    end
  end

  def test_a_refusal_without_fita_s_body_gives_the_status
    ["<html>", "{}", '{"error":"x"}', '{"error":{"code":7}}', nil].each do |body|
      assert_equal "http_400", Transport.refusal_code(400, body), body.inspect
    end
  end

  def test_the_4xx_brings_the_refusal_code
    @ingest.status["/v1/logs"] = 403
    assert_equal Transport::SendResult.new(ok: false, retry: false, status: 403, code: "forced"),
                 Transport.http_send("#{@ingest.url}/v1/logs", {}, "[]")
  end

  def test_network_down_retries
    url = @ingest.url
    @ingest.close
    assert_equal Transport::RETRY, Transport.http_send("#{url}/v1/logs", {}, "[]", 1)
  end

  def test_https_verifies_the_certificate
    http, = Transport.open("https://in-br.fita.sh/v1/logs", 1)
    assert http.use_ssl?
    assert_equal OpenSSL::SSL::VERIFY_PEER, http.verify_mode
  end
end
