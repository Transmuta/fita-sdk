defmodule FitaShIntegrations.TelemetryMetricsTest do
  @moduledoc """
  The metrics the app already declares with `Telemetry.Metrics` (the `MyAppWeb.Telemetry.metrics/0` of every Phoenix
  app) go to Fita through `FitaSh.TelemetryMetrics`, with no collector in between: each kind becomes the one of
  `FitaSh.metric/4`, with the tags as labels and the time in seconds.
  """
  use FitaSh.Case, async: false

  import Telemetry.Metrics

  @duration [:shop, :checkout, :stop]
  @queue [:shop, :queue]

  defp metrics do
    [
      counter("shop.checkout.stop.count", tags: [:gateway]),
      sum("shop.checkout.stop.amount", tags: [:gateway]),
      last_value("shop.queue.depth", tags: [:queue]),
      last_value("shop.queue.lag",
        event_name: @queue,
        measurement: :wait,
        unit: {:native, :millisecond}
      ),
      summary("shop.checkout.stop.duration", unit: {:native, :millisecond}, tags: [:gateway]),
      distribution("shop.checkout.stop.size", unit: :byte, measurement: :bytes),
      counter("shop.checkout.stop.kept",
        event_name: @duration,
        keep: &(&1[:gateway] == "pix"),
        tag_values: &Map.put(&1, :gateway, String.upcase(&1.gateway)),
        tags: [:gateway]
      )
    ]
  end

  defp sent(fake) do
    assert FitaSh.flush(3000)

    for p <- points(FakeFita.requests(fake, "/v1/metrics")),
        String.starts_with?(p.name, "shop."),
        into: %{} do
      {{p.name, p.labels}, p}
    end
  end

  defp native(ms), do: System.convert_time_unit(ms, :millisecond, :native)

  test "each kind becomes the SDK's, with the tags as labels and the time in seconds", %{fake: fake} do
    start(fake, metrics: :app)
    start_supervised!({FitaSh.TelemetryMetrics, metrics: metrics()})

    for {gateway, ms} <- [{"pix", 200}, {"pix", 400}, {"card", 100}],
        do:
          :telemetry.execute(@duration, %{duration: native(ms), amount: 10, bytes: 2048}, %{
            gateway: gateway
          })

    :telemetry.execute(@queue, %{depth: 7, wait: native(1500)}, %{queue: "emails"})
    :telemetry.execute(@queue, %{depth: 3, wait: native(500)}, %{queue: "emails"})

    points = sent(fake)
    pix = %{"gateway" => "pix"}

    assert %{kind: "sum", data: %{"asDouble" => 2}} = points[{"shop.checkout.stop.count", pix}]
    assert %{kind: "sum", data: %{"asDouble" => 20}} = points[{"shop.checkout.stop.amount", pix}]

    assert %{kind: "gauge", data: %{"asDouble" => 3}} =
             points[{"shop.queue.depth", %{"queue" => "emails"}}]

    assert %{kind: "gauge", unit: "s", data: %{"asDouble" => 0.5}} = points[{"shop.queue.lag", %{}}]

    assert %{kind: "histogram", unit: "s", data: %{"count" => 2} = data} =
             points[{"shop.checkout.stop.duration", pix}]

    assert_in_delta data["sum"], 0.6, 0.0001

    assert %{kind: "histogram", unit: "By", data: %{"count" => 3}} =
             points[{"shop.checkout.stop.size", %{}}]

    # keep and tag_values, as the app wrote them
    assert %{data: %{"asDouble" => 2}} = points[{"shop.checkout.stop.kept", %{"gateway" => "PIX"}}]
    refute Map.has_key?(points, {"shop.checkout.stop.kept", %{"gateway" => "CARD"}})
  end

  test "an event without the measurement, or a measurement that breaks, is left out; the app carries on",
       %{fake: fake} do
    start(fake, metrics: :app)

    start_supervised!(
      {FitaSh.TelemetryMetrics,
       metrics: [
         last_value("shop.queue.depth"),
         last_value("shop.queue.broken", event_name: @queue, measurement: fn _ -> raise "boom" end)
       ]}
    )

    :telemetry.execute(@queue, %{other: 1}, %{})
    :telemetry.execute(@queue, %{depth: 4}, %{})
    assert %{kind: "gauge", data: %{"asDouble" => 4}} = sent(fake)[{"shop.queue.depth", %{}}]
    refute Enum.any?(Map.keys(sent(fake)), &match?({"shop.queue.broken", _}, &1))
  end

  test "the other units, keep with the measurements, and definitions that aren't metrics", %{
    fake: fake
  } do
    start(fake, metrics: :app)

    start_supervised!(
      {FitaSh.TelemetryMetrics,
       metrics: [
         last_value("shop.queue.size", event_name: @queue, measurement: :kb, unit: :kilobyte),
         last_value("shop.queue.waiting", event_name: @queue, measurement: :n, unit: :job),
         last_value("shop.queue.wait",
           event_name: @queue,
           measurement: fn m, meta -> m.us + meta.extra end,
           unit: :microsecond
         ),
         counter("shop.queue.big", event_name: @queue, keep: fn _meta, m -> m.n > 5 end),
         :not_a_metric
       ]}
    )

    :telemetry.execute(@queue, %{kb: 2, n: 3, us: 1500}, %{extra: 500})
    points = sent(fake)
    assert %{unit: "By", data: %{"asDouble" => 2000}} = points[{"shop.queue.size", %{}}]
    assert %{unit: "job", data: %{"asDouble" => 3}} = points[{"shop.queue.waiting", %{}}]
    assert %{unit: "s", data: %{"asDouble" => wait}} = points[{"shop.queue.wait", %{}}]
    assert_in_delta wait, 0.002, 1.0e-9
    refute Map.has_key?(points, {"shop.queue.big", %{}})
  end

  test "a list that isn't a list of metrics doesn't stop the app from booting", %{fake: fake} do
    start(fake, metrics: :app)
    assert {:ok, _pid} = start_supervised({FitaSh.TelemetryMetrics, metrics: :not_a_list})
    other = {FitaSh.TelemetryMetrics, name: :other, metrics: [:x, 1]}
    assert {:ok, _pid} = start_supervised(Supervisor.child_spec(other, id: :other))
  end

  test "stopping detaches the handlers", %{fake: fake} do
    start(fake, metrics: :app)

    start_supervised!(
      {FitaSh.TelemetryMetrics, metrics: [counter("shop.queue.count", event_name: @queue)]}
    )

    stop_supervised!(FitaSh.TelemetryMetrics)
    :telemetry.execute(@queue, %{}, %{})
    assert sent(fake) == %{}
  end

  test "with metrics: :off, nothing goes out, and the handlers are harmless", %{fake: fake} do
    start(fake, metrics: :off)

    start_supervised!(
      {FitaSh.TelemetryMetrics, metrics: [counter("shop.queue.count", event_name: @queue)]}
    )

    :telemetry.execute(@queue, %{}, %{})
    assert sent(fake) == %{}
  end
end
