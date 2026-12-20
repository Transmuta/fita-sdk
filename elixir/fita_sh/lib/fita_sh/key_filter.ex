defmodule FitaSh.KeyFilter do
  @moduledoc """
  The key kept out of the crash reports that aren't the SDK's.

  In the SDK's processes, the key only exists inside a function (`FitaSh.Keys.seal/1`), which no log
  opens. But the sending goes through Erlang's HTTP client, and that needs the real header: the
  connection process keeps the request in its state, and its crash would write the `Authorization` to the
  app's log.

  This is a primary `:logger` filter, which runs before any handler and before Elixir's text. It only
  looks at Erlang's reports (crashes, supervision) written by the processes of the SDK, of the HTTP
  client and of TLS, and replaces the key with `[redacted]`. Every other log goes straight through,
  unread.
  """

  alias FitaSh.{Keys, Redact}

  @id :fita_sh_key
  # who is at the top of the supervision of the processes the key goes through
  @roots [FitaSh.Supervisor, :inets_sup, :ssl_sup]

  @doc "Installs the filter for this key (sealed)."
  @spec install(Keys.sealed()) :: :ok
  def install(key) do
    remove()
    :logger.add_primary_filter(@id, {&__MODULE__.filter/2, key})
  end

  @doc "Removes the filter."
  @spec remove() :: :ok
  def remove do
    _ = :logger.remove_primary_filter(@id)
    :ok
  end

  @doc false
  def filter(%{msg: msg, meta: %{error_logger: _} = meta} = event, key) do
    if ours?(meta) do
      secret = Keys.reveal(key)
      %{event | msg: scrub(msg, secret), meta: scrub(meta, secret)}
    else
      :ignore
    end
  catch
    # when in doubt, the report doesn't go out
    _kind, _reason -> :stop
  end

  def filter(_event, _key), do: :ignore

  # The report is written by the crashing process itself, or by its supervisor. The one of a detached
  # process (unsupervised) comes from the emulator, and is small: it always goes through the replacement.
  defp ours?(%{error_logger: %{emulator: true}}), do: true

  defp ours?(_meta) do
    Enum.any?(Process.get(:"$ancestors", []), &(&1 in @roots)) or
      match?({:registered_name, name} when name in @roots, Process.info(self(), :registered_name))
  end

  @doc "The same term, with the key replaced by `[redacted]` in every text of it."
  @spec scrub(term(), String.t()) :: term()
  def scrub(term, secret) when is_binary(term) do
    if :binary.match(term, secret) == :nomatch,
      do: term,
      else: String.replace(term, secret, Redact.redacted())
  end

  def scrub([], _secret), do: []

  def scrub(list, secret) when is_list(list) do
    case charlist(list) do
      nil -> cells(list, secret)
      text -> if String.contains?(text, secret), do: ~c"#{scrub(text, secret)}", else: list
    end
  end

  def scrub(term, secret) when is_tuple(term),
    do: term |> Tuple.to_list() |> Enum.map(&scrub(&1, secret)) |> List.to_tuple()

  # structs too, without going through their protocols
  def scrub(term, secret) when is_map(term),
    do: :maps.from_list(for {k, v} <- :maps.to_list(term), do: {scrub(k, secret), scrub(v, secret)})

  def scrub(term, _secret), do: term

  # the list may not end in []
  defp cells([head | tail], secret), do: [scrub(head, secret) | cells(tail, secret)]
  defp cells([], _secret), do: []
  defp cells(tail, secret), do: scrub(tail, secret)

  defp charlist(list) do
    if List.ascii_printable?(list), do: List.to_string(list)
  rescue
    _not_proper -> nil
  end
end
