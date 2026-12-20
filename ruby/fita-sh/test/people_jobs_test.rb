# frozen_string_literal: true

require_relative "test_helper"

# The automatic user and the jobs, without the libraries: the path that Warden and the job adapters use (the tests against
# the real Warden, Sidekiq, GoodJob and ActiveJob are in ruby/rails and ruby/jobs).
class PeopleTest < ClientTest
  # A Rack app that says who the user is, the way Warden would (`after_set_user`).
  def app(client, &block)
    Fita::Rack.new(lambda do |env|
      block.call(env)
      [200, {}, ["ok"]]
    end, client: client)
  end

  def test_the_person_the_app_loaded_goes_in_logs_errors_and_flags_only_with_the_id
    @ingest.rules = [toggle("new", [EVERYONE])]
    c = start
    assert c.ready(3)
    rack = app(c) do |env|
      c.info("before the login")
      c.person_seen(env, "u_7")
      c.info("after the login")
      c.flag("new", false)
      c.capture_error(RuntimeError.new("crashed"))
    end
    rack.call({})
    c.flush(2)
    before, after = @ingest.items("/v1/logs")
    assert_nil before["user_id"]
    assert_equal "u_7", after["user_id"]
    event, = @ingest.events
    assert_equal({ "id" => "u_7" }, event["user"])
    assert_equal "on", event["tags"]["flag.new"]
    exposure = @ingest.items("/v1/events").find { |e| e["type"] == "exposure" }
    assert_equal "u_7", exposure["person_id"]
  end

  def test_the_person_does_not_leak_to_the_next_request_and_with_user_wins
    c = start
    rack = app(c) do |env|
      c.person_seen(env, "u_1") if env["login"]
      c.with_user("from-code") { c.info("inside with_user") }
      c.info("in the request")
    end
    rack.call({ "login" => true })
    rack.call({})
    c.info("outside")
    c.flush(2)
    got = @ingest.items("/v1/logs").map { |l| [l["message"], l["user_id"]] }
    assert_equal [["inside with_user", "from-code"], ["in the request", "u_1"], ["inside with_user", "from-code"],
                  ["in the request", nil], ["outside", nil]], got
  end

  def test_logout_takes_the_person_away_and_another_request_env_is_ignored
    c = start
    rack = app(c) do |env|
      c.person_seen(env, "u_1")
      c.person_seen({}, "other") # Warden from another request
      c.info("logged-in")
      c.person_seen(env, nil)
      c.info("logged out")
    end
    rack.call({})
    c.flush(2)
    assert_equal [%w[logged-in u_1], ["logged out", nil]], @ingest.items("/v1/logs").map { |l| [l["message"], l["user_id"]] }
  end

  def test_capture_user_false_turns_it_off
    c = start(capture_user: false)
    app(c) do |env|
      c.person_seen(env, "u_1")
      c.info("no user")
    end.call({})
    c.flush(2)
    assert_nil @ingest.items("/v1/logs").first["user_id"]
  end

  def test_the_user_object_gives_only_the_id
    user = Struct.new(:id, :email, :name).new(42, "ana@example.com", "Ana")
    assert_equal "42", Fita::People.id_of(user)
    assert_nil Fita::People.id_of(Object.new)
  end
end

class JobsTest < ClientTest
  def test_the_job_error_goes_once_with_the_job_name_and_goes_on_to_the_worker
    c = start
    error = assert_raises(IOError) do
      Fita::Jobs.run(c, name: "ChargeJob", id: "j-1", queue: "default", mechanism: "active_job") do
        c.info("in the job")
        begin
          raise IOError, "gateway down"
        rescue IOError => e
          c.capture_unhandled(e, mechanism: "rails") # the Rails executor saw it first
          raise
        end
      end
    end
    assert_equal "gateway down", error.message
    c.flush(2)
    event, = @ingest.events
    assert_equal 1, @ingest.events.size
    assert_equal({ "type" => "active_job", "handled" => false }, event["exception"]["values"].last["mechanism"])
    assert_equal "ChargeJob", event["transaction"]
    assert_equal "ChargeJob", event["tags"]["job"]
    assert_equal({ "job" => "ChargeJob", "job_id" => "j-1", "queue" => "default" }, event["extra"])
    assert_nil Fita::Jobs.current
  end

  def test_the_job_that_works_is_not_an_error_and_returns_its_value
    c = start
    assert_equal 3, Fita::Jobs.run(c, name: "AddJob", mechanism: "sidekiq") { 1 + 2 }
    c.flush(1)
    assert_empty @ingest.events
  end

  def test_capture_error_inside_a_job_carries_the_name_and_keeps_the_app_fields
    c = start
    Fita::Jobs.run(c, name: "NotifyJob", mechanism: "sidekiq") do
      c.capture_error(KeyError.new("missing key"), job: "from the app", order: 1)
    end
    c.flush(2)
    event, = @ingest.events
    assert_equal({ "type" => "generic", "handled" => true }, event["exception"]["values"].last["mechanism"])
    assert_equal "NotifyJob", event["transaction"]
    assert_equal({ "job" => "from the app", "order" => 1 }, event["extra"])
  end
end
