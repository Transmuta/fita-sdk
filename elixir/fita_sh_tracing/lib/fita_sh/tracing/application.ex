defmodule FitaSh.Tracing.Application do
  @moduledoc """
  The `:fita_sh_tracing` application: attaches the bridge with `:fita_sh` and the instrumentations
  through `:telemetry` (Bandit, Phoenix and LiveView, Ecto, Oban, Finch and Tesla), which only wake up
  when the app has the library.

  OpenTelemetry belongs to the app: the version is the one the app chooses within the range, and it is the
  app that tells OpenTelemetry to deliver the spans to Fita, in OpenTelemetry's public configuration:

      config :opentelemetry,
        traces_exporter: :none,
        processors: [{FitaSh.Tracing.Processor, %{}}],
        sampler: {FitaSh.Tracing.Sampler, %{}}

  An app that already uses OpenTelemetry with other processors just adds Fita's to the list. This
  package touches neither the configuration nor the processes of OpenTelemetry: if Fita's processor
  isn't in the list, it warns once through the `Logger` and carries on, with the logs and errors
  carrying the `trace_id` all the same, but without the spans in Fita.
  """

  use Application

  alias FitaSh.Guard
  alias FitaSh.Tracing.{Bandit, Ecto, Http, Oban, Phoenix, Processor}

  @impl true
  def start(_type, _args) do
    Processor.tables()

    try do
      if not configured?(), do: warn_unconfigured()
      FitaSh.Bridge.register(FitaSh.Tracing)
      Bandit.setup()
      Phoenix.setup()
      Ecto.setup()
      Oban.setup()
      Http.setup()
    catch
      kind, reason ->
        Guard.warn(
          "tracing:start",
          "the traces didn't start, and the rest of the SDK carries on: #{Guard.banner(kind, reason)}"
        )
    end

    opts = [strategy: :one_for_one, name: FitaSh.Tracing.Supervisor]
    Supervisor.start_link([FitaSh.Tracing.Sweeper], opts ++ FitaSh.Application.never_give_up())
  end

  @impl true
  def stop(_state) do
    FitaSh.Bridge.register(nil)
    :ok
  end

  @doc "Is Fita's processor in the OpenTelemetry configuration?"
  @spec configured?() :: boolean()
  def configured? do
    processors =
      List.wrap(Application.get_env(:opentelemetry, :processors)) ++
        List.wrap(Application.get_env(:opentelemetry, :span_processor))

    Enum.any?(processors, fn
      {Processor, _config} -> true
      Processor -> true
      _other -> false
    end)
  end

  @doc false
  def warn_unconfigured do
    Guard.warn(
      "tracing:unconfigured",
      "the spans aren't going to Fita: Fita's processor is missing from the OpenTelemetry configuration " <>
        "(config :opentelemetry, processors: [{FitaSh.Tracing.Processor, %{}}], " <>
        "sampler: {FitaSh.Tracing.Sampler, %{}})."
    )
  end
end
