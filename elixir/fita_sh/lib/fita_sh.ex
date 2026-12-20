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
  before sending, with no option to let them through, even in the text of an object
  (`"login \#{inspect(body)}"`). CPF, CNPJ and card numbers too, by default; that can be adjusted with
  `redact: [allow: ..., patterns: false]`.
  """

  alias FitaSh.{Analytics, Bridge, Capture, Client, Decisions}
  alias FitaSh.{Guard, Logs, Metrics, Rules, Scope}

  @type fields :: map() | keyword()

  @doc """
  Starts the SDK with these options, for code that doesn't use the application configuration (a
  script, a test). The environment variables (`FITA_KEY`, `FITA_REGION`, `FITA_HOST`, `FITA_SERVICE`,
  `FITA_ENV`, `FITA_RELEASE`, `FITA_LOG_LEVEL`, `FITA_SAMPLE_RATE`, `FITA_METRICS`,
  `FITA_ENABLED`) win over the code. If it is already running, the first configuration stands.

  Options: `:key`, `:region`, `:host`, `:service`, `:env`, `:release`, `:log_level`,
  `:sample_rate`, `:metrics`, `:batch`, `:enabled`, `:redact`, `:before_send`, `:logger`,
  `:capture_crashes`, `:capture_user`, `:flush_on_exit`, `:buffer_bytes` and `:flags_interval`
  (see `FitaSh.Config`).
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
    Guard.run(level, :ok, fn -> Logs.log(level, message, fields) end)
  end

  @doc """
  Sends an error. Returns the event id (the same one Fita shows), or `nil` with the SDK off.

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
      stacktrace =
        case Keyword.get(opts, :stacktrace) do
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
  Says who the user is (`email` and `company`). Inside `with_user/2` for the same user, the email and
  the company also apply to the flags.
  """
  @spec identify(String.t() | integer(), fields()) :: :ok
  def identify(id, traits \\ %{}) do
    Guard.run(:identify, :ok, fn -> Analytics.identify(id, traits) end)
  end

  @doc "A custom event. The `revenue` property, in Brazilian reais, becomes revenue."
  @spec track(String.t(), fields()) :: :ok
  def track(event, properties \\ %{}) do
    Guard.run(:track, :ok, fn -> Analytics.track(event, properties) end)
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
  @spec metric(String.t() | atom(), number(), fields(), keyword()) :: :ok
  def metric(name, value, labels \\ %{}, opts \\ []) do
    Guard.run(:metric, :ok, fn ->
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
      case Decisions.decide(to_string(name)) do
        nil -> fallback
        %{kind: "config", value: value} -> value
        decision -> decision.variant
      end
    end)
  end

  @doc """
  Runs `fun` on behalf of the user `id`: the flags, logs, errors, events and the active span inside it
  carry that user. Keeps the user in the process dictionary and removes it at the end, even on error.
  The tasks the block waits for (`Task.async`, `Task.async_stream`, `Task.Supervisor.async` and the
  like) inherit the user; a detached task (`Task.start`, `Task.Supervisor.start_child`) and other
  processes don't: use `FitaSh.with_user/2` again inside them (see `FitaSh.Scope`).
  """
  @spec with_user(String.t() | integer(), (-> result)) :: result when result: term()
  def with_user(id, fun) when is_function(fun, 0) do
    case Guard.run(:with_user, "", fn -> Scope.id_text(id) end) do
      "" ->
        fun.()

      user ->
        Scope.run(%{user: %{id: user}, flags: %{}}, fn ->
          Guard.run(:with_user, :ok, fn -> Bridge.call(:on_user, [user]) end)
          fun.()
        end)
    end
  end

  def with_user(_id, _not_a_function), do: nil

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
