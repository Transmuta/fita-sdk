defmodule FitaSh.TextContractTest do
  @moduledoc """
  The text that goes out is always valid Unicode (`contract/text.json`, the file and not a copy). Elixir cuts by
  character, so it runs only the `broken` cases in bytes; the `cut` ones check that no limit splits a character.
  """
  use FitaSh.Case, async: false

  alias FitaSh.Redact

  @contract Path.expand("../../../contract/text.json", __DIR__) |> File.read!() |> JSON.decode!()
  @broken for %{"utf8" => bytes} = c <- @contract["broken"],
              do: {c["name"], :binary.list_to_bin(bytes), c["expected"]}

  test "the file has cases in bytes" do
    assert length(@broken) >= 4
  end

  for {name, text, expected} <- @broken do
    test "#{name}: in the text, in the value and in the field name" do
      text = unquote(text)
      expected = unquote(expected)
      assert Redact.redact(text, Redact.policy()) == expected
      assert Redact.redact(%{text => [text]}, Redact.policy()) == %{expected => [expected]}
    end

    test "#{name}: in everything the app chooses, without losing the good items of the batch", %{
      fake: fake
    } do
      text = unquote(text)
      expected = unquote(expected)
      start(fake, service: text, release: text, metrics: :app)
      FitaSh.info("the good one")
      FitaSh.info(text, %{text => text})
      Logger.bare_log(:info, text)
      FitaSh.track(text, %{text => text})
      FitaSh.identify(text, %{company: text})
      FitaSh.capture_error(%RuntimeError{message: text}, %{text => text})
      FitaSh.metric("good", 1)
      FitaSh.metric(text, 1, %{text => text}, unit: text)
      assert FitaSh.flush(3000)

      logs = items(FakeFita.requests(fake, "/v1/logs"))
      assert Enum.any?(logs, &(&1["message"] == "the good one" and &1["service"] == expected))

      assert [%{^expected => ^expected, "release" => ^expected}, %{"logger" => "logger"}] =
               Enum.filter(logs, &(&1["message"] == expected))

      events = items(FakeFita.requests(fake, "/v1/events"))
      assert %{"properties" => %{^expected => ^expected}} = Enum.find(events, & &1["name"])
      assert Enum.any?(events, &(&1["traits"]["company"] == expected))

      # envelope_event also checks the length, in bytes, of the event already repaired
      assert [error] = Enum.map(FakeFita.requests(fake, "/api/1/envelope/"), &envelope_event/1)
      assert [%{"value" => ^expected}] = error["exception"]["values"]
      assert error["extra"] == %{expected => expected}

      points = points(FakeFita.requests(fake, "/v1/metrics"))
      assert Enum.any?(points, &(&1.name == "good" and &1.resource["service.name"] == expected))
      assert %{labels: labels, unit: ^expected} = Enum.find(points, &(&1.name == expected))
      assert labels == %{expected => expected}
      refute Enum.any?(warnings(0), &(&1 =~ "internal error"))
    end
  end

  test "the cut falls between two characters, whatever the limit" do
    for %{"text" => text} <- @contract["cut"], max <- 0..String.length(text) do
      m = FitaSh.Metrics.new(Redact.policy(), %{label_value_length: max})
      FitaSh.Metrics.record(m, "m", 1, %{"a" => text}, [])
      assert [%{labels: [{"a", cut}]}] = FitaSh.Metrics.drain(m)
      assert String.valid?(cut) and String.starts_with?(text, cut) and String.length(cut) == max
    end

    long = String.duplicate("a", 32_767) <> "😀😀"
    cut = Redact.redact(long, Redact.policy())
    assert cut == String.duplicate("a", 32_767) <> "😀…"
  end

  test "the spans of the traces too", %{fake: fake} do
    start(fake)
    FitaSh.Bridge.send_spans(%{"scopeSpans" => [%{"spans" => [%{"name" => <<"hi", 255>>}]}]})
    assert FitaSh.flush(2000)
    assert [%{body: body}] = FakeFita.requests(fake, "/v1/traces")
    assert body =~ "hi\uFFFD"
  end
end
