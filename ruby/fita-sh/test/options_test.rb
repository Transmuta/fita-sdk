# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"

# The init options that apply to every server language: the region, the batch, sampling, the discovered service and the log
# level.
class OptionsTest < ClientTest
  def config
    @client.instance_variable_get(:@config)
  end

  def test_the_region_comes_from_the_key_and_the_option_only_checks
    @client = Fita::Client.new(stderr: @stderr)
    @client.init(key: KEY, region: "us", env: "development", logger: false, flush_on_exit: false, capture_uncaught: false)
    assert_equal "https://in-br.fita.sh", config.host
    assert_includes warnings, "the key belongs to region br, not us: using the key's"
    @client.close(0)

    @stderr.truncate(0)
    @client = Fita::Client.new(stderr: @stderr)
    @client.init(key: KEY, region: "br", env: "development", logger: false, flush_on_exit: false, capture_uncaught: false)
    assert_empty warnings
    @client.close(0)

    @client = Fita::Client.new(stderr: @stderr)
    @client.init(key: KEY, region: "mars", env: "development", logger: false, flush_on_exit: false, capture_uncaught: false)
    assert_includes warnings, "region \"mars\" does not exist"
    assert_equal "https://in-br.fita.sh", config.host
  end

  def test_fita_region_is_checked_too
    ENV["FITA_REGION"] = "de"
    start
    assert_includes warnings, "the key belongs to region br, not de"
  end

  def test_the_batch_has_the_default_as_ceiling_and_warns_out_of_range
    c = start(batch: { interval: 0.0, max_items: 9_000, max_bytes: 5 * 1024 * 1024, extra: 1 })
    logs = c.lanes["logs"]
    assert_equal 0.1, logs.instance_variable_get(:@interval)
    assert_equal 500, logs.instance_variable_get(:@max_items)
    assert_equal 1024 * 1024, logs.instance_variable_get(:@max_bytes)
    assert_includes warnings, "interval 0.0 is outside 0.1 to 60.0, using 0.1"
    assert_includes warnings, "max_items 9000 is outside 1 to 500, using 500"
    assert_includes warnings, "ignored: extra"
    # errors still go out one per request, right away
    assert_equal 1, c.lanes["errors"].instance_variable_get(:@max_items)
  end

  def test_a_smaller_batch_sends_in_smaller_pieces
    c = start(batch: { interval: 30, max_items: 2 })
    assert_empty warnings
    5.times { |i| c.info("line #{i}") }
    @ingest.wait_for("/v1/logs", 2)
    assert_equal [2, 2], @ingest.at("/v1/logs").first(2).map { |r| r.json.size }
    c.flush(2)
    assert_equal 5, @ingest.items("/v1/logs").size
  end

  def test_a_batch_that_is_not_a_hash_keeps_the_default
    c = start(batch: 3)
    assert_equal 1.0, c.lanes["logs"].instance_variable_get(:@interval)
    assert_includes warnings, "batch must be a Hash"
  end

  def test_a_value_that_does_not_serve_keeps_the_default_with_a_warning
    c = start(batch: { interval: "soon", max_items: Float::NAN }, metrics: "everything", flags_interval: -1, buffer_bytes: "10")
    logs = c.lanes["logs"]
    assert_equal [1.0, 500, 10 * 1024 * 1024],
                 %i[@interval @max_items @max_buffer].map { |name| logs.instance_variable_get(name) }
    assert_equal ["all", 1.0], [config.metrics, config.flags_interval]
    assert_includes warnings, "flags_interval goes from 1 to 3600 seconds: using 1."
    assert_includes warnings, "buffer_bytes must be a whole number of bytes"
    assert_includes warnings, "interval is not a number, using 1.0."
    assert_includes warnings, "max_items is not a number, using 500."
    assert_includes warnings, "metrics \"everything\" does not exist"
  end

  def test_sample_rate_in_init_with_the_environment_winning
    start(sample_rate: 0.25)
    assert_in_delta 0.25, Fita::Bridge.sink.sample_rate
    @client.close(0)

    ENV["FITA_SAMPLE_RATE"] = "0.5"
    start(sample_rate: 0.25)
    assert_in_delta 0.5, Fita::Bridge.sink.sample_rate
    @client.close(0)
    ENV.delete("FITA_SAMPLE_RATE")

    start
    assert_nil Fita::Bridge.sink.sample_rate
    @client.close(0)

    start(sample_rate: 7)
    assert_in_delta 1.0, Fita::Bridge.sink.sample_rate
    assert_includes warnings, "sample_rate 7.0 is outside 0 to 1; using 1.0"
    @client.close(0)

    start(sample_rate: "a lot")
    assert_in_delta 1.0, Fita::Bridge.sink.sample_rate
    assert_includes warnings, "sample_rate \"a lot\" is not a number"
  end

  def test_the_service_option_then_otel_service_name_then_the_app_then_ruby
    ENV["OTEL_SERVICE_NAME"] = "from-otel"
    start(service: nil)
    assert_equal "from-otel", config.service
    @client.close(0)

    start(service: "checkout")
    assert_equal "checkout", config.service
    @client.close(0)

    ENV["FITA_SERVICE"] = "from-env"
    start(service: "checkout")
    assert_equal "from-env", config.service
  ensure
    ENV.delete("OTEL_SERVICE_NAME")
  end

  def test_the_app_name_comes_from_its_gemspec_read_as_text
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "shop.gemspec"), <<~RUBY)
        Gem::Specification.new do |s|
          raise "the gemspec must not run"
          s.name = "shop-api"
        end
      RUBY
      Dir.chdir(dir) do
        start(service: nil)
        assert_equal "shop-api", config.service
        @client.close(0)
      end
      Dir.mkdir(File.join(dir, "empty"))
      Dir.chdir(File.join(dir, "empty")) do
        start(service: nil)
        assert_equal "ruby", config.service
      end
    end
  end

  def test_the_log_level_defaults_by_environment_and_warns_when_unknown
    start(env: "production")
    assert_equal 1, config.min_level
    @client.close(0)

    start(env: "staging")
    assert_equal 0, config.min_level
    @client.close(0)

    start(log_level: "WARNING")
    assert_equal 2, config.min_level
    assert_empty warnings
    @client.close(0)

    start(log_level: "noisy")
    assert_equal 1, config.min_level
    assert_includes warnings, "log_level \"noisy\" does not exist (debug, info, warn or error); using info."
  end

  def test_in_development_flags_answer_the_fallback_and_nothing_is_fetched
    @ingest.rules = [toggle("new", [EVERYONE])]
    c = start(env: "development")
    refute c.ready(0.3)
    assert c.flag("new", false) == false
    c.info("console only")
    c.flush(1)
    assert_includes warnings, "(development, not sent) log"
    assert_empty @ingest.at("/v1/flags/rules")
    assert_empty @ingest.at("/v1/logs")
  end
end

# A message built with the value of a field that has a sensitive name (.NET found it: "login {Senha}" went out with the
# password in the text).
class MessageScrubTest < ClientTest
  def test_the_part_of_the_message_that_came_from_a_secret_field_goes_hidden
    c = start
    password = "hunter2-secret"
    c.info("login of ana with password #{password}", senha: password, order: 7)
    c.info("card 4111 and password 1", cvv: 4111, password: 1, "nothing" => "4111")
    c.info("token", token: { value: "abc-def-ghi" })
    c.info("credential abc-def-ghi in the text", credential: { value: "abc-def-ghi" })
    c.flush(2)
    first, second, third, fourth = @ingest.items("/v1/logs")
    assert_equal "login of ana with password [redacted]", first["message"]
    assert_equal 7, first["order"]
    # a short one only when it does not touch a letter or a digit
    assert_equal "card [redacted] and password [redacted]", second["message"]
    assert_equal "4111", second["nothing"]
    assert_equal "token", third["message"]
    assert_equal "credential [redacted] in the text", fourth["message"]
  end

  def test_the_allowed_name_stays_and_a_short_value_does_not_cut_words
    c = start(redact: { allow: ["cpf"], patterns: false })
    c.info("cpf 52998224725 and password a, at home", cpf: "52998224725", senha: "a")
    c.flush(2)
    log, = @ingest.items("/v1/logs")
    assert_equal "cpf 52998224725 and password [redacted], at home", log["message"]
    assert_equal "52998224725", log["cpf"]
  end

  def test_the_logger_with_a_hash_message_also_hides_it
    require "logger"
    c = start(logger: true)
    out = StringIO.new
    logger = Logger.new(out)
    logger.info({ message: "logged in with password s3cr3t-strong", senha: "s3cr3t-strong", order: 9 })
    c.flush(2)
    log = @ingest.items("/v1/logs").find { |l| l["order"] == 9 }
    assert_equal "logged in with password [redacted]", log["message"]
    assert_equal "[redacted]", log["senha"]
  ensure
    Fita::LoggerHook.detach(@client) if @client
  end

  def test_a_name_seen_before_still_decides_by_its_value
    policy = Fita::Redact.make_policy
    2.times do
      assert policy.secret_name?("password", "x")
      refute policy.secret_name?("password", true)
      refute policy.secret_name?("prompt_tokens", 812)
      assert policy.secret_name?("prompt_tokens", "abc")
    end
    3000.times { |i| policy.secret_name?("name#{i}", "x") }
    assert_operator policy.instance_variable_get(:@known).size, :<=, Fita::Redact::Policy::MAX_KNOWN
  end
end
