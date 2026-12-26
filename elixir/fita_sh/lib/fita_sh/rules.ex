defmodule FitaSh.Rules do
  @moduledoc """
  The flag rules in memory: `GET /v1/flags/rules?env=<environment>` every 30 s (±10%), with the
  `If-None-Match` of the last `ETag`. The decision is local (`FitaSh.Flags`), right away, reading the ETS
  table; this process only keeps it current.

  Without an answer, it tries again in 1 s, 2 s, 4 s… up to 5 min, and the flags go on with the last rule
  stored (or the `fallback`, before the first one). A rejected key (401, 403) warns and waits 5 min. Rules in a
  shape this SDK doesn't know (`FitaSh.Flags.read/1`) aren't used: the last ones stay, with a warning.
  """

  use GenServer

  alias FitaSh.{Flags, Guard, Http, Lanes}

  @max_backoff 5 * 60_000

  @doc "Starts the process that fetches the rules."
  def start_link(config), do: GenServer.start_link(__MODULE__, config, name: __MODULE__)

  @doc "Waits up to `timeout` ms for the rules. `true` if they arrived."
  @spec await(non_neg_integer()) :: boolean()
  def await(timeout) do
    GenServer.call(__MODULE__, {:await, timeout}, timeout + 1000)
  catch
    :exit, _ -> false
  end

  @impl true
  def init(config) do
    Guard.enter()
    send(self(), :fetch)

    {:ok,
     %{
       config: config,
       etag: nil,
       backoff: 0,
       loaded: false,
       waiters: [],
       fetching: nil,
       timer: nil
     }}
  end

  @impl true
  def handle_call({:await, _timeout}, _from, %{loaded: true} = s), do: {:reply, true, s}

  def handle_call({:await, timeout}, from, s) do
    ref = make_ref()
    timer = Process.send_after(self(), {:await_timeout, ref}, timeout)
    {:noreply, %{s | waiters: [{ref, from, timer} | s.waiters]}}
  end

  @impl true
  def handle_info(:fetch, %{fetching: nil} = s) do
    config = s.config
    etag = s.etag
    parent = self()
    tag = make_ref()

    {_pid, monitor} =
      spawn_monitor(fn ->
        Guard.quiet()
        Guard.enter()
        send(parent, {tag, fetch(config, etag)})
      end)

    {:noreply, %{s | fetching: {tag, monitor}, timer: nil}}
  end

  def handle_info(:fetch, s), do: {:noreply, s}

  def handle_info({tag, result}, %{fetching: {tag, monitor}} = s) do
    Process.demonitor(monitor, [:flush])
    {:noreply, settle(%{s | fetching: nil}, result)}
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, %{fetching: {_tag, monitor}} = s) do
    {:noreply, settle(%{s | fetching: nil}, :error)}
  end

  def handle_info({:await_timeout, ref}, s) do
    case List.keytake(s.waiters, ref, 0) do
      {{^ref, from, _timer}, rest} ->
        GenServer.reply(from, s.loaded)
        {:noreply, %{s | waiters: rest}}

      nil ->
        {:noreply, s}
    end
  end

  def handle_info(_other, s), do: {:noreply, s}

  defp fetch(config, etag) do
    headers = fn ->
      Lanes.auth_headers(config.key) ++ if(etag, do: [{"if-none-match", etag}], else: [])
    end

    url = config.host <> "/v1/flags/rules?env=" <> URI.encode_www_form(config.env)

    case Http.get(url, headers) do
      {:ok, 304, _headers, _body} -> :not_modified
      {:ok, status, headers, body} when status in 200..299 -> parse(body, headers)
      {:ok, status, _headers, _body} when status in [401, 403] -> {:refused, status}
      _other -> :error
    end
  catch
    _kind, _reason -> :error
  end

  defp parse(body, headers) do
    case JSON.decode(body) do
      {:ok, body} ->
        with {:ok, flags} <- Flags.read(body) do
          {:ok, Enum.map(flags, &{&1["key"], &1}), etag(headers)}
        end

      _not_json ->
        :error
    end
  end

  defp etag(headers),
    do: Enum.find_value(headers, fn {k, v} -> if String.downcase(k) == "etag", do: v end)

  defp settle(s, :not_modified), do: loaded(s) |> next(interval(s))

  defp settle(s, {:ok, flags, etag}) do
    keys = MapSet.new(flags, &elem(&1, 0))
    :ets.insert(:fita_sh_rules, flags)

    for {key, _flag} <- :ets.tab2list(:fita_sh_rules),
        not MapSet.member?(keys, key),
        do: :ets.delete(:fita_sh_rules, key)

    loaded(%{s | etag: etag}) |> next(interval(s))
  end

  # without the ETag, so that the next answer comes whole, and not a 304 that keeps these out
  defp settle(s, :refused) do
    Guard.warn(
      "flags:schema",
      "flags: Fita sent the rules in a format this version of the SDK doesn't know, and they weren't used: the flags go on with the last ones it understood. Update the SDK."
    )

    next(s, interval(s))
  end

  defp settle(s, {:refused, status}) do
    Guard.warn(
      "refused:flags:#{status}",
      "flags: the key was rejected (#{status}); the flags answer with the fallback. Trying again in 5 min."
    )

    next(s, 5 * 60_000)
  end

  defp settle(s, :error) do
    backoff = min(@max_backoff, if(s.backoff > 0, do: s.backoff * 2, else: 1000))
    next(%{s | backoff: backoff}, backoff)
  end

  defp loaded(s) do
    for {_ref, from, timer} <- s.waiters do
      Process.cancel_timer(timer)
      GenServer.reply(from, true)
    end

    %{s | loaded: true, backoff: 0, waiters: []}
  end

  defp interval(s), do: round(s.config.flags_interval * (0.9 + :rand.uniform() * 0.2))

  defp next(s, ms) do
    if s.timer, do: Process.cancel_timer(s.timer)
    %{s | timer: Process.send_after(self(), :fetch, ms)}
  end
end
