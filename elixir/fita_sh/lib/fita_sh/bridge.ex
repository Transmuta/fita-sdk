defmodule FitaSh.Bridge do
  @moduledoc """
  The link with the tracing package (`:fita_sh_tracing`), both ways. It registers itself here when it
  is installed and on, and this package calls it through `call/3`, without knowing OpenTelemetry:
  without the tracing package, the call does nothing, and a defect in it never reaches the app (every
  call swallows its own error).

  The other way around, this is where it delivers: `send_spans/1`, `clean/1` and `resource/0` put the
  spans in the same queue, with the same key and the same redaction as everything else.
  """

  alias FitaSh.{Client, Lane, Outgoing, Patterns, Redact, Routine, Text}

  @key {__MODULE__, :tracing}

  @doc "The active span in the process: `{trace_id, span_id}` in hexadecimal."
  @callback current() :: {String.t(), String.t()} | nil
  @doc "The user checked the flag `name` and got `variant`."
  @callback on_flag(name :: String.t(), variant :: String.t()) :: any()
  @doc "The active span belongs to the user `id`."
  @callback on_user(id :: String.t()) :: any()
  @doc "The app sent an error from inside the active span."
  @callback on_error(error :: Exception.t(), stacktrace :: list()) :: any()
  @doc "Opens a span with this name and leaves it active. Returns what `end_span` closes."
  @callback start_span(name :: String.t(), attributes :: map()) :: term()
  @doc "Closes the span, with the error that ended it, if any: `{kind, reason, stacktrace}`."
  @callback end_span(open :: term(), failure :: {atom(), term(), list()} | nil) :: any()
  @doc "Hands the queue the spans still in OpenTelemetry's batch."
  @callback flush(timeout :: non_neg_integer()) :: any()

  @doc "Registers the module of the tracing package."
  @spec register(module() | nil) :: :ok
  def register(nil), do: :persistent_term.erase(@key) && :ok
  def register(module) when is_atom(module), do: :persistent_term.put(@key, module)

  @doc "Calls the tracing package, if there is one; `default` if there isn't or if it fails."
  @spec call(atom(), list(), term()) :: term()
  def call(function, args, default \\ nil) do
    case :persistent_term.get(@key, nil) do
      nil -> default
      module -> apply(module, function, args)
    end
  catch
    _kind, _reason -> default
  end

  @doc "The active span as it goes in logs and errors, or `nil` without one."
  @spec trace_fields() :: %{String.t() => String.t()} | nil
  def trace_fields do
    case call(:current, []) do
      {trace_id, span_id} when is_binary(trace_id) and is_binary(span_id) ->
        %{"trace_id" => trace_id, "span_id" => span_id}

      _none ->
        nil
    end
  end

  @doc "How many bytes the space at the start of the text has, in any script, or 0."
  @spec space(String.t()) :: 0..3
  defdelegate space(text), to: Redact.Search

  @doc "The spans already in OTLP (one `resourceSpans`), through the SDK's queue."
  @spec send_spans(map()) :: :ok | :not_running
  def send_spans(resource_spans) do
    case Client.config() do
      nil -> :not_running
      %{dry_run: true} -> IO.puts("[fita] (development, not sent) trace")
      _config -> Lane.push(:fita_sh_traces, Text.encode!(resource_spans), 1)
    end
  end

  @doc "The SDK's redaction on the attributes of a span."
  @spec clean(map()) :: map()
  def clean(attributes), do: Redact.redact(attributes, Client.policy())

  @doc "Is this request left out of the traces: a probe, the metrics scrape, a static file (`FitaSh.Routine`)?"
  @spec left_out?(term(), term()) :: boolean()
  def left_out?(method, path), do: Routine.left_out?(Client.config(), method, path)

  @doc "Does the `traceparent` go to this address (`trace_propagation_targets`)?"
  @spec propagates?(term()) :: boolean()
  def propagates?(url) do
    case Client.config() do
      %{trace_propagation_targets: targets} -> Patterns.target?(targets, url)
      _off -> false
    end
  end

  @doc "The address of an outgoing call as it can leave the app (`FitaSh.Outgoing.clean_url/2`)."
  @spec clean_url(String.t()) :: String.t()
  def clean_url(url),
    do: Outgoing.clean_url(url, full_paths?())

  @doc "The path of an outgoing call to `host` as it can leave the app."
  @spec clean_path(String.t(), String.t()) :: String.t()
  def clean_path(host, path), do: Outgoing.clean_path(host, path, full_paths?())

  defp full_paths?, do: match?(%{breadcrumbs: %{full_paths: true}}, Client.config())

  @doc "Who the spans belong to (their `resource`), or `nil` with the SDK off."
  @spec resource() :: %{service: String.t(), env: String.t(), release: String.t() | nil} | nil
  def resource do
    with %{} = config <- Client.config(), do: Map.take(config, [:service, :env, :release])
  end
end
