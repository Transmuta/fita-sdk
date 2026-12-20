# frozen_string_literal: true

require "json"
require "socket"
require "zlib"

# A fake ingest server, on the machine itself: keeps what arrives and answers like Fita.
class FakeIngest
  # rubocop:disable-next Lint/StructNewOverride -- `method` is HTTP's
  Received = Struct.new(:method, :path, :query, :headers, :body, keyword_init: true) do
    def json
      JSON.parse(body)
    end
  end

  REASONS = { 200 => "OK", 202 => "Accepted", 304 => "Not Modified" }.freeze

  attr_reader :url
  # `cohort`: the flags Fita decides, for the cohort question (`POST /v1/flags`)
  attr_accessor :rules, :cohort, :etag, :status, :headers, :delay

  def initialize
    @received = []
    @rules = []
    @cohort = {}
    @etag = '"v1"'
    @status = {}
    @headers = {}
    @delay = 0.0
    @lock = Thread::Mutex.new
  end

  def start
    @server = TCPServer.new("127.0.0.1", 0)
    @url = "http://127.0.0.1:#{@server.addr[1]}"
    @thread = Thread.new do
      loop do
        socket = @server.accept
        Thread.new(socket) { |s| handle(s) }
      end
    rescue IOError, SystemCallError
      nil
    end
    @thread.report_on_exception = false
    self
  end

  def close
    @server&.close
    @thread&.join(1)
  end

  def at(path)
    @lock.synchronize { @received.select { |r| r.path == path } }
  end

  def wait_for(path, count = 1, timeout = 5.0)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      found = at(path)
      return found if found.size >= count

      sleep 0.01
    end
    raise Minitest::Assertion, "expected #{count} at #{path}, got #{at(path).size}"
  end

  # The items of all the JSON lists that arrived at `path`.
  def items(path)
    at(path).flat_map(&:json)
  end

  # The event of each envelope that arrived.
  def events
    at("/api/1/envelope/").map { |r| JSON.parse(r.body.split("\n")[2]) }
  end

  # The spans that arrived at `/v1/traces`, without the OTLP nesting.
  def spans
    resources = at("/v1/traces").flat_map { |r| r.json["resourceSpans"] }
    resources.flat_map { |r| r["scopeSpans"] }.flat_map { |s| s["spans"] }
  end

  private

  def handle(socket)
    request_line = socket.gets("\r\n") or return
    method, target, = request_line.split
    headers = {}
    while (line = socket.gets("\r\n")) && line != "\r\n"
      name, value = line.split(":", 2)
      headers[name.strip.downcase] = value.to_s.strip
    end
    length = headers["content-length"].to_i
    raw = length.positive? ? socket.read(length) : +""
    raw = Zlib.gunzip(raw) if headers["content-encoding"] == "gzip"
    path, query = target.split("?", 2)
    @lock.synchronize do
      @received << Received.new(method: method, path: path, query: query.to_s, headers: headers,
                                body: raw.force_encoding(Encoding::UTF_8))
    end
    sleep @delay if @delay.positive?
    respond(socket, path, headers)
  rescue IOError, SystemCallError
    nil
  ensure
    socket.close
  end

  def respond(socket, path, headers)
    forced = @status[path]
    if forced
      extra = @headers.fetch(path, {})
      return write(socket, forced, JSON.generate({ error: { code: "forced", message: "test" } }), extra)
    end
    if path == "/v1/flags/rules"
      return write(socket, 304, "", {}) if headers["if-none-match"] == @etag

      write(socket, 200, JSON.generate({ flags: @rules }), { "etag" => @etag })
    elsif path == "/v1/flags"
      write(socket, 200, JSON.generate({ flags: @cohort }), {})
    elsif path.start_with?("/api/")
      write(socket, 200, '{"id":"x"}', {})
    else
      write(socket, 202, '{"accepted":1}', {})
    end
  end

  def write(socket, status, body, extra)
    head = "HTTP/1.1 #{status} #{REASONS.fetch(status, "Status")}\r\n"
    head << "content-type: application/json\r\n" unless status == 304
    extra.each { |k, v| head << "#{k}: #{v}\r\n" }
    head << "content-length: #{body.bytesize}\r\nconnection: close\r\n\r\n"
    socket.write(head, body)
  end
end
