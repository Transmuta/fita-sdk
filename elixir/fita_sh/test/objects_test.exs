defmodule FitaSh.ObjectsTest do
  @moduledoc """
  The object the app turns into text (`inspect`), or passes in its place: the password inside doesn't go out
  through any door (the log, the `Logger`, the error, the event, the metric). The rule for the text is in the
  contract.
  """
  use FitaSh.Case, async: false

  require Logger

  @secret "s3cret-must-not-leak"

  defmodule Login do
    defstruct [:id, :senha]
  end

  defmodule LoginError do
    defexception [:senha]
    def message(error), do: "failed #{inspect(Map.from_struct(error))}"
  end

  # everything that arrived, on every route, without the password
  defp sent(fake, path) do
    assert FitaSh.close(3000)
    for request <- FakeFita.requests(fake), do: refute(request.body =~ @secret, request.path)
    assert [_ | _] = requests = FakeFita.requests(fake, path)
    requests
  end

  defp messages(fake), do: fake |> sent("/v1/logs") |> items() |> Enum.map(& &1["message"])

  test "written in the message and in a field", %{fake: fake} do
    start(fake)

    for term <- [
          %{senha: @secret, id: 7},
          [senha: @secret, id: 7],
          %Login{id: 7, senha: @secret},
          %{"senha" => @secret, "id" => 7},
          %{"body" => inspect(%{senha: @secret})}
        ],
        do: FitaSh.info("login " <> inspect(term), body: inspect(term), list: [inspect(term)])

    assert messages(fake) == [
             ~s(login %{id: 7, senha: "[redacted]"}),
             ~s(login [senha: "[redacted]", id: 7]),
             ~s(login %FitaSh.ObjectsTest.Login{id: 7, senha: "[redacted]"}),
             ~s(login %{"id" => 7, "senha" => "[redacted]"}),
             ~S(login %{"body" => "%{senha: \"[redacted]\"}"})
           ]
  end

  test "in place of the message", %{fake: fake} do
    start(fake)

    for term <- [
          %{senha: @secret},
          [senha: @secret],
          %Login{id: 7, senha: @secret},
          %{"my senha" => {@secret, 1}}
        ],
        do: FitaSh.info(term)

    assert messages(fake) == [
             ~s(%{senha: "[redacted]"}),
             ~s([senha: "[redacted]"]),
             ~s(%FitaSh.ObjectsTest.Login{id: 7, senha: "[redacted]"}),
             ~s(%{"my senha" => "[redacted]"})
           ]
  end

  test "through the Logger", %{fake: fake} do
    start(fake)
    Logger.warning("body #{inspect(%{senha: @secret})}")
    Logger.warning(%{senha: @secret})
    :logger.warning(~c"body ~p", [%{senha: @secret}])
    assert [first, _second, _third] = messages(fake)
    assert first == ~s(body %{senha: "[redacted]"})
  end

  test "as Erlang writes it" do
    for {term, expected} <- [
          {%{senha: @secret, id: 7}, ~S(#{id => 7,senha => <<"[redacted]">>})},
          {%{"senha" => "a, b] " <> @secret, "id" => 7},
           ~S(#{<<"id">> => 7,<<"senha">> => <<"[redacted]">>})}
        ] do
      text = ~c"~p" |> :io_lib.format([term]) |> IO.chardata_to_string()
      clean = FitaSh.Redact.text(text)
      assert clean == expected
      assert FitaSh.Redact.text(clean) == clean
    end
  end

  test "in an error", %{fake: fake} do
    start(fake)
    FitaSh.capture_error(%RuntimeError{message: "failed #{inspect(%Login{senha: @secret})}"})
    FitaSh.capture_error(%LoginError{senha: @secret})
    FitaSh.capture_error(%{"my senha" => @secret})
    FitaSh.capture_error("failed #{inspect(%{"senha" => @secret})}")
    assert length(sent(fake, "/api/1/envelope/")) == 4
  end

  test "in an event and in a metric", %{fake: fake} do
    start(fake)
    text = inspect(%{senha: @secret})
    FitaSh.track(text, %{body: text})
    FitaSh.metric(text, 1, %{body: text})
    sent(fake, "/v1/events")
    assert [_ | _] = FakeFita.requests(fake, "/v1/metrics")
  end

  test "the redact options decide in the text too", %{fake: fake} do
    start(fake, redact: [fields: ["badge"], allow: ["cpf"]])
    FitaSh.info(~s({"badge":"123","cpf":"456"}))
    assert messages(fake) == [~s({"badge":"[redacted]","cpf":"456"})]
  end

  # counted together, a log with 200 fields lost its own message
  test "the limit of 200 fields is for the app's fields", %{fake: fake} do
    flag = %{
      "key" => "new",
      "kind" => "toggle",
      "variants" => [%{"key" => "on", "value" => "true"}, %{"key" => "off", "value" => "false"}],
      "fallback" => "off",
      "on" => true,
      "rules" => [%{"who" => %{"kind" => "everyone"}, "percent" => 100, "split" => %{"on" => 100}}],
      "rest" => "off"
    }

    FakeFita.respond(fake, "/v1/flags/rules", {200, [], JSON.encode!(%{"flags" => [flag]})})
    start(fake, release: "v9")
    assert FitaSh.ready()
    fields = Map.new(1..250, &{"field_#{String.pad_leading("#{&1}", 3, "0")}", &1})

    FitaSh.with_user("u_1", fn ->
      FitaSh.flag("new", false)
      # a name that is the SDK's: the SDK wins, as always
      FitaSh.warn(
        "many",
        Map.merge(fields, %{"level" => "from the app", "service" => "from the app"})
      )
    end)

    assert [log] = fake |> sent("/v1/logs") |> items()
    {app, own} = Map.split_with(log, fn {name, _value} -> String.starts_with?(name, "field_") end)
    assert {"" <> _, own} = Map.pop(own, "dt")

    assert own == %{
             "message" => "many",
             "level" => "warn",
             "service" => "test",
             "env" => "production",
             "release" => "v9",
             "user_id" => "u_1",
             "flag.new" => "on"
           }

    # the first ones in name order
    assert app |> Map.values() |> Enum.sort() == Enum.to_list(1..200)
  end
end
