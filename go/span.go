package fita

// A span of the app's own, without importing OpenTelemetry.

import (
	"context"
	"encoding/json"

	"fita.sh/go/internal/bridge"
)

const maxSpanName = 200

// Span runs fn inside a span of the trace, with its duration, and returns its error, which marks the span:
//
//	err := fita.Span(ctx, "charge", func(ctx context.Context) error {
//		return gateway.Charge(ctx, order)
//	}, fita.Fields{"gateway": "pix"})
//
// Use the ctx fn receives: the logs, the errors and the spans made with it stay inside. Without the traces
// (fita.sh/go/tracing), it only runs fn.
func Span(ctx context.Context, name string, fn func(context.Context) error, attributes ...Fields) error {
	if fn == nil {
		return nil
	}
	ctx, span := startSpan(orBackground(ctx), name, attributes)
	if span == nil {
		return fn(ctx)
	}
	var err error
	defer func() {
		v := recover()
		endSpan(span, v, err)
		if v != nil {
			panic(v)
		}
	}()
	err = fn(ctx)
	return err
}

// startSpan starts the span; nil without the traces, or without a name.
func startSpan(ctx context.Context, name string, attributes []Fields) (out context.Context, span bridge.Span) {
	defer func() {
		if recover() != nil {
			out, span = ctx, nil
		}
	}()
	spans := bridge.CurrentSpans()
	if spans == nil || name == "" {
		return ctx, nil
	}
	all := Fields{}
	for _, some := range attributes {
		for k, v := range some {
			all[k] = spanValue(v)
		}
	}
	return spans.Start(ctx, truncate(name, maxSpanName), bridge.KindInternal, all)
}

// spanValue is the value as an attribute, which is a text, a number or a bool: the rest goes as text.
func spanValue(v any) any {
	simple, ok := propertyValue(v)
	if !ok {
		simple = std.panicText(v)
	}
	n, isNumber := simple.(json.Number)
	if !isNumber {
		return simple
	}
	if whole, err := n.Int64(); err == nil {
		return whole
	}
	f, _ := n.Float64()
	return f
}

func endSpan(span bridge.Span, v any, err error) {
	defer func() { _ = recover() }()
	switch {
	case v != nil:
		span.SetError(std.panicText(v))
	case err != nil:
		span.RecordError(err)
	}
	span.End()
}
