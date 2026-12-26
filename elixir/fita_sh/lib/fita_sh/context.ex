defmodule FitaSh.Context do
  @moduledoc """
  What goes with everything inside a request, besides its user (`FitaSh.Scope`), in the process dictionary: the
  fields of `FitaSh.with_fields/2`, the breadcrumbs (`contract/breadcrumbs.json`), the device and the route.

  It opens on its own for each request (Bandit, Phoenix), for each event of a LiveView and for each Oban job, and in
  a `with_user` or a `with_fields` outside them. **It belongs to the request, never to the process that stays:**
  the connection and the LiveView process serve one after the other, and the steps of one don't go with the error of
  the next. The trail keeps the last 50 steps.

  A task the request waits for inherits a copy, by the same rule as the user (`FitaSh.Scope`); the steps it takes stay
  in it, and go with its own errors.

  **An error that leaves a block** (`keeping/1`) carries what was around it: whoever catches it (the HTTP server, Oban,
  the crash report) runs outside, when the user and the fields are already gone.
  """

  alias FitaSh.{Bridge, Device, Errors, Scope}

  @key :"$fita_sh_context"
  @adopted :"$fita_sh_context_adopted"
  @left :"$fita_sh_left"
  @max_crumbs 50
  # whoever catches an error does it right away: a later one that is equal isn't it
  @left_ttl 5_000

  @type crumb :: %{String.t() => term()}
  @type t :: %{
          fields: map(),
          trail: [crumb()],
          count: non_neg_integer(),
          device: String.t() | {:agent, String.t()} | nil,
          method: String.t() | nil,
          route: String.t() | nil,
          owner: atom()
        }

  @new %{fields: %{}, trail: [], count: 0, device: nil, method: nil, route: nil, owner: nil}

  @doc "The context of the process, the one inherited from its creator, or `nil`."
  @spec get() :: t() | nil
  def get, do: Process.get(@key) || inherited()

  @doc "Opens a new one, for the rest of what runs here, and returns the previous one."
  @spec open(map()) :: t() | nil
  def open(attributes \\ %{}) do
    Process.delete(@adopted)
    Process.delete(@left)
    Process.put(@key, Map.merge(@new, attributes))
  end

  @doc "The end of what `open/1` started: what was there before comes back, or nothing."
  @spec close(t() | nil) :: :ok
  def close(previous \\ nil) do
    if previous, do: Process.put(@key, previous), else: Process.delete(@key)
    Process.delete(@adopted)
    Process.delete(@left)
    :ok
  end

  @doc "Changes the open context, if there is one."
  @spec update(map()) :: :ok
  def update(attributes) do
    with %{} = context <- Process.get(@key), do: Process.put(@key, Map.merge(context, attributes))
    :ok
  end

  @doc """
  Runs `fun` with `fields` added to the ones around (the inner ones win), and takes them out at the end, even on
  error. The steps `fun` took stay in the request's trail.
  """
  @spec run(map(), (-> result)) :: result when result: term()
  def run(fields, fun) do
    around = get()
    own? = Process.get(@key) != nil
    context = around || @new
    Process.put(@key, %{context | fields: Map.merge(context.fields, fields)})

    try do
      keeping(fun)
    after
      if own?, do: update(%{fields: context.fields}), else: Process.delete(@key)
    end
  end

  # ----- the breadcrumbs -----

  @doc "One more step, if a context is open."
  @spec add(crumb()) :: :ok
  def add(crumb) do
    case get() do
      nil ->
        :ok

      %{trail: trail, count: count} = context ->
        crumb = Map.put(crumb, "timestamp", System.os_time(:millisecond) / 1000)

        # the oldest leave in batches: cutting the list on every step would copy it every time
        {trail, count} =
          if count >= 2 * @max_crumbs,
            do: {[crumb | Enum.take(trail, @max_crumbs - 1)], @max_crumbs},
            else: {[crumb | trail], count + 1}

        Process.put(@key, %{context | trail: trail, count: count})
        :ok
    end
  end

  @doc "The last steps, from the oldest to the newest."
  @spec crumbs(t() | nil) :: [crumb()]
  def crumbs(nil), do: []
  def crumbs(%{trail: trail}), do: trail |> Enum.take(@max_crumbs) |> Enum.reverse()

  # ----- the device -----

  @doc "The device the request came from. The `User-Agent` is only read when a flag asks for it."
  @spec device() :: String.t() | nil
  def device do
    case get() do
      %{device: {:agent, agent}} ->
        device = Device.of(agent)
        update(%{device: device})
        device

      %{device: device} ->
        device

      nil ->
        nil
    end
  end

  # ----- the error that leaves a block -----

  @doc "Runs `fun`, and an error that leaves it is remembered with what was around it."
  @spec keeping((-> result)) :: result when result: term()
  def keeping(fun) do
    fun.()
  catch
    kind, reason ->
      remember(kind, reason, __STACKTRACE__)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  # the innermost block is the closest to where it happened
  defp remember(kind, reason, stack) do
    hash = hash(Exception.normalize(kind, reason, stack))

    if not match?(%{hash: ^hash}, Process.get(@left)),
      do:
        Process.put(@left, %{
          hash: hash,
          at: System.monotonic_time(:millisecond),
          scope: Scope.get(),
          context: get(),
          trace: Bridge.trace_fields()
        })
  catch
    _kind, _reason -> nil
  end

  @doc "What was around the error when it left its block, or `nil`. It is only for the first who asks."
  @spec take_left(term()) :: map() | nil
  def take_left(error) do
    with %{hash: hash, at: at} = left <- Process.delete(@left),
         true <- hash == hash(error) and System.monotonic_time(:millisecond) - at < @left_ttl do
      left
    else
      _none -> nil
    end
  end

  @doc "The same error has the same number, however it arrives."
  @spec hash(term()) :: non_neg_integer()
  def hash(error), do: error |> Errors.normalize() |> :erlang.phash2()

  # ----- the task's creator -----

  defp inherited do
    case {Process.get(@adopted), Process.get(:"$callers")} do
      {nil, [_ | _]} ->
        Process.put(@adopted, true)
        context = Scope.from_callers(@key)
        if context, do: Process.put(@key, context)
        context

      _adopted_or_not_a_task ->
        nil
    end
  end
end
