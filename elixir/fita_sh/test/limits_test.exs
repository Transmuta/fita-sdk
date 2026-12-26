defmodule FitaSh.LimitsTest do
  @moduledoc """
  What protects the app's memory and what Fita rejects: the full queues, the capped state, the send that dies
  halfway and the warning of each rejection.
  """
  use FitaSh.Case, async: false

  alias FitaSh.Lane

  test "a full queue drops the lowest levels, and warns how many", %{fake: fake} do
    FakeFita.respond(fake, "/v1/logs", {503, [], ""})
    start(fake, buffer_bytes: 400_000, log_level: :debug)
    text = String.duplicate("x", 20_000)
    for _ <- 1..40, do: FitaSh.debug(text) && Lane.size(:fita_sh_logs)
    assert Lane.size(:fita_sh_logs) < 25
    assert [warning] = Enum.filter(warnings(), &(&1 =~ "the logs queue is full"))
    assert warning =~ ~r/\d+ items dropped/
  end

  test "a rejection says what to check", %{fake: fake} do
    FakeFita.respond(fake, "/v1/logs", {401, [], ""})
    FakeFita.respond(fake, "/v1/events", {422, [], ~s({"error":{"code":"invalid_event"}})})
    start(fake)
    FitaSh.info("x")
    FitaSh.track("x")
    assert FitaSh.flush(2000)
    warnings = warnings()
    assert Enum.any?(warnings, &(&1 =~ "logs: the key was rejected; check FITA_KEY"))
    assert Enum.any?(warnings, &(&1 =~ "events: rejected (422 invalid_event)"))
  end

  test "the exposure and the error already seen are forgotten when the state goes past its cap", %{
    fake: fake
  } do
    rules = %{
      "key" => "a",
      "on" => true,
      "fallback" => "on",
      "variants" => [%{"key" => "on"}],
      "rules" => []
    }

    FakeFita.respond(fake, "/v1/flags/rules", {200, [], JSON.encode!(%{"flags" => [rules]})})
    start(fake)
    assert FitaSh.ready(2000)
    at = System.monotonic_time(:millisecond)
    on_exit(fn -> :ets.match_delete(:fita_sh_state, {{:seen, :_}, :_, :_}) end)

    for i <- 1..30_000 do
      :ets.insert(:fita_sh_state, {{:exposure, "a", "p#{i}", "on"}, at})
      :ets.insert(:fita_sh_state, {{:seen, i}, "id", at})
    end

    FitaSh.with_user("u1", fn -> FitaSh.flag("a", false) end)
    assert :ets.match(:fita_sh_state, {{:exposure, :_, :"$1", :_}, :_}) == [["u1"]]

    for i <- 1..30_000, do: :ets.insert(:fita_sh_state, {{:exposure, "a", "p#{i}", "on"}, at})
    FitaSh.capture_error(%RuntimeError{message: "x"})
    assert length(:ets.match(:fita_sh_state, {{:seen, :"$1"}, :_, :_})) == 1
  end

  describe "the queue, on its own" do
    defp lane(send, opts \\ []) do
      start_supervised!({Lane, Keyword.merge([send: send, interval: 10], opts)}, id: make_ref())
    end

    test "a send that raises, and one killed halfway, are tried again" do
      me = self()
      tries = :counters.new(1, [])

      pid =
        lane(fn items ->
          :counters.add(tries, 1, 1)
          send(me, {:tried, items, self()})

          case :counters.get(tries, 1) do
            1 -> raise "the network went down"
            2 -> Process.sleep(:infinity)
            _ -> :ok
          end
        end)

      Lane.push(pid, "one", 1)
      assert_receive {:tried, ["one"], _}, 1000
      assert_receive {:tried, ["one"], sender}, 3000
      Process.exit(sender, :kill)
      assert_receive {:tried, ["one"], _}, 5000
      assert Lane.flush(pid, 1000)
      assert Lane.size(pid) == 0
    end

    test "closed, accepts nothing more; stopped, takes down neither whoever pushes nor whoever waits" do
      pid = lane(fn _ -> :ok end)
      Lane.close(pid)
      Lane.push(pid, "x", 1)
      assert Lane.size(pid) == 0
      send(pid, :whatever)
      send(pid, {:flush_timeout, make_ref()})
      assert Lane.size(pid) == 0

      assert Lane.push(:queue_that_does_not_exist, "x", 1) == :ok
      assert Lane.size(:queue_that_does_not_exist) == 0
      refute Lane.flush(:queue_that_does_not_exist, 10)
    end

    test "full and with nobody to tell, it carries on" do
      pid = lane(fn _ -> {:retry, nil} end, max_buffer: 100, interval: 60_000)
      for i <- 1..10, do: Lane.push(pid, "#{i}" <> String.duplicate("x", 50), 1)
      assert Lane.size(pid) == 1
    end
  end
end
