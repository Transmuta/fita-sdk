# frozen_string_literal: true

require_relative "test_helper"
require_relative "metrics_points"
require "logger"
require "net/http"

# Whose the work is: the user, the fields and the steps follow the request through its threads and fibers, and never reach
# another request, not even through a thread that is reused.
class ContextTest < ClientTest
  def env(path = "/orders/7", extra = {})
    { "REQUEST_METHOD" => "GET", "PATH_INFO" => path, "SCRIPT_NAME" => "", "action_dispatch.route_uri_pattern" => "/orders/:id(.:format)" }.merge(extra)
  end

  def serve(client, env = self.env, body: ["ok"], &block)
    app = lambda do |e|
      block&.call(e)
      [200, {}, body]
    end
    Fita::Rack.new(app, client: client).call(env)
  end

  def by_message = @ingest.items("/v1/logs").to_h { |l| [l["message"], l] }

  def steps(event) = event.dig("breadcrumbs", "values").to_a.map { |s| s["message"] || s["data"].values_at("method", "url", "status_code") }

  # ----- steps -----

  def test_the_error_carries_the_steps_of_its_own_request_only
    c = start
    serve(c) { c.info("other request") }
    c.info("outside")
    serve(c) do
      c.info("charging", card: "4111111111111111")
      c.warn("slow")
      c.capture_error(RuntimeError.new("down"))
    end
    c.capture_error(RuntimeError.new("nobody's"))
    c.flush(3)
    down, nobody = @ingest.events.sort_by { |e| e["exception"]["values"].last["value"] }
    assert_equal %w[charging slow], steps(down)
    assert_equal %w[info warning], down["breadcrumbs"]["values"].map { |s| s["level"] }
    assert_nil nobody["breadcrumbs"]
  end

  def test_an_outgoing_call_is_a_step_with_a_clean_address
    other = FakeIngest.new.start
    c = start
    serve(c) do
      uri = URI("#{other.url}/reset/eyJhbGciOiJIUzI1NiJ9abcdef0123456789?token=secret")
      Net::HTTP.get_response(uri)
      c.capture_error(RuntimeError.new("x"))
    end
    c.flush(3)
    method, url, status = steps(@ingest.events.first).first
    assert_equal ["GET", 202], [method, status]
    assert url.start_with?(other.url), url
    refute_match(/secret|eyJ/, url)
  ensure
    other.close
  end

  def test_full_paths_keeps_the_path_and_never_the_query
    other = FakeIngest.new.start
    c = start(breadcrumbs: { full_paths: true })
    serve(c) do
      Net::HTTP.get_response(URI("#{other.url}/files/0123456789abcdef0123456789abcdef?sig=1"))
      c.capture_error(RuntimeError.new("x"))
    end
    c.flush(3)
    assert_equal "#{other.url}/files/0123456789abcdef0123456789abcdef", steps(@ingest.events.first).first[1]
  ensure
    other.close
  end

  def test_a_call_that_does_not_answer_is_a_step_without_a_status
    c = start
    closed = TCPServer.new("127.0.0.1", 0)
    port = closed.addr[1]
    drop = Thread.new { closed.accept.close }
    serve(c) do
      assert_raises(EOFError, SystemCallError) { Net::HTTP.start("127.0.0.1", port, max_retries: 0) { |h| h.get("/x") } }
      c.capture_error(RuntimeError.new("x"))
    end
    c.flush(3)
    assert_equal [["GET", "http://127.0.0.1:#{port}/x", nil]], steps(@ingest.events.first)
  ensure
    closed.close
    drop.join
  end

  def test_breadcrumbs_false_sends_none
    c = start(breadcrumbs: false)
    serve(c) do
      c.info("a")
      c.capture_error(RuntimeError.new("x"))
    end
    c.flush(3)
    assert_nil @ingest.events.first["breadcrumbs"]
  end

  def test_a_log_the_burst_cap_dropped_is_still_a_step
    c = start(burst: { max: 1, period: 60 })
    serve(c) do
      c.info("first")
      c.info("second")
      c.capture_error(RuntimeError.new("x"))
    end
    c.flush(3)
    assert_equal %w[first second], steps(@ingest.events.first)
    messages = @ingest.items("/v1/logs").map { |l| l.values_at("message", "fita.dropped") }
    assert_equal ["first", nil], messages.first
    assert_equal 1, messages.last[1]
    assert_equal 2, messages.size
  end

  # ----- the request on the error and on the event -----

  def test_a_framework_error_has_the_route_and_never_the_address
    c = start
    app = ->(_env) { raise KeyError, "no order" }
    assert_raises(KeyError) { Fita::Rack.new(app, client: c).call(env("/orders/7", "QUERY_STRING" => "cpf=1")) }
    c.flush(3)
    event, = @ingest.events
    assert_equal({ "method" => "GET", "url" => "/orders/:id" }, event["request"])
    refute_includes JSON.generate(event), "/orders/7"
  end

  def test_without_a_route_the_address_does_not_go
    c = start
    app = ->(_env) { raise KeyError, "x" }
    assert_raises(KeyError) { Fita::Rack.new(app, client: c).call({ "REQUEST_METHOD" => "GET", "PATH_INFO" => "/u/ana@example.com" }) }
    c.flush(3)
    assert_equal({ "method" => "GET" }, @ingest.events.first["request"])
  end

  def test_the_event_of_a_request_has_its_route_as_the_page
    c = start
    serve(c) { c.track("order_paid") }
    c.flush(3)
    assert_equal "/orders/:id", @ingest.items("/v1/events").first["path"]
  end

  def test_the_device_of_the_request_decides_the_flag
    c = start
    agent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"
    seen = nil
    serve(c, env("/", "HTTP_USER_AGENT" => agent)) { seen = c.with_user("u1") { c.__send__(:flag_context, c.instance_variable_get(:@scopes).now) } }
    assert_equal Fita::Device.of(agent), seen["device"]
    refute_nil seen["device"]
  end

  # ----- threads and fibers -----

  def test_threads_and_fibers_of_the_block_carry_the_user_the_fields_and_the_steps
    c = start
    serve(c) do
      c.with_user("u1") do
        c.with_fields(order: 7) do
          Thread.new { c.info("thread") }.join
          Fiber.new { c.info("fiber") }.resume
          Enumerator.new { |y| y << c.info("enumerator") }.next
          c.capture_error(RuntimeError.new("x"))
        end
      end
    end
    c.flush(3)
    assert_equal [["u1", 7]], by_message.values.map { |l| l.values_at("user_id", "order") }.uniq
    assert_equal %w[thread fiber enumerator], steps(@ingest.events.first)
  end

  def test_a_worker_born_in_a_request_does_not_keep_its_user
    c = start
    tasks = Thread::Queue.new
    worker = nil
    serve(c) do
      c.with_user("u1") do
        c.with_fields(order: 7) do
          worker = Thread.new { while (task = tasks.pop) do task.call end }
          done = Thread::Queue.new
          tasks << -> { done << c.info("during") }
          done.pop
        end
      end
    end
    tasks << -> { c.info("after") }
    tasks << -> { serve(c) { c.info("another request") } }
    tasks.close
    worker.join
    c.flush(3)
    assert_equal ["u1", 7], by_message["during"].values_at("user_id", "order")
    ["after", "another request"].each { |m| assert_equal [nil, nil], by_message[m].values_at("user_id", "order"), m }
  end

  def test_a_request_served_while_another_one_is_open_on_the_parent_thread_is_nobody_s
    c = start
    c.with_user("boot") do
      Thread.new { serve(c) { c.info("served") } }.join
    end
    c.flush(3)
    assert_nil by_message.fetch("served")["user_id"]
  end

  def test_the_thread_the_block_gives_back_keeps_the_user_until_it_ends
    c = start
    go = Thread::Queue.new
    kept = c.with_user("u1") { Thread.new { go.pop && c.info("returned") } }
    lost = nil
    c.with_user("u1") do
      lost = Thread.new { go.pop && c.info("left alone") }
      nil
    end
    2.times { go << true }
    [kept, lost].each(&:join)
    c.flush(3)
    assert_equal ["u1", nil], [by_message["returned"]["user_id"], by_message["left alone"]["user_id"]]
  end

  def test_fifty_requests_at_once_never_mix
    c = start
    Array.new(50) do |i|
      Thread.new do
        serve(c) do
          c.with_user("u#{i}") do
            c.with_fields(order: i) do
              c.info("start #{i}")
              sleep(rand * 0.02)
              Thread.new { c.capture_error(RuntimeError.new("e#{i}")) }.join
            end
          end
        end
      end
    end.each(&:join)
    c.flush(5)
    assert_equal 50, @ingest.events.size
    @ingest.events.each do |event|
      i = event["exception"]["values"].last["value"].delete_prefix("e").to_i
      assert_equal ["u#{i}", i, ["start #{i}"]], [event["user"]["id"], event["extra"]["order"], steps(event)]
    end
  end

  # ----- the response that is still going out -----

  def test_the_context_lasts_until_the_body_ends
    c = start
    orders = Thread::Queue.new
    answers = Thread::Queue.new
    worker = nil
    _, _, body = serve(c, body: [].each) do
      worker = Thread.new { while (name = orders.pop) do answers << c.track(name) end }
    end
    ask = lambda do |name|
      orders << name
      answers.pop
    end
    ask.call("streaming")
    body.close
    ask.call("finished")
    orders.close
    worker.join
    c.flush(3)
    assert_equal({ "streaming" => "/orders/:id", "finished" => nil },
                 @ingest.items("/v1/events").to_h { |e| e.values_at("name", "path") })
  end

  # ----- the function -----

  def test_the_lambda_handler_sends_before_it_returns_and_raises_the_app_s_error
    c = start
    handler = Fita::Lambda.wrap_handler(client: c) do |event:, context:|
      c.info("invoked #{context}")
      raise IOError, "down" if event["fail"]

      { "ok" => true }
    end
    assert_equal({ "ok" => true }, handler.call(event: {}, context: 1))
    assert_equal 1, @ingest.items("/v1/logs").size
    assert_raises(IOError) { handler.call(event: { "fail" => true }, context: 2) }
    event, = @ingest.events
    assert_equal({ "type" => "aws-lambda", "handled" => false }, event["exception"]["values"].last["mechanism"])
    assert_equal ["invoked 2"], steps(event)
  end

  def test_the_lambda_handler_takes_an_object_and_refuses_nothing
    c = start
    assert_equal 3, Fita::Lambda.wrap_handler(->(a, b) { a + b }, client: c).call(1, 2)
    assert_raises(ArgumentError) { Fita::Lambda.wrap_handler(client: c) }
  end

  # ----- routine -----

  def test_the_probe_the_scrape_and_the_static_files_do_not_count_in_the_metrics
    c = start(ignore_paths: ["/internal"])
    %w[/healthz /metrics /assets/app-1a2b3c4d.js /internal/x /orders/7].each { |path| serve(c, env(path)) }
    c.flush(3)
    assert_equal 1, MetricsPoints.durations(@ingest).sum(&:last)
  end
end
