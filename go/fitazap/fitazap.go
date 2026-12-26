// Package fitazap connects zap (go.uber.org/zap) to Fita: a zapcore.Core that sends each record to Fita, to
// put next to the core the app already has, which keeps writing as before.
//
//	logger := zap.New(zapcore.NewTee(core, fitazap.Core()))
//
// or, on a logger that already exists:
//
//	logger = logger.WithOptions(zap.WrapCore(func(c zapcore.Core) zapcore.Core {
//		return zapcore.NewTee(c, fitazap.Core())
//	}))
//
// The level that counts for Fita is the SDK's LogLevel (info in production, debug outside it), and the app's
// core keeps its own. zap does not carry the context.Context: for the log to carry the request's user, flags
// and trace, pass the ctx in a field, which the other cores ignore:
//
//	logger.Info("charging", fitazap.Context(ctx), zap.Int("order", 88231))
//
// Fatal waits up to 2 s for the sending before zap ends the process; Sync sends what is in the queue and
// waits, also for up to 2 s.
package fitazap

import (
	"context"
	"time"

	"go.uber.org/zap"
	"go.uber.org/zap/zapcore"

	fita "fita.sh/go"
	"fita.sh/go/internal/hook"
)

// Version is the version of this module. The tag in the fita-go mirror is fitazap/vX.Y.Z.
const Version = "0.1.0"

const ctxKey = "fita.ctx"

// Context is the field that carries the request's ctx to Fita's log. The other cores write nothing from
// it.
func Context(ctx context.Context) zap.Field {
	return zap.Field{Key: ctxKey, Type: zapcore.SkipType, Interface: ctx}
}

// Core returns the core that sends the records to Fita.
func Core() zapcore.Core { return &core{} }

// core sends the records to Fita. The fields from With are kept: the ctx may be in one of them.
type core struct {
	fields []zapcore.Field
}

// level is zap's level in Fita's four: from DPanic up, it is error.
func level(l zapcore.Level) string {
	switch {
	case l >= zapcore.ErrorLevel:
		return "error"
	case l >= zapcore.WarnLevel:
		return "warn"
	case l >= zapcore.InfoLevel:
		return "info"
	}
	return "debug"
}

func (c *core) Enabled(l zapcore.Level) bool {
	return hook.LogEnabled(level(l))
}

func (c *core) With(fields []zapcore.Field) zapcore.Core {
	return &core{fields: append(append([]zapcore.Field(nil), c.fields...), fields...)}
}

func (c *core) Check(e zapcore.Entry, ce *zapcore.CheckedEntry) *zapcore.CheckedEntry {
	if c.Enabled(e.Level) {
		return ce.AddCore(e, c)
	}
	return ce
}

func (c *core) Write(e zapcore.Entry, fields []zapcore.Field) error {
	defer func() { _ = recover() }()
	ctx := context.Background()
	enc := zapcore.NewMapObjectEncoder()
	for _, list := range [][]zapcore.Field{c.fields, fields} {
		for _, f := range list {
			if f.Type == zapcore.SkipType && f.Key == ctxKey {
				if fc, ok := f.Interface.(context.Context); ok && fc != nil {
					ctx = fc
				}
				continue
			}
			if err, ok := f.Interface.(error); ok && f.Type == zapcore.ErrorType {
				// zap would write only its message: whole, Fita also gets the type, the causes and the driver's code
				_ = enc.AddReflected(f.Key, err)
				continue
			}
			f.AddTo(enc)
		}
	}
	if e.LoggerName != "" {
		enc.Fields["zap.logger"] = e.LoggerName
	}
	hook.Log(ctx, level(e.Level), e.Message, enc.Fields, "zap", e.Time)
	// zap ends the process right after Fatal: what is in the queue goes out first
	if e.Level >= zapcore.FatalLevel {
		fita.Flush(2 * time.Second)
	}
	return nil
}

// Sync sends what is in the queue and waits, for up to 2 s (the defer logger.Sync() at the end of main).
func (c *core) Sync() error {
	fita.Flush(2 * time.Second)
	return nil
}
