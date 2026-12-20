# frozen_string_literal: true

# A server that turns the SDK on, adds something up and only then forks, like Puma in cluster mode with `preload_app!`:
# the children share the socket. SIGTERM goes to the children, then the parent.
require "fita"
require "socket"

Fita.client.instance_variable_set(:@metrics_interval, 0.3)
Fita.init(logger: false)
5.times { Fita.metric("from.parent", 1, type: :counter) }

APP = Fita::Rack.new(lambda do |_env|
  Fita.metric("orders", 1, type: :counter)
  [200, {}, [Process.pid.to_s]]
end)

server = TCPServer.new("127.0.0.1", 0)
children = Array.new(3) do
  fork do
    loop do
      socket = server.accept
      Thread.new(socket) do |s|
        method, path = s.gets("\r\n").to_s.split
        nil until s.gets("\r\n") == "\r\n"
        status, _, body = APP.call({ "REQUEST_METHOD" => method, "PATH_INFO" => path })
        text = body.join
        s.write("HTTP/1.1 #{status} OK\r\ncontent-length: #{text.bytesize}\r\nconnection: close\r\n\r\n#{text}")
        s.close
      end
    end
  end
end

# `Process.daemon` switches processes without going through the fork hook: the first call turns the timer back on
daemon = fork do
  Process.daemon(true, true)
  Fita.metric("after.daemon", 1)
  # the minute (0.3 s here) and the queue's second
  sleep 2
  exit!(0)
end
Process.wait(daemon)

$stdout.puts server.addr[1]
$stdout.flush
trap("TERM") do
  children.each { |pid| Process.kill("TERM", pid) }
  children.each { |pid| Process.wait(pid) }
  exit 0
end
sleep
