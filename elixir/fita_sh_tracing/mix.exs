defmodule FitaShTracing.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source "https://github.com/Transmuta/fita-sdk"

  def project do
    [
      app: :fita_sh_tracing,
      version: @version,
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      # in the tests, the main package's test support (the fake Fita, the case)
      elixirc_paths:
        if(Mix.env() == :test,
          do: ["lib", Path.expand("../fita_sh/test/support", __DIR__)],
          else: ["lib"]
        ),
      description: "The traces of the Fita SDK for Elixir, through OpenTelemetry.",
      package: package(),
      test_coverage: test_coverage(),
      docs: [main: "readme", extras: ["README.md"], source_url: @source],
      source_url: @source,
      homepage_url: "https://fita.sh/docs/sdk"
    ]
  end

  def application do
    [mod: {FitaSh.Tracing.Application, []}, extra_applications: [:logger]]
  end

  # OpenTelemetry belongs to the app: a range of versions, which the app updates in its own normal flow,
  # without waiting for a release of ours. That is why this package only uses OpenTelemetry's public API.
  # The main package still has no dependencies at all. The minimums are the ones CI tests (the mix.lock);
  # CI also tests the newest of the range that is out of quarantine.
  defp deps do
    [
      fita_sh(),
      {:opentelemetry_api, "~> 1.5"},
      {:opentelemetry, "~> 1.7"},
      # Bandit and Finch report through :telemetry, which comes with them; without them, it isn't needed
      {:telemetry, "~> 1.0", optional: true}
    ]
  end

  # In the repository, the main package comes from the folder next door; published, from Hex.
  defp fita_sh do
    if System.get_env("FITA_SH_FROM_HEX"),
      do: {:fita_sh, "~> 0.1.0"},
      else: {:fita_sh, path: "../fita_sh"}
  end

  # The count joins the tests here with the integrations' (`../scripts/coverage.sh`), and the floor applies
  # to both together. The test support is left out.
  defp test_coverage do
    [
      ignore_modules: [~r/FitaSh\.(Case|FakeFita|BadTerms|DriverError|GroupError)/],
      summary: [threshold: 94]
    ]
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{"Fita" => "https://fita.sh/docs/sdk", "GitHub" => @source},
      files: ~w(lib mix.exs README.md LICENSE)
    ]
  end
end
