// Package fitazerolog connects zerolog (github.com/rs/zerolog) to Fita: an io.Writer that sends each record
// to Fita, to put next to the destination the app already has, which keeps receiving as before.
//
//	logger := zerolog.New(zerolog.MultiLevelWriter(os.Stderr, fitazerolog.Writer())).With().Timestamp().Logger()
//
// The level that counts for Fita is the SDK's LogLevel (info in production, debug outside it), on top of the
// logger's level. Writer only sees the JSON zerolog writes, without the context.Context: for the log to
// carry the request's user, flags and trace, add the Hook and pass the ctx in the event. The Hook writes
// user_id, flag.<name>, trace_id and span_id in the record, and the fields of fita.WithFields inside "fita", and so
// they also show up in the app's destination (the trace_id in the console log is, in fact, what links the log to the trace in any tool):
//
//	logger = logger.Hook(fitazerolog.Hook())
//	logger.Info().Ctx(ctx).Int("order", 88231).Msg("charging")
//
// Fatal waits up to 2 s for the sending before zerolog ends the process.
package fitazerolog

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"sort"
	"time"

	"github.com/rs/zerolog"

	_ "fita.sh/go" // connects the integrations' door
	"fita.sh/go/internal/hook"
)

// Version is the version of this module. The tag in the fita-go mirror is fitazerolog/vX.Y.Z.
const Version = "0.2.0"

// Writer returns the destination that sends the records to Fita.
func Writer() io.Writer { return writer{} }

// writer receives the JSON of each record.
type writer struct{}

var _ zerolog.LevelWriter = writer{}

func (w writer) Write(p []byte) (int, error) {
	return w.WriteLevel(zerolog.NoLevel, p)
}

// levelName is zerolog's level in Fita's four. Without the level in the call (Write), the JSON's applies.
func levelName(l zerolog.Level, fields map[string]any) string {
	if l == zerolog.NoLevel {
		if text, ok := fields[zerolog.LevelFieldName].(string); ok {
			if parsed, err := zerolog.ParseLevel(text); err == nil {
				l = parsed
			}
		}
	}
	switch {
	case l == zerolog.NoLevel:
		return "info"
	case l >= zerolog.ErrorLevel:
		return "error"
	case l >= zerolog.WarnLevel:
		return "warn"
	case l >= zerolog.InfoLevel:
		return "info"
	}
	return "debug"
}

// WriteLevel reads the record's JSON and sends it. It never returns an error: a defect in Fita cannot become an
// error in the app's log (MultiLevelWriter would stop at the other destinations).
func (w writer) WriteLevel(l zerolog.Level, p []byte) (int, error) {
	n := len(p)
	if l == zerolog.Disabled {
		return n, nil
	}
	defer func() { _ = recover() }()
	dec := json.NewDecoder(bytes.NewReader(p))
	dec.UseNumber()
	var fields map[string]any
	if dec.Decode(&fields) != nil || fields == nil {
		return n, nil
	}
	level := levelName(l, fields)
	message, _ := fields[zerolog.MessageFieldName].(string)
	when := timeOf(fields[zerolog.TimestampFieldName])
	// those of WithFields, which the Hook writes apart: the record's own win
	if around, ok := fields[contextField].(map[string]any); ok {
		delete(fields, contextField)
		for name, value := range around {
			if _, has := fields[name]; !has {
				fields[name] = value
			}
		}
	}
	delete(fields, zerolog.MessageFieldName)
	delete(fields, zerolog.LevelFieldName)
	if !when.IsZero() {
		delete(fields, zerolog.TimestampFieldName)
	}
	hook.Log(context.Background(), level, message, fields, "zerolog", when)
	// zerolog ends the process right after Fatal: what is in the queue goes out first
	if l == zerolog.FatalLevel {
		hook.Flush(2 * time.Second)
	}
	return n, nil
}

// timeOf reads the record's time, in the format the app gave zerolog. Zero when it cannot: the current time applies,
// and the app's field goes as it came.
func timeOf(v any) time.Time {
	switch x := v.(type) {
	case string:
		for _, layout := range []string{zerolog.TimeFieldFormat, time.RFC3339Nano, time.RFC3339} {
			if layout == "" {
				continue
			}
			if t, err := time.Parse(layout, x); err == nil {
				return t
			}
		}
	case json.Number:
		if i, err := x.Int64(); err == nil {
			switch zerolog.TimeFieldFormat {
			case zerolog.TimeFormatUnix:
				return time.Unix(i, 0)
			case zerolog.TimeFormatUnixMs:
				return time.UnixMilli(i)
			case zerolog.TimeFormatUnixMicro:
				return time.UnixMicro(i)
			case zerolog.TimeFormatUnixNano:
				return time.Unix(0, i)
			}
		}
	}
	return time.Time{}
}

// contextField is where the Hook writes the fields of WithFields.
const contextField = "fita"

// Hook writes in the record the user, the flags, the trace and the fields of WithFields of the event's ctx (the
// .Ctx(ctx)), and keeps the record as one of the steps that go along with an error of that request.
func Hook() zerolog.Hook { return ctxHook{} }

type ctxHook struct{}

func (ctxHook) Run(e *zerolog.Event, level zerolog.Level, message string) {
	defer func() { _ = recover() }()
	ctx := e.GetCtx()
	if ctx == nil || ctx == context.Background() {
		return
	}
	hook.Logged(ctx, levelName(level, nil), message)
	if around := hook.ContextFields(ctx); len(around) > 0 {
		e.Interface(contextField, around)
	}
	fields := hook.Fields(ctx)
	keys := make([]string, 0, len(fields))
	for k := range fields {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	for _, k := range keys {
		if s, ok := fields[k].(string); ok {
			e.Str(k, s)
		}
	}
}
