defmodule FitaShScenario.MixProject do
  use Mix.Project

  # The end-to-end test app (e2e/README.md at the root): a real customer of the SDK, with an HTTP
  # server of its own (Bandit), which isn't the SDK's. The HTTP client is :httpc, from the standard library.
  def project do
    [app: :fita_sh_scenario, version: "0.1.0", elixir: "~> 1.18", deps: deps()]
  end

  def application, do: [extra_applications: [:logger, :inets]]

  defp deps do
    [
      {:fita_sh, path: "../fita_sh"},
      {:fita_sh_tracing, path: "../fita_sh_tracing"},
      {:bandit, "== 1.15.0"},
      # pinned by hand: the newest version already out of the 7-day quarantine
      {:hpax, "== 1.1.1", override: true},
      {:plug, "== 1.20.4", override: true},
      {:websock, "== 0.5.3", override: true}
    ]
  end
end
