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
    * **the start and the end of every request** of Bandit and Phoenix: the automatic user, the breadcrumbs
      (`FitaSh.Context`) and the list of errors already sent are forgotten, because the same process serves the next request of the
      connection, which can be another user's. `FitaSh.Plug` only sets the user when this cleanup is
      attached;
    * **the breadcrumbs** start again on each request, on each event of a LiveView (its process lives for
      hours) and on each job, and the calls of Finch, Req and Tesla are steps (`FitaSh.Outgoing`);
    * **the duration of every request**, for the metrics (`FitaSh.Requests`).

  Nothing here changes what the app or the library does: the events are only read, and every error is
  swallowed.
  """

  # :telemetry is the app's, and may not exist: it is only reached through `telemetry?/0`; Phoenix, from its events
  @compile {:no_warn_undefined, [:telemetry, Phoenix.Router]}

  alias FitaSh.{Bridge, Capture, Client, Context, Guard, Outgoing, Person, Requests, Scope}

  @handler __MODULE__
  @ready {__MODULE__, :boundaries}
  @reported :"$fita_sh_oban_reported"
  @around_job :"$fita_sh_oban_around"

  @boundaries [
    [:bandit, :request, :start],
    [:bandit, :request, :stop],
    [:phoenix, :endpoint, :start],
    [:phoenix, :router_dispatch, :start],
    [:plug, :router_dispatch, :start]
  ]

  @live [
    [:phoenix, :live_view, :mount, :start],
    [:phoenix, :live_view, :mount, :stop],
    [:phoenix, :live_view, :handle_params, :start],
    [:phoenix, :live_view, :handle_event, :start],
    [:phoenix, :live_component, :handle_event, :start]
  ]

  @oban [[:oban, :job, :start], [:oban, :job, :stop], [:oban, :job, :exception]]

  @doc "Attaches the events. Without `:telemetry`, does nothing."
  @spec attach(FitaSh.Config.t()) :: :ok
  def attach(config) do
    if telemetry?() do
      listen(@handler, @boundaries ++ @oban ++ @live, &__MODULE__.handle/4)
      :persistent_term.put(@ready, true)
      requests = if config.metrics == :all, do: Requests.events(), else: []
      listen(Requests.handler(), requests, &Requests.handle/4)
      outgoing = if config.breadcrumbs.on, do: Outgoing.events(), else: []
      listen(Outgoing.handler(), outgoing, &Outgoing.handle/4)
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

    # without asking for it to start (`telemetry?/0`): this runs while the application stops, and the controller of the
    # applications would wait for itself
    if Code.ensure_loaded?(:telemetry) do
      :telemetry.detach(@handler)
      :telemetry.detach(Requests.handler())
      :telemetry.detach(Outgoing.handler())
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

  defp on([:bandit, :request, :start], meta) do
    Capture.request_boundary()
    open_request(:bandit, meta[:conn])
  end

  # On `:exception`, the context stays until the next request: Bandit logs the crash after it.
  defp on([:bandit, :request, :stop], _meta), do: Capture.request_boundary()

  defp on([:phoenix, :endpoint, :start], meta) do
    if match?(%{owner: :bandit}, Context.get()) do
      Scope.clear_auto()
      Capture.forget_seen()
    else
      Capture.request_boundary()
      open_request(:phoenix, meta[:conn])
    end
  end

  # a router inside another: the inner one's route stands
  defp on([_library, :router_dispatch, :start], %{route: route}) when is_binary(route),
    do: Context.update(%{route: route})

  defp on([:phoenix, :live_view, :mount, :stop], %{socket: socket}), do: put_user(socket.assigns)

  defp on([:phoenix, _kind, _callback, :start] = event, %{socket: socket} = meta) do
    open_live(socket, meta)
    # at the start of the mount nobody has said who the user is yet
    if event != [:phoenix, :live_view, :mount, :start], do: put_user(socket.assigns)
  end

  defp on([:oban, :job, :start], _meta) do
    Process.delete(@reported)
    Capture.forget_seen()
    Process.put(@around_job, {Context.open(%{owner: :oban})})
  end

  defp on([:oban, :job, :stop], _meta), do: close_job()

  defp on([:oban, :job, :exception], meta) do
    report_oban(meta)
    close_job()
  end

  defp on(_event, _meta), do: :ok

  defp open_request(owner, conn) do
    agent = conn && header(Map.get(conn, :req_headers), "user-agent")
    method = conn && Map.get(conn, :method)
    Context.open(%{owner: owner, method: method, device: agent && {:agent, agent}})
  end

  defp header(headers, name) when is_list(headers),
    do: Enum.find_value(headers, fn {key, value} -> if key == name, do: value end)

  defp header(_none, _name), do: nil

  # The first mount runs inside the request of the page, whose context stays. In the process of the LiveView, each
  # event starts one; the device and the page are of the connection.
  defp open_live(socket, meta) do
    case Context.get() do
      %{owner: owner} when owner in [:bandit, :phoenix] ->
        :ok

      previous ->
        previous = previous || %{device: nil, route: nil}

        Context.open(%{
          owner: :live,
          device: live_device(socket) || previous.device,
          route: live_route(socket, meta[:uri]) || previous.route
        })
    end
  end

  # it only comes when the app asks for it: `socket "/live", ..., websocket: [connect_info: [:user_agent]]`
  defp live_device(%{private: %{connect_info: %{user_agent: agent}}}) when is_binary(agent),
    do: {:agent, agent}

  defp live_device(_socket), do: nil

  defp live_route(%{router: router}, uri)
       when is_atom(router) and router != nil and is_binary(uri) do
    %URI{path: path, host: host} = URI.parse(uri)

    case Phoenix.Router.route_info(router, "GET", path || "/", host) do
      %{route: route} -> route
      _none -> nil
    end
  end

  defp live_route(_socket, _uri), do: nil

  # a job can run inside something else (Oban's testing mode): what was there before comes back
  defp close_job do
    case Process.delete(@around_job) do
      {previous} -> Context.close(previous)
      nil -> :ok
    end
  end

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
    if is_map(user), do: Person.id(Map.get(user, :id)), else: ""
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
