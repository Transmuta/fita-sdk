import Config

# The scenario starts the SDK with FitaSh.init right at the beginning, with no address or key
# (everything comes from the environment), so that the first flag is checked before the rules arrive, as
# the scenario asks.
config :fita_sh, autostart: false

# OpenTelemetry belongs to the app: it is the app that tells it to deliver the spans to Fita, through
# fita_sh_tracing's processor and sampler, written as any customer would.
config :opentelemetry,
  traces_exporter: :none,
  processors: [{FitaSh.Tracing.Processor, %{}}],
  sampler: {FitaSh.Tracing.Sampler, %{}}
