defmodule FitaSh.Tracing.KeyLeakTest do
  @moduledoc """
  No process of the tracing package writes the key when it goes down: it only knows `fita_sh`'s
  configuration, which keeps the key inside a function.
  """
  use ExUnit.Case, async: false

  alias FitaSh.FakeFita

  @key "fita_br_sec_test1234567890"
  @processes [FitaSh.Tracing.Supervisor, FitaSh.Tracing.Sweeper]

  defmodule Raw do
    @moduledoc false
    def log(event, %{config: %{pid: pid}}), do: send(pid, {:raw, event})
  end

  setup do
    :ets.delete(:fita_sh_state, :closed)
    fake = FakeFita.start()
    FitaSh.init(key: @key, host: fake.url, service: "traces")
    :ok = :logger.add_handler(:fita_raw, Raw, %{level: :all, config: %{pid: self()}})

    on_exit(fn ->
      :logger.remove_handler(:fita_raw)
      FitaSh.close(1000)
      FakeFita.stop(fake)
      Application.stop(:fita_sh_tracing)
      {:ok, _} = Application.ensure_all_started(:fita_sh_tracing)
      :ets.delete(:fita_sh_state, :closed)
    end)
  end

  defp written(term) do
    IO.chardata_to_string([
      inspect(term, limit: :infinity, printable_limit: :infinity, structs: false),
      :io_lib.format(~c"~tp", [term])
    ])
  end

  defp events do
    receive do
      {:raw, event} -> [event | events()]
    after
      200 -> []
    end
  end

  test "the list above has every process of the package" do
    children = Supervisor.which_children(FitaSh.Tracing.Supervisor)
    assert [{FitaSh.Tracing.Sweeper, pid, _, _}] = children
    assert pid == Process.whereis(FitaSh.Tracing.Sweeper)
  end

  for name <- @processes do
    @name name
    test "#{inspect(name)}: the state, the dictionary, the crash and the reason" do
      pid = Process.whereis(@name)
      refute written(:sys.get_status(pid)) =~ @key
      refute written(Process.info(pid)) =~ @key

      ref = Process.monitor(pid)
      :sys.replace_state(pid, fn s -> {:spoiled, s} end)
      GenServer.cast(pid, {:does_not_exist, 1})
      send(pid, {:"$gen_call", {self(), make_ref()}, {:does_not_exist, 1}})
      assert_receive {:DOWN, ^ref, _, _, reason}, 2000
      refute written(reason) =~ @key
      assert [_ | _] = events = events()
      for event <- events, do: refute(written(event) =~ @key)
    end
  end
end
