defmodule FitaSh.Analytics do
  @moduledoc """
  The Analytics events: who the user is, the custom event and the exposure to a flag. On the server,
  the device is the user, and the visit is the server.
  """

  alias FitaSh.{Client, Fields, Outbox, Scope, Text}

  @exposure_ttl 24 * 60 * 60_000
  # how many rows the state table can have before it forgets the exposures
  @max_state 50_000

  @doc "Says who the user is. Inside the user's own `with_user`, the traits also apply to the flags."
  @spec identify(term(), term()) :: :ok
  def identify(id, traits) do
    with %{} = config <- Client.config(), id when id != "" <- Scope.id_text(id) do
      known = traits |> Fields.new() |> Map.take(["email", "company"])
      traits = Map.reject(known, fn {_name, value} -> value == nil end)

      Scope.put_traits(
        id,
        %{} |> Fields.put_if(:email, known["email"]) |> Fields.put_if(:company, known["company"])
      )

      push(config, Map.merge(%{"type" => "identify", "traits" => traits}, person(id)), 2)
    end

    :ok
  end

  @doc "A custom event. The `revenue` property, in Brazilian reais, becomes revenue."
  @spec track(term(), term()) :: :ok
  def track(event, properties) do
    with %{} = config <- Client.config(), true <- is_binary(event) and event != "" do
      who =
        case Scope.get() do
          %{user: %{id: id}} -> person(id)
          nil -> %{"visitor_id" => "server", "session_id" => "server"}
        end

      data = %{
        "type" => "event",
        "name" => String.slice(event, 0, 200),
        "properties" => Fields.new(properties)
      }

      push(config, Map.merge(data, who), 2)
    end

    :ok
  end

  @doc "The user saw the variant of the flag. Goes out once per flag and user every 24 h."
  @spec expose(FitaSh.Config.t(), String.t(), String.t(), String.t()) :: :ok
  def expose(config, flag, variant, id) do
    now = System.monotonic_time(:millisecond)
    key = {:exposure, flag, id}
    last = :ets.lookup_element(:fita_sh_state, key, 2, nil)

    if last == nil or last <= now - @exposure_ttl do
      if :ets.info(:fita_sh_state, :size) > @max_state,
        do: :ets.match_delete(:fita_sh_state, {{:exposure, :_, :_}, :_})

      :ets.insert(:fita_sh_state, {key, now})
      data = %{"type" => "exposure", "flag" => flag, "variant" => variant}
      push(config, Map.merge(data, person(id)), 1)
    end

    :ok
  end

  defp person(id) do
    %{
      "person_id" => String.slice(id, 0, 128),
      "visitor_id" => String.slice(id, 0, 64),
      "session_id" => "server"
    }
  end

  defp push(config, data, priority) do
    data = Map.merge(data, %{"env" => config.env, "dt" => Outbox.now()})
    Outbox.push(config, :fita_sh_events, :event, data, priority, &Text.encode!/1)
  end
end
