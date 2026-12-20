import Config

# Each test starts the SDK with FitaSh.init/1, against a fake Fita.
config :fita_sh, autostart: false

# OpenTelemetry belongs to the app: Fita's processor and sampler, written as any customer would.
config :opentelemetry,
  traces_exporter: :none,
  processors: [{FitaSh.Tracing.Processor, %{}}],
  sampler: {FitaSh.Tracing.Sampler, %{}}

config :phoenix, :json_library, JSON

config :fita_sh_integrations, FitaShIntegrations.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  http: [ip: {127, 0, 0, 1}, port: 0],
  server: true,
  secret_key_base: String.duplicate("integrations-test-key-", 4),
  live_view: [signing_salt: "integrations-test"],
  render_errors: [formats: [html: FitaShIntegrations.ErrorHTML], layout: false]

# The database is only for the Ecto query: FITA_SDK_TEST_DATABASE_URL (without it, the Ecto tests are left
# out). Oban doesn't use a database: the jobs run through its testing mode.
config :fita_sh_integrations, FitaShIntegrations.Repo,
  url: System.get_env("FITA_SDK_TEST_DATABASE_URL"),
  pool_size: 2

config :fita_sh_integrations, ecto_repos: [FitaShIntegrations.Repo]

config :logger, level: :info
