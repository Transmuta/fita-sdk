defmodule FitaSh.LoggerHandlerTest do
  @moduledoc "What the app and OTP write through the `Logger`, with each shape of message."
  use FitaSh.Case, async: false

  alias FitaSh.LoggerHandler

  setup %{fake: fake} do
    start(fake, env: "staging", capture_crashes: true)
    :ok
  end

  defp log(level, msg, meta \\ %{}),
    do: assert(LoggerHandler.log(%{level: level, msg: msg, meta: meta}, %{}) == :ok)

  defp logs(fake) do
    assert FitaSh.flush(2000)
    items(FakeFita.requests(fake, "/v1/logs"))
  end

  test "Erlang's eight levels become Fita's four", %{fake: fake} do
    levels = [
      emergency: "error",
      alert: "error",
      critical: "error",
      error: "error",
      warning: "warn",
      notice: "info",
      info: "info",
      debug: "debug"
    ]

    for {level, _expected} <- levels, do: log(level, {:string, Atom.to_string(level)})
    logs = logs(fake)
    for log <- logs, do: assert(log["level"] == levels[String.to_existing_atom(log["message"])])
    assert length(logs) == 8
  end

  test "what is the SDK's own and OTP's progress don't come back", %{fake: fake} do
    log(:error, {:string, "x"}, %{domain: [:fita_sh]})
    log(:error, {:string, "x"}, %{domain: [:otp, :sasl]})
    log(:error, {:string, "x"}, %{fita_sh: true})
    FitaSh.Guard.run(:test, nil, fn -> log(:error, {:string, "x"}) end)
    assert logs(fake) == []
  end

  test "a throw nobody caught is an error and a log, built again without the arguments", %{
    fake: fake
  } do
    stack = [{MyApp, :login, [%{senha: "s3cret"}], [file: ~c"my_app.ex", line: 7]}]
    log(:error, {:string, "text with s3cret"}, %{crash_reason: {{:nocatch, {:balance, 0}}, stack}})

    assert [%{"message" => message}] = logs(fake)
    assert message =~ "** (throw) {:balance, 0}"
    assert message =~ "my_app.ex:7: MyApp.login/1"
    [request] = FakeFita.requests(fake, "/api/1/envelope/")
    assert [%{"value" => value}] = envelope_event(request)["exception"]["values"]
    assert value =~ "{:balance, 0}"
    refute request.body <> message =~ "s3cret"
  end

  test "a report Elixir translates is translated from the redacted copy; without a translation, it is written",
       %{
         fake: fake
       } do
    log(
      :error,
      {:report, %{elixir_translation: "with s3cret", label: :nothing, report: %{senha: "s3cret"}}}
    )

    log(:error, {:report, [elixir_translation: "with s3cret", senha: "s3cret", id: 7]})
    log(:info, {:report, %{label: :x, a: 1}}, %{report_cb: fn r -> {~c"a=~p", [r.a]} end})
    log(:info, {:report, %{label: :x, a: 2}}, %{report_cb: fn r, _opts -> "a=#{r.a}" end})

    assert [translated, list, "a=1", "a=2"] = Enum.map(logs(fake), & &1["message"])
    assert translated =~ ~s(senha: "[redacted]")
    assert list =~ "id: 7"
    refute translated <> list =~ "s3cret"
  end

  test "a message of another shape is written, redacted", %{fake: fake} do
    log(:info, {:other, %{senha: "s3cret", id: 7}})
    assert [%{"message" => message}] = logs(fake)
    assert message =~ "id: 7"
    refute message =~ "s3cret"
  end
end
