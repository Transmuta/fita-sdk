defmodule FitaSh.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source "https://github.com/Transmuta/fita-sdk"

  def project do
    [
      app: :fita_sh,
      version: @version,
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: [],
      elixirc_paths: if(Mix.env() == :test, do: ["lib", "test/support"], else: ["lib"]),
      description:
        "The Fita SDK for Elixir: logs, errors, metrics, Analytics and Flags, with no dependencies.",
      package: package(),
      test_coverage: test_coverage(),
      docs: [main: "readme", extras: ["README.md"], source_url: @source],
      source_url: @source,
      homepage_url: "https://fita.sh/docs/sdk"
    ]
  end

  # Only the standard library: HTTP is :httpc (inets) with :ssl verifying the certificate, JSON is
  # Elixir's JSON module (1.18) and the SHA-256 of the flags is :crypto.
  #
  # :telemetry isn't a dependency: it is an optional application, which starts before this one when the
  # app has it (every Phoenix, Oban or Ecto app), for the SDK to read its events (FitaSh.Integrations).
  # Without it in the app, nothing changes.
  def application do
    [
      mod: {FitaSh.Application, []},
      extra_applications: [:logger, :inets, :ssl, :public_key, :crypto, telemetry: :optional]
    ]
  end

  # The count joins the tests here with the integrations' (`../scripts/coverage.sh`), and the floor applies
  # to both together. The test support is left out.
  defp test_coverage do
    [
      ignore_modules: [~r/FitaSh\.(Case|FakeFita|BadTerms|DriverError|GroupError)/],
      summary: [threshold: 97]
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
