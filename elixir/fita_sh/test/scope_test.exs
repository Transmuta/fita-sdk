defmodule FitaSh.ScopeTest do
  use FitaSh.Case, async: false

  alias FitaSh.Scope

  @rules %{
    "flags" => [
      %{
        "key" => "a",
        "kind" => "toggle",
        "on" => true,
        "fallback" => "off",
        "rest" => "off",
        "variants" => [
          %{"key" => "on", "value" => "true"},
          %{"key" => "off", "value" => "false"}
        ],
        "rules" => [
          %{"who" => %{"kind" => "everyone"}, "percent" => 100, "split" => %{"on" => 100}}
        ]
      }
    ]
  }

  defp id(scope), do: scope && scope.user.id

  test "the tasks the block waits for inherit the user, and the user's flags" do
    {:ok, sup} = Task.Supervisor.start_link()

    FitaSh.with_user("u1", fn ->
      assert Task.async(fn -> id(Scope.get()) end) |> Task.await() == "u1"

      assert Task.async(fn -> Task.async(fn -> id(Scope.get()) end) |> Task.await() end)
             |> Task.await() == "u1"

      assert [ok: "u1", ok: "u1"] =
               Task.async_stream([1, 2], fn _ -> id(Scope.get()) end)
               |> Enum.to_list()

      assert Task.Supervisor.async(sup, fn -> id(Scope.get()) end) |> Task.await() == "u1"
      assert Task.Supervisor.async_nolink(sup, fn -> id(Scope.get()) end) |> Task.await() == "u1"

      assert [ok: "u1"] =
               Task.Supervisor.async_stream_nolink(sup, [1], fn _ -> id(Scope.get()) end)
               |> Enum.to_list()
    end)
  end

  test "a detached task and a plain process don't inherit" do
    {:ok, sup} = Task.Supervisor.start_link()
    me = self()

    FitaSh.with_user("u1", fn ->
      Task.start(fn -> send(me, {:detached, Scope.get()}) end)
      Task.start_link(fn -> send(me, {:linked, Scope.get()}) end)
      Task.Supervisor.start_child(sup, fn -> send(me, {:child, Scope.get()}) end)
      spawn(fn -> send(me, {:spawn, Scope.get()}) end)

      for tag <- [:detached, :linked, :child, :spawn], do: assert_receive({^tag, nil})
    end)
  end

  test "a task keeps the user from the start, even if its creator changes later" do
    me = self()

    task =
      FitaSh.with_user("u1", fn ->
        task =
          Task.async(fn ->
            first = id(Scope.get())
            send(me, :read)

            receive do
              :again -> {first, id(Scope.get())}
            end
          end)

        assert_receive :read
        task
      end)

    FitaSh.with_user("u2", fn ->
      send(task.pid, :again)
      assert Task.await(task) == {"u1", "u1"}
    end)
  end

  test "the task's log, error and flag carry the user", %{fake: fake} do
    FakeFita.respond(fake, "/v1/flags/rules", {200, [], JSON.encode!(@rules)})
    start(fake)
    assert FitaSh.ready(2000)

    FitaSh.with_user("u7", fn ->
      Task.async(fn ->
        assert FitaSh.flag("a", false)
        FitaSh.info("in the task")
        FitaSh.capture_error(%RuntimeError{message: "in the task"})
      end)
      |> Task.await()
    end)

    assert FitaSh.flush(2000)
    assert [log] = items(FakeFita.requests(fake, "/v1/logs"))
    assert %{"user_id" => "u7", "flag.a" => "on"} = log
    [request] = FakeFita.requests(fake, "/api/1/envelope/")
    assert %{"user" => %{"id" => "u7"}} = envelope_event(request)
  end

  test "the automatic user lasts until the request boundary, and with_user wins over it" do
    assert Scope.put_auto("auto")
    assert id(Scope.get()) == "auto"
    refute Scope.put_auto("auto")

    FitaSh.with_user("code", fn ->
      refute Scope.put_auto("other")
      assert id(Scope.get()) == "code"
    end)

    assert id(Scope.get()) == "auto"
    FitaSh.Capture.request_boundary()
    assert Scope.get() == nil

    FitaSh.with_user("code", fn ->
      FitaSh.Capture.request_boundary()
      assert id(Scope.get()) == "code"
    end)
  end

  test "the automatic user can change, and the inherited one is gone at the request boundary" do
    assert Scope.put_auto("a")
    assert Scope.put_auto("b")
    assert id(Scope.get()) == "b"
    Scope.clear_auto()

    FitaSh.with_user("u1", fn ->
      Task.async(fn ->
        assert id(Scope.get()) == "u1"
        Scope.clear_auto()
        # and, as the creator is still waiting, the next reading inherits again
        assert id(Scope.get()) == "u1"
      end)
      |> Task.await()
    end)
  end

  test "a task whose creator has no user doesn't look again, not even when the creator gets one" do
    me = self()

    task =
      Task.async(fn ->
        send(me, {:before, Scope.get()})
        receive(do: (:again -> Scope.get()))
      end)

    assert_receive {:before, nil}

    FitaSh.with_user("u1", fn ->
      send(task.pid, :again)
      assert Task.await(task) == nil
    end)
  end

  test "the creator has already ended, or the list has another shape: nobody" do
    {pid, ref} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^ref, _, _, _}

    for callers <- [[pid], [:not_a_pid], :malformed] do
      Task.async(fn ->
        Process.put(:"$callers", callers)
        assert Scope.get() == nil
      end)
      |> Task.await()
    end
  end
end
