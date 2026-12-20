defmodule FitaSh.Integrations do
  @moduledoc """
  What the SDK picks up on its own from the app's libraries, through the `:telemetry` events they already
  emit. This package depends on none of them, nor on `:telemetry`: with the SDK on and `:telemetry` in
  the app (every Phoenix, Oban or Ecto app has it), the events are attached here; without it, nothing
  here runs.

    * **an Oban job that fails** (`[:oban, :job, :exception]`) becomes an error, with the worker, the
      queue, the attempt and the state. It goes out on every failed attempt, as in Sentry: a job that
      fails three times and passes on the fourth has a real problem (an unstable dependency), and the
      last attempt alone would hide it; Fita groups the attempts under the same error. To get only the
      last one, filter in `before_send` by the `oban.state` tag (`discard` on the last). `{:discard, _}`
      and `{:cancel, _}` aren't errors and don't go out. The job's arguments don't go out: they are the
      body of the work, with the user's data;
    * **the automatic user of LiveView**: after `mount` (the `on_mount` hooks of `phx.gen.auth` have
      already set `current_scope` or `current_user`) and on every `handle_params` and `handle_event`, the
      id of the logged-in user applies to the LiveView process. Only the id. `capture_user: false` turns
      it off;
    * **the start and the end of every request** of Bandit and Phoenix: the automatic user and the list
      of errors already sent are forgotten, because the same process serves the next request of the
      connection, which can be another user's. `FitaSh.Plug` only sets the user when this cleanup is
      attached;
    * **the duration of every request**, for the metrics (`FitaSh.Requests`).

  Nothing here changes what the app or the library does: the events are only read, and every error is
  swallowed.
  """

  # :telemetry is the app's, and may not exist: it is only reached through `telemetry?/0`
  @compile {:no_warn_undefined, :telemetry}

  alias FitaSh.{Bridge, Capture, Client, Guard, Requests, Scope}

  @handler __MODULE__
  @ready {__MODULE__, :boundaries}
  @reported :"$fita_sh_oban_reported"

  @boundaries [
    [:bandit, :request, :start],
    [:bandit, :request, :stop],
    [:phoenix, :endpoint, :start]
  ]

  @live [
    [:phoenix, :live_view, :mount, :stop],
    [:phoenix, :live_view, :handle_params, :start],
    [:phoenix, :live_view, :handle_event, :start],
    [:phoenix, :live_component, :handle_event, :start]
  ]

  @oban [[:oban, :job, :start], [:oban, :job, :exception]]

  @doc "Attaches the events. Without `:telemetry`, does nothing."
  @spec attach(FitaSh.Config.t()) :: :ok
  def attach(config) do
    if telemetry?() do
      events = @boundaries ++ @oban ++ if(config.capture_user, do: @live, else: [])
      listen(@handler, events, &__MODULE__.handle/4)
      :persistent_term.put(@ready, true)
      requests = if config.metrics == :all, do: Requests.events(), else: []
      listen(Requests.handler(), requests, &Requests.handle/4)
    end

    :ok
  catch
    _kind, _reason -> :ok
  end

  defp listen(id, events, fun) do
    _ = :telemetry.detach(id)
    if events != [], do: :ok = :telemetry.attach_many(id, events, fun, nil)
  end

  @doc "Detaches the events."
  @spec detach() :: :ok
  def detach do
    :persistent_term.erase(@ready)

    if telemetry?() do
      :telemetry.detach(@handler)
      :telemetry.detach(Requests.handler())
    end

    :ok
  catch
    _kind, _reason -> :ok
  end

  @doc "Is the cleanup at the start and the end of every request attached?"
  @spec boundaries?() :: boolean()
  def boundaries?, do: :persistent_term.get(@ready, false)

  # The app's :telemetry, running. It starts before this package when it exists (it is an optional
  # application of :fita_sh); in a script that turns the SDK on earlier, it starts here.
  defp telemetry? do
    Code.ensure_loaded?(:telemetry) and
      match?({:ok, _}, Application.ensure_all_started(:telemetry))
  end

  @doc false
  def handle(event, _measurements, meta, _config) do
    Guard.run(:telemetry, :ok, fn -> on(event, meta) end)
  catch
    _kind, _reason -> :ok
  end

  defp on([:bandit, :request, _], _meta), do: Capture.request_boundary()
  defp on([:phoenix, :endpoint, :start], _meta), do: Capture.request_boundary()

  defp on([:phoenix, kind, _callback, _], %{socket: socket})
       when kind in [:live_view, :live_component],
       do: put_user(Map.get(socket, :assigns))

  defp on([:oban, :job, :start], _meta) do
    Process.delete(@reported)
    Capture.forget_seen()
  end

  defp on([:oban, :job, :exception], meta), do: report_oban(meta)
  defp on(_event, _meta), do: :ok

  @doc """
  The logged-in user (`current_scope.user.id` from today's `phx.gen.auth`, or `current_user.id` from the
  earlier one) in the `assigns` of a connection or a socket becomes the automatic user of the process.
  """
  @spec put_user(term()) :: :ok
  def put_user(assigns) do
    with %{capture_user: true} <- Client.config(),
         id when id != "" <- user_id(assigns),
         true <- Scope.put_auto(id) do
      Bridge.call(:on_user, [id])
    end

    :ok
  end

  @doc "The id of the logged-in user in the `assigns`, as text, or `\"\"`."
  @spec user_id(term()) :: String.t()
  def user_id(assigns) when is_map(assigns) do
    scope = Map.get(assigns, :current_scope)
    user = (is_map(scope) && Map.get(scope, :user)) || Map.get(assigns, :current_user)
    if is_map(user), do: Scope.id_text(Map.get(user, :id)), else: ""
  end

  def user_id(_other), do: ""

  @doc """
  The error of an Oban job, once per run (the tracing package calls it too, so that the error goes out
  with the job's span still open; whoever arrives first sends it).
  """
  @spec report_oban(map()) :: :ok
  def report_oban(%{job: job} = meta) do
    if not Process.get(@reported, false) do
      Process.put(@reported, true)
      reason = meta[:reason]

      if report?(reason) do
        stack = stacktrace(meta[:stacktrace], job)
        error = unwrap(meta[:kind] || :error, reason, stack)

        Capture.automatic(
          error,
          %{
            "oban.job_id" => Map.get(job, :id),
            "oban.attempt" => Map.get(job, :attempt),
            "oban.max_attempts" => Map.get(job, :max_attempts)
          },
          stack,
          mechanism: "oban",
          tags: %{
            "oban.worker" => Map.get(job, :worker),
            "oban.queue" => Map.get(job, :queue),
            "oban.state" => meta[:state] && to_string(meta[:state])
          }
        )
      end
    end

    :ok
  end

  def report_oban(_meta), do: :ok

  # {:discard, _} and {:cancel, _} arrive wrapped in an Oban.PerformError in older versions: they aren't
  # errors.
  defp report?(%{__struct__: Oban.PerformError, reason: {kind, _}}), do: kind == :error
  defp report?(_reason), do: true

  # The {:error, exception} the job returned goes out as the exception.
  defp unwrap(_kind, %{__struct__: Oban.PerformError, reason: {:error, error}}, _stack)
       when is_exception(error),
       do: error

  defp unwrap(_kind, reason, _stack) when is_exception(reason), do: reason
  defp unwrap(kind, reason, stack), do: Exception.normalize(kind, reason, stack)

  # Without a stacktrace (the job returned {:error, _}), the frame of the worker's perform.
  defp stacktrace([_ | _] = stack, _job), do: stack

  defp stacktrace(_none, job) do
    case Map.get(job, :worker) do
      worker when is_binary(worker) ->
        module = String.to_existing_atom("Elixir." <> worker)
        if Code.ensure_loaded?(module), do: [{module, :perform, 1, []}], else: []

      _other ->
        []
    end
  rescue
    _ -> []
  end
end
