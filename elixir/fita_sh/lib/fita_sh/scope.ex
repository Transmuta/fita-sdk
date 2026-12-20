defmodule FitaSh.Scope do
  @moduledoc """
  The user of the request and the variants that user got, in the process dictionary (like the `Logger`
  metadata). `run/2` puts the previous scope back at the end, even on error: a reused process (the HTTP
  server's connection, which serves the next request) doesn't keep the previous one's user.

  **A task inherits.** A `Task` (and one from `Task.Supervisor`) has no scope of its own: on first use,
  it reads the scope of whoever created it through the `$callers` list that `Task` itself keeps, without
  wrapping `Task`, and keeps a copy. The reading only holds while the creator waits for the task (the
  monitor of `Task.async`, `Task.async_stream`, `Task.Supervisor.async_nolink` and the like): a detached
  task (`Task.start`, `Task.Supervisor.start_child`) can outlive the request, and its creator may
  already be serving another user. Reading the user at that point would put one user's work on another's
  account; that is why a detached task doesn't inherit, and code that needs it uses `FitaSh.with_user/2`
  inside the task.

  **The automatic user** (from `FitaSh.Plug` and from LiveView) lasts until the end of the request and
  loses to the one from `FitaSh.with_user/2`, which hides it while the block runs.
  """

  @key :"$fita_sh_scope"
  @adopted :"$fita_sh_adopted"
  @max_hops 8

  @type user :: %{
          required(:id) => String.t(),
          optional(:email) => term(),
          optional(:company) => term()
        }
  @type t :: %{
          required(:user) => user(),
          required(:flags) => %{optional(String.t()) => String.t()},
          optional(:auto) => true
        }

  @doc "The scope of the process, the one inherited from its creator, or `nil`."
  @spec get() :: t() | nil
  def get do
    case Process.get(@key) do
      nil -> inherited()
      scope -> scope
    end
  end

  @doc "Runs `fun` with the scope `scope`, and puts the previous one back at the end."
  @spec run(t(), (-> result)) :: result when result: term()
  def run(scope, fun) do
    previous = Process.put(@key, scope)

    try do
      fun.()
    after
      if previous == nil, do: Process.delete(@key), else: Process.put(@key, previous)
    end
  end

  @doc """
  The automatic user (`id`, already as text): lasts until `clear_auto/0`. Inside `run/2`, it changes
  nothing, because the user from the code wins. Returns `true` if the user is now in effect.
  """
  @spec put_auto(String.t()) :: boolean()
  def put_auto(id) do
    case Process.get(@key) do
      nil ->
        Process.put(@key, %{user: %{id: id}, flags: %{}, auto: true})
        true

      %{auto: true, user: %{id: ^id}} ->
        false

      %{auto: true} ->
        Process.put(@key, %{user: %{id: id}, flags: %{}, auto: true})
        true

      _explicit ->
        false
    end
  end

  @doc "Removes the automatic user and what the task inherited (at the start and the end of every request)."
  @spec clear_auto() :: :ok
  def clear_auto do
    case Process.get(@key) do
      %{auto: true} -> Process.delete(@key)
      %{inherited: true} -> Process.delete(@key)
      _other -> nil
    end

    Process.delete(@adopted)
    :ok
  end

  @doc "Keeps the variant the user got, if there is a scope."
  @spec put_flag(String.t(), String.t()) :: :ok
  def put_flag(name, variant) do
    case get() do
      %{flags: flags} = scope -> Process.put(@key, %{scope | flags: Map.put(flags, name, variant)})
      nil -> nil
    end

    :ok
  end

  @doc "The variants of the scope as fields of a log or tags of an error (`flag.<name>`)."
  @spec flag_fields(t() | nil) :: %{optional(String.t()) => String.t()}
  def flag_fields(nil), do: %{}

  def flag_fields(%{flags: flags}),
    do: Map.new(flags, fn {name, variant} -> {"flag." <> name, variant} end)

  @doc "The id of a user as text, or `\"\"` for what isn't an id."
  @spec id_text(term()) :: String.t()
  def id_text(id) when is_binary(id), do: id
  def id_text(id) when is_integer(id) or is_atom(id), do: to_string(id)
  def id_text(_other), do: ""

  @doc "Adds the email and the company to the user of the scope, if it is that user."
  @spec put_traits(String.t(), map()) :: :ok
  def put_traits(id, traits) do
    case get() do
      %{user: %{id: ^id} = user} = scope ->
        Process.put(@key, %{scope | user: Map.merge(user, traits)})

      _other ->
        nil
    end

    :ok
  end

  @doc """
  The value of `key` in the dictionary of the first process of `$callers` that has it, as long as each
  step of the list waits for or is linked to the next (see the start of this module). The tracing
  package uses the same path for the active span.
  """
  @spec from_callers(term()) :: term() | nil
  def from_callers(key) do
    walk(Process.get(:"$callers", []), self(), key, @max_hops)
  catch
    _kind, _reason -> nil
  end

  defp walk([caller | rest], child, key, hops) when is_pid(caller) and hops > 0 do
    if owns?(caller, child) do
      case :erlang.process_info(caller, {:dictionary, key}) do
        {{:dictionary, ^key}, value} when value not in [nil, :undefined] -> value
        _none -> walk(rest, caller, key, hops - 1)
      end
    end
  end

  defp walk(_callers, _child, _key, _hops), do: nil

  # The creator still waits for the task (the monitor of `Task.async` and the like; being linked isn't
  # enough, because `Task.start_link` also links and doesn't wait). In `async_stream`, between the two
  # there is the process that follows the batch: the creator waits for it, and it waits for the task or
  # is linked to it. The tasks' supervisor doesn't count: its creator is only linked to it.
  defp owns?(owner, child) do
    direct?(owner, child, false) or
      case Process.info(child, [:links, :monitored_by]) do
        [links: links, monitored_by: watchers] ->
          Enum.any?(Enum.uniq(links ++ watchers) -- [owner], fn middle ->
            is_pid(middle) and direct?(owner, middle, false) and direct?(middle, child, true)
          end)

        nil ->
          false
      end
  end

  defp direct?(owner, child, links?) do
    case Process.info(owner, [:monitors, :links]) do
      [monitors: monitors, links: links] ->
        (links? and child in links) or Enum.any?(monitors, &match?({:process, ^child}, &1))

      nil ->
        false
    end
  end

  # The copy of the scope of the task's creator, kept on first use. The flags the task checks stay in
  # its own copy.
  defp inherited do
    case {Process.get(@adopted), Process.get(:"$callers")} do
      {nil, [_ | _]} -> adopt(from_callers(@key))
      _adopted_or_not_a_task -> nil
    end
  end

  defp adopt(%{user: %{id: _}} = scope) do
    scope = scope |> Map.delete(:auto) |> Map.put(:inherited, true)
    Process.put(@key, scope)
    Process.put(@adopted, true)
    scope
  end

  # the creator had no user: it isn't looked up again on every log
  defp adopt(_none) do
    Process.put(@adopted, true)
    nil
  end
end
