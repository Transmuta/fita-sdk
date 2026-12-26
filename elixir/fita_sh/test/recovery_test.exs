defmodule FitaSh.RecoveryTest do
  @moduledoc """
  An SDK process that dies comes back, and the whole SDK comes back with it: logs, errors, events, metrics, traces
  and flags. And, however many times it goes down, the SDK doesn't take the app's tree with it.
  """
  use FitaSh.Case, async: false

  @flag %{
    "key" => "a",
    "kind" => "toggle",
    "on" => true,
    "fallback" => "off",
    "variants" => [%{"key" => "on"}, %{"key" => "off"}],
    "rules" => [
      %{"who" => %{"kind" => "everyone"}, "percent" => 100, "split" => %{"on" => 100}}
    ]
  }

  @processes [
    FitaSh.Client,
    FitaSh.Running,
    FitaSh.Tasks,
    FitaSh.Rules,
    FitaSh.Reporter,
    FitaSh.Exit,
    :fita_sh_logs,
    :fita_sh_errors,
    :fita_sh_events,
    :fita_sh_traces,
    :fita_sh_metrics
  ]

  setup %{fake: fake} do
    # a rule that didn't change comes back as 304: whoever lost the ones in memory wouldn't see them again
    FakeFita.respond(fake, "/v1/flags/rules", fn request ->
      if request.headers["if-none-match"] == "\"v1\"",
        do: {304, [], ""},
        else: {200, [{"etag", "\"v1\""}], JSON.encode!(%{"flags" => [@flag]})}
    end)

    start(fake, capture_crashes: true, metrics: :app)
    assert FitaSh.ready(2000)

    on_exit(fn ->
      # whatever a failed test may have left halfway
      Application.stop(:fita_sh)
      {:ok, _} = Application.ensure_all_started(:fita_sh)
    end)
  end

  defp kill(name) do
    pid = Process.whereis(name)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1000
    pid
  end

  # waits for every SDK process to be up, and to stay that way
  defp settle(tries \\ 60) do
    before = Enum.map(@processes, &Process.whereis/1)
    Process.sleep(50)

    cond do
      Enum.all?(before, &is_pid/1) and before == Enum.map(@processes, &Process.whereis/1) ->
        :ok

      tries == 0 ->
        flunk("didn't come back: #{inspect(Enum.reject(@processes, &Process.whereis/1))}")

      true ->
        settle(tries - 1)
    end
  end

  defp works(fake, mark) do
    assert FitaSh.flag("a", false)
    FitaSh.info(mark)
    FitaSh.track(mark)
    FitaSh.metric(mark, 1, %{}, type: :counter)
    assert is_binary(FitaSh.capture_error(%RuntimeError{message: mark}))
    FitaSh.Bridge.send_spans(%{"mark" => mark})
    assert FitaSh.flush(3000)

    for path <- ~w(/v1/logs /v1/events /v1/metrics /v1/traces /api/1/envelope/),
        do: assert(Enum.any?(FakeFita.requests(fake, path), &(&1.body =~ mark)), "#{path}: #{mark}")
  end

  for name <- @processes do
    @tag process: name
    test "#{inspect(name)} killed from outside: everything goes on", %{fake: fake, process: name} do
      works(fake, "before")
      FitaSh.metric("added-before", 2, %{}, type: :counter)
      kill(name)
      settle()
      # goes through a fetch of the rules after the crash
      refetch_rules()
      Process.sleep(300)
      works(fake, "after")
      assert FitaSh.Client.config() != nil

      # what had already been added doesn't belong to the one that went down
      assert [%{data: %{"asDouble" => 2}}] =
               fake
               |> FakeFita.requests("/v1/metrics")
               |> points()
               |> Enum.filter(&(&1.name == "added-before"))

      assert FitaSh.close(2000)
      assert DynamicSupervisor.which_children(FitaSh.Running) == []
    end
  end

  test "repeated crashes don't take the application down, and the SDK still comes back", %{
    fake: fake
  } do
    top = Process.whereis(FitaSh.Supervisor)

    for name <- [FitaSh.Client, FitaSh.Running, FitaSh.Tasks, :fita_sh_logs, FitaSh.Rules],
        _ <- 1..10 do
      if Process.whereis(name), do: kill(name)
      settle()
    end

    assert Process.whereis(FitaSh.Supervisor) == top
    works(fake, "after")
  end

  test "unable to come back (a queue's name is already someone else's), warns and stays off", %{
    fake: fake
  } do
    pid = Process.whereis(:fita_sh_traces)
    :ok = DynamicSupervisor.terminate_child(FitaSh.Running, pid)
    Process.register(self(), :fita_sh_traces)
    kill(FitaSh.Client)
    assert Enum.any?(warnings(2000), &(&1 =~ "the SDK went down and didn't come back"))
    assert FitaSh.Client.config() == nil
    assert DynamicSupervisor.which_children(FitaSh.Running) == []
    assert FitaSh.info("nothing") == :ok
    assert FitaSh.flag("a", true)
    assert FakeFita.requests(fake, "/v1/logs") == []
  end

  test "a cohort question that died halfway doesn't get stuck", %{fake: fake} do
    cohort = put_in(@flag, ["rules", Access.at(0), "who"], %{"kind" => "cohort", "value" => "c"})
    :ets.insert(:fita_sh_rules, {"b", Map.put(cohort, "key", "b")})
    me = self()

    FakeFita.respond(fake, "/v1/flags", fn request ->
      if request.path == "/v1/flags" do
        send(me, :asked)
        Process.sleep(200)
        {200, [], ~s({"flags":{"b":{"variant":"on"}}})}
      else
        {304, [], ""}
      end
    end)

    FitaSh.with_user("u1", fn -> FitaSh.flag("b", false) end)
    assert_receive :asked, 1000
    kill(FitaSh.Tasks)
    settle()
    FitaSh.with_user("u1", fn -> FitaSh.flag("b", false) end)
    assert_receive :asked, 1000
  end

  test "an application stopped and started again begins from scratch, with the new configuration",
       %{fake: fake} do
    Application.stop(:fita_sh)
    assert FitaSh.Client.config() == nil
    refute :fita_sh in :logger.get_handler_ids()
    {:ok, _} = Application.ensure_all_started(:fita_sh)
    start(fake, service: "other", capture_crashes: true, metrics: :app)
    assert FitaSh.ready(2000)
    works(fake, "again")
    assert Enum.any?(FakeFita.requests(fake, "/v1/logs"), &(&1.body =~ "other"))
  end
end
