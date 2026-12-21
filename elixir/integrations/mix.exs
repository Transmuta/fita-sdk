defmodule FitaShIntegrations.MixProject do
  use Mix.Project

  # The Elixir SDK's integrations against the real libraries: a separate test app, with Phoenix,
  # LiveView, Bandit, Ecto (Postgres), Oban, Req (Finch) and Tesla in the versions locked here and in
  # mix.lock, all published more than 7 days ago (the quarantine, scripts/quarantine.exs). None of this
  # goes into the packages: fita_sh and fita_sh_tracing depend on none of these libraries.
  #
  # The analyzer (Credo) lives here too, and looks at the four projects (`mix lint`): fita_sh has no
  # dependencies at all, not even development ones.
  def project do
    [
      app: :fita_sh_integrations,
      version: "0.1.0",
      elixir: "~> 1.18",
      deps: deps(),
      test_coverage: [tool: FitaShIntegrations.Coverage],
      aliases: [lint: "credo --strict --working-dir .."],
      # with the main package's test support (the fake Fita, the case)
      elixirc_paths:
        if(Mix.env() == :test,
          do: ["test/support", Path.expand("../fita_sh/test/support", __DIR__)],
          else: []
        )
    ]
  end

  def application, do: [extra_applications: [:logger, :inets]]

  defp deps do
    [
      {:fita_sh, path: "../fita_sh"},
      {:fita_sh_tracing, path: "../fita_sh_tracing"},
      {:phoenix, "== 1.8.18"},
      # the fix for 1.2.16's published vulnerabilities came out in 1.2.17, still in quarantine
      {:phoenix_live_view, "== 1.2.16"},
      {:bandit, "== 1.15.0"},
      {:ecto_sql, "== 3.15.0"},
      # 0.23.0 was retired, and 0.23.1, with the fix, is still in quarantine
      {:postgrex, "== 0.22.4"},
      {:oban, "== 2.24.2"},
      {:req, "== 0.7.5"},
      {:tesla, "== 1.23.0"},
      # the app's own metrics declarations (the MyAppWeb.Telemetry of every Phoenix app)
      {:telemetry_metrics, "== 1.1.0"},
      {:credo, "== 1.7.19", only: [:dev, :test], runtime: false},
      # the ones that come with those above, locked to a version already out of quarantine
      {:decimal, "== 3.2.1", override: true},
      {:hpax, "== 1.1.1", override: true},
      {:mint, "== 1.12.0", override: true},
      {:plug, "== 1.20.4", override: true},
      {:websock, "== 0.5.3", override: true}
    ]
  end
end
