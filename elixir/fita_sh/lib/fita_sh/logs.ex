defmodule FitaSh.Logs do
  @moduledoc """
  A log: the caller's fields with the SDK's on top (the service, the environment, the user, the flag
  variants and the active span), so that no field from the app passes for one of them. It is also
  a step of the request (`FitaSh.Context`), and counts for the burst cap (`FitaSh.Burst`).
  """

  alias FitaSh.{Bridge, Burst, Client, Config, Context, Fields, Guard, Outbox, Redact, Scope, Text}
  alias FitaSh.Redact.QueryLog

  @crumb_levels %{debug: "debug", info: "info", warn: "warning", warning: "warning", error: "error"}
  @max_crumb 300
  # an unusual space may be part of a secret, and as a plain one it would end it before the redaction
  @spaces [" ", "\t", "\n", "\v", "\f", "\r"]

  @doc "Sends a log. `origin` is where it came from (`logger` for what the app wrote through the `Logger`)."
  @spec log(atom(), term(), term(), String.t() | nil) :: :ok
  def log(level, message, fields, origin \\ nil) do
    with %{} = config <- Client.config(),
         name = Atom.to_string(level),
         n when is_integer(n) <- Config.level(name),
         true <- n >= config.min_level do
      message = text(message, config.policy)
      context = Context.get()
      fields = fields(context, fields)

      if context && config.breadcrumbs.on,
        do: Context.add(crumb(level, message, origin || fields["logger"], config.policy))

      {keep?, dropped} = Burst.admit(config.burst, n >= 2)
      if dropped > 0, do: say_dropped(config, dropped)
      if keep?, do: send_log(config, name, n, message, fields, origin)
    end

    :ok
  end

  defp fields(nil, fields), do: Fields.of_log(fields)
  defp fields(%{fields: around}, fields), do: Map.merge(around, Fields.of_log(fields))

  defp send_log(config, level, priority, message, fields, origin) do
    data =
      fields
      |> Map.merge(context(config))
      |> Map.merge(%{"dt" => Outbox.now(), "level" => level, "message" => message})
      |> Fields.put_if("logger", origin)

    Outbox.push(config, :fita_sh_logs, :log, data, priority, &Text.encode!/1)
  end

  @doc "The SDK's own log with what the burst cap dropped, which doesn't count against it."
  @spec say_dropped(Config.t(), pos_integer()) :: :ok
  def say_dropped(config, n) do
    Guard.warn(
      "burst",
      "#{Burst.message(n)} (the burst option). The ones over it don't reach Fita."
    )

    send_log(config, "warn", 2, Burst.message(n), %{"fita.dropped" => n}, nil)
  end

  # The step is the log's level and message, in one line and without its fields. What a driver writes in it is hidden
  # first: in one line and cut, a password would lose the `@` that ends it, and Postgres's lines the break that starts
  # them, and the redaction before sending would let them through.
  defp crumb(level, message, logger, policy) do
    %{
      "category" => "log",
      "level" => @crumb_levels[level],
      "message" =>
        message |> Redact.driver_text(policy, %{query: QueryLog.logger?(logger)}) |> line()
    }
  end

  # one with no line break and that fits is already a line
  defp line(message) when byte_size(message) <= @max_crumb do
    if :binary.match(message, ["  " | tl(@spaces)]) == :nomatch,
      do: String.trim(message, " "),
      else: joined(message)
  end

  defp line(message) do
    line = message |> String.slice(0, 4 * @max_crumb) |> joined()

    if String.length(line) > @max_crumb,
      do: String.slice(line, 0, @max_crumb - 1) <> "…",
      else: line
  end

  defp joined(text), do: text |> String.split(@spaces, trim: true) |> Enum.join(" ")

  # The message should be a text. A term in its place becomes text without the value of the fields with a
  # sensitive name: once written, the redaction wouldn't find the password inside it.
  defp text(message, _policy) when is_binary(message), do: message
  defp text(message, policy), do: message |> Redact.scrub(policy) |> Text.describe()

  defp context(config) do
    scope = Scope.get()

    %{"service" => config.service, "env" => config.env}
    |> Fields.put_if("release", config.release)
    |> Fields.put_if("user_id", scope && scope.user.id)
    |> Map.merge(Scope.flag_fields(scope))
    |> Map.merge(Bridge.trace_fields() || %{})
  end
end
