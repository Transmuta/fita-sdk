defmodule FitaSh.Outbox do
  @moduledoc """
  The path of every log, error and event to the queue: the app's `before_send`, the redaction and, last,
  the text. The order is the guarantee: the redaction (`FitaSh.Redact`) runs after `before_send`, and
  whatever that puts back is redacted too.

  In `development`, the item stops here: it goes to the console, already redacted, and not to Fita.
  """

  alias FitaSh.{Guard, Lane, Redact}

  @doc """
  Puts an item in the queue `lane`. `to_text` writes the redacted data; `priority` is the order in which a
  full queue drops it (`FitaSh.Lane.push/3`).
  """
  @spec push(FitaSh.Config.t(), atom(), atom(), map(), 0..3, (map() -> String.t())) :: :ok
  def push(config, lane, type, data, priority, to_text) do
    case before_send(config.before_send, %{type: type, data: data}) do
      %{data: %{} = data} ->
        clean = Redact.redact_item(type, data, config.policy)

        if config.dry_run,
          do: IO.puts("[fita] (development, not sent) #{type} #{inspect(clean, limit: 50)}"),
          else: Lane.push(lane, to_text.(clean), priority)

      _dropped ->
        :ok
    end
  end

  defp before_send(nil, item), do: item

  defp before_send(fun, item) do
    fun.(item)
  catch
    kind, reason ->
      Guard.warn(
        "before_send",
        "before_send raised an error, and the item was sent without it: #{Guard.banner(kind, reason)}"
      )

      item
  end

  @doc "The current time, as it goes in the `dt` of logs and events."
  @spec now() :: String.t()
  def now, do: DateTime.utc_now() |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()
end
