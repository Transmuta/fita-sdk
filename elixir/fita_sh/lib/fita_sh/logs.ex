defmodule FitaSh.Logs do
  @moduledoc """
  A log: the caller's fields with the SDK's on top (the service, the environment, the user, the flag
  variants and the active span), so that no field from the app passes for one of them.
  """

  alias FitaSh.{Bridge, Client, Config, Fields, Outbox, Redact, Scope, Text}

  @doc "Sends a log. `origin` is where it came from (`logger` for what the app wrote through the `Logger`)."
  @spec log(atom(), term(), term(), String.t() | nil) :: :ok
  def log(level, message, fields, origin \\ nil) do
    with %{} = config <- Client.config(),
         name = Atom.to_string(level),
         n when is_integer(n) <- Config.level(name),
         true <- n >= config.min_level do
      data =
        fields
        |> Fields.new()
        |> Map.merge(context(config))
        |> Map.merge(%{
          "dt" => Outbox.now(),
          "level" => name,
          "message" => text(message, config.policy)
        })
        |> Fields.put_if("logger", origin)

      Outbox.push(config, :fita_sh_logs, :log, data, n, &Text.encode!/1)
    end

    :ok
  end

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
