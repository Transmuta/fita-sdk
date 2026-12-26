# frozen_string_literal: true

require_relative "test_helper"

# The options that came with the rest of the SDKs, and their environment variables.
class MoreOptionsTest < ClientTest
  def config = @client.instance_variable_get(:@config)

  def test_without_a_release_it_warns_except_in_development
    start(release: nil)
    assert_includes warnings, "no release: set FITA_RELEASE"
    @client.close(0.1)
    @stderr.truncate(0)
    start(release: nil, env: "development")
    refute_includes warnings, "no release"
  end

  def test_the_flags_interval_stays_from_a_second_to_an_hour
    [[0.2, 1.0, true], [9999, 3600.0, true], [60, 60.0, false], ["60", 30.0, true], [Float::NAN, 30.0, true]].each do |given, used, warned|
      @stderr = StringIO.new
      start(flags_interval: given)
      assert_equal used, config.flags_interval
      assert_equal warned, warnings.include?("flags_interval")
      @client.close(0.1)
    end
  end

  def test_each_wrong_value_has_its_own_warning
    start(burst: { max: -1, period: 1 }, ignore_errors: "TypeError", breadcrumbs: "yes", keep_properties: "plan",
          ignore_paths: [7], trace_propagation_targets: 7, before_send: "x", buffer_bytes: "big")
    %w[burst ignore_errors breadcrumbs keep_properties ignore_paths trace_propagation_targets before_send buffer_bytes].each do |name|
      assert_match(/\[fita\] .*#{name}/, warnings)
    end
    assert config.breadcrumbs
    @client.info("still on")
    @client.flush(3)
    assert_equal 1, @ingest.items("/v1/logs").size
  end

  def test_the_environment_wins_over_the_code_and_the_paths_add_up
    ENV["FITA_IGNORE_PATHS"] = "/status, /ready-too"
    ENV["FITA_IGNORE_STATIC_ASSETS"] = "false"
    ENV["FITA_TRACE_PROPAGATION_TARGETS"] = "api.example.com"
    start(ignore_paths: ["/internal"], ignore_static_assets: true, trace_propagation_targets: ["other.example.com"])
    routine = config.routine
    %w[/status /ready-too /internal /healthz].each { |path| assert routine.ignored?("GET", path), path }
    refute routine.ignored?("GET", "/assets/app.js")
    assert_equal ["api.example.com"], config.propagation_targets
  end

  def test_trace_routine_keeps_everything
    ENV["FITA_TRACE_ROUTINE"] = "true"
    start(ignore_paths: ["/internal"])
    %w[/healthz /internal].each { |path| refute config.routine.ignored?("GET", path), path }
  end

  def test_the_traceparent_goes_nowhere_by_default
    start
    refute Fita::Bridge.sink.target?("https://api.example.com/x")
    assert_empty config.propagation_targets
  end

  def test_burst_false_has_no_cap
    start(burst: false, log_level: "info")
    300.times { |i| @client.info("line #{i}") }
    @client.flush(3)
    assert_equal 300, @ingest.items("/v1/logs").size
  end

  def test_the_warnings_and_errors_get_the_rest_of_the_burst
    start(burst: { max: 10, period: 60 })
    20.times { @client.info("noise") }
    3.times { @client.error("matters") }
    @client.flush(3)
    seen = @ingest.items("/v1/logs").map { |l| l["message"] }.tally
    assert_equal 3, seen["matters"]
    assert_operator seen["noise"], :<=, 10
  end
end
