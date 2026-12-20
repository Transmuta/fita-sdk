// The end-to-end test app (e2e/README.md): a customer's app with the SDK, the traces and fitahttp, as a real
// app would have. It is not published; the SDK comes from the repository folder through the replace.
module fita-e2e

go 1.26.0

require (
	fita.sh/go v0.1.0
	fita.sh/go/tracing v0.1.0
	go.opentelemetry.io/otel v1.48.0
)

require (
	github.com/cespare/xxhash/v2 v2.3.0 // indirect
	github.com/go-logr/logr v1.4.4 // indirect
	github.com/go-logr/stdr v1.2.2 // indirect
	github.com/google/uuid v1.6.0 // indirect
	go.opentelemetry.io/auto/sdk v1.2.2 // indirect
	go.opentelemetry.io/otel/log v1.48.0 // indirect
	go.opentelemetry.io/otel/metric v1.48.0 // indirect
	go.opentelemetry.io/otel/sdk v1.48.0 // indirect
	go.opentelemetry.io/otel/trace v1.48.0 // indirect
	golang.org/x/sys v0.50.0 // indirect
)

replace (
	fita.sh/go => ../
	fita.sh/go/tracing => ../tracing
)
