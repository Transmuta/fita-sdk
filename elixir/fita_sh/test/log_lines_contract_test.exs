defmodule FitaSh.LogLinesContractTest do
  @moduledoc """
  A log line written as JSON (`contract/log-lines.json`, the file and not a copy): what the app writes through the
  `Logger` as a JSON text, alone, becomes a log with its own message, level and fields, and not a message with the
  whole JSON in it.
  """
  use FitaSh.Case, async: false

  require Logger

  @contract Path.expand("../../../contract/log-lines.json", __DIR__)
            |> File.read!()
            |> JSON.decode!()
  # what the SDK itself puts in every log, which isn't the app's field
  @own ~w(dt level message service env release logger domain mfa file line pid time application)
  @level %{"debug" => :debug, "info" => :info, "warn" => :warning, "error" => :error}

  defp sent(fake) do
    assert FitaSh.flush(3000)
    items(FakeFita.requests(fake, "/v1/logs"))
  end

  for c <- @contract["cases"] do
    test c["name"], %{fake: fake} do
      c = unquote(Macro.escape(c))
      start(fake, log_level: :debug)
      Logger.bare_log(@level[c["level"]], c["line"])
      [log] = sent(fake)
      assert log["message"] == c["expected"]["message"]
      assert log["level"] == c["expected"]["level"]
      assert Map.drop(log, @own) == (c["expected"]["fields"] || %{})
    end
  end

  test "the names of each part are the contract's" do
    names = FitaSh.LogLine.names()
    contract = @contract["names"]
    assert names.message == contract["message"]
    assert names.level == contract["level"]
    assert names.time == contract["time"]

    assert Map.new(names.levels, fn {name, level} -> {name, to_string(level)} end) ==
             contract["levels"]
  end

  test "a line over the limit stays as text, unread", %{fake: fake} do
    start(fake)
    Logger.info(JSON.encode!(%{message: "big", pad: String.duplicate("x", @contract["max_bytes"])}))
    [log] = sent(fake)
    refute log["message"] == "big"
    refute Map.has_key?(log, "pad")
  end

  test "the SDK's own fields and the Logger's metadata win over the line's", %{fake: fake} do
    start(fake, service: "web")
    Logger.info(JSON.encode!(%{message: "x", service: "other", order: 1}), order: 2)
    [log] = sent(fake)
    assert %{"message" => "x", "service" => "web", "order" => 2} = log
  end

  describe "FitaSh.LogLine" do
    alias FitaSh.LogLine

    test "the level by pino's number" do
      for {number, level} <- [
            {60, :error},
            {50, :error},
            {40, :warn},
            {30, :info},
            {20, :debug},
            {10, :debug}
          ] do
        assert {:ok, %{level: ^level}} =
                 LogLine.read(JSON.encode!(%{msg: "x", level: number}), :info)
      end
    end

    test "what isn't text stays as text" do
      assert LogLine.read(nil, :info) == :text
      assert LogLine.read(String.duplicate(" ", 200_000), :info) == :text

      assert LogLine.read(~s({"message":"x","level":true}), :warn) ==
               {:ok, %{message: "x", level: :warn, fields: %{}}}
    end
  end
end
