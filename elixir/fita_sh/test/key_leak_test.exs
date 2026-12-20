defmodule FitaSh.KeyLeakTest do
  @moduledoc """
  The key doesn't show up anywhere the app writes: not in the crash report of each SDK process (the message,
  the state, the arguments, the dictionary, the reason), nor in what `:sys` shows, nor in the SDK's own
  warnings. The events are seen raw, as a `:logger` handler receives them, and also as Elixir writes them.
  """
  use FitaSh.Case, async: false

  alias FitaSh.Client

  @processes [
    FitaSh.Supervisor,
    FitaSh.Client,
    FitaSh.Tasks,
    FitaSh.Running,
    FitaSh.Rules,
    FitaSh.Reporter,
    FitaSh.Exit,
    :fita_sh_logs,
    :fita_sh_errors,
    :fita_sh_events,
    :fita_sh_traces,
    :fita_sh_metrics
  ]

  defmodule Raw do
    @moduledoc false
    def log(event, %{config: %{pid: pid}}), do: send(pid, {:raw, event})
  end

  setup %{fake: fake} do
    :ok = :logger.add_handler(:fita_raw, Raw, %{level: :all, config: %{pid: self()}})

    on_exit(fn ->
      :logger.remove_handler(:fita_raw)
      restart()
    end)

    restart()
    # capture_crashes: FitaSh.Exit only starts with it
    start(fake, capture_crashes: true)
    :ok
  end

  # the application again: the supervisor gives up on it after three crashes in a row
  defp restart do
    Application.stop(:fita_sh)
    {:ok, _} = Application.ensure_all_started(:fita_sh)
  end

  # without Elixir's translator, the supervision reports arrive too, and everything arrives raw
  defp raw_reports(fun) do
    {:ok, {translator, extra}} = fetch_filter(:logger_translator)
    :ok = :logger.remove_primary_filter(:logger_translator)

    try do
      fun.()
    after
      :ok = :logger.add_primary_filter(:logger_translator, {translator, extra})
    end
  end

  defp fetch_filter(id) do
    Enum.find_value(:logger.get_primary_config().filters, :error, fn {name, filter} ->
      if name == id, do: {:ok, filter}
    end)
  end

  defp events(wait \\ 300) do
    receive do
      {:raw, event} -> [event | events(50)]
    after
      wait -> []
    end
  end

  # the term as each one would write it: Elixir's inspect, Erlang's ~p, and the text already built
  defp written(term) do
    text =
      case term do
        %{msg: {:string, chardata}} -> IO.chardata_to_string(chardata)
        %{msg: {format, args}} when is_list(args) -> :io_lib.format(format, args)
        _other -> ""
      end

    IO.chardata_to_string([
      inspect(term, limit: :infinity, printable_limit: :infinity, structs: false),
      :io_lib.format(~c"~tp", [term]),
      text
    ])
  end

  defp refute_key(term, key, what) do
    text = written(term)

    if text =~ key do
      {at, _} = :binary.match(text, key)
      flunk("the key shows up in #{what}: …#{binary_part(text, max(0, at - 160), 160)}")
    end
  end

  test "the list above has every SDK process" do
    found =
      for {id, pid, _type, _modules} <- Supervisor.which_children(FitaSh.Supervisor),
          do: {id, pid}

    running = for {_id, pid, _, _} <- DynamicSupervisor.which_children(FitaSh.Running), do: pid
    known = Enum.map(@processes, &Process.whereis/1)
    assert Enum.all?(Enum.map(found, &elem(&1, 1)) ++ running, &(&1 in known))
    assert Enum.all?(known, &is_pid/1)
  end

  for name <- @processes do
    @name name
    test "#{inspect(name)}: the state, the dictionary, :sys and the child spec", %{key: key} do
      pid = Process.whereis(@name)
      refute_key(:sys.get_status(pid), key, "sys.get_status")
      refute_key(:sys.get_state(pid), key, "sys.get_state")
      refute_key(Process.info(pid, [:dictionary, :messages, :links]), key, "process_info")

      if @name in [FitaSh.Supervisor, FitaSh.Tasks, FitaSh.Running] do
        for {id, _pid, _, _} <- Supervisor.which_children(pid),
            id != :undefined,
            do: refute_key(:supervisor.get_childspec(pid, id), key, "get_childspec")
      end
    end

    for translated <- [true, false], how <- [:message, :state, :reason] do
      @tag name: name, translated: translated, how: how
      test "#{inspect(name)} goes down (#{how}, #{if translated, do: "Elixir's text", else: "the raw event"})",
           %{key: key, name: name, translated: translated, how: how} do
        pid = Process.whereis(name)
        ref = Process.monitor(pid)

        fall = fn ->
          fall(pid, how)
          assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 2000
          refute_key(reason, key, "the exit reason")
          events()
        end

        events = if translated, do: fall.(), else: raw_reports(fall)
        for event <- events, do: refute_key(event, key, "a logger event")
        if not translated, do: assert(events != [])
      end
    end
  end

  # taken down by a message nobody expects (DynamicSupervisor only goes down with a call)
  defp fall(pid, :message) do
    GenServer.cast(pid, {:does_not_exist, 1})
    send(pid, {:"$gen_call", {self(), make_ref()}, {:does_not_exist, 1}})
  end

  # with a state that won't do, and the real one inside it
  defp fall(pid, :state) do
    try do
      :sys.replace_state(pid, fn s -> {:spoiled, s} end)
    catch
      :exit, _ -> :ok
    end

    fall(pid, :message)
  end

  # from outside, with a reason nobody handles; one that traps exits goes down with kill
  defp fall(pid, :reason) do
    Process.exit(pid, :boom)
    Process.sleep(50)
    Process.exit(pid, :kill)
  end

  test "the processes of Erlang's HTTP client that go down holding a request", %{key: key} do
    # a server that accepts the connection and never answers
    {:ok, silent} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(silent)
    me = self()

    for translated <- [true, false], name <- [:httpc_handler, :httpc_manager] do
      fall = fn ->
        spawn(fn ->
          headers = fn -> FitaSh.Lanes.auth_headers(Client.config().key) end
          answer = FitaSh.Http.post_json("http://127.0.0.1:#{port}/x", headers, "{}")
          send(me, {:answer, answer})
        end)

        {:ok, socket} = :gen_tcp.accept(silent, 2000)
        # the whole request arrived, with the key: it is in the state of the connection process
        {:ok, request} = :gen_tcp.recv(socket, 0, 2000)
        assert request =~ key

        pids = if name == :httpc_manager, do: [Process.whereis(:httpc_fita_sh)], else: handlers()
        assert pids != []

        for pid <- pids do
          ref = Process.monitor(pid)
          fall(pid, :state)

          # the exit reason is the Erlang process's, and only :httpc gets it: what counts is the log
          assert_receive {:DOWN, ^ref, _, _, _reason}, 2000
        end

        :gen_tcp.close(socket)
        assert_receive {:answer, answer}, 12_000
        assert answer in [{:error, :network}, {:error, :client}]
        events()
      end

      events = if translated, do: fall.(), else: raw_reports(fall)
      assert events != [], "no crash of #{name} was written"
      for event <- events, do: refute_key(event, key, "a logger event (#{name})")
    end
  end

  defp handlers do
    for pid <- Process.list(),
        {:dictionary, dictionary} <- [Process.info(pid, :dictionary)],
        match?({:httpc_handler, _, _}, dictionary[:"$initial_call"]),
        do: pid
  end

  test "the filter only touches the reports the key goes through, and leaves with the application",
       %{key: key} do
    require Logger
    sealed = Client.config().key
    report = %{msg: {:report, %{state: key}}, level: :error, meta: %{error_logger: %{tag: :error}}}

    # the app's log, and the crash of an app process, go through unread
    assert FitaSh.KeyFilter.filter(put_in(report.meta, %{}), sealed) == :ignore
    assert FitaSh.KeyFilter.filter(report, sealed) == :ignore
    Logger.error("from the app")
    assert Enum.any?(events(), &(written(&1) =~ "from the app"))

    # the key as text, as a charlist, in an improper list, in a struct and as a field name
    Process.put(:"$ancestors", [:inets_sup])

    term = [
      ~c"Bearer #{key}",
      ["a" | key],
      {key, %URI{host: key}},
      %{key => 1},
      [~c"x", 1.5, self()],
      <<3::3>>
    ]

    assert %{msg: {:report, %{state: clean}}} =
             FitaSh.KeyFilter.filter(put_in(report.msg, {:report, %{state: term}}), sealed)

    assert clean == [
             ~c"Bearer [redacted]",
             ["a" | "[redacted]"],
             {"[redacted]", %URI{host: "[redacted]"}},
             %{"[redacted]" => 1},
             [~c"x", 1.5, self()],
             <<3::3>>
           ]

    installed? = fn -> List.keymember?(:logger.get_primary_config().filters, :fita_sh_key, 0) end
    assert installed?.()
    Application.stop(:fita_sh)
    refute installed?.()
  end

  test "an error from inside the SDK doesn't carry the configuration to the warning", %{key: key} do
    config = Client.config()
    refute_key(config, key, "the configuration")
    # called with extra arguments, and therefore without the name in the compiler's sight
    module = Enum.random([FitaSh.Keys])

    for fun <- [
          fn -> Map.fetch!(config, :does_not_exist) end,
          fn -> Keyword.fetch!([key: key], :does_not_exist) end,
          fn -> raise("the key is #{key}") end,
          fn -> module.region_host(config, key) end,
          fn -> exit({:timeout, {GenServer, :call, [Client, {:start, [key: key]}, 1]}}) end
        ],
        do: FitaSh.Guard.run(:"test_#{System.unique_integer([:positive])}", nil, fun)

    warnings = warnings()
    assert length(warnings) == 5
    for warning <- warnings, do: refute(warning =~ key, warning)
  end

  test "an init that doesn't answer doesn't write the options", %{key: key} do
    Application.stop(:fita_sh)
    FitaSh.init(key: key, host: "http://127.0.0.1:1")
    Application.ensure_all_started(:fita_sh)
    pid = Process.whereis(Client)
    :sys.suspend(pid)
    caller = spawn(fn -> FitaSh.init(key: key, host: "http://127.0.0.1:1") end)
    Process.sleep(50)
    refute_key(Process.info(pid, :messages), key, "the init message")
    Process.exit(pid, :kill)
    Process.sleep(50)
    refute Process.alive?(caller)
    for event <- events(), do: refute_key(event, key, "a logger event")
  end

  test "a network and a JSON that fail don't give the header back", %{fake: fake, key: key} do
    headers = [{"authorization", "Bearer " <> key}]

    for {url, body} <- [
          {"http://127.0.0.1:1/x", "{}"},
          {"http:// crooked/x", "{}"},
          {"", "{}"},
          {fake.url <> "/x", :not_a_text}
        ] do
      result =
        try do
          {FitaSh.Http.post_json(url, headers, body), FitaSh.Http.get(url, headers)}
        catch
          kind, reason -> {kind, reason, __STACKTRACE__}
        end

      refute_key(result, key, "the result of #{inspect(url)}")
    end

    FakeFita.respond(fake, "/v1/flags/rules", {200, [], "this is not JSON"})
    send(FitaSh.Rules, :fetch)
    Process.sleep(200)
    for event <- events(), do: refute_key(event, key, "a logger event")
  end

  test "a detached process that goes down holding the key, and the filter's doubt", %{key: key} do
    raw_reports(fn ->
      spawn(fn -> :erlang.error({:with_the_key, key}) end)
      # the one that writes this crash is the emulator, through a process of its own
      Process.sleep(200)
      events = events()
      assert Enum.any?(events, &(written(&1) =~ "with_the_key"))
      for event <- events, do: refute_key(event, key, "the crash of the detached process")
    end)

    # unable to read the key, the report doesn't go out
    event = %{msg: {:report, %{}}, level: :error, meta: %{error_logger: %{emulator: true}}}
    assert FitaSh.KeyFilter.filter(event, %{secret: fn -> raise("x") end}) == :stop

    assert FitaSh.KeyFilter.filter(
             put_in(event.msg, {:report, %{l: [?a | -1]}}),
             Client.config().key
           )
  end
end
