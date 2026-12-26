defmodule FitaSh.Lane do
  @moduledoc """
  A sending queue: logs, errors, events or traces, each with its own.

  It gathers items and sends them together, on whatever comes first: the interval (1 s), the limit of
  items (500) or of bytes (1 MB). With no connection, it keeps up to the queue limit (10 MB on the
  server) and tries again in 1 s, 2 s, 4 s… up to 5 min, honoring `Retry-After`. When full, it drops the
  lowest priority first (`debug`, then `info`), and errors are the last to go. A 4xx is dropped with a
  warning, without a retry: repeating a 401 doesn't fix it and would use up the app's network.

  **The mailbox is capped too.** Whoever pushes an item doesn't wait, so with the cores busy the items
  arrive faster than this process receives them. The pusher counts the bytes on the way, and beyond a
  quarter of the queue limit (half, for errors) the new item doesn't even leave.

  **Errors go up to 20 at once** (`:parallel`, `contract/sending.json`): Fita answers an error only once it is stored,
  about a second later, and one at a time a burst would still be in the queue when the app ends. After a failure a
  single request goes, to find out whether Fita is back, and the wait grows once per failure, not once per request
  that failed with it.

  The request runs in a separate process, so the queue keeps accepting items while the network answers.
  That process is marked as the SDK's own, and the tracing package doesn't trace it.
  """

  use GenServer

  alias FitaSh.Guard

  @max_backoff 5 * 60_000

  @type result :: :ok | {:retry, non_neg_integer() | nil} | {:refused, integer(), String.t()}

  defstruct [
    :send,
    :on_refused,
    :on_dropped,
    max_items: 500,
    max_bytes: 1024 * 1024,
    max_buffer: 10 * 1024 * 1024,
    interval: 1000,
    parallel: 1,
    # what waits, and what is on the network: the count and the bytes are of both
    items: :queue.new(),
    flying: %{},
    count: 0,
    bytes: 0,
    # one more on each failure: a request that left before it says nothing new about Fita
    round: 0,
    backoff: 0,
    wake_at: nil,
    timer: nil,
    waiters: [],
    closed: false,
    gauge: nil
  ]

  # the positions of the pushers' count: the bytes on the way, and how many items didn't fit
  @on_the_way 1
  @refused 2
  # in a queue with a small limit, what can always be on the way
  @way_at_least 64 * 1024

  @doc """
  Options: `:send` (takes the list of texts and returns `t:result/0`), `:on_refused` and
  `:on_dropped`, `:max_items`, `:max_bytes`, `:max_buffer`, `:interval` (ms) and `:parallel` (requests at once).
  """
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @doc "One more item, already in JSON. `priority`: 0 debug, 1 info, 2 warn, 3 error."
  @spec push(GenServer.server(), iodata(), 0..3) :: :ok
  def push(lane, text, priority) do
    text = IO.iodata_to_binary(text)

    if room?(:persistent_term.get({__MODULE__, lane}, nil), byte_size(text), priority),
      do: GenServer.cast(lane, {:push, text, priority}),
      else: :ok
  end

  defp room?(nil, _size, _priority), do: true

  defp room?({gauge, max_buffer}, size, priority) do
    waiting = :atomics.add_get(gauge, @on_the_way, size)
    limit = max(@way_at_least, div(max_buffer, if(priority >= 3, do: 2, else: 4)))

    # an item larger than the limit still goes, if it is the only one on the way
    if waiting <= limit or waiting == size do
      true
    else
      :atomics.sub(gauge, @on_the_way, size)
      :atomics.add(gauge, @refused, 1)
      false
    end
  end

  @doc "Sends what it has and waits up to `timeout` ms. `true` if the queue emptied."
  @spec flush(GenServer.server(), non_neg_integer()) :: boolean()
  def flush(lane, timeout) do
    GenServer.call(lane, {:flush, timeout}, timeout + 100)
  catch
    :exit, _ -> false
  end

  @doc "How many items are waiting to be sent."
  @spec size(GenServer.server()) :: non_neg_integer()
  def size(lane) do
    GenServer.call(lane, :size)
  catch
    :exit, _ -> 0
  end

  @doc "Accepts nothing more; what is already in the queue still goes out with a `flush/2`."
  def close(lane), do: GenServer.cast(lane, :close)

  @impl true
  def init(opts) do
    s = struct!(__MODULE__, Keyword.drop(opts, [:name]))
    gauge = :atomics.new(2, signed: true)

    # pushers find the count by the queue's name; a queue that goes down and comes back starts another
    :persistent_term.put({__MODULE__, opts[:name] || self()}, {gauge, s.max_buffer})
    {:ok, %{s | gauge: gauge}}
  end

  @impl true
  def handle_cast({:push, text, _priority}, %{closed: true} = s) do
    :atomics.sub(s.gauge, @on_the_way, byte_size(text))
    {:noreply, s}
  end

  def handle_cast({:push, text, priority}, s) do
    :atomics.sub(s.gauge, @on_the_way, byte_size(text))
    tell_dropped(s, :atomics.exchange(s.gauge, @refused, 0))

    s = %{
      s
      | items: :queue.in({text, priority}, s.items),
        count: s.count + 1,
        bytes: s.bytes + byte_size(text)
    }

    s = if s.bytes > s.max_buffer, do: shed(s), else: s

    s =
      if s.count >= s.max_items or s.bytes >= s.max_bytes,
        do: schedule(s, 0),
        else: schedule(s, s.interval)

    {:noreply, s}
  end

  def handle_cast(:close, s), do: {:noreply, %{s | closed: true}}

  @impl true
  def handle_call(:size, _from, s), do: {:reply, s.count, s}

  def handle_call({:flush, _timeout}, _from, %{count: 0} = s), do: {:reply, true, s}

  def handle_call({:flush, timeout}, from, s) do
    ref = make_ref()
    timer = Process.send_after(self(), {:flush_timeout, ref}, timeout)
    s = schedule(%{s | wake_at: nil, waiters: [{ref, from, timer} | s.waiters]}, 0)
    {:noreply, s}
  end

  @impl true
  def handle_info(:drain, s), do: {:noreply, drain(%{s | timer: nil})}

  def handle_info({:flush_timeout, ref}, s) do
    case List.keytake(s.waiters, ref, 0) do
      {{^ref, from, _timer}, rest} ->
        GenServer.reply(from, false)
        {:noreply, %{s | waiters: rest}}

      nil ->
        {:noreply, s}
    end
  end

  def handle_info({:DOWN, tag, :process, _pid, reason}, s) when is_map_key(s.flying, tag) do
    result = with {:sent, result} <- reason, do: result
    {:noreply, settle(s, tag, if(result == reason, do: {:retry, nil}, else: result))}
  end

  def handle_info(_other, s), do: {:noreply, s}

  # Full: the lowest priority leaves, from the oldest to the newest, until it is at 90% of the limit.
  # What is on the network stays.
  defp shed(s) do
    target = s.max_buffer * 0.9
    waiting = :queue.to_list(s.items)
    {items, bytes} = Enum.reduce(0..3, {waiting, s.bytes}, &shed(&1, &2, target))
    dropped = length(waiting) - length(items)
    tell_dropped(s, dropped)
    %{s | items: :queue.from_list(items), count: s.count - dropped, bytes: bytes}
  end

  defp shed(_priority, {items, bytes}, target) when bytes <= target, do: {items, bytes}

  defp shed(priority, {items, bytes}, target) do
    Enum.flat_map_reduce(items, bytes, fn {text, p} = item, bytes ->
      if bytes > target and p == priority,
        do: {[], bytes - byte_size(text)},
        else: {[item], bytes}
    end)
  end

  defp tell_dropped(_s, 0), do: :ok
  defp tell_dropped(%{on_dropped: nil}, _n), do: :ok
  defp tell_dropped(s, n), do: Guard.safe(fn -> s.on_dropped.(n) end)

  defp schedule(s, ms) do
    now = now()
    at = if s.wake_at, do: max(now + ms, s.wake_at), else: now + ms

    # the one already scheduled will do, unless it is for right now
    if s.timer != nil and ms > 0 do
      s
    else
      if s.timer, do: Process.cancel_timer(s.timer)
      %{s | timer: Process.send_after(self(), :drain, max(0, at - now))}
    end
  end

  # as many requests as fit, or a single one while Fita hasn't answered well since a failure
  defp drain(s) do
    most = if s.backoff > 0, do: 1, else: s.parallel

    if :queue.is_empty(s.items) or map_size(s.flying) >= most,
      do: wake_waiters(s),
      else: s |> take_off() |> drain()
  end

  defp take_off(s) do
    {batch, items} = take(s.items, s, [], 0, 0)
    send_fun = s.send
    texts = Enum.map(batch, &elem(&1, 0))

    # the result is the reason it ends with: the monitor brings it, and also a process that died halfway
    {_pid, tag} =
      spawn_monitor(fn ->
        # the SDK's own request: out of tracing and of any scope of the app
        Guard.quiet()
        # an error here would become a log of the emulator, in the app's name
        result = Guard.safe(fn -> send_fun.(texts) end)
        exit({:sent, result || {:retry, nil}})
      end)

    %{s | items: items, flying: Map.put(s.flying, tag, {batch, s.round})}
  end

  # only the batch, and not the whole queue: with Fita down, it has tens of thousands of items
  defp take(items, s, batch, count, size) do
    with true <- count < s.max_items,
         {:value, {text, _priority} = item} <- :queue.peek(items),
         true <- count == 0 or size + byte_size(text) <= s.max_bytes do
      take(:queue.drop(items), s, [item | batch], count + 1, size + byte_size(text))
    else
      _enough -> {Enum.reverse(batch), items}
    end
  end

  defp settle(s, tag, {:retry, retry_after}) do
    {{batch, round}, flying} = Map.pop!(s.flying, tag)
    # back to the front, in the order they had
    items = batch |> Enum.reverse() |> Enum.reduce(s.items, &:queue.in_r/2)
    s = %{s | items: items, flying: flying}

    if round == s.round do
      backoff = min(@max_backoff, if(s.backoff > 0, do: s.backoff * 2, else: 1000))
      wait = if is_integer(retry_after) and retry_after > 0, do: retry_after, else: backoff
      schedule(%{s | backoff: backoff, wake_at: now() + wait, round: s.round + 1}, 0)
    else
      schedule(s, 0)
    end
  end

  defp settle(s, tag, result) do
    {{batch, _round}, flying} = Map.pop!(s.flying, tag)
    bytes = Enum.reduce(batch, 0, fn {text, _priority}, sum -> sum + byte_size(text) end)

    s = %{
      s
      | flying: flying,
        count: s.count - length(batch),
        bytes: s.bytes - bytes,
        backoff: 0,
        wake_at: nil
    }

    case result do
      {:refused, status, code} when is_function(s.on_refused, 2) ->
        Guard.safe(fn -> s.on_refused.(status, code) end)

      _ok ->
        :ok
    end

    drain(s)
  end

  defp wake_waiters(%{count: 0, waiters: [_ | _] = waiters} = s) do
    for {_ref, from, timer} <- waiters do
      Process.cancel_timer(timer)
      GenServer.reply(from, true)
    end

    %{s | waiters: []}
  end

  defp wake_waiters(s), do: s

  defp now, do: System.monotonic_time(:millisecond)
end
