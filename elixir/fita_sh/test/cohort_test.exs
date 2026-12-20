defmodule FitaSh.CohortTest do
  @moduledoc """
  A flag with a cohort rule, which only the api can answer: nobody waits for it, and the answer for a user
  is good for 60 s.
  """
  use FitaSh.Case, async: false

  @flag %{
    "key" => "beta",
    "kind" => "toggle",
    "on" => true,
    "fallback" => "off",
    "rest" => "off",
    "variants" => [%{"key" => "on", "value" => "true"}, %{"key" => "off", "value" => "false"}],
    "rules" => [
      %{
        "who" => %{"kind" => "cohort", "value" => "c1"},
        "percent" => 100,
        "split" => %{"on" => 100}
      }
    ]
  }

  setup %{fake: fake} do
    FakeFita.respond(fake, "/v1/flags", answer("on"))
    FakeFita.respond(fake, "/v1/flags/rules", {200, [], JSON.encode!(%{"flags" => [@flag]})})
    start(fake)
    assert FitaSh.ready(2000)
    :ok
  end

  defp answer(variant),
    do: {200, [], JSON.encode!(%{"flags" => %{"beta" => %{"variant" => variant, "value" => true}}})}

  # the questions to the api, without the fetches of the rules
  defp asked(fake), do: Enum.filter(FakeFita.requests(fake), &(&1.path == "/v1/flags"))

  defp beta?(id), do: FitaSh.with_user(id, fn -> FitaSh.flag("beta", false) end)

  # waits for the asking task to finish, with or without an answer
  defp settle(tries \\ 100) do
    if Task.Supervisor.children(FitaSh.Tasks) != [] and tries > 0 do
      Process.sleep(20)
      settle(tries - 1)
    end
  end

  defp age(id, ms) do
    [{key, at, flags}] = :ets.lookup(:fita_sh_state, {:cohort, id})
    :ets.insert(:fita_sh_state, {key, at - ms, flags})
  end

  test "decides without the cohort until the answer arrives, and with it afterwards, with a single question",
       %{
         fake: fake,
         key: key
       } do
    FitaSh.with_user("u1", fn ->
      FitaSh.identify("u1", %{email: "ana@example.com", company: "Shop X"})
      refute FitaSh.flag("beta", false)
      settle()
      assert FitaSh.flag("beta", false)
      assert FitaSh.variant("beta", "x") == "on"
    end)

    assert [request] = asked(fake)
    assert request.method == "POST"
    assert request.headers["authorization"] == "Bearer #{key}"

    assert JSON.decode!(request.body) == %{
             "env" => "production",
             "context" => %{"id" => "u1", "email" => "ana@example.com", "company" => "Shop X"}
           }
  end

  test "once expired, the answer still serves while the new one doesn't arrive", %{fake: fake} do
    beta?("u1")
    settle()
    assert beta?("u1")
    FakeFita.respond(fake, "/v1/flags", answer("off"))
    FakeFita.respond(fake, "/v1/flags/rules", {304, [], ""})
    age("u1", 61_000)
    assert beta?("u1")
    settle()
    refute beta?("u1")
    assert length(asked(fake)) == 2
  end

  test "without a user, there is nothing to ask", %{fake: fake} do
    refute FitaSh.flag("beta", false)
    settle()
    assert asked(fake) == []
  end

  test "an api failure isn't remembered, and an answer without the flag is", %{fake: fake} do
    FakeFita.respond(fake, "/v1/flags", {503, [], ""})
    refute beta?("u1")
    settle()
    assert :ets.lookup(:fita_sh_state, {:cohort, "u1"}) == []

    FakeFita.respond(fake, "/v1/flags", {200, [], "this is not JSON"})
    refute beta?("u1")
    settle()
    asked = length(asked(fake))
    refute beta?("u1")
    settle()
    assert length(asked(fake)) == asked
  end

  test "a trait that doesn't fit in JSON warns, and the user can still be asked about later" do
    FitaSh.with_user("u1", fn ->
      FitaSh.identify("u1", %{email: {:not, :a, :text}})
      refute FitaSh.flag("beta", false)
    end)

    settle()
    assert Enum.any?(warnings(), &(&1 =~ "when asking for the cohort"))
    beta?("u1")
    settle()
    assert beta?("u1")
  end

  test "the remembered answers are capped" do
    now = System.monotonic_time(:millisecond)
    for i <- 1..10_001, do: :ets.insert(:fita_sh_state, {{:cohort, "p#{i}"}, now, %{}})
    beta?("u1")
    settle()
    assert [[_at]] = :ets.match(:fita_sh_state, {{:cohort, :_}, :"$1", :_})
    assert beta?("u1")
  end

  # an app that is shutting down doesn't change behavior halfway
  test "after close, the latest rules and answers decide, without network and without exposure", %{
    fake: fake
  } do
    beta?("u1")
    settle()
    assert beta?("u1")
    assert FitaSh.close(1000)
    sent = length(FakeFita.requests(fake))

    assert beta?("u1")

    # nobody answered for this user's cohort: decides as for someone outside it, and not with the fallback
    assert FitaSh.with_user("u2", fn -> FitaSh.variant("beta", "fallback") end) == "off"
    assert FitaSh.variant("no-rule", "fallback") == "fallback"

    # and with the cohort answer already expired
    :ets.insert(
      :fita_sh_state,
      {{:cohort, "u1"}, System.monotonic_time(:millisecond) - 61_000,
       %{"beta" => %{"variant" => "on"}}}
    )

    assert beta?("u1")
    settle()
    assert length(FakeFita.requests(fake)) == sent
    assert :ets.match(:fita_sh_state, {{:exposure, :_, "u2"}, :_}) == []
    assert warnings() == []
  end
end
