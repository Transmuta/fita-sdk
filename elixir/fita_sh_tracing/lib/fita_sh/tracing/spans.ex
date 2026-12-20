defmodule FitaSh.Tracing.Spans do
  @moduledoc """
  What the instrumentations share: the parent context of a new span, the span that opens and closes in
  the same process, and the rule of not repeating an instrumentation the app has already attached.

    * **the parent** is the active span of the process; without it, that of the task's creator
      (`Task.async` and the like), by the same path as the user of `FitaSh.with_user/2`
      (`FitaSh.Scope`). A database query and an HTTP call from inside a task land in the request's
      trace;
    * **a span that opened always closes**, even if the closing annotation breaks (`finish/2`): the
      connection process serves the next request, and a context forgotten in it would put one in the
      other's trace;
    * **a library the app already instruments** with one from OpenTelemetry (`opentelemetry_phoenix`,
      `opentelemetry_ecto`, `opentelemetry_oban`, `opentelemetry_finch`…) doesn't get a second span from
      here: that one stays, and this instrumentation stays quiet on that event.
  """

  # an optional dependency: the package compiles without it
  @compile {:no_warn_undefined, :telemetry}

  alias FitaSh.{Client, Errors, Fields, Redact}

  @ctx_key :"$__current_otel_ctx"
  @inherited :"$fita_sh_inherited_ctx"

  @typedoc "An open span: the span itself and the previous context, which comes back when it closes."
  @type open :: {tuple(), term()}

  @doc "The context of the process, or that of the task's creator when the process has no span."
  @spec parent_ctx() :: map() | :undefined
  def parent_ctx do
    ctx = :otel_ctx.get_current()

    if valid?(:otel_tracer.current_span_ctx(ctx)) do
      ctx
    else
      inherited_ctx() || ctx
    end
  end

  @doc """
  The context inherited from the task's creator, if it has a span. Read once per process (on first use,
  like the user) and kept: the parent span of the task is the one that was active when it started using
  the SDK.
  """
  @spec inherited_ctx() :: map() | nil
  def inherited_ctx do
    case Process.get(@inherited) do
      nil -> inherit(Process.get(:"$callers"))
      :none -> nil
      ctx -> ctx
    end
  end

  defp inherit([_ | _] = _callers) do
    ctx = FitaSh.Scope.from_callers(@ctx_key)
    found = if is_map(ctx) and valid?(:otel_tracer.current_span_ctx(ctx)), do: ctx
    Process.put(@inherited, found || :none)
    found
  end

  # it isn't a task
  defp inherit(_none), do: nil

  @doc "The active span of the process, or that of the task's creator."
  @spec active() :: tuple() | :undefined
  def active, do: :otel_tracer.current_span_ctx(parent_ctx())

  @doc "Is there a trace in progress here (an active span, own or inherited)?"
  @spec in_trace?() :: boolean()
  def in_trace?, do: valid?(active())

  @doc "Opens a child span of the parent and leaves it active. Returns what `finish/2` closes."
  @spec start(map() | :undefined, String.t(), map()) :: open()
  def start(parent \\ parent_ctx(), name, opts) do
    span = :otel_tracer.start_span(parent, tracer(), name, opts)
    token = :otel_ctx.attach(:otel_tracer.set_current_span(parent, span))
    {span, token}
  end

  @doc "Annotates the end of the span with `annotate`, closes it and puts the previous context back."
  @spec finish(open(), (tuple() -> any())) :: :ok
  def finish({span, token}, annotate \\ fn _span -> :ok end) do
    annotate.(span)
    :ok
  after
    :otel_span.end_span(span)
    :otel_ctx.detach(token)
  end

  @doc "A span that has already ended (the database query, which only reports at the end)."
  @spec record(String.t(), integer(), map()) :: tuple()
  def record(name, duration_native, opts) do
    start_time = :opentelemetry.timestamp() - max(0, duration_native)
    :otel_tracer.start_span(parent_ctx(), tracer(), name, Map.put(opts, :start_time, start_time))
  end

  @doc "The HTTP status on the span. From 500 up, the span is an error."
  @spec put_status(tuple(), term()) :: :ok
  def put_status(span, status) when is_integer(status) do
    :otel_span.set_attribute(span, "http.response.status_code", status)
    if status >= 500, do: :otel_span.set_status(span, :error, "")
    :ok
  end

  def put_status(_span, _none), do: :ok

  @doc """
  The error on the span: the `exception` event and the error status. The message goes out without the
  value of the fields with a sensitive name, and the stacktrace, if there is one, with only file, line
  and function.
  """
  @spec error(tuple(), term(), term(), Exception.stacktrace() | nil) :: :ok
  def error(span, kind, reason, stacktrace \\ nil) do
    exception = if is_exception(reason), do: reason, else: Exception.normalize(kind, reason, [])
    # `throw` and `exit` don't become an exception on their own
    exception = Errors.normalize(exception)
    message = Redact.exception_message(exception, Client.policy())

    attributes = %{
      "exception.type" => inspect(exception.__struct__),
      "exception.message" => message
    }

    stack = stacktrace && stack_text(stacktrace)

    :otel_span.add_event(
      span,
      "exception",
      Fields.put_if(attributes, "exception.stacktrace", stack)
    )

    :otel_span.set_status(span, :error, message)
    :ok
  end

  # only file, line and function: no arguments, no variables
  defp stack_text(stacktrace) do
    stacktrace
    |> Enum.take(50)
    |> Enum.map_join("\n", fn
      {module, function, arity, location} when is_atom(module) ->
        arity = if is_list(arity), do: length(arity), else: arity
        "#{location[:file]}:#{location[:line]}: #{inspect(module)}.#{function}/#{arity}"

      _other ->
        ""
    end)
  end

  @doc "Keeps an open span in the process, by key."
  def put(key, value), do: Process.put({__MODULE__, key}, value)

  @doc "Takes the open span out of the process, by key."
  def take(key), do: Process.delete({__MODULE__, key})

  @doc "What is kept in the process under the key, without taking it out."
  def get(key), do: Process.get({__MODULE__, key})

  @doc "The text, if it isn't empty. Anything else becomes `nil`, and the attribute isn't sent."
  @spec present(term()) :: String.t() | nil
  def present(value) when is_binary(value) and value != "", do: value
  def present(_none), do: nil

  @doc """
  Does the app already attach an OpenTelemetry instrumentation to this event? The answer is kept on the
  first event, when the app has already started and attached its own.
  """
  @spec instrumented_elsewhere?(list()) :: boolean()
  def instrumented_elsewhere?(event) do
    key = {__MODULE__, :elsewhere, event}

    case :persistent_term.get(key, nil) do
      nil ->
        found =
          event
          |> :telemetry.list_handlers()
          |> Enum.any?(&String.contains?(inspect(&1.id), ["Opentelemetry", "OpenTelemetry"]))

        :persistent_term.put(key, found)
        found

      found ->
        found
    end
  catch
    _kind, _reason -> false
  end

  @doc "The tracer of this package (the instrumentation scope `fita_sh_tracing`)."
  def tracer, do: :opentelemetry.get_application_tracer(__MODULE__)

  @doc "Is it a real span?"
  @spec valid?(tuple() | :undefined) :: boolean()
  def valid?(:undefined), do: false
  def valid?(span_ctx), do: :otel_span.is_valid(span_ctx)

  @doc """
  Attaches the `:telemetry` events to `fun`, without taking anything down. Without `:telemetry` (the app
  has no library that brings it), does nothing.
  """
  @spec attach(term(), [list()], function()) :: :ok
  def attach(id, events, fun) do
    if Code.ensure_loaded?(:telemetry) do
      _ = :telemetry.detach(id)
      :telemetry.attach_many(id, events, fun, nil)
    end

    :ok
  catch
    _kind, _reason -> :ok
  end
end
