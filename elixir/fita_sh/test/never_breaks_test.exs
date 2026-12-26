defmodule FitaSh.NeverBreaksTest do
  @moduledoc """
  What the app passes can break when read: no public call raises, and what can't be read disappears alone,
  without taking the rest of the log, the error or the event with it.
  """
  use FitaSh.Case, async: false

  require Logger

  alias FitaSh.BadTerms

  defp logs(fake) do
    assert FitaSh.flush(2000)
    items(FakeFita.requests(fake, "/v1/logs"))
  end

  test "no public function raises with an unreadable term in any argument", %{
    fake: fake
  } do
    start(fake)

    for bad <- BadTerms.all() do
      for fields <- [bad, %{field: bad}, %{bad => 1}, [{:field, bad}], [bad]] do
        assert FitaSh.info("x", fields) == :ok
        assert FitaSh.identify("u1", fields) == :ok
        assert FitaSh.track("x", fields) == :ok
        assert FitaSh.metric("x", 1, fields) == :ok
        assert is_binary(FitaSh.capture_error(%RuntimeError{message: "x"}, fields))
      end

      assert FitaSh.info(bad) == :ok
      assert FitaSh.identify(bad) == :ok
      assert FitaSh.track(bad) == :ok
      assert FitaSh.metric(bad, bad, bad, bad) == :ok
      assert is_binary(FitaSh.capture_error(bad))
      assert is_binary(FitaSh.capture_error(bad, bad, bad))
      assert FitaSh.flag(bad, true) == true
      assert FitaSh.variant(bad, "a") == "a"
      assert FitaSh.with_user(bad, fn -> :ran end) == :ran
      assert FitaSh.with_user("u1", bad) == nil
      assert FitaSh.with_user(bad, bad, fn -> :ran end) == :ran
      assert FitaSh.with_user("u1", %{properties: bad, email: bad}, fn -> :ran end) == :ran
      assert FitaSh.with_user("u1", bad, bad) == nil
      assert FitaSh.with_fields(bad, fn -> FitaSh.info("x") end) == :ok
      assert FitaSh.with_fields(%{bad => bad}, fn -> FitaSh.info("x") end) == :ok
      assert FitaSh.with_fields(bad, bad) == nil
      assert FitaSh.span(bad, bad, fn -> :ran end) == :ran
      assert FitaSh.span(bad, bad) == nil
      assert FitaSh.heartbeat(bad, bad, bad) == :ok
      assert FitaSh.with_heartbeat(bad, fn -> bad end) === bad
      assert FitaSh.with_heartbeat(bad, bad) == nil
      assert is_binary(FitaSh.to_html_json(bad))
      assert FitaSh.info("x", %RuntimeError{message: bad}) == :ok
      assert FitaSh.ready(bad) == false
      assert FitaSh.flush(bad) == false
      assert FitaSh.init(bad) == :ok
      assert FitaSh.close(bad) == false
    end
  end

  test "a timeout that isn't a number doesn't raise", %{fake: fake} do
    start(fake)

    for timeout <- [:infinity, nil, "2000"] do
      assert FitaSh.flush(timeout) == false
      assert FitaSh.ready(timeout) == false
      assert FitaSh.close(timeout) == false
    end

    # the SDK is still on, and the real close still works
    assert FitaSh.close(1000) == true
  end

  test "an unreadable value hides only its own field, and not the log", %{fake: fake} do
    start(fake)
    for bad <- BadTerms.all(), do: FitaSh.info("order", %{field: bad, order: 7})

    logs = logs(fake)
    assert length(logs) == 4

    for log <- logs,
        do: assert(%{"message" => "order", "order" => 7, "field" => "[unreadable]"} = log)
  end

  test "an unreadable field name doesn't take the log with it either", %{fake: fake} do
    start(fake)
    for bad <- BadTerms.all(), do: FitaSh.info("order", %{bad => 1, order: 7})
    logs = logs(fake)
    assert length(logs) == 4
    for log <- logs, do: assert(%{"message" => "order", "order" => 7} = log)
  end

  test "an unreadable message: the log goes out, with its fields", %{fake: fake} do
    start(fake)
    for bad <- BadTerms.all(), do: FitaSh.info(bad, %{order: 7})
    logs = logs(fake)
    assert length(logs) == 4
    for log <- logs, do: assert(%{"order" => 7, "message" => message} = log) && is_binary(message)
  end

  # straight to the handler: with a term like these, the test's own console would break too
  test "through the Logger, too: the metadata, the report, the format and the text of whoever writes the report",
       %{fake: fake} do
    start(fake)

    log =
      &FitaSh.LoggerHandler.log(%{level: :info, msg: &1, meta: Map.merge(%{order: 7}, &2)}, %{})

    for bad <- BadTerms.all() do
      assert log.({:string, "through the logger"}, %{field: bad}) == :ok
      assert log.({:report, %{event: "report", field: bad}}, %{}) == :ok
      assert log.({~c"format ~ts", [bad]}, %{}) == :ok
      assert log.({:report, %{label: :x}}, %{report_cb: fn _ -> to_string(bad) end}) == :ok
      assert log.({:report, %{label: :x}}, %{report_cb: fn _, _ -> to_string(bad) end}) == :ok
      assert log.({:string, "crashed"}, %{crash_reason: {bad, []}}) == :ok
    end

    logs = logs(fake)
    assert length(logs) == 24
    assert Enum.all?(logs, &(&1["order"] == 7))
    assert Enum.count(logs, &(&1["message"] == "through the logger")) == 4
    assert Enum.count(logs, &(&1["event"] == "report")) == 4
    assert Enum.count(logs, &(&1["message"] == "%{label: :x}")) == 8
  end

  test "an exception with an unreadable message still becomes an error, with its type", %{
    fake: fake
  } do
    start(fake)
    error = %BadTerms.BadError{code: 7}
    assert is_binary(FitaSh.capture_error(error, %{order: 7, cause: error}))
    assert FitaSh.flush(2000)
    assert [request] = FakeFita.requests(fake, "/api/1/envelope/")
    event = envelope_event(request)

    assert [%{"type" => "FitaSh.BadTerms.BadError", "value" => value}] =
             event["exception"]["values"]

    assert is_binary(value)
    assert %{"order" => 7, "cause" => %{"type" => "FitaSh.BadTerms.BadError"}} = event["extra"]
  end

  test "a message that isn't a text goes out without the value of the sensitive field", %{
    fake: fake
  } do
    start(fake)
    FitaSh.info(%{senha: "s3cret-1", order: 7})
    FitaSh.info(order: 8, token: "tok-2")
    text = JSON.encode!(logs(fake))
    assert text =~ "order: 7" and text =~ "order: 8"
    refute text =~ "s3cret-1"
    refute text =~ "tok-2"
  end

  test "a secret too deep or in an improper list doesn't go out in a text either", %{fake: fake} do
    start(fake)
    deep = Enum.reduce(1..20, %{senha: "s3cret-1"}, fn _, inside -> %{inside: inside} end)
    FitaSh.info(deep)
    FitaSh.info([{:senha, "s3cret-2"} | :tail])
    FitaSh.info("field", %{improper: [{:senha, "s3cret-3"} | :tail]})
    assert [%{"message" => deep}, %{"message" => improper}, %{"improper" => field}] = logs(fake)
    assert deep =~ "[…]"
    assert improper == field and improper =~ "[redacted]"
    refute deep <> improper =~ "s3cret"
  end
end
