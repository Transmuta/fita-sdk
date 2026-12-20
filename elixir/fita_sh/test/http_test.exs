defmodule FitaSh.HttpTest do
  @moduledoc "The sending: TLS always verified, redirects refused and the Retry-After."
  use ExUnit.Case, async: true

  alias FitaSh.{FakeFita, Http}

  test "TLS checks the server's certificate and name" do
    opts = Http.ssl_options("in-br.fita.sh")
    assert opts[:verify] == :verify_peer
    assert is_list(opts[:cacerts]) and opts[:cacerts] != []
    assert opts[:server_name_indication] == ~c"in-br.fita.sh"
    assert opts[:customize_hostname_check][:match_fun]
  end

  test "an IP address doesn't go as a name in TLS" do
    refute Keyword.has_key?(Http.ssl_options("127.0.0.1"), :server_name_indication)
    refute Keyword.has_key?(Http.ssl_options("::1"), :server_name_indication)
  end

  test "a certificate the system doesn't know is refused, and nothing is sent" do
    %{server_config: server} =
      :public_key.pkix_test_data(%{
        server_chain: %{root: [], peer: []},
        client_chain: %{root: [], peer: []}
      })

    {:ok, listen} = :ssl.listen(0, [:binary, active: false, reuseaddr: true] ++ server)
    {:ok, {_, port}} = :ssl.sockname(listen)
    me = self()

    spawn_link(fn ->
      {:ok, socket} = :ssl.transport_accept(listen)

      case :ssl.handshake(socket, 5000) do
        {:ok, tls} -> send(me, {:received, :ssl.recv(tls, 0, 1000)})
        {:error, reason} -> send(me, {:refused, reason})
      end
    end)

    assert {:retry, nil} =
             Http.post("https://localhost:#{port}/v1/logs", [], "application/json", "[]")

    assert_receive {:refused, _reason}, 5000
  end

  test "a redirect is neither followed nor retried: it is a rejection, with the code redirect" do
    fake = FakeFita.start()
    other = FakeFita.start()
    FakeFita.respond(fake, "/v1/logs", {307, [{"location", other.url <> "/v1/logs"}], ""})

    assert {:refused, 307, "redirect"} =
             Http.post(
               fake.url <> "/v1/logs",
               [{"authorization", "Bearer k"}],
               "application/json",
               "[]"
             )

    assert length(FakeFita.requests(fake)) == 1
    assert FakeFita.requests(other) == []
  end

  test "the Retry-After, in seconds or as a date, capped at 5 min" do
    assert Http.retry_after("3") == 3000
    assert Http.retry_after("100000") == 300_000
    assert Http.retry_after("0") == nil
    assert Http.retry_after(nil) == nil
    assert Http.retry_after("tomorrow") == nil

    future =
      DateTime.utc_now()
      |> DateTime.add(10)
      |> Calendar.strftime("%a, %d %b %Y %H:%M:%S GMT")

    assert Http.retry_after(future) in 8000..10_000
  end

  test "a rejection brings Fita's code, or the status" do
    fake = FakeFita.start()
    FakeFita.respond(fake, "/a", {401, [], ~s({"error":{"code":"invalid_key"}})})
    FakeFita.respond(fake, "/b", {422, [], "not json"})

    assert {:refused, 401, "invalid_key"} =
             Http.post(fake.url <> "/a", [], "application/json", "[]")

    assert {:refused, 422, "http_422"} = Http.post(fake.url <> "/b", [], "application/json", "[]")

    # a body that Elixir's JSON can't even read
    FakeFita.respond(fake, "/c", {400, [], <<255, 0>>})
    assert {:refused, 400, "http_400"} = Http.post(fake.url <> "/c", [], "application/json", "[]")
  end

  test "a body of 1 KB and up goes in gzip" do
    fake = FakeFita.start()
    body = "[" <> String.duplicate("1,", 600) <> "1]"
    assert :ok = Http.post(fake.url <> "/v1/logs", [], "application/json", body)
    [request] = FakeFita.requests(fake)
    assert request.headers["content-encoding"] == "gzip"
    assert request.body == body
  end
end
