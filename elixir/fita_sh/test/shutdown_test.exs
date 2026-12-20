defmodule FitaSh.ShutdownTest do
  @moduledoc """
  The end of the app with Fita silent (it accepts the connection and never answers, for the flag rules too): 2 s at
  most, by any path, and nothing is left hanging afterwards.
  """
  use FitaSh.Case, async: false

  setup do
    {:ok, silent} = :gen_tcp.listen(0, [:binary, active: false, backlog: 100, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(silent)
    start(%{url: "http://127.0.0.1:#{port}"})
    FitaSh.info("x")
    FitaSh.capture_error(%RuntimeError{message: "e"})
    FitaSh.track("t")
    FitaSh.metric("m", 1)
    # the rules and the first batch are already on the network, without an answer
    Process.sleep(100)

    on_exit(fn ->
      Application.stop(:fita_sh)
      {:ok, _} = Application.ensure_all_started(:fita_sh)
    end)
  end

  defp ms(fun) do
    {us, result} = :timer.tc(fun)
    {div(us, 1000), result}
  end

  test "close, and everything called after it" do
    assert {time, false} = ms(fn -> FitaSh.close() end)
    assert time < 3000

    assert {after_close, _} =
             ms(fn ->
               FitaSh.info("after")
               FitaSh.metric("after", 1)
               assert FitaSh.flag("x", true) == true
               assert FitaSh.ready(5000) == false
               assert FitaSh.flush() == true
               assert FitaSh.close() == true
               Application.stop(:fita_sh)
             end)

    assert after_close < 1000
  end

  test "Application.stop, which is how a release shuts down" do
    assert {time, :ok} = ms(fn -> Application.stop(:fita_sh) end)
    assert time < 3000
  end

  test "the flush at the end of the script and the SDK's right after it count only once" do
    assert {time, _} =
             ms(fn ->
               FitaSh.flush()
               Application.stop(:fita_sh)
             end)

    assert time < 3000
  end

  test "flush and close, one after the other, too" do
    assert {time, false} =
             ms(fn ->
               FitaSh.flush()
               FitaSh.close()
             end)

    assert time < 3000
  end

  test "whoever asked for a short flush still has the rest of the 2 s at the end" do
    FitaSh.flush(200)
    assert {time, false} = ms(fn -> FitaSh.Client.last_flush() end)
    assert time in 1500..2600
  end

  test "a tracing package that hangs doesn't add to the timeout" do
    defmodule Stuck do
      def flush(_timeout), do: Process.sleep(:infinity)
      def current, do: nil
    end

    FitaSh.Bridge.register(Stuck)
    on_exit(fn -> FitaSh.Bridge.register(nil) end)
    :sys.suspend(FitaSh.Reporter)
    assert {time, false} = ms(fn -> FitaSh.flush() end)
    assert time < 3000
    :sys.resume(FitaSh.Reporter)
  end
end
