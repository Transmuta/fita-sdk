defmodule FitaSh.ExitTest do
  @moduledoc """
  The error that escapes a script, with a fake process in place of the command line's. The real script, in a
  separate VM, is in `process_test.exs`.
  """
  use FitaSh.Case, async: false

  alias FitaSh.Exit

  setup %{fake: fake} do
    start(fake, capture_crashes: true)
    :ok
  end

  # the process FitaSh.Exit watches in place of the script
  defp watch(fun) do
    pid =
      spawn(fn ->
        receive do
          :go -> fun.()
        end
      end)

    # the replace_state function runs in FitaSh.Exit itself, which is the one that needs the monitor
    :sys.replace_state(Exit, fn s -> %{s | watched: {pid, Process.monitor(pid)}} end)
    pid
  end

  defp errors(fake) do
    assert FitaSh.flush(2000)
    for request <- FakeFita.requests(fake, "/api/1/envelope/"), do: envelope_event(request)
  end

  defp value(event), do: List.last(event["exception"]["values"])

  for {name, fun, type, text} <- [
        {"an exit with any reason", quote(do: exit(:blew_up)), "ErlangError", "blew_up"},
        {"a throw", quote(do: :erlang.raise(:exit, {{:nocatch, :ball}, []}, [])), "ErlangError",
         "ball"},
        {"an exception", quote(do: :erlang.raise(:exit, {%ArgumentError{message: "bad"}, []}, [])),
         "ArgumentError", "bad"},
        {"an Erlang error", quote(do: :erlang.raise(:exit, {:badarith, []}, [])), "ArithmeticError",
         "arithmetic"}
      ] do
    test "#{name} becomes an unhandled error, and whoever was waiting goes on right away", %{
      fake: fake
    } do
      pid = watch(fn -> unquote(fun) end)
      waiting = Task.async(fn -> :timer.tc(fn -> Exit.await_down(3000) end) end)
      Process.sleep(50)
      send(pid, :go)
      assert {us, :ok} = Task.await(waiting)
      assert us < 1_500_000

      assert [event] = errors(fake)
      assert %{"type" => unquote(type), "value" => value} = value(event)
      assert value =~ unquote(text)
      assert value(event)["mechanism"] == %{"type" => "onuncaughtexception", "handled" => false}
    end
  end

  test "a requested exit isn't an error", %{fake: fake} do
    for reason <- [:normal, :shutdown, {:shutdown, :end}] do
      pid = watch(fn -> exit(reason) end)
      ref = Process.monitor(pid)
      send(pid, :go)
      assert_receive {:DOWN, ^ref, _, _, _}
      assert Exit.await_down(500) == :ok
    end

    assert errors(fake) == []
  end

  test "a script that didn't crash doesn't hold the exit beyond the timeout" do
    pid = watch(fn -> :ok end)
    {us, :ok} = :timer.tc(fn -> Exit.await_down(100) end)
    assert us in 90_000..1_000_000
    # and its process is still up, and stray messages don't take it down
    send(Exit, {:await_timeout, :nobodys})
    send(Exit, :whatever)
    assert Exit.await_down(10) == :ok
    Process.exit(pid, :kill)
  end

  test "the exit hook sends what is in the queue, and never raises", %{fake: fake} do
    watch(fn -> :ok end) |> Process.exit(:shutdown)
    FitaSh.info("at the end")
    assert Exit.at_exit(1) == :ok
    assert [%{"message" => "at the end"}] = items(FakeFita.requests(fake, "/v1/logs"))
    assert FitaSh.close(1000)
    # off, and with the process already stopped
    assert Exit.at_exit(1) == :ok
    assert Exit.await_down(10) == :ok
  end
end
