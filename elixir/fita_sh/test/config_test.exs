defmodule FitaSh.ConfigTest do
  use FitaSh.Case, async: false

  alias FitaSh.Config

  # the app's release also comes from the CI's and the hosting's variables: the test runs without the local ones
  @release_vars ~w(RENDER_GIT_COMMIT RAILWAY_GIT_COMMIT_SHA HEROKU_SLUG_COMMIT SOURCE_VERSION
                   GITHUB_SHA CI_COMMIT_SHA FLY_IMAGE_REF RELEASE_VSN)

  setup do
    found = for name <- @release_vars, value = System.get_env(name), do: {name, value}
    Enum.each(@release_vars, &System.delete_env/1)
    on_exit(fn -> System.put_env(found) end)
  end

  defp with_env(vars, fun) do
    Enum.each(vars, fn {k, v} -> System.put_env(k, v) end)

    try do
      fun.()
    after
      Enum.each(vars, fn {k, _} -> System.delete_env(k) end)
    end
  end

  defp resolve(opts), do: Config.resolve([key: "fita_br_sec_test1234567890"] ++ opts)

  describe "region" do
    test "without a host, the address is the one of the key's region" do
      assert {:ok, %{host: "https://in-br.fita.sh"}, []} = resolve([])

      assert {:ok, %{host: "https://in-us.fita.sh"}, []} =
               Config.resolve(key: "fita_us_sec_test1234567890", region: "us")
    end

    test "an option that disagrees with the key warns, and the key's applies" do
      assert {:ok, %{host: "https://in-br.fita.sh"}, [warning]} = resolve(region: "us")
      assert warning =~ "the key's applies"

      assert {:ok, %{host: "https://in-br.fita.sh"}, [warning]} = resolve(region: "xx")
      assert warning =~ "doesn't exist"

      with_env([{"FITA_REGION", "de"}], fn ->
        assert {:ok, %{host: "https://in-br.fita.sh"}, [_]} = resolve(region: "br")
      end)
    end
  end

  describe "batch" do
    test "the default is 1 s, 500 items and 1 MB" do
      assert {:ok, %{batch: %{interval: 1000, max_items: 500, max_bytes: 1_048_576}}, []} =
               resolve([])

      assert {:ok, %{batch: %{interval: 250, max_items: 50, max_bytes: 4096}}, []} =
               resolve(batch: [interval: 250, max_items: 50, max_bytes: 4096])
    end

    test "what goes past the cap becomes the limit, with a warning" do
      assert {:ok, %{batch: batch}, [warning]} =
               resolve(batch: [interval: 10, max_items: 5000, max_bytes: 10_000_000, x: 1])

      assert batch == %{interval: 100, max_items: 500, max_bytes: 1_048_576}
      assert warning =~ "interval 10 is outside 100 to 60000"
      assert warning =~ "max_items 5000"
      assert warning =~ "ignored: x"

      assert {:ok, %{batch: %{interval: 60_000}}, [_]} = resolve(batch: %{interval: 3_600_000})
      assert {:ok, %{batch: %{interval: 1000}}, [_]} = resolve(batch: :fast)
    end

    test "the queue uses the configured batch", %{fake: fake} do
      start(fake, batch: [interval: 60_000, max_items: 2])
      FitaSh.info("one")
      Process.sleep(200)
      assert FakeFita.requests(fake, "/v1/logs") == []
      FitaSh.info("two")
      assert [request] = FakeFita.wait(fake, "/v1/logs")
      assert length(JSON.decode!(request.body)) == 2
    end
  end

  describe "sample_rate" do
    test "comes from init, and FITA_SAMPLE_RATE wins" do
      assert {:ok, %{sample_rate: nil}, []} = resolve([])
      assert {:ok, %{sample_rate: 0.25}, []} = resolve(sample_rate: 0.25)

      with_env([{"FITA_SAMPLE_RATE", "0.5"}], fn ->
        assert {:ok, %{sample_rate: 0.5}, []} = resolve(sample_rate: 0.25)
      end)
    end

    test "outside 0 to 1 becomes the limit, and what isn't a number becomes 1, with a warning" do
      assert {:ok, %{sample_rate: 1.0}, [warning]} = resolve(sample_rate: 3)
      assert warning =~ "outside 0 to 1"
      assert {:ok, %{sample_rate: +0.0}, [_]} = resolve(sample_rate: -1)
      assert {:ok, %{sample_rate: 1.0}, [warning]} = resolve(sample_rate: "half")
      assert warning =~ "isn't a number"
    end
  end

  describe "log_level" do
    test "info in production and debug elsewhere; an unknown one warns and the default applies" do
      assert {:ok, %{min_level: 1}, []} = resolve([])
      assert {:ok, %{min_level: 0}, []} = resolve(env: "staging")
      assert {:ok, %{min_level: 2}, []} = resolve(log_level: :warning)
      assert {:ok, %{min_level: 1}, [warning]} = resolve(log_level: "verbose")
      assert warning =~ "log_level \"verbose\" doesn't exist"
      assert warning =~ "using info"
    end
  end

  describe "unexpected values" do
    test "what isn't a text takes the default, with a warning, and the SDK starts" do
      assert {:ok, config, warnings} =
               resolve(
                 service: {:shop, 1},
                 env: %{name: "x"},
                 release: self(),
                 region: {:br},
                 log_level: {:info}
               )

      assert %{service: "fita_sh", env: "production", release: nil, min_level: 1} = config
      assert length(warnings) == 5

      for name <- [
            "service {:shop, 1}",
            "env %{name",
            "release #PID",
            "region {:br}",
            "log_level {:"
          ],
          do: assert(Enum.any?(warnings, &(&1 =~ name)), name)
    end

    test "every configuration warning goes out, and not only the first", %{fake: fake} do
      start(fake, sample_rate: 3, log_level: "verbose", redact: [allow: ["senha"]])
      warnings = warnings()

      for text <- ["sample_rate", "log_level", "redact allow"],
          do: assert(Enum.any?(warnings, &(&1 =~ text)), text)
    end
  end

  describe "the environment variables and the options" do
    test "FITA_ENABLED wins over the code, both ways" do
      for {value, expected} <- [{"1", true}, {"on", true}, {"0", false}, {"no", false}] do
        with_env([{"FITA_ENABLED", value}], fn ->
          assert match?({:ok, _, _}, resolve(enabled: not expected)) == expected
        end)
      end

      assert resolve(enabled: false) == :disabled
      # an empty variable says nothing
      with_env([{"FITA_ENABLED", " "}], fn -> assert resolve(enabled: false) == :disabled end)
    end

    test "Mix's environment becomes Fita's name, and an empty one doesn't count" do
      assert {:ok, %{env: "production"}, []} = resolve(env: :prod)
      assert {:ok, %{env: "development", dry_run: true}, []} = resolve(env: :dev)
      assert {:ok, %{env: "production", service: "fita_sh"}, []} = resolve(env: " ", service: "")
      with_env([{"FITA_REGION", "br"}], fn -> assert {:ok, _, []} = resolve([]) end)
      assert {:ok, _, []} = resolve(region: "")
    end

    test "before_send as {module, function}; what isn't a function doesn't count" do
      assert {:ok, %{before_send: fun}, []} = resolve(before_send: {__MODULE__, :mark})
      assert fun.(%{type: :log, data: %{}}) == %{type: :log, data: %{mark: 1}}
      assert {:ok, %{before_send: nil}, [warning]} = resolve(before_send: "mark")
      assert warning =~ "before_send must be a function"
    end

    test "a batch with something that isn't a number takes the default, with a warning" do
      assert {:ok, %{batch: %{interval: 1000, max_items: 10}}, [warning]} =
               resolve(batch: %{"interval" => "fast", "max_items" => 10.9})

      assert warning =~ ~s(interval "fast" isn't a number, using 1000)
    end
  end

  def mark(item), do: put_in(item, [:data, :mark], 1)

  describe "service" do
    test "the option, then OTEL_SERVICE_NAME, then the app's name" do
      assert {:ok, %{service: "fita_sh"}, _} = resolve([])

      with_env([{"OTEL_SERVICE_NAME", "from-otel"}], fn ->
        assert {:ok, %{service: "from-otel"}, _} = resolve([])
        assert {:ok, %{service: "from-code"}, _} = resolve(service: "from-code")

        with_env([{"FITA_SERVICE", "from-fita"}], fn ->
          assert {:ok, %{service: "from-fita"}, _} = resolve(service: "from-code")
        end)
      end)

      with_env([{"RELEASE_NAME", "my_release"}], fn ->
        assert {:ok, %{service: "my_release"}, _} = resolve([])
      end)
    end
  end

  describe "development" do
    test "writes to the console what it would send, redacted, and sends nothing", %{fake: fake} do
      output =
        ExUnit.CaptureIO.capture_io(fn ->
          start(fake, env: "development")
          FitaSh.info("console only", %{senha: "must-not-leak"})
          assert is_binary(FitaSh.capture_error(%RuntimeError{message: "it broke"}))
          FitaSh.track("purchased", %{revenue: 10})
          refute FitaSh.flag("any", false)
          assert FitaSh.variant("any", "old") == "old"
          refute FitaSh.ready(10)
        end)

      assert output =~ "(development, not sent) log"
      assert output =~ "(development, not sent) error"
      assert output =~ "(development, not sent) event"
      assert output =~ "[redacted]"
      refute output =~ "must-not-leak"
      assert FitaSh.flush(500)
      Process.sleep(100)
      assert FakeFita.requests(fake) == []
    end
  end
end
