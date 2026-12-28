defmodule FitaSh.ReportTest do
  @moduledoc """
  A message built from a term (the `Logger`'s report, the GenServer that went down, the `MatchError`) doesn't
  carry the value of a field with a sensitive name; and the error goes out only once, whichever way it comes.
  """
  use FitaSh.Case, async: false

  require Logger

  defmodule Vault do
    use GenServer
    def init(state), do: {:ok, state}
    def handle_call({:login, _credentials}, _from, _state), do: raise("the vault broke")
  end

  defp logs(fake) do
    assert FitaSh.flush(2000)
    items(FakeFita.requests(fake, "/v1/logs"))
  end

  defp errors(fake), do: Enum.map(FakeFita.requests(fake, "/api/1/envelope/"), &envelope_event/1)

  test "the Logger's report goes out without the value of the sensitive field, in the text and in the fields",
       %{
         fake: fake
       } do
    start(fake)
    Logger.info(%{event: "login", senha: "s3cret-1", user: 7})
    Logger.info(event: "login", token: "tok-2")
    :logger.error(~c"state ~p", [%{password: "pw-3", ok: true}])

    [map, list, format] = logs(fake)
    text = JSON.encode!([map, list, format])
    refute text =~ "s3cret-1"
    refute text =~ "tok-2"
    refute text =~ "pw-3"

    assert map["message"] =~ ~s(senha: "[redacted]")
    assert %{"event" => "login", "user" => 7, "senha" => "[redacted]"} = map
    assert list["message"] =~ ~s(token: "[redacted]")
    assert format["message"] =~ ~s(password => <<"[redacted]">>)
  end

  test "a GenServer that goes down: the last message and the state go out without the secret, and the error once",
       %{
         fake: fake
       } do
    start(fake, capture_crashes: true)
    level = :logger.get_primary_config().level
    :logger.update_primary_config(%{level: :debug})

    try do
      {:ok, pid} = GenServer.start(Vault, %{api_key: "apikey-4", name: "vault"})
      ref = Process.monitor(pid)
      catch_exit(GenServer.call(pid, {:login, %{senha: "s3cret-5", cpf: "529.982.247-25"}}))
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1000
      FakeFita.wait(fake, "/api/1/envelope/")
    after
      :logger.update_primary_config(%{level: level})
    end

    text = JSON.encode!(logs(fake)) <> JSON.encode!(errors(fake))
    assert text =~ "the vault broke"

    # when Elixir writes the last message and the state (the translated report), they go with the sensitive field
    # hidden; when only the text of the crash arrives, it is built again without them
    if text =~ "Last message" do
      assert text =~ ~s(senha: \\"[redacted]\\")
      assert text =~ ~s(api_key: \\"[redacted]\\")
    end

    refute text =~ "apikey-4"
    refute text =~ "s3cret-5"
    refute text =~ "529.982.247-25"
    assert [%{"exception" => %{"values" => [%{"value" => "the vault broke"}]}}] = errors(fake)
  end

  test "the MatchError message doesn't carry the value of the sensitive field", %{fake: fake} do
    start(fake)

    secret = Enum.random([%{senha: "s3cret-6", id: 1}])

    try do
      {:ok, _} = secret
    rescue
      e -> FitaSh.capture_error(e, %{}, stacktrace: __STACKTRACE__)
    end

    [event] = errors(FakeFita.wait(fake, "/api/1/envelope/") && fake)
    [value] = event["exception"]["values"]
    assert value["type"] == "MatchError"
    assert value["value"] =~ ~s(senha: "[redacted]")
    refute JSON.encode!(event) =~ "s3cret-6"
  end

  test "capture_error and then the reraise: the error goes out only once", %{fake: fake} do
    start(fake)

    {:ok, pid} =
      Task.start(fn ->
        try do
          raise ArgumentError, "only once"
        rescue
          e ->
            FitaSh.capture_error(e, %{order: 1}, stacktrace: __STACKTRACE__)
            reraise e, __STACKTRACE__
        end
      end)

    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1000
    FakeFita.wait(fake, "/api/1/envelope/")
    assert FitaSh.flush(2000)
    Process.sleep(200)
    assert [%{"extra" => %{"order" => 1}}] = errors(fake)
  end

  test "two calls to capture_error are two errors", %{fake: fake} do
    start(fake)
    error = %RuntimeError{message: "again"}
    a = FitaSh.capture_error(error)
    b = FitaSh.capture_error(error)
    assert a != b
    FakeFita.wait(fake, "/api/1/envelope/", 2)
    assert length(errors(fake)) == 2
  end

  test "a crash logged in another process, without a user (Cowboy), doesn't repeat the error sent",
       %{
         fake: fake
       } do
    start(fake, capture_crashes: true)
    error = %RuntimeError{message: "in the request"}
    stack = [{__MODULE__, :request, 0, [file: ~c"x.ex", line: 1]}]
    me = self()

    spawn(fn ->
      FitaSh.capture_error(error, %{}, stacktrace: stack)
      send(me, :sent)
    end)

    assert_receive :sent

    # the connection process logs the crash of the request process
    spawn(fn ->
      Logger.error("crashed", crash_reason: {error, stack})
      send(me, :wrote)
    end)

    assert_receive :wrote

    # another request, from another user, with the same error: goes out
    spawn(fn ->
      FitaSh.with_user("u9", fn -> Logger.error("crashed", crash_reason: {error, stack}) end)
      send(me, :other)
    end)

    assert_receive :other
    FakeFita.wait(fake, "/api/1/envelope/", 2)
    assert FitaSh.flush(2000)
    Process.sleep(200)
    # the errors go at the same time: which one arrives first isn't promised
    assert fake |> errors() |> Enum.map(& &1["user"]) |> Enum.sort() == [nil, %{"id" => "u9"}]
  end
end
