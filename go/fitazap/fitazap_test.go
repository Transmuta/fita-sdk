package fitazap_test

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"strings"
	"testing"
	"time"

	"go.uber.org/zap"
	"go.uber.org/zap/zapcore"

	fita "fita.sh/go"
	"fita.sh/go/fitazap"
	"fita.sh/go/internal/testingest"
)

var ingest *testingest.Server

func TestMain(m *testing.M) {
	testingest.ClearEnv()
	ingest = testingest.New()
	fita.Init(fita.Options{Key: testingest.Key, Host: ingest.URL})
	code := m.Run()
	fita.Close(2 * time.Second)
	ingest.Close()
	os.Exit(code)
}

func TestTheZapLogGoesToFitaAndTheAppCoreKeepsWriting(t *testing.T) {
	ingest.Reset()
	var app bytes.Buffer
	appCore := zapcore.NewCore(zapcore.NewJSONEncoder(zap.NewProductionEncoderConfig()), zapcore.AddSync(&app), zapcore.DebugLevel)
	logger := zap.New(zapcore.NewTee(appCore, fitazap.Core())).Named("billing").With(zap.String("component", "checkout"))

	ctx := fita.WithUser(context.Background(), "u_4932")
	logger.Debug("debug does not pass Fita's level in production")
	logger.Info("charging order", fitazap.Context(ctx), zap.Int("order", 88231), zap.String("password", "must-not-leak"),
		zap.Any("shipping", map[string]any{"amount": 12.5}))
	logger.Error("the gateway fell over", zap.Error(errors.New("database timeout")))
	_ = logger.Sync()

	logs := ingest.Logs()
	if len(logs) != 2 {
		t.Fatalf("expected 2 logs, got %d: %v", len(logs), logs)
	}
	l := logs[0]
	if l["message"] != "charging order" || l["level"] != "info" || l["logger"] != "zap" || l["user_id"] != "u_4932" ||
		l["component"] != "checkout" || l["order"] != float64(88231) || l["password"] != "[redacted]" || l["zap.logger"] != "billing" {
		t.Fatalf("the log: %v", l)
	}
	if l["shipping"].(map[string]any)["amount"] != 12.5 {
		t.Fatalf("the object field: %v", l["shipping"])
	}
	if problem, _ := logs[1]["error"].(map[string]any); logs[1]["level"] != "error" || problem["message"] != "database timeout" || problem["name"] != "errorString" {
		t.Fatalf("the error: %v", logs[1])
	}
	out := app.String()
	if !strings.Contains(out, "debug does not pass") || !strings.Contains(out, "charging order") || strings.Contains(out, "fita.ctx") {
		t.Fatalf("the app's core: %s", out)
	}
}

// zap does not build the message from the fields: Infow takes named fields (hidden by their name), and Infof is
// positional, without names. A secret parameter written in the text is hidden too.
func TestTheZapMessageDoesNotLeakTheSensitiveField(t *testing.T) {
	ingest.Reset()
	sugar := zap.New(fitazap.Core()).Sugar()
	sugar.Infow("login", "password", "secret-123", "username", "ana")
	sugar.Infof("login password=%s", "secret-123")
	fita.Flush(2 * time.Second)
	logs := ingest.Logs()
	if len(logs) != 2 || logs[0]["password"] != "[redacted]" || logs[1]["message"] != "login password=[redacted]" {
		t.Fatalf("the logs: %v", logs)
	}
	if strings.Contains(strings.Join(ingest.Bodies("/v1/logs"), ""), "secret-123") {
		t.Fatal("the password went out")
	}
}

type login struct {
	User     string
	Password string
}

// An object that goes in a field, or that the app wrote in the text, goes out without the password.
func TestThePasswordOfAnObjectDoesNotLeaveByZap(t *testing.T) {
	ingest.Reset()
	who := login{"ana", "secret-123"}
	logger := zap.New(fitazap.Core())
	logger.Info("login", zap.Any("body", who), zap.Reflect("pointer", &who), zap.ByteString("raw", []byte(`{"password":"secret-123"}`)),
		zap.Error(fmt.Errorf("failed: %+v", who)))
	logger.Sugar().Infof("login %+v", who)
	logger.Sugar().Info("login ", map[string]string{"password": "secret-123"})
	fita.Flush(2 * time.Second)
	logs := ingest.Logs()
	if len(logs) != 3 || logs[1]["message"] != "login {User:ana Password:[redacted]}" || logs[2]["message"] != "login map[password:[redacted]]" {
		t.Fatalf("the logs: %v", logs)
	}
	if strings.Contains(strings.Join(ingest.Bodies("/v1/logs"), ""), "secret-123") {
		t.Fatalf("the password went out: %v", logs)
	}
}

func TestEachZapLevelBecomesAFitaLevelAndTheFatalWaitsForTheSend(t *testing.T) {
	ingest.Reset()
	core := fitazap.Core()
	if core.Enabled(zapcore.DebugLevel) || !core.Enabled(zapcore.InfoLevel) {
		t.Fatal("in production, the minimum level is info")
	}
	when := time.Date(2026, 12, 1, 10, 0, 0, 0, time.UTC)
	for _, l := range []zapcore.Level{zapcore.DebugLevel, zapcore.InfoLevel, zapcore.WarnLevel, zapcore.ErrorLevel, zapcore.DPanicLevel, zapcore.FatalLevel} {
		e := zapcore.Entry{Level: l, Time: when, Message: l.String()}
		if err := core.Write(e, nil); err != nil {
			t.Fatal(err)
		}
	}
	// without Flush or Sync: zap ends the process right after Fatal
	var got []string
	for _, l := range ingest.Logs() {
		got = append(got, l["message"].(string)+"="+l["level"].(string))
		if l["dt"] != "2026-12-01T10:00:00.000Z" {
			t.Errorf("the time is the record's: %v", l["dt"])
		}
	}
	if strings.Join(got, ",") != "info=info,warn=warn,error=error,dpanic=error,fatal=error" {
		t.Fatalf("the levels: %v", got)
	}
}

// brokenField is one of the app's objects that breaks when writing itself.
type brokenField struct{}

func (brokenField) MarshalLogObject(zapcore.ObjectEncoder) error { panic("it broke") }

func TestAFieldThatBreaksDoesNotReachTheApp(t *testing.T) {
	if err := fitazap.Core().Write(zapcore.Entry{Level: zapcore.InfoLevel}, []zapcore.Field{zap.Object("x", brokenField{})}); err != nil {
		t.Fatal(err)
	}
}

func TestTheZapErrorGoesWithItsCauseInsideTheNamespaceAndTheContextGivesTheFields(t *testing.T) {
	ingest.Reset()
	ctx := fita.WithFields(context.Background(), fita.Fields{"tenant": "x", "order": 1})
	zap.New(fitazap.Core()).Error("failed", fitazap.Context(ctx), zap.Int("order", 2), zap.Namespace("db"), zap.Error(fmt.Errorf("query: %w", errors.New("timeout"))))
	fita.CaptureError(ctx, errors.New("x"), nil)
	fita.Flush(2 * time.Second)
	l := ingest.Logs()[0]
	problem, _ := l["db"].(map[string]any)["error"].(map[string]any)
	if cause, _ := problem["cause"].(map[string]any); cause["message"] != "timeout" || l["tenant"] != "x" || l["order"] != float64(2) {
		t.Fatalf("the log: %v", l)
	}
	if ev := ingest.Errors()[0]; !strings.Contains(fmt.Sprint(ev["breadcrumbs"]), "message:failed") {
		t.Fatalf("the step: %v", ev["breadcrumbs"])
	}
}
