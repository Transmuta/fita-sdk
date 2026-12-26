defmodule FitaSh do
  @moduledoc """
  The [Fita](https://fita.sh) SDK for Elixir: logs, errors, metrics, Analytics and Flags, with no
  dependencies.

  The `:fita_sh` application starts on its own from the configuration and the environment:

      # config/runtime.exs
      config :fita_sh, service: "checkout", env: config_env()
      # the secret key comes from FITA_KEY

  Every function here answers right away and never raises: with the SDK off, Fita down or a strange
  input, the app carries on as usual, and the flags answer with the latest rules, or with the
  `fallback` when there are none.

  Passwords, tokens, keys, `authorization` and cookies never leave the app: they become `[redacted]`
  before sending, even in the text of an object (`"login \#{inspect(body)}"`). CPF, CNPJ and card
  numbers too. An exact name that the app wants to see goes in `redact: [allow: ["token_count"]]`, and
  `patterns: false` turns off the search by format.
  """

  alias FitaSh.{Analytics, Bridge, Capture, Client, Context, Decisions, Fields}
  alias FitaSh.{Guard, Heartbeats, Html, Logs, Metrics, Person, Rules, Scope, Text}

  @typedoc "The fields, or the error itself in their place: `FitaSh.error(\"charge failed\", e)`."
  @type fields :: map() | keyword() | Exception.t()

  @typedoc "What a flag answers: the variant and, in a `config` flag, its value."
  @type decision :: %{variant: String.t(), value: String.t() | nil}

  @doc """
  Starts the SDK with these options, for code that doesn't use the application configuration (a
  script, a test). The environment variables (`FITA_KEY`, `FITA_REGION`, `FITA_HOST`, `FITA_SERVICE`,
  `FITA_ENV`, `FITA_RELEASE`, `FITA_LOG_LEVEL`, `FITA_SAMPLE_RATE`, `FITA_METRICS`,
  `FITA_ENABLED`, `FITA_TRACE_ROUTINE`, `FITA_IGNORE_PATHS`, `FITA_IGNORE_STATIC_ASSETS`,
  `FITA_TRACE_PROPAGATION_TARGETS`) win over the code. If it is already running, the first configuration stands.

  Options: `:key`, `:region`, `:host`, `:service`, `:env`, `:release`, `:log_level`,
  `:sample_rate`, `:metrics`, `:batch`, `:enabled`, `:redact`, `:before_send`, `:logger`,
  `:capture_crashes`, `:capture_user`, `:flush_on_exit`, `:buffer_bytes`, `:flags_interval`, `:burst`,
  `:ignore_errors`, `:breadcrumbs`, `:keep_properties`, `:trace_routine`, `:ignore_paths`,
  `:ignore_static_assets` and `:trace_propagation_targets` (see `FitaSh.Config`).
  """
  @spec init(keyword()) :: :ok
  def init(opts \\ []), do: Client.start(opts)

  @doc "A `debug` log."
  @spec debug(String.t(), fields()) :: :ok
  def debug(message, fields \\ %{}), do: log(:debug, message, fields)

  @doc "An `info` log."
  @spec info(String.t(), fields()) :: :ok
  def info(message, fields \\ %{}), do: log(:info, message, fields)

  @doc "A `warn` log."
  @spec warn(String.t(), fields()) :: :ok
  def warn(message, fields \\ %{}), do: log(:warn, message, fields)

  @doc "An `error` log."
  @spec error(String.t(), fields()) :: :ok
  def error(message, fields \\ %{}), do: log(:error, message, fields)

  defp log(level, message, fields) do
    Guard.run(level, :ok, fn ->
      Client.early("FitaSh.#{level}")
      Logs.log(level, message, fields)
    end)
  end

  @doc """
  Sends an error. Returns the event id (the same one Fita shows), or `nil` with the SDK off or an error
  of `ignore_errors`. It carries the user, the fields of `with_fields/2` and the last steps before it.

  Pass the stacktrace of the `rescue` in `stacktrace:`; without it, the stacktrace of where this
  function was called is sent. The cause goes in the `:cause` field of the exception, when it has one
  (`defexception [:message, :cause]`).

      try do
        charge(order)
      rescue
        e -> FitaSh.capture_error(e, %{order: order.id}, stacktrace: __STACKTRACE__)
      end
  """
  @spec capture_error(term(), fields(), keyword()) :: String.t() | nil
  def capture_error(error, fields \\ %{}, opts \\ []) do
    Guard.run(:capture_error, nil, fn ->
      Client.early("FitaSh.capture_error")

      stacktrace =
        case Keyword.keyword?(opts) && Keyword.get(opts, :stacktrace) do
          stack when is_list(stack) ->
            stack

          _none ->
            {:current_stacktrace, stack} = Process.info(self(), :current_stacktrace)
            Enum.drop_while(stack, fn {mod, _f, _a, _l} -> mod in [Process, FitaSh, Guard] end)
        end

      Capture.explicit(error, fields, stacktrace)
    end)
  end

  @doc """
  Says who the user is: `:email`, `:company` and `:properties` (what a flag rule can ask about: `%{plan:
  "pro"}`). Inside `with_user/3` for the same user, they also apply to the flags. The properties stay in the
  app, except the ones named in `keep_properties`, which Fita keeps in Analytics.
  """
  @spec identify(String.t() | integer(), map() | keyword()) :: :ok
  def identify(id, traits \\ %{}) do
    Guard.run(:identify, :ok, fn ->
      Client.early("FitaSh.identify")
      Analytics.identify(id, traits)
    end)
  end

  @doc "A custom event. The `revenue` property, in Brazilian reais, becomes revenue."
  @spec track(String.t() | atom(), map() | keyword()) :: :ok
  def track(event, properties \\ %{}) do
    Guard.run(:track, :ok, fn ->
      Client.early("FitaSh.track")
      Analytics.track(event, properties)
    end)
  end

  @doc """
  Adds up a number from the app: the size of a queue, the orders placed, how long a charge took.

      FitaSh.metric("queue.emails", length(queue))
      FitaSh.metric("orders", 1, %{gateway: "pix"}, type: :counter)
      FitaSh.metric("charge.duration", 0.84, %{}, type: :histogram, unit: "s")

  `:type` is `:gauge` (the default, the last value of the minute), `:counter` (the sum of the calls,
  zero and up only) or `:histogram` (how the values spread, for the p95); the one from the first call
  of each name stands. `:unit` is as in OpenTelemetry: `"s"`, `"ms"`, `"By"` (bytes), `"1"`.

  It adds up in memory and goes out every minute, one point per combination of labels: calling it on
  every request is cheap, but whatever changes on each one (the order id) can't be a label. A label
  value is a text, a number, an atom, `true` or `false`; anything else is left out.
  """
  @spec metric(String.t() | atom(), number(), map() | keyword(), keyword()) :: :ok
  def metric(name, value, labels \\ %{}, opts \\ []) do
    Guard.run(:metric, :ok, fn ->
      Client.early("FitaSh.metric")
      opts = if Keyword.keyword?(opts), do: Keyword.take(opts, [:type, :unit]), else: []

      with %{} = running <- Metrics.running(),
           do: Metrics.record(running, name, value, labels, opts)

      :ok
    end)
  end

  @doc """
  On/off. Answers right away, from the rules in memory; without them, the `fallback`. After `close/1`,
  it answers with the latest ones.
  """
  @spec flag(String.t(), boolean()) :: boolean()
  def flag(name, fallback) do
    Guard.run(:flag, fallback, fn ->
      Client.early("FitaSh.flag")

      case Decisions.decide(to_string(name)) do
        nil -> fallback
        decision -> decision.variant == "on"
      end
    end)
  end

  @doc "The variant (`variants`) or the configuration value (`config`). Without the rules, the `fallback`."
  @spec variant(String.t(), String.t()) :: String.t()
  def variant(name, fallback) do
    Guard.run(:variant, fallback, fn ->
      Client.early("FitaSh.variant")

      case Decisions.decide(to_string(name)) do
        nil -> fallback
        %{kind: "config", value: value} -> value
        decision -> decision.variant
      end
    end)
  end

  @doc """
  Every flag decided for the user of `with_user/3`: `%{"new-checkout" => %{variant: "on", value: nil}}`.
  It doesn't count exposure: nobody has seen anything yet. Without the rules, an empty map.
  """
  @spec get_all_flags() :: %{optional(String.t()) => decision()}
  def get_all_flags, do: flags("FitaSh.get_all_flags", :all)

  @doc """
  The same, with only the flags Fita marks for the browser, to put in the page and spare it the first
  request. In the HTML, write it with `to_html_json/1`:

      <script id="fita-flags" type="application/json"><%= raw(FitaSh.to_html_json(@flags)) %></script>
  """
  @spec get_browser_flags() :: %{optional(String.t()) => decision()}
  def get_browser_flags, do: flags("FitaSh.get_browser_flags", :browser)

  defp flags(name, which) do
    Guard.run(:flags, %{}, fn ->
      Client.early(name)
      Decisions.all(which)
    end)
  end

  @doc "A value as JSON that is safe inside the page's HTML (`FitaSh.Html`): it can't close a `<script>`."
  @spec to_html_json(term()) :: String.t()
  def to_html_json(value), do: Html.encode(value)

  @doc """
  Runs `fun` on behalf of the user `id`: the flags, logs, errors, events and the active span inside it
  carry that user. Keeps the user in the process dictionary and removes it at the end, even on error; an
  error that leaves the block still goes out with the user. Nobody (`nil`, `""`) only runs `fun`.

  `traits` is what the flag rules can ask about, for this block: `:email`, `:company`, `:properties` and
  `:device`. Nothing of it is sent, except the email in the errors.

      FitaSh.with_user(user.id, [company: org.id, properties: %{plan: org.plan}], fn -> ... end)

  The tasks the block waits for (`Task.async`, `Task.async_stream`, `Task.Supervisor.async` and the
  like) inherit the user; a detached task (`Task.start`, `Task.Supervisor.start_child`) and other
  processes don't: use `FitaSh.with_user/2` again inside them (see `FitaSh.Scope`). What `fun` returns
  comes back as it is: a `Stream` or an `Ecto.Query` runs later, outside the block, without the user.
  """
  @spec with_user(String.t() | integer() | nil, map() | keyword(), (-> result)) :: result
        when result: term()
  def with_user(id, traits \\ %{}, fun)

  def with_user(id, traits, fun) when is_function(fun, 0) do
    user =
      Guard.run(:with_user, nil, fn ->
        Client.early("FitaSh.with_user")
        with id when id != "" <- Person.id(id), do: Map.put(Person.traits(traits), :id, id)
      end)

    if is_map(user) do
      Scope.run(%{user: user, flags: %{}}, fn ->
        Guard.run(:with_user, :ok, fn -> Bridge.call(:on_user, [user.id]) end)
        fun.()
      end)
    else
      fun.()
    end
  end

  def with_user(_id, _traits, _not_a_function), do: nil

  @doc """
  Runs `fun` with these fields on every log and error inside it. The fields of a call win over them, and an
  inner block's over the outer's. It follows the same rules as `with_user/3` for tasks and errors.

      FitaSh.with_fields(%{order: order.id}, fn -> charge(order) end)
  """
  @spec with_fields(map() | keyword(), (-> result)) :: result when result: term()
  def with_fields(fields, fun) when is_function(fun, 0) do
    fields =
      Guard.run(:with_fields, %{}, fn ->
        Client.early("FitaSh.with_fields")
        Fields.new(fields)
      end)

    Context.run(fields, fun)
  end

  def with_fields(_fields, _not_a_function), do: nil

  @doc """
  Runs `fun` inside a span with this name, which shows in the trace of the request; an error that leaves it
  marks the span. Without the `:fita_sh_tracing` package, it only runs `fun`. A lazy result (a `Stream`, an
  `Ecto.Query`) or a `Task` isn't waited for: the span closes when `fun` returns.

      FitaSh.span("price the cart", %{items: length(items)}, fn -> price(items) end)
  """
  @spec span(String.t(), map() | keyword(), (-> result)) :: result when result: term()
  def span(name, attributes \\ %{}, fun)

  def span(name, attributes, fun) when is_function(fun, 0) do
    open =
      Guard.run(:span, nil, fn ->
        Client.early("FitaSh.span")
        Bridge.call(:start_span, [Text.name(name), Fields.new(attributes)])
      end)

    if open == nil, do: fun.(), else: in_span(open, fun)
  end

  def span(_name, _attributes, _not_a_function), do: nil

  defp in_span(open, fun) do
    Context.keeping(fun)
  catch
    kind, reason ->
      end_span(open, {kind, reason, __STACKTRACE__})
      :erlang.raise(kind, reason, __STACKTRACE__)
  else
    result ->
      end_span(open, nil)
      result
  end

  defp end_span(open, failure),
    do: Guard.run(:span, :ok, fn -> Bridge.call(:end_span, [open, failure]) end)

  @doc """
  Says that a job ran (or failed, with `:error`), for the heartbeat with this slug in Fita's Monitors, which has
  to accept the Sentry check-in (an option in it, off by default). `:duration` is how long it took, in ms.

      FitaSh.heartbeat("backup-nightly")
      FitaSh.heartbeat("backup-nightly", :error, duration: 1200)
  """
  @spec heartbeat(String.t() | atom(), :ok | :error, keyword()) :: :ok
  def heartbeat(slug, status \\ :ok, opts \\ []) do
    Guard.run(:heartbeat, :ok, fn ->
      Client.early("FitaSh.heartbeat")
      duration = if Keyword.keyword?(opts), do: opts[:duration]
      Heartbeats.send(slug, if(status in [:error, "error"], do: :error, else: :ok), duration)
    end)
  end

  @doc """
  Runs `fun` and says how it went to the heartbeat with this slug, with the duration (see `heartbeat/3`). It
  counts as a failure when `fun` raises, throws, exits or returns `:error` or `{:error, reason}`, as in an Oban
  job. What it returns, or raises, comes back unchanged. A `Task` it returns isn't waited for.
  """
  @spec with_heartbeat(String.t() | atom(), (-> result)) :: result when result: term()
  def with_heartbeat(slug, fun) when is_function(fun, 0) do
    Client.early("FitaSh.with_heartbeat")
    Heartbeats.run(slug, fun)
  end

  def with_heartbeat(_slug, _not_a_function), do: nil

  @doc "Waits up to `timeout` ms for the flag rules. Never fails: `true` if they arrived."
  @spec ready(non_neg_integer()) :: boolean()
  def ready(timeout \\ 1000) do
    case Client.config() do
      %{dry_run: false} -> Rules.await(timeout)
      _off -> false
    end
  catch
    _kind, _reason -> false
  end

  @doc "Sends what is in the queue and waits up to `timeout` ms. `true` if everything was sent."
  @spec flush(non_neg_integer()) :: boolean()
  def flush(timeout \\ 2000) do
    Client.flush(timeout)
  catch
    _kind, _reason -> false
  end

  @doc """
  `flush/1` and then off: after it, the calls do nothing, and the flags decide with the latest rules,
  without asking Fita and without sending exposures.
  """
  @spec close(non_neg_integer()) :: boolean()
  def close(timeout \\ 2000), do: Client.stop(timeout)
end
