# frozen_string_literal: true

# The end-to-end test scenario (e2e/README.md), as a customer's app would run: the gems installed by Bundler,
# the app's OpenTelemetry with Fita's processor, and a real HTTP server receiving the request. Everything comes
# from the environment: FITA_KEY, FITA_HOST, FITA_SERVICE, FITA_RELEASE (the code of this run) and
# FITA_SAMPLE_RATE.
require "json"
require "logger"
require "net/http"
require "socket"
require "stringio"
require "fita/tracing"
require "opentelemetry/instrumentation/net/http"

RUN = ENV.fetch("FITA_RELEASE", "")
PROBLEMS = [] # rubocop:disable Style/MutableConstant -- `expect` appends to it

def expect(what, got, want)
  PROBLEMS << "#{what}: got #{got.inspect}, expected #{want.inspect}" unless got == want
end

# the app's log, the way an app configures it
LOG = Logger.new($stderr, progname: "scenario", level: Logger::INFO)

# the app's OpenTelemetry, with Fita as one more processor, the Net::HTTP instrumentation the app would already
# use, and Fita's sampling; spans that start before init wait for it
OpenTelemetry::SDK.configure do |c|
  c.service_name = "scenario"
  c.add_span_processor(Fita::Tracing.processor)
  c.use "OpenTelemetry::Instrumentation::Net::HTTP"
end
OpenTelemetry.tracer_provider.sampler = Fita::Tracing::Sampler.new
# a name that looks like a credential's and is not one: the app lets it through (contract/redact.json, version 2)
Fita.init(redact: { allow: ["token_count"] })

expect("flag before the rules", Fita.flag("new-checkout", false), false)
expect("ready", Fita.ready(5), true)

class DatabaseTimeout < StandardError; end
class GatewayDown < StandardError; end

def charge
  raise DatabaseTimeout, "database timeout"
rescue DatabaseTimeout
  raise GatewayDown, "gateway down #{RUN}"
end

def write_logs
  Fita.info("charging order", { order: 88_231, password: "must-not-leak", cpf: "529.982.247-25", prompt_tokens: 812,
                                hasPassword: true, token_count: 3, reset_token: 482_913 })
  LOG.info("order 88231 confirmed")
  # a structured logger's line: its own message, level and fields (contract/log-lines.json)
  LOG.info(JSON.generate({ message: "payment queued", severity: "warning", gateway: "pix" }))
end

def measure
  # two calls become a single point, with the sum
  2.times { Fita.metric("orders.paid", 1, { gateway: "pix", password: "must-not-leak" }, type: :counter) }
  Fita.metric("queue.emails", 7)
  Fita.metric("charge.duration", 0.2, type: :histogram, unit: "s")
end

# the user's work happens inside a request that the app itself receives
APP = lambda do |env|
  # the health probe, failing: even with an error, the routine does not become a trace (contract/routine.json)
  if env["PATH_INFO"] == "/healthz"
    Fita.info("health probed")
    return [503, { "content-type" => "text/plain" }, [""]]
  end
  # the request without an error: with a fraction of 0, it does not become a trace
  if env["PATH_INFO"] == "/v1/stock"
    Fita.info("stock checked")
    return [200, { "content-type" => "text/plain" }, [""]]
  end

  Fita.with_user("u_4932") do
    expect("new-checkout", Fita.flag("new-checkout", false), true)
    expect("internal-limit", Fita.flag("internal-limit", false), true)
    Fita.identify("u_4932", email: "ana@example.com", company: "Shop X")
    Fita.track("purchased", { revenue: 129.9, order: 88_231 })
    write_logs
    # a span without an error inside the request with an error: it has to arrive with it, at a fraction of 0
    Fita.span("check stock") { nil }
    begin
      charge
    rescue GatewayDown => e
      ident = Fita.capture_error(e, { order: 88_231 })
      expect("error id", ident.to_s.match?(/\A[0-9a-f]{32}\z/), true)
    end
    measure
  end
  [502, { "content-type" => "text/plain" }, [""]]
end

# A small HTTP/1.1 server, which serves one connection and hands the request to a Rack app: what Puma or WEBrick
# would do, with only the standard library.
def serve_one(server, app)
  socket = server.accept
  method, target, protocol = socket.gets("\r\n").to_s.split
  path, query = target.to_s.split("?", 2)
  env = { "REQUEST_METHOD" => method, "PATH_INFO" => path, "QUERY_STRING" => query.to_s, "SCRIPT_NAME" => "",
          "SERVER_NAME" => "127.0.0.1", "SERVER_PORT" => server.addr[1].to_s, "SERVER_PROTOCOL" => protocol,
          "REMOTE_ADDR" => socket.peeraddr[3], "rack.url_scheme" => "http", "rack.input" => StringIO.new }
  while (line = socket.gets("\r\n")) && line != "\r\n"
    name, value = line.split(":", 2)
    env["HTTP_#{name.strip.upcase.tr("-", "_")}"] = value.to_s.strip
  end
  status, headers, body = app.call(env)
  chunks = []
  body.each { |chunk| chunks << chunk }
  text = chunks.join
  head = "HTTP/1.1 #{status} Response\r\n"
  headers.each { |k, v| head << "#{k}: #{v}\r\n" }
  head << "content-length: #{text.bytesize}\r\nconnection: close\r\n\r\n"
  socket.write(head, text)
  body.close if body.respond_to?(:close)
ensure
  socket&.close
end

server = TCPServer.new("127.0.0.1", 0)
port = server.addr[1]
thread = Thread.new { 3.times { serve_one(server, Fita::Rack.new(APP)) } }
# no proxy: the call goes to the machine itself
response = Net::HTTP.new("127.0.0.1", port, nil).start { |http| http.get("/v1/checkout?token=must-not-leak") }
expect("the request answered", response.code.to_i, 502)
probe = Net::HTTP.new("127.0.0.1", port, nil).start { |http| http.get("/healthz") }
expect("the health probe answered", probe.code.to_i, 503)
quiet = Net::HTTP.new("127.0.0.1", port, nil).start { |http| http.get("/v1/stock") }
expect("the request without an error answered", quiet.code.to_i, 200)
thread.join
server.close

expect("close", Fita.close(10), true)

unless PROBLEMS.empty?
  warn "the scenario failed:\n#{PROBLEMS.map { |p| "  #{p}\n" }.join}"
  exit 2
end
