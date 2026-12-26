defmodule FitaSh.FakeFita do
  @moduledoc """
  A fake Fita for the tests: a minimal HTTP/1.1 server, on `:gen_tcp`, that keeps each request and answers what
  the test asks for (`respond/2`), by path.
  """

  use GenServer

  def start do
    {:ok, pid} = GenServer.start(__MODULE__, nil)
    port = GenServer.call(pid, :port)
    %{pid: pid, port: port, url: "http://127.0.0.1:#{port}"}
  end

  def stop(%{pid: pid}), do: GenServer.stop(pid)

  @doc "The requests received, in order."
  def requests(%{pid: pid}), do: GenServer.call(pid, :requests)

  @doc "The requests to a path (start of the path)."
  def requests(fake, prefix),
    do: fake |> requests() |> Enum.filter(&String.starts_with?(&1.path, prefix))

  @doc "Waits until there are `n` requests to the path, for up to 3 s."
  def wait(fake, prefix, n \\ 1, tries \\ 60) do
    found = requests(fake, prefix)

    cond do
      length(found) >= n -> found
      tries == 0 -> found
      true -> Process.sleep(50) && wait(fake, prefix, n, tries - 1)
    end
  end

  @doc "The answer of a path: `{status, headers, body}` or a function of the request."
  def respond(%{pid: pid}, prefix, response), do: GenServer.call(pid, {:respond, prefix, response})

  @impl true
  def init(nil) do
    {:ok, socket} =
      :gen_tcp.listen(0, [
        :binary,
        packet: :raw,
        active: false,
        reuseaddr: true,
        # the default (5) makes one of 20 connections at once wait a whole second
        backlog: 128,
        ip: {127, 0, 0, 1}
      ])

    {:ok, port} = :inet.port(socket)
    me = self()
    spawn_link(fn -> accept(socket, me) end)
    {:ok, %{socket: socket, port: port, requests: [], responses: []}}
  end

  @impl true
  def handle_call(:port, _from, s), do: {:reply, s.port, s}
  def handle_call(:requests, _from, s), do: {:reply, Enum.reverse(s.requests), s}

  def handle_call({:respond, prefix, response}, _from, s),
    do: {:reply, :ok, %{s | responses: [{prefix, response} | s.responses]}}

  def handle_call({:request, req}, _from, s) do
    response =
      Enum.find_value(s.responses, {200, [], ""}, fn {prefix, response} ->
        if String.starts_with?(req.path, prefix), do: response
      end)

    response = if is_function(response, 1), do: response.(req), else: response
    {:reply, response, %{s | requests: [req | s.requests]}}
  end

  defp accept(socket, server) do
    case :gen_tcp.accept(socket) do
      {:ok, client} ->
        spawn(fn -> serve(client, server) end)
        accept(socket, server)

      _closed ->
        :ok
    end
  end

  defp serve(client, server) do
    with {:ok, req} <- read(client, "") do
      # `{:after, ms, response}`: slow for this request, and not for the others
      {status, headers, body} =
        with {:after, ms, response} <- GenServer.call(server, {:request, req}) do
          Process.sleep(ms)
          response
        end

      head =
        Enum.map_join(headers, "", fn {k, v} -> "#{k}: #{v}\r\n" end)

      :gen_tcp.send(
        client,
        "HTTP/1.1 #{status} X\r\ncontent-length: #{byte_size(body)}\r\nconnection: close\r\n#{head}\r\n#{body}"
      )

      serve(client, server)
    end

    :gen_tcp.close(client)
  end

  defp read(client, buffer) do
    case String.split(buffer, "\r\n\r\n", parts: 2) do
      [head, rest] ->
        [line | header_lines] = String.split(head, "\r\n")
        [method, target, _] = String.split(line, " ")

        headers =
          Map.new(header_lines, fn h ->
            [k, v] = String.split(h, ":", parts: 2)
            {String.downcase(k), String.trim(v)}
          end)

        length = String.to_integer(Map.get(headers, "content-length", "0"))
        {:ok, body} = read_body(client, rest, length)
        body = if headers["content-encoding"] == "gzip", do: :zlib.gunzip(body), else: body
        uri = URI.parse(target)

        {:ok,
         %{
           method: method,
           path: uri.path,
           query: uri.query,
           target: target,
           headers: headers,
           body: body
         }}

      [_incomplete] ->
        case :gen_tcp.recv(client, 0, 5000) do
          {:ok, data} -> read(client, buffer <> data)
          error -> error
        end
    end
  end

  defp read_body(_client, buffer, length) when byte_size(buffer) >= length,
    do: {:ok, binary_part(buffer, 0, length)}

  defp read_body(client, buffer, length) do
    case :gen_tcp.recv(client, 0, 5000) do
      {:ok, data} -> read_body(client, buffer <> data, length)
      error -> error
    end
  end
end
