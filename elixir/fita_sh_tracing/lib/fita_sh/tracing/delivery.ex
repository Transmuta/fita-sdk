defmodule FitaSh.Tracing.Delivery do
  @moduledoc """
  The delivery of the spans to the main package, already in OTLP: the queue, the key and the redaction
  are its own, and there is no second network path. Before the SDK is on (OpenTelemetry starts first),
  it keeps up to 2,000 spans, and sends them along with the first one that goes out afterwards.
  """

  alias FitaSh.Bridge
  alias FitaSh.Tracing.Otlp

  @waiting :fita_sh_tracing_waiting
  @max_waiting 2000
  @version Mix.Project.config()[:version]

  @doc "The tables of this module: `{name, type}`."
  def tables, do: [{@waiting, :ordered_set}]

  @doc "Delivers the spans (`{span, extra attributes}`), and with them those waiting for the SDK to start."
  @spec deliver([{tuple(), map()}]) :: any()
  def deliver(spans) do
    case Bridge.resource() do
      nil ->
        for item <- spans, do: :ets.insert(@waiting, {System.unique_integer([:monotonic]), item})
        trim()

      resource ->
        all = take_waiting() ++ spans

        if all != [],
          do: Bridge.send_spans(Otlp.resource_spans(all, attributes(resource), &Bridge.clean/1))
    end
  end

  defp attributes(%{service: service, env: env, release: release}) do
    FitaSh.Fields.put_if(
      %{
        "service.name" => service,
        "deployment.environment.name" => env,
        "telemetry.sdk.name" => "fita-sh",
        "telemetry.sdk.language" => "elixir",
        "telemetry.sdk.version" => @version
      },
      "service.version",
      release
    )
  end

  # Each span comes out with a `take`, which is atomic: two processes delivering at the same time don't
  # send it twice.
  defp take_waiting do
    if :ets.info(@waiting, :size) > 0,
      do:
        for(
          {key, _item} <- :ets.tab2list(@waiting),
          {_key, item} <- :ets.take(@waiting, key),
          do: item
        ),
      else: []
  end

  # the oldest ones go first
  defp trim do
    extra = :ets.info(@waiting, :size) - @max_waiting

    if extra > 0,
      do:
        for(
          {key, _item} <- @waiting |> :ets.tab2list() |> Enum.take(extra),
          do: :ets.delete(@waiting, key)
        )
  end
end
