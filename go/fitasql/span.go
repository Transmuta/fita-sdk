package fitasql

// The span of a query, through the bridge with the tracing package.

import (
	"context"
	"database/sql/driver"
	"errors"
	"strings"
	"unicode"
	"unicode/utf8"

	"fita.sh/go/internal/bridge"
	"fita.sh/go/internal/querytext"
)

// maxQuery is the maximum size of the query text in the span.
const maxQuery = 2000

// operation is the first word of the query, in upper case (SELECT, INSERT, WITH).
func operation(query string) string {
	q := strings.TrimLeftFunc(query, func(r rune) bool { return unicode.IsSpace(r) || r == '(' })
	end := strings.IndexFunc(q, func(r rune) bool { return !unicode.IsLetter(r) })
	if end < 0 {
		end = len(q)
	}
	if end == 0 || end > 20 {
		return ""
	}
	return strings.ToUpper(q[:end])
}

// clip cuts the query text, without splitting a character.
func clip(s string) string {
	if len(s) <= maxQuery {
		return s
	}
	cut := maxQuery
	for cut > 0 && !utf8.RuneStart(s[cut]) {
		cut--
	}
	return s[:cut] + "…"
}

// start starts the query's span, if the traces are on and ctx has a span. The text goes without the
// parameters: they do not even get here. The values written in it by hand go away before the cut, which would leave one
// with no end.
func start(ctx context.Context, system, query string) (span bridge.Span) {
	defer func() {
		if recover() != nil {
			span = nil
		}
	}()
	spans := bridge.CurrentSpans()
	if spans == nil || !spans.Active(ctx) {
		return nil
	}
	op := operation(query)
	name := op
	if name == "" {
		name = system
	}
	attrs := map[string]any{"db.system.name": system, "db.query.text": clip(querytext.Hide(query, system, ""))}
	if op != "" {
		attrs["db.operation.name"] = op
	}
	_, s := spans.Start(ctx, name, bridge.KindClient, attrs)
	return s
}

// finish ends the span with the result of the query.
func finish(span bridge.Span, err error) {
	if span == nil {
		return
	}
	defer func() { _ = recover() }()
	// ErrSkip is the driver saying "not this way", and database/sql tries another one
	if err != nil && !errors.Is(err, driver.ErrSkip) {
		span.RecordError(err)
	}
	span.End()
}
