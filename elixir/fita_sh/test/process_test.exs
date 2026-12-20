defmodule FitaSh.ProcessTest do
  @moduledoc """
  The SDK in a real, separate VM: a script that ends, one that crashes and one that gets the `SIGTERM`, each
  with the key and the address only in the environment, like a customer's app.
  """
  use ExUnit.Case, async: false

  alias FitaSh.FakeFita

  @moduletag timeout: 60_000

  setup do
    fake = FakeFita.start()
    FakeFita.respond(fake, "/v1/flags/rules", {200, [], ~s({"flags":[]})})
    on_exit(fn -> FakeFita.stop(fake) end)
    %{fake: fake}
  end

  defp script(dir, body) do
    path = Path.join(dir, "app.exs")
    File.write!(path, body)
    path
  end

  defp env(fake) do
    [
      {"FITA_KEY", "fita_br_sec_test1234567890"},
      {"FITA_HOST", fake.url},
      {"FITA_SERVICE", "process"},
      {"FITA_RELEASE", "r1"}
    ]
  end

  defp elixir(path, fake) do
    ebin = Application.app_dir(:fita_sh, "ebin")
    System.cmd("elixir", ["-pa", ebin, path], env: env(fake), stderr_to_stdout: false)
  end

  @tag :tmp_dir
  test "a script that ends sends what is left before exiting", %{fake: fake, tmp_dir: dir} do
    path =
      script(dir, """
      {:ok, _} = Application.ensure_all_started(:fita_sh)
      FitaSh.info("at the end of the script")
      """)

    {_out, status} = elixir(path, fake)
    assert status == 0
    assert [request] = FakeFita.requests(fake, "/v1/logs")

    assert [%{"message" => "at the end of the script", "service" => "process"}] =
             JSON.decode!(request.body)
  end

  # without `mix`, asking Mix for the app's name takes down whoever asks
  @tag :tmp_dir
  test "a standalone script, without the service name, starts too", %{fake: fake, tmp_dir: dir} do
    path =
      script(dir, """
      {:ok, _} = Application.ensure_all_started(:fita_sh)
      FitaSh.info("no service")
      """)

    ebin = Application.app_dir(:fita_sh, "ebin")
    env = List.keyreplace(env(fake), "FITA_SERVICE", 0, {"FITA_SERVICE", nil})
    assert {_out, 0} = System.cmd("elixir", ["-pa", ebin, path], env: env)
    assert [request] = FakeFita.requests(fake, "/v1/logs")
    assert [%{"message" => "no service", "service" => "elixir"}] = JSON.decode!(request.body)
  end

  @tag :tmp_dir
  test "the error that escapes the script: sends it, writes to stderr and exits with 1, as without the SDK",
       %{fake: fake, tmp_dir: dir} do
    path =
      script(dir, """
      {:ok, _} = Application.ensure_all_started(:fita_sh)
      Process.sleep(50)
      raise ArgumentError, "unhandled crash r1"
      """)

    port =
      Port.open({:spawn_executable, System.find_executable("elixir")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: ["-pa", Application.app_dir(:fita_sh, "ebin"), path],
        env: Enum.map(env(fake), fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)
      ])

    {output, status} = collect(port, "")
    assert status == 1
    assert output =~ "** (ArgumentError) unhandled crash r1"

    assert [request] = FakeFita.requests(fake, "/api/1/envelope/")
    [_, _, event, ""] = String.split(request.body, "\n")
    [value] = JSON.decode!(event)["exception"]["values"]
    assert value["type"] == "ArgumentError"
    assert value["value"] == "unhandled crash r1"
    assert value["mechanism"] == %{"type" => "onuncaughtexception", "handled" => false}
    assert List.last(value["stacktrace"]["frames"])["filename"] =~ "app.exs"
  end

  @tag :tmp_dir
  test "SIGTERM: sends what is left and ends as it would without the SDK", %{
    fake: fake,
    tmp_dir: dir
  } do
    path =
      script(dir, """
      {:ok, _} = Application.ensure_all_started(:fita_sh)
      FitaSh.info("before the signal", %{os_pid: System.pid()})
      IO.puts("ready " <> System.pid())
      Process.sleep(:infinity)
      """)

    port =
      Port.open({:spawn_executable, System.find_executable("elixir")}, [
        :binary,
        :exit_status,
        args: ["-pa", Application.app_dir(:fita_sh, "ebin"), path],
        env: Enum.map(env(fake), fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)
      ])

    os_pid =
      receive do
        {^port, {:data, "ready " <> pid}} -> String.trim(pid)
      after
        20_000 -> flunk("the script didn't start")
      end

    assert FakeFita.requests(fake, "/v1/logs") == []
    System.cmd("kill", ["-TERM", os_pid])
    {_output, status} = collect(port, "")
    assert status == 0
    assert [request] = FakeFita.requests(fake, "/v1/logs")
    messages = request.body |> JSON.decode!() |> Enum.map(& &1["message"])
    assert "before the signal" in messages
    # OTP's own notice on getting the signal goes too, through the Logger
    assert "SIGTERM received - shutting down" in messages
  end

  # On OTP 28, killing a process in the middle of a regular expression takes down the whole VM (SIGSEGV). The
  # redaction runs in the app's process, which can be killed at any time: the canceled request, the Task that ran
  # out of time.
  @tag :tmp_dir
  test "a process killed in the middle of the redaction doesn't take the VM down", %{
    fake: fake,
    tmp_dir: dir
  } do
    path =
      script(dir, """
      text = String.duplicate("a1=2 key-3.4 token=x Bearer abc123def456 1 2 3 4 5 6 7 8 9 0 1 2 ", 400)
      policy = FitaSh.Redact.policy()
      stop = System.monotonic_time(:millisecond) + 5_000

      run = fn run ->
        pids =
          for _ <- 1..16,
              do: spawn_monitor(fn -> for(_ <- 1..5, do: FitaSh.Redact.redact(%{text => text}, policy)) end)

        Process.sleep(:rand.uniform(8))
        for {pid, _} <- pids, do: Process.exit(pid, :kill)
        for {_, ref} <- pids, do: receive(do: ({:DOWN, ^ref, _, _, _} -> :ok))
        if System.monotonic_time(:millisecond) < stop, do: run.(run)
      end

      run.(run)
      IO.puts("still up")
      """)

    assert {"still up\n", 0} = elixir(path, fake)
  end

  defp collect(port, acc) do
    receive do
      {^port, {:data, data}} -> collect(port, acc <> data)
      {^port, {:exit_status, status}} -> {acc, status}
    after
      30_000 -> flunk("the process didn't end: #{acc}")
    end
  end
end
