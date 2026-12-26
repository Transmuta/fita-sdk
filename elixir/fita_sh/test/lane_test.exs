defmodule FitaSh.LaneTest do
  @moduledoc """
  The queue with Fita silent, down or slow: the memory is capped, the process mailbox's too, and whoever pushes
  an item doesn't wait.
  """
  use ExUnit.Case, async: true

  alias FitaSh.Lane

  @mb 1024 * 1024

  defp lane(opts) do
    me = self()

    defaults = [
      send: fn _items -> Process.sleep(:infinity) end,
      on_dropped: fn n -> send(me, {:dropped, n}) end,
      max_buffer: @mb,
      interval: 10
    ]

    start_supervised!({Lane, Keyword.merge(defaults, opts)}, id: make_ref())
  end

  # the bytes waiting in the mailbox
  defp held(pid) do
    {:messages, messages} = Process.info(pid, :messages)
    Enum.sum(for {:"$gen_cast", {:push, text, _priority}} <- messages, do: byte_size(text))
  end

  defp dropped(total \\ 0) do
    receive do
      {:dropped, n} -> dropped(total + n)
    after
      100 -> total
    end
  end

  test "with the queue's process stopped, the mailbox is capped too" do
    pid = lane([])
    :sys.suspend(pid)

    1..8
    |> Enum.map(fn _ ->
      Task.async(fn -> for _ <- 1..500, do: Lane.push(pid, String.duplicate("x", 10_000), 1) end)
    end)
    |> Task.await_many()

    # 40 MB pushed into a 1 MB queue
    assert held(pid) in 1..div(@mb, 2)
    :sys.resume(pid)
    size = Lane.size(pid)
    Lane.push(pid, "one more", 1)
    assert size + dropped() == 4000
  end

  test "an error still gets in when an info no longer fits" do
    pid = lane([])
    :sys.suspend(pid)
    for _ <- 1..200, do: Lane.push(pid, String.duplicate("x", 10_000), 1)
    for _ <- 1..10, do: Lane.push(pid, "error" <> String.duplicate("x", 10_000), 3)
    {:messages, messages} = Process.info(pid, :messages)
    assert Enum.count(messages, &(inspect(&1) =~ "error")) == 10
    :sys.resume(pid)
  end

  test "the order, the batch and what arrives during the send, with the queue full" do
    me = self()

    pid =
      lane(
        max_items: 10,
        send: fn items ->
          send(me, {:batch, items, self()})

          receive do
            :go -> :ok
          end
        end
      )

    for i <- 1..10, do: Lane.push(pid, "a#{i}", 1)
    assert_receive {:batch, first, sender}
    assert first == for(i <- 1..10, do: "a#{i}")

    # fills up while the batch is on the network: what is being sent stays, and the oldest info leaves
    for i <- 1..150, do: Lane.push(pid, "b#{i}-" <> String.duplicate("x", 10_000), 1)
    Lane.push(pid, "an error", 3)
    Lane.size(pid)
    assert dropped() > 40
    send(sender, :go)
    assert_receive {:batch, [oldest | _] = second, _sender}
    assert length(second) == 10
    refute oldest =~ ~r/^(a\d|b1-)/
    assert Enum.all?(second, &(&1 =~ "b"))
  end

  test "flush doesn't go past the timeout, even with the process busy" do
    pid = lane([])
    Lane.push(pid, "x", 1)
    {us, false} = :timer.tc(fn -> Lane.flush(pid, 200) end)
    assert us < 600_000
    :sys.suspend(pid)
    {us, false} = :timer.tc(fn -> Lane.flush(pid, 200) end)
    assert us < 600_000
  end

  describe "requests at once" do
    test "up to :parallel, a single one after a failure, and the wait grows once per round" do
      me = self()

      pid =
        lane(
          parallel: 4,
          max_items: 1,
          interval: 0,
          send: fn [text] ->
            send(me, {:sending, self(), text})

            receive do
              result -> result
            end
          end
        )

      for n <- 1..6, do: Lane.push(pid, "#{n}", 3)
      first = for _ <- 1..4, do: assert_receive({:sending, _pid, _text})
      refute_receive {:sending, _pid, _text}, 50
      assert Lane.size(pid) == 6

      for {:sending, sender, _text} <- first, do: send(sender, {:retry, nil})
      Process.sleep(50)
      state = :sys.get_state(pid)
      assert state.backoff == 1000
      assert Lane.size(pid) == 6

      # the first in the queue goes alone to find out whether Fita is back
      assert_receive {:sending, probe, _text}, 1500
      refute_receive {:sending, _pid, _text}, 50
      send(probe, :ok)
      for _ <- 1..4, do: assert_receive({:sending, _pid, _text})
      assert :sys.get_state(pid).backoff == 0
    end

    test "a request whose process is killed goes back to the queue" do
      me = self()
      send_fun = fn [text] -> send(me, {:sending, self(), text}) && Process.sleep(:infinity) end
      pid = lane(parallel: 2, max_items: 1, interval: 0, send: send_fun)
      Lane.push(pid, "a", 3)
      assert_receive {:sending, sender, "a"}
      Process.exit(sender, :kill)
      assert_receive {:sending, _again, "a"}, 1500
      assert Lane.size(pid) == 1
    end
  end
end
