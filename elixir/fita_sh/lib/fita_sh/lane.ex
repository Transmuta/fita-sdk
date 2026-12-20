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
    items: :queue.new(),
    count: 0,
    bytes: 0,
    next_id: 0,
    sending: nil,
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
  `:on_dropped`, `:max_items`, `:max_bytes`, `:max_buffer` and `:interval` (ms).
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
      | items: :queue.in({s.next_id, text, priority}, s.items),
        next_id: s.next_id + 1,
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

  def handle_call({:flush, _timeout}, _from, %{count: 0, sending: nil} = s), do: {:reply, true, s}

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

  def handle_info({tag, result}, %{sending: {tag, monitor, batch}} = s) do
    Process.demonitor(monitor, [:flush])
    {:noreply, settle(%{s | sending: nil}, batch, result)}
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, %{sending: {_tag, monitor, batch}} = s) do
    {:noreply, settle(%{s | sending: nil}, batch, {:retry, nil})}
  end

  def handle_info(_other, s), do: {:noreply, s}

  # Full: the lowest priority leaves, from the oldest to the newest, until it is at 90% of the limit.
  # What is being sent right now stays.
  defp shed(s) do
    target = s.max_buffer * 0.9
    busy = sending_ids(s)

    {items, bytes} =
      Enum.reduce(0..3, {:queue.to_list(s.items), s.bytes}, &shed(&1, &2, target, busy))

    tell_dropped(s, s.count - length(items))
    %{s | items: :queue.from_list(items), count: length(items), bytes: bytes}
  end

  defp shed(_priority, {items, bytes}, target, _busy) when bytes <= target, do: {items, bytes}

  defp shed(priority, {items, bytes}, target, busy) do
    Enum.flat_map_reduce(items, bytes, fn {id, text, p} = item, bytes ->
      if bytes > target and p == priority and not MapSet.member?(busy, id),
        do: {[], bytes - byte_size(text)},
        else: {[item], bytes}
    end)
  end

  defp tell_dropped(_s, 0), do: :ok
  defp tell_dropped(%{on_dropped: nil}, _n), do: :ok
  defp tell_dropped(s, n), do: Guard.safe(fn -> s.on_dropped.(n) end)

  defp sending_ids(%{sending: {_tag, _monitor, batch}}), do: MapSet.new(batch)
  defp sending_ids(_s), do: MapSet.new()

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

  defp drain(%{sending: nil, count: count} = s) when count > 0 do
    {batch, texts} = take(s)
    send_fun = s.send
    parent = self()
    tag = make_ref()

    {_pid, monitor} =
      spawn_monitor(fn ->
        # the SDK's own request: out of tracing and of any scope of the app
        Guard.quiet()

        result =
          try do
            send_fun.(texts)
          catch
            _kind, _reason -> {:retry, nil}
          end

        send(parent, {tag, result})
      end)

    %{s | sending: {tag, monitor, batch}}
  end

  defp drain(s), do: wake_waiters(s)

  # only the batch, and not the whole queue: with Fita down, it has tens of thousands of items
  defp take(s), do: take(:queue.out(s.items), s, [], [], 0, 0)

  defp take({{:value, {id, text, _priority}}, rest}, s, ids, texts, count, size)
       when count < s.max_items and (count == 0 or size + byte_size(text) <= s.max_bytes) do
    take(:queue.out(rest), s, [id | ids], [text | texts], count + 1, size + byte_size(text))
  end

  defp take(_enough, _s, ids, texts, _count, _size), do: {Enum.reverse(ids), Enum.reverse(texts)}

  defp settle(s, _batch, {:retry, retry_after}) do
    backoff = min(@max_backoff, if(s.backoff > 0, do: s.backoff * 2, else: 1000))
    wait = if is_integer(retry_after) and retry_after > 0, do: retry_after, else: backoff
    schedule(%{s | backoff: backoff, wake_at: now() + wait}, 0)
  end

  defp settle(s, batch, result) do
    # the batch stays at the front: what arrives goes behind, and a full queue doesn't drop what is on
    # the network
    {items, removed_bytes} = drop(s.items, batch, 0)

    s = %{
      s
      | items: items,
        count: s.count - length(batch),
        bytes: s.bytes - removed_bytes,
        backoff: 0,
        wake_at: nil
    }

    case result do
      {:refused, status, code} when is_function(s.on_refused, 2) ->
        Guard.safe(fn -> s.on_refused.(status, code) end)

      _ok ->
        :ok
    end

    if s.count > 0, do: drain(s), else: wake_waiters(s)
  end

  defp drop(items, [], bytes), do: {items, bytes}

  defp drop(items, [id | ids], bytes) do
    {{:value, {^id, text, _priority}}, rest} = :queue.out(items)
    drop(rest, ids, bytes + byte_size(text))
  end

  defp wake_waiters(%{count: 0, sending: nil, waiters: [_ | _] = waiters} = s) do
    for {_ref, from, timer} <- waiters do
      Process.cancel_timer(timer)
      GenServer.reply(from, true)
    end

    %{s | waiters: []}
  end

  defp wake_waiters(s), do: s

  defp now, do: System.monotonic_time(:millisecond)
end
