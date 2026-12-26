defmodule FitaSh.BridgeTest do
  @moduledoc "The link with the tracing package, with a fake package in its place."
  use FitaSh.Case, async: false

  defmodule FakeTracing do
    @behaviour FitaSh.Bridge
    def current, do: {String.duplicate("a", 32), String.duplicate("b", 16)}
    def on_flag(name, variant), do: send(target(), {:on_flag, name, variant})
    def on_user(id), do: send(target(), {:on_user, id})
    def on_error(error, _stack), do: send(target(), {:on_error, error})
    def start_span(name, attributes), do: send(target(), {:start_span, name, attributes})
    def end_span(open, failure), do: send(target(), {:end_span, open, failure})
    def flush(_timeout), do: send(target(), :flush)
    defp target, do: :persistent_term.get({__MODULE__, :target})
  end

  defmodule BrokenTracing do
    @behaviour FitaSh.Bridge
    def current, do: raise("broken")
    def on_flag(_, _), do: raise("broken")
    def on_user(_), do: exit(:broken)
    def on_error(_, _), do: throw(:broken)
    def start_span(_, _), do: raise("broken")
    def end_span(_, _), do: exit(:broken)
    def flush(_), do: raise("broken")
  end

  setup do
    on_exit(fn -> FitaSh.Bridge.register(nil) end)
    :ok
  end

  @rules %{
    "flags" => [
      %{
        "key" => "a",
        "on" => true,
        "fallback" => "off",
        "variants" => [%{"key" => "on"}, %{"key" => "off"}],
        "rules" => [
          %{"who" => %{"kind" => "everyone"}, "percent" => 100, "split" => %{"on" => 100}}
        ]
      }
    ]
  }

  test "log and error carry the trace; the flag, the user and the error go to the span", %{
    fake: fake
  } do
    :persistent_term.put({FakeTracing, :target}, self())
    FitaSh.Bridge.register(FakeTracing)
    FakeFita.respond(fake, "/v1/flags/rules", {200, [], JSON.encode!(@rules)})
    start(fake)
    assert FitaSh.ready(2000)

    FitaSh.with_user("u1", fn ->
      FitaSh.flag("a", false)
      FitaSh.info("inside")
      FitaSh.capture_error(%RuntimeError{message: "x"})
    end)

    assert_received {:on_user, "u1"}
    assert_received {:on_flag, "a", "on"}
    assert_received {:on_error, %RuntimeError{message: "x"}}

    assert FitaSh.flush(2000)
    assert_received :flush
    [log] = items(FakeFita.requests(fake, "/v1/logs"))
    assert log["trace_id"] == String.duplicate("a", 32)
    assert log["span_id"] == String.duplicate("b", 16)
    [envelope] = FakeFita.requests(fake, "/api/1/envelope/")
    assert envelope_event(envelope)["contexts"]["trace"]["trace_id"] == String.duplicate("a", 32)
  end

  test "the delivery point sends the redacted spans to /v1/traces", %{fake: fake, key: key} do
    start(fake)

    spans = %{
      "resource" => %{"attributes" => []},
      "scopeSpans" => [%{"spans" => [%{"name" => "x"}]}]
    }

    assert FitaSh.Bridge.clean(%{"senha" => "1", "url.query" => "token=2"}) ==
             %{"senha" => "[redacted]", "url.query" => "token=[redacted]"}

    FitaSh.Bridge.send_spans(spans)
    assert FitaSh.close(2000)
    [request] = FakeFita.requests(fake, "/v1/traces")
    assert request.headers["authorization"] == "Bearer #{key}"
    assert JSON.decode!(request.body) == %{"resourceSpans" => [spans]}
  end

  test "span opens and closes in the tracing package, with the error that ended it", %{fake: fake} do
    :persistent_term.put({FakeTracing, :target}, self())
    FitaSh.Bridge.register(FakeTracing)
    start(fake)
    assert FitaSh.span("price", %{items: 2}, fn -> :priced end) == :priced
    assert_received {:start_span, "price", %{"items" => 2} = attributes}
    assert_received {:end_span, {:start_span, "price", ^attributes}, nil}

    assert_raise RuntimeError, "x", fn -> FitaSh.span(:price, fn -> raise "x" end) end
    assert_received {:end_span, _open, {:error, %RuntimeError{message: "x"}, [_ | _]}}
    assert catch_throw(FitaSh.span("price", fn -> throw(:out) end)) == :out
    assert_received {:end_span, _open, {:throw, :out, _stack}}

    FitaSh.span(String.duplicate("n", 300), fn -> :ok end)
    assert_received {:start_span, name, %{}} when byte_size(name) == 200
  end

  test "span without the tracing package, or with a broken one, runs the function once", %{
    fake: fake
  } do
    start(fake)
    me = self()

    for module <- [nil, BrokenTracing] do
      FitaSh.Bridge.register(module)
      assert FitaSh.span("x", fn -> send(me, :ran) end) == :ran
      assert_received :ran
      refute_received :ran
      assert catch_exit(FitaSh.span("x", fn -> exit(:out) end)) == :out
    end
  end

  test "a defect in the tracing package doesn't reach the app", %{fake: fake} do
    FitaSh.Bridge.register(BrokenTracing)
    FakeFita.respond(fake, "/v1/flags/rules", {200, [], JSON.encode!(@rules)})
    start(fake)
    assert FitaSh.ready(2000)

    assert FitaSh.with_user("u1", fn ->
             assert FitaSh.flag("a", false)
             FitaSh.info("go")
             assert FitaSh.capture_error(%RuntimeError{message: "x"}) =~ ~r/^[0-9a-f]{32}$/
             :ok
           end) == :ok

    assert FitaSh.flush(2000)
    [log] = items(FakeFita.requests(fake, "/v1/logs"))
    refute Map.has_key?(log, "trace_id")
  end

  test "off, there is nobody to deliver to; in development, the trace only shows in the console", %{
    fake: fake
  } do
    assert FitaSh.Bridge.resource() == nil
    assert FitaSh.Bridge.send_spans(%{}) == :not_running
    assert FitaSh.Bridge.clean(%{"senha" => 1}) == %{"senha" => "[redacted]"}

    output =
      ExUnit.CaptureIO.capture_io(fn ->
        start(fake, env: :dev, release: "r1")
        assert FitaSh.Bridge.resource() == %{service: "test", env: "development", release: "r1"}
        assert FitaSh.Bridge.send_spans(%{}) == :ok
      end)

    assert output =~ "not sent) trace"
    assert FitaSh.flush(500)
    assert FakeFita.requests(fake, "/v1/traces") == []
  end
end
