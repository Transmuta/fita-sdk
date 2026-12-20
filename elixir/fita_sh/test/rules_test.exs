defmodule FitaSh.RulesTest do
  @moduledoc "The flag rules: what Fita answers, and what stays in memory."
  use FitaSh.Case, async: false

  defp toggle(key) do
    %{
      "key" => key,
      "kind" => "toggle",
      "on" => true,
      "fallback" => "off",
      "variants" => [%{"key" => "on"}, %{"key" => "off"}],
      "rules" => [%{"who" => %{"kind" => "everyone"}, "percent" => 100, "split" => %{"on" => 100}}]
    }
  end

  defp rules(fake, flags),
    do: FakeFita.respond(fake, "/v1/flags/rules", {200, [], JSON.encode!(%{"flags" => flags})})

  defp refetch(fake) do
    n = length(FakeFita.requests(fake, "/v1/flags/rules"))
    send(FitaSh.Rules, :fetch)
    FakeFita.wait(fake, "/v1/flags/rules", n + 1)
    # the process has already read the answer
    Process.sleep(50)
    :sys.get_state(FitaSh.Rules)
  end

  test "a flag deleted in Fita goes back to the fallback, and a malformed one doesn't get in", %{
    fake: fake
  } do
    rules(fake, [toggle("a"), toggle("b"), %{"key" => "malformed"}, 7])
    start(fake)
    assert FitaSh.ready(2000)
    assert FitaSh.flag("a", false) and FitaSh.flag("b", false)
    assert FitaSh.flag("malformed", true)

    rules(fake, [toggle("b")])
    refetch(fake)
    refute FitaSh.flag("a", false)
    assert FitaSh.flag("b", false)
  end

  test "with the rules in memory, ready answers right away, and a later failure doesn't lose them",
       %{
         fake: fake
       } do
    rules(fake, [toggle("a")])
    start(fake)
    assert FitaSh.ready(2000)
    {us, true} = :timer.tc(fn -> FitaSh.ready(2000) end)
    assert us < 100_000

    for response <- [{500, [], ""}, {200, [], "this is not JSON"}, {200, [], ~s({"flags":1})}] do
      FakeFita.respond(fake, "/v1/flags/rules", response)
      assert %{loaded: true, backoff: backoff} = refetch(fake)
      assert backoff >= 1000
      assert FitaSh.flag("a", false)
    end
  end

  test "a rejected key warns once and waits 5 min", %{fake: fake} do
    FakeFita.respond(fake, "/v1/flags/rules", {401, [], ""})
    start(fake)
    refute FitaSh.ready(300)
    assert FitaSh.flag("a", true)
    state = refetch(fake)
    assert Process.read_timer(state.timer) > 4 * 60_000
    assert [_one] = Enum.filter(warnings(), &(&1 =~ "the key was rejected (401)"))
  end

  test "the fetcher can go down, and a stray message doesn't take it down: tries again later", %{
    fake: fake
  } do
    me = self()

    FakeFita.respond(fake, "/v1/flags/rules", fn _request ->
      send(me, :asked)
      Process.sleep(300)
      {200, [], JSON.encode!(%{"flags" => [toggle("a")]})}
    end)

    start(fake)
    assert_receive :asked, 1000
    {:monitors, [process: fetcher]} = Process.info(Process.whereis(FitaSh.Rules), :monitors)
    # the second fetch doesn't go out with one on the network
    send(FitaSh.Rules, :fetch)
    send(FitaSh.Rules, :whatever)
    send(FitaSh.Rules, {:await_timeout, make_ref()})
    Process.exit(fetcher, :kill)
    Process.sleep(50)
    assert %{fetching: nil, backoff: 1000} = :sys.get_state(FitaSh.Rules)
    assert FitaSh.ready(3000)
    assert FitaSh.flag("a", false)
  end
end
