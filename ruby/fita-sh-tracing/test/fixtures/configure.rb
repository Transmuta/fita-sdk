# frozen_string_literal: true

# The app that already has its own OpenTelemetry: Fita joins as one more processor, in the app's
# OpenTelemetry::SDK.configure, without the OTLP exporter (and without a warning that it is missing). A span created
# before Fita.init waits for it.
require "fita/tracing"

OpenTelemetry::SDK.configure do |c|
  c.service_name = "from-app"
  c.add_span_processor(Fita::Tracing.processor)
end
OpenTelemetry.tracer_provider.tracer("app").in_span("before init", kind: :internal) { nil }
Fita.init
Fita.with_user("u_1") do
  OpenTelemetry.tracer_provider.tracer("app").in_span("after init") do
    Fita.info("inside the span")
  end
end
$stdout.puts "close #{Fita.close(3)}"
