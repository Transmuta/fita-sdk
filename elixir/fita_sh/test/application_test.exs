defmodule FitaSh.ApplicationTest do
  @moduledoc "The application that starts on its own from the configuration, and the init that fails."
  use FitaSh.Case, async: false

  defp restart(env) do
    Application.stop(:fita_sh)
    for {k, v} <- env, do: Application.put_env(:fita_sh, k, v)
    {:ok, _} = Application.ensure_all_started(:fita_sh)
  end

  setup do
    on_exit(fn ->
      for k <- [:key, :host, :service], do: Application.delete_env(:fita_sh, k)
      restart(autostart: false)
    end)
  end

  test "starts with the application configuration, and sends what is left when stopping", %{
    fake: fake,
    key: key
  } do
    restart(autostart: true, key: key, host: fake.url, service: "from-config")
    FitaSh.info("before stopping")
    Application.stop(:fita_sh)

    assert [%{"message" => "before stopping", "service" => "from-config"}] =
             items(FakeFita.requests(fake, "/v1/logs"))
  end

  test "with flush_on_exit off, stopping doesn't wait for the send", %{fake: fake} do
    restart(autostart: false)
    start(fake, flush_on_exit: false, batch: [interval: 60_000])
    FitaSh.info("left behind")
    Application.stop(:fita_sh)
    assert FakeFita.requests(fake, "/v1/logs") == []
    # stopped, nothing raises
    assert FitaSh.info("after") == :ok
    assert FitaSh.init([]) == :ok
    assert FitaSh.close() == false
  end

  test "an init that breaks halfway undoes what it started and warns, and the app carries on", %{
    fake: fake
  } do
    restart(autostart: false)
    # the name of one of the queues is already taken
    Process.register(self(), :fita_sh_metrics)
    assert start(fake) == :ok
    assert FitaSh.Client.config() == nil
    assert DynamicSupervisor.which_children(FitaSh.Running) == []
    assert Enum.any?(warnings(), &(&1 =~ "internal error in init, the SDK won't start"))
    assert FitaSh.info("nothing") == :ok
    assert FitaSh.flush(100)
  end
end
