defmodule FitaSh.LogLine do
  @moduledoc """
  A log line the app wrote as JSON (`contract/log-lines.json`): the object becomes a log with its own message, level
  and fields. Whoever logs `Logger.info(JSON.encode!(%{message: ..., severity: ...}))` had the whole JSON as the
  message: no field could be filtered, and a `"severity":"warning"` arrived as `info`. An object without a message
  keeps the line as the message, and still gets its level and fields. Fita does the same at the door, for the line
  that arrives from a collector.
  """

  @max_bytes 65_536
  # the names the loggers give each part, in order
  @message ~w(message msg @m short_message)
  @level ~w(level severity lvl levelname loglevel @l log.level)
  @time ~w(timestamp time ts @t @timestamp)
  @envelope @message ++ @level ++ @time

  @levels %{
    debug: ~w(debug dbug trace verbose silly fine finer finest),
    info: ~w(info information informational notice http log config),
    warn: ~w(warn warning),
    error: ~w(error eror err severe fatal panic dpanic crit critical alert emerg emergency)
  }
  @level_of for {level, names} <- @levels, name <- names, into: %{}, do: {name, level}

  @doc "The names of the message, of the level and of the time, and the level of each name."
  @spec names() :: map()
  def names, do: %{message: @message, level: @level, time: @time, levels: @level_of}

  @type level :: :debug | :info | :warn | :error

  @doc """
  The log in a JSON line, or `:text` when the line isn't one (it stays as it came). `level` is the one the line came
  with, used when the object doesn't say its own.
  """
  @spec read(String.t(), level()) ::
          {:ok, %{message: String.t(), level: level(), fields: map()}} | :text
  def read(line, level) when is_binary(line) and byte_size(line) <= @max_bytes * 2 do
    text = String.trim(line)

    with true <- byte_size(text) <= @max_bytes,
         true <- String.starts_with?(text, "{") and String.ends_with?(text, "}"),
         {:ok, %{} = map} <- JSON.decode(text) do
      {:ok,
       %{
         message: Enum.find_value(@message, text, &present(map[&1])),
         level: Enum.find_value(@level, level, &level(map[&1])),
         fields: Map.drop(map, @envelope)
       }}
    else
      _not_a_line -> :text
    end
  end

  def read(_line, _level), do: :text

  defp present(text) when is_binary(text) and text != "", do: text
  defp present(_none), do: nil

  defp level(number) when is_number(number) and number >= 50, do: :error
  defp level(number) when is_number(number) and number >= 40, do: :warn
  defp level(number) when is_number(number) and number >= 30, do: :info
  defp level(number) when is_number(number), do: :debug
  defp level(name) when is_binary(name), do: @level_of[String.downcase(name)]
  defp level(_other), do: nil
end
