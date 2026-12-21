defmodule FitaSh.LogLine do
  @moduledoc """
  A log line the app wrote as JSON (`contract/log-lines.json`): the object with `message` or `msg` becomes a log
  with its own message, level and fields. Whoever logs `Logger.info(JSON.encode!(%{message: ..., severity: ...}))`
  had the whole JSON as the message: no field could be filtered, and a `"severity":"warning"` arrived as `info`.
  Fita does the same at the door, for the line that arrives from a collector.
  """

  @max_bytes 65_536
  @envelope ~w(message msg level severity time timestamp)

  @levels %{
    "debug" => :debug,
    "trace" => :debug,
    "info" => :info,
    "notice" => :info,
    "http" => :info,
    "log" => :info,
    "warn" => :warn,
    "warning" => :warn,
    "error" => :error,
    "err" => :error,
    "fatal" => :error,
    "crit" => :error,
    "critical" => :error,
    "alert" => :error,
    "emerg" => :error,
    "emergency" => :error
  }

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
         {:ok, %{} = map} <- JSON.decode(text),
         message when is_binary(message) <- message(map) do
      {:ok,
       %{
         message: message,
         level: level(map["level"]) || level(map["severity"]) || level,
         fields: Map.drop(map, @envelope)
       }}
    else
      _not_a_line -> :text
    end
  end

  def read(_line, _level), do: :text

  defp message(map), do: Enum.find([map["message"], map["msg"]], &(is_binary(&1) and &1 != ""))

  defp level(number) when is_number(number) and number >= 50, do: :error
  defp level(number) when is_number(number) and number >= 40, do: :warn
  defp level(number) when is_number(number) and number >= 30, do: :info
  defp level(number) when is_number(number), do: :debug
  defp level(name) when is_binary(name), do: @levels[String.downcase(name)]
  defp level(_other), do: nil
end
