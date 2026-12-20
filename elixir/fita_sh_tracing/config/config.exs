import Config

if config_env() == :test do
  # each test starts the SDK with FitaSh.init/1, against a fake Fita
  config :fita_sh, autostart: false
  # the configuration a customer's app writes: Fita's processor and sampler
  config :opentelemetry,
    traces_exporter: :none,
    processors: [{FitaSh.Tracing.Processor, %{}}],
    sampler: {FitaSh.Tracing.Sampler, %{}}
end
