defmodule FitaSh.PlugTest do
  @moduledoc """
  `FitaSh.Plug` with a fake connection. With the real Phoenix and Bandit, it is in the integrations.
  """
  use FitaSh.Case, async: false

  alias FitaSh.Scope

  @boundaries {FitaSh.Integrations, :boundaries}
  @conn %{assigns: %{current_user: %{id: 42, email: "ana@example.com"}}}

  setup %{fake: fake} do
    start(fake)
    :persistent_term.put(@boundaries, true)

    on_exit(fn -> :persistent_term.erase(@boundaries) end)
  end

  defp user(conn, opts) do
    assert FitaSh.Plug.call(conn, FitaSh.Plug.init(opts)) == conn
    scope = Scope.get()
    Scope.clear_auto()
    scope && scope.user
  end

  test "the logged-in user applies from then on, by id only" do
    assert user(@conn, []) == %{id: "42"}

    assert user(%{assigns: %{current_scope: %{user: %{id: "u7"}}, current_user: %{id: 1}}}, []) ==
             %{id: "u7"}
  end

  test "without a user, turned off, or without the cleanup at the start of the request, nobody" do
    assert user(@conn, user: false) == nil

    for assigns <- [
          %{},
          %{current_user: nil},
          %{current_scope: %{user: nil}},
          %{current_user: 7},
          nil
        ],
        do: assert(user(%{assigns: assigns}, []) == nil)

    :persistent_term.erase(@boundaries)
    assert user(@conn, []) == nil
  end

  test "what isn't a connection, and a malformed option, don't take the request down" do
    assert user(%{without: :assigns}, []) == nil
    assert user(@conn, :malformed) == %{id: "42"}
  end
end
