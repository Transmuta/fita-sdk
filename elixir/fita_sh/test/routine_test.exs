defmodule FitaSh.RoutineTest do
  @moduledoc """
  The routine nobody is behind (`contract/routine.json`, the file and not a copy): the paths whose requests become
  neither a trace nor a point of `http.server.request.duration`, and how the app's list and `FITA_TRACE_ROUTINE`
  come in. The traces side is in `fita_sh_tracing`.
  """
  use FitaSh.Case, async: false

  alias FitaSh.{Config, Routine}

  @contract Path.expand("../../../contract/routine.json", __DIR__) |> File.read!() |> JSON.decode!()

  describe "contract/routine.json" do
    test "the default list" do
      assert Routine.default_paths() == @contract["default_paths"]
    end

    for c <- @contract["cases"] do
      test "#{c["path"]}: #{c["note"]}" do
        c = unquote(Macro.escape(c))
        list = Routine.paths(c["extra"], c["routine"] == true)
        assert Routine.ignored?(c["path"], list) == c["expected"]
      end
    end

    for c <- @contract["env"] do
      test "FITA_IGNORE_PATHS: #{c["note"]}" do
        c = unquote(Macro.escape(c))
        assert Routine.read_list(c["value"]) == c["expected"]
      end
    end
  end

  describe "in the configuration" do
    defp resolve(opts, env \\ []) do
      Enum.each(env, fn {k, v} -> System.put_env(k, v) end)

      try do
        {:ok, config, _notes} = Config.resolve([key: "fita_br_sec_test1234567890"] ++ opts)
        config.ignore_paths
      after
        Enum.each(env, fn {k, _} -> System.delete_env(k) end)
      end
    end

    test "the option and the variable add to the default list" do
      assert resolve([ignore_paths: ["/saude"]], [{"FITA_IGNORE_PATHS", "/ping"}]) ==
               @contract["default_paths"] ++ ["/saude", "/ping"]
    end

    test "FITA_TRACE_ROUTINE=true (or 1) empties the list, over the code" do
      assert resolve([ignore_paths: ["/saude"]], [{"FITA_TRACE_ROUTINE", "true"}]) == []
      assert resolve([], [{"FITA_TRACE_ROUTINE", "1"}]) == []
      assert resolve(trace_routine: true) == []

      assert resolve([trace_routine: true], [{"FITA_TRACE_ROUTINE", "false"}]) ==
               @contract["default_paths"]
    end

    test "what isn't a list of text is left out, and the default stays" do
      assert resolve(ignore_paths: "/saude") == @contract["default_paths"]
      assert resolve(ignore_paths: [1, "/saude"]) == @contract["default_paths"] ++ ["/saude"]
    end
  end

  describe "the request metric" do
    defp request(path, status) do
      conn = %{method: "GET", request_path: path, status: status, state: :sent, private: %{}}
      FitaSh.Requests.handle([:bandit, :request, :start], %{}, %{conn: conn}, nil)
      FitaSh.Requests.handle([:bandit, :request, :stop], %{duration: 1000}, %{conn: conn}, nil)
    end

    defp counted(fake) do
      FitaSh.flush()

      for p <- points(FakeFita.requests(fake, "/v1/metrics")),
          p.name == "http.server.request.duration",
          do: {p.labels["http.response.status_code"], p.data["count"]}
    end

    test "the health probe, the metrics scrape and the app's own path don't count", %{fake: fake} do
      start(fake, ignore_paths: ["/saude"])
      for path <- ["/healthz", "/saude", "/metrics", "/readyz"], do: request(path, 200)
      request("/orders", 201)
      assert counted(fake) == [{"201", 1}]
    end

    test "with trace_routine, they count", %{fake: fake} do
      start(fake, trace_routine: true)
      request("/healthz", 200)
      assert counted(fake) == [{"200", 1}]
    end
  end
end
