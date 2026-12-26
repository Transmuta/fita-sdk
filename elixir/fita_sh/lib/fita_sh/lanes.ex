defmodule FitaSh.Lanes do
  @moduledoc """
  The SDK's five queues (`FitaSh.Lane`): where each one sends to, the format of the body, the size and
  the warnings for a rejection and for a full queue. Each has its own so that one queue doesn't hold up
  the others: a plan without Logs rejects the logs, and the errors carry on.

  The key arrives sealed (`FitaSh.Keys.seal/1`) and is only opened inside `FitaSh.Http`, which takes the
  headers in a function: no process state shows it.
  """

  alias FitaSh.{Client, Guard, Http, Keys, Lane, Running}

  @names [:fita_sh_logs, :fita_sh_errors, :fita_sh_events, :fita_sh_traces, :fita_sh_metrics]

  @doc "Starts the queues in the SDK's supervision. One that is already up stays."
  @spec start(FitaSh.Config.t()) :: :ok
  def start(config), do: Enum.each(specs(config), &Running.start_child/1)

  defp specs(%{batch: %{max_items: items}, buffer_bytes: buffer} = config) do
    quarter = div(buffer, 4)
    list = &json(config, &1, "[", "]")
    otlp = &json(config, &1, ~s({"#{&2}":[), "]}")
    traces = otlp.("/v1/traces", "resourceSpans")
    metrics = otlp.("/v1/metrics", "resourceMetrics")

    [
      spec(config, :fita_sh_logs, "logs", list.("/v1/logs"), max_items: items, max_buffer: buffer),
      spec(config, :fita_sh_events, "events", list.("/v1/events"),
        max_items: items,
        max_buffer: quarter
      ),
      # one error per request, right away and up to 20 at once: it is what people most want to see
      spec(config, :fita_sh_errors, "errors", envelope(config),
        max_items: 1,
        max_buffer: quarter,
        interval: 0,
        parallel: 20
      ),
      spec(config, :fita_sh_traces, "traces", traces,
        max_items: min(items, 100),
        max_buffer: quarter
      ),
      # an item here is a resourceMetrics with up to 500 points
      spec(config, :fita_sh_metrics, "metrics", metrics,
        max_items: min(items, 20),
        max_buffer: quarter
      )
    ]
  end

  # `what` is the queue's name in the warnings
  defp spec(%{batch: batch}, name, what, send, opts) do
    defaults = [
      name: name,
      max_bytes: batch.max_bytes,
      interval: batch.interval,
      send: send,
      on_refused: &refused(what, &1, &2),
      on_dropped: &dropped(what, &1)
    ]

    Supervisor.child_spec({Lane, Keyword.merge(defaults, opts)}, id: name)
  end

  defp json(%{host: host, key: key}, path, open, close) do
    fn items ->
      body = open <> Enum.join(items, ",") <> close
      Http.post(host <> path, fn -> auth_headers(key) end, "application/json", body)
    end
  end

  # The Sentry envelope: the key goes in its header, and each request carries a single error.
  defp envelope(%{host: host, key: key}) do
    agent = Client.user_agent()

    headers = fn ->
      auth = "Sentry sentry_version=7, sentry_key=#{Keys.reveal(key)}, sentry_client=#{agent}"
      [{"x-sentry-auth", auth}, {"user-agent", agent}]
    end

    fn [item] ->
      Http.post(host <> "/api/1/envelope/", headers, "application/x-sentry-envelope", item)
    end
  end

  @doc "The headers of a request. Only built inside `FitaSh.Http`, which takes the function."
  @spec auth_headers(Keys.sealed()) :: [{String.t(), String.t()}]
  def auth_headers(key),
    do: [
      {"authorization", "Bearer " <> Keys.reveal(key)},
      {"user-agent", Client.user_agent()}
    ]

  defp refused(what, status, code) do
    hint =
      cond do
        status == 401 ->
          "the key was rejected; check FITA_KEY"

        status == 403 ->
          "rejected (#{code}): the plan doesn't have the product, the workspace is stopped or the key isn't meant for this"

        status in 300..399 ->
          "the address redirected (#{status}), and the SDK doesn't follow redirects; check FITA_HOST"

        true ->
          "rejected (#{status} #{code})"
      end

    Guard.warn(
      "refused:#{what}:#{status}",
      "#{what}: #{hint}. What was rejected isn't sent again."
    )
  end

  defp dropped(what, n) do
    Guard.warn(
      "dropped:#{what}",
      "the #{what} queue is full (is Fita not responding?): #{n} items dropped, the lowest level first."
    )
  end

  @doc """
  Sends what is in all the queues, at the same time, and waits up to `timeout` ms. `true` if all of them
  emptied.
  """
  @spec flush(non_neg_integer()) :: boolean()
  def flush(timeout) do
    @names
    |> Enum.map(fn lane -> Task.async(fn -> Lane.flush(lane, timeout) end) end)
    # the queue answers within its own timeout; the slack is for the answer to arrive
    |> Task.yield_many(timeout + 150)
    |> Enum.map(fn
      {_task, {:ok, sent?}} -> sent? == true
      {task, _other} -> Task.shutdown(task, :brutal_kill) && false
    end)
    |> Enum.all?()
  end

  @doc "The queues stop accepting items."
  @spec close() :: :ok
  def close, do: Enum.each(@names, &Lane.close/1)
end
