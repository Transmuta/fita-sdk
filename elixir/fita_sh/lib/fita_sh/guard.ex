defmodule FitaSh.Guard do
  @moduledoc """
  What keeps the SDK out of the app's way: the internal error that stops here, the warning that doesn't
  flood the log, and the mark of the processes that belong to the SDK itself.

    * **the internal error** (`run/3`) becomes a warning and the fallback answer, and never reaches the
      caller;
    * **the warning** (`warn/2`) goes out through the `Logger` in the `[:fita_sh]` domain, which the
      `Logger` capture ignores, at most once a minute per topic, and never carries the key;
    * **inside the SDK** (`inside?/0`): a log or an error written while an SDK call runs, or in one of
      its processes, doesn't come back to the SDK, which would loop;
    * **out of tracing** (`quiet/0`): a process that sends data to Fita doesn't become a span, which
      would become another send. The tracing package reads the mark (`FitaSh.Tracing.Sampler`).
  """

  alias FitaSh.{Client, KeyFilter, Keys}

  @inside :"$fita_sh_inside"
  @quiet :"$fita_sh_quiet"
  @warn_every 60_000

  @doc """
  Runs `fun` as SDK code: an error becomes a warning and `fallback`, and whatever happens inside it (a
  log, an error) doesn't come back to the SDK.
  """
  @spec run(atom(), term(), (-> term())) :: term()
  def run(name, fallback, fun) do
    if inside?() do
      fallback
    else
      enter()

      try do
        fun.()
      catch
        kind, reason ->
          failed(name, "in #{name}", kind, reason)
          fallback
      after
        leave()
      end
    end
  end

  @doc "Runs `fun` and swallows the error, without a warning: for cleanup that can fail harmlessly."
  @spec safe((-> term())) :: term()
  def safe(fun) do
    fun.()
  catch
    _kind, _reason -> nil
  end

  @doc "Is this process inside the SDK?"
  @spec inside?() :: boolean()
  def inside?, do: Process.get(@inside) == true

  @doc "From here on, this process is inside the SDK."
  def enter, do: Process.put(@inside, true)

  @doc "This process belongs to the app again."
  def leave, do: Process.delete(@inside)

  @doc "The spans of this process stay out of the traces."
  def quiet, do: Process.put(@quiet, true)

  @doc "Is this process out of tracing?"
  @spec quiet?() :: boolean()
  def quiet?, do: Process.get(@quiet) == true

  @doc "The warning of an internal error. `where` completes the sentence: `in info`, `in the metrics`."
  @spec failed(atom(), String.t(), Exception.kind(), term()) :: :ok
  def failed(name, where, kind, reason),
    do:
      warn(
        "internal:#{name}",
        "internal error #{where}, the app carries on: #{banner(kind, reason)}"
      )

  @doc "A warning in the `Logger`, at most one a minute per topic."
  @spec warn(String.t(), String.t()) :: :ok
  def warn(topic, message) do
    if turn_to_warn?({:warned, topic}, System.monotonic_time(:millisecond)),
      do: :logger.warning(~c"[fita] ~ts", [without_key(message)], %{domain: [:fita_sh]})

    :ok
  catch
    _kind, _reason -> :ok
  end

  # Without the application there is no table: a warning of this kind (a call before the SDK started) goes once.
  defp turn_to_warn?(key, now) do
    if :ets.whereis(:fita_sh_state) == :undefined,
      do: not :persistent_term.get(key, false) and :persistent_term.put(key, true) == :ok,
      else: turn?(key, now)
  end

  # Two processes with the same topic at the same time: only one warns.
  defp turn?(key, now) do
    case :ets.lookup_element(:fita_sh_state, key, 2, nil) do
      nil ->
        :ets.insert_new(:fita_sh_state, {key, now})

      last when last <= now - @warn_every ->
        1 == :ets.select_replace(:fita_sh_state, [{{key, last}, [], [{{{:const, key}, now}}]}])

      _recent ->
        false
    end
  end

  # The text of an error can carry the term that caused it (KeyError carries the whole map).
  defp without_key(message) do
    case Client.config() do
      nil -> message
      config -> KeyFilter.scrub(message, Keys.reveal(config.key))
    end
  end

  @doc "The reason of an error in one line, capped. The error's message is the app's, and can break too."
  @spec banner(Exception.kind(), term()) :: String.t()
  def banner(kind, reason) do
    kind |> Exception.format_banner(reason) |> String.slice(0, 300)
  catch
    _kind, _reason -> "the reason can't be read"
  end
end
