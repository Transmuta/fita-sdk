package fitazerolog_test

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/rs/zerolog"

	fita "fita.sh/go"
	"fita.sh/go/fitazerolog"
	"fita.sh/go/internal/testingest"
)

var ingest *testingest.Server

func TestMain(m *testing.M) {
	testingest.ClearEnv()
	ingest = testingest.New()
	ingest.Rules = []any{testingest.Toggle("new-checkout")}
	fita.Init(fita.Options{Key: testingest.Key, Host: ingest.URL})
	fita.Ready(5 * time.Second)
	code := m.Run()
	fita.Close(2 * time.Second)
	ingest.Close()
	os.Exit(code)
}

func TestTheZerologLogGoesToFitaAndTheAppWriterKeepsReceiving(t *testing.T) {
	ingest.Reset()
	var app bytes.Buffer
	logger := zerolog.New(zerolog.MultiLevelWriter(&app, fitazerolog.Writer())).With().Timestamp().Str("component", "checkout").Logger()

	logger.Debug().Msg("debug does not pass Fita's level in production")
	logger.Info().Int("order", 88231).Str("password", "must-not-leak").Dict("shipping", zerolog.Dict().Float64("amount", 12.5)).Msg("charging order")
	logger.Error().Err(errors.New("database timeout")).Msg("the gateway fell over")
	logger.Log().Msg("no level")
	fita.Flush(2 * time.Second)

	logs := ingest.Logs()
	if len(logs) != 3 {
		t.Fatalf("expected 3 logs, got %d: %v", len(logs), logs)
	}
	l := logs[0]
	if l["message"] != "charging order" || l["level"] != "info" || l["logger"] != "zerolog" || l["component"] != "checkout" ||
		l["order"] != float64(88231) || l["password"] != "[redacted]" || l["shipping"].(map[string]any)["amount"] != 12.5 {
		t.Fatalf("the log: %v", l)
	}
	if _, has := l["time"]; has {
		t.Fatalf("the time goes in dt, not in a field: %v", l)
	}
	if logs[1]["level"] != "error" || logs[1]["error"] != "database timeout" || logs[2]["level"] != "info" {
		t.Fatalf("the error and the one without a level: %v", logs[1:])
	}
	if strings.Count(app.String(), "\n") != 4 {
		t.Fatalf("the app's destination: %s", app.String())
	}
}

func TestTheHookPutsTheUserTheFlagAndTheTraceInTheRecord(t *testing.T) {
	ingest.Reset()
	fake := &testingest.FakeSpans{}
	t.Cleanup(fake.Install())
	var app bytes.Buffer
	logger := zerolog.New(zerolog.MultiLevelWriter(&app, fitazerolog.Writer())).Hook(fitazerolog.Hook())

	ctx, root := fake.Root(context.Background(), "request")
	ctx = fita.WithUser(ctx, "u_4932")
	fita.Flag(ctx, "new-checkout", false)
	logger.Info().Ctx(ctx).Msg("inside the request")
	logger.Info().Msg("outside")
	root.End()
	fita.Flush(2 * time.Second)

	logs := ingest.Logs()
	if len(logs) != 2 {
		t.Fatalf("expected 2 logs, got %d", len(logs))
	}
	l := logs[0]
	if l["user_id"] != "u_4932" || l["flag.new-checkout"] != "on" || l["trace_id"] == nil || l["span_id"] == nil {
		t.Fatalf("the request's log: %v", l)
	}
	if _, has := logs[1]["user_id"]; has {
		t.Fatalf("the outside log belongs to nobody: %v", logs[1])
	}
	if !strings.Contains(app.String(), `"user_id":"u_4932"`) {
		t.Fatalf("the hook writes in the record, for every destination: %s", app.String())
	}
}

// zerolog does not build the message from the fields: Msgf is positional, without names. A field with a sensitive
// name and a secret parameter written in the text are both hidden.
func TestTheZerologMessageDoesNotLeakTheSensitiveField(t *testing.T) {
	ingest.Reset()
	logger := zerolog.New(fitazerolog.Writer())
	logger.Info().Str("password", "secret-123").Msgf("login password=%s", "secret-123")
	fita.Flush(2 * time.Second)
	logs := ingest.Logs()
	if len(logs) != 1 || logs[0]["password"] != "[redacted]" || logs[0]["message"] != "login password=[redacted]" {
		t.Fatalf("the log: %v", logs)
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
func TestThePasswordOfAnObjectDoesNotLeaveByZerolog(t *testing.T) {
	ingest.Reset()
	who := login{"ana", "secret-123"}
	logger := zerolog.New(fitazerolog.Writer())
	logger.Info().Interface("body", who).Bytes("raw", []byte(`{"password":"secret-123"}`)).Err(fmt.Errorf("failed: %+v", who)).Msgf("login %+v", who)
	fita.Flush(2 * time.Second)
	logs := ingest.Logs()
	if len(logs) != 1 || logs[0]["message"] != "login {User:ana Password:[redacted]}" {
		t.Fatalf("the logs: %v", logs)
	}
	if strings.Contains(strings.Join(ingest.Bodies("/v1/logs"), ""), "secret-123") {
		t.Fatalf("the password went out: %v", logs)
	}
}

func TestEachZerologLevelBecomesAFitaLevel(t *testing.T) {
	ingest.Reset()
	// as the only destination, without the level in the call: it comes from the JSON
	direct := struct{ io.Writer }{fitazerolog.Writer()}
	logger := zerolog.New(direct)
	logger.Trace().Msg("trace")
	logger.Debug().Msg("debug")
	logger.Info().Msg("info")
	logger.Warn().Msg("warn")
	logger.Error().Msg("error")
	logger.WithLevel(zerolog.FatalLevel).Msg("fatal")
	logger.WithLevel(zerolog.PanicLevel).Msg("panic")
	_, _ = direct.Write([]byte(`{"level":"made-up","message":"other"}`))
	fita.Flush(2 * time.Second)
	var got []string
	for _, l := range ingest.Logs() {
		got = append(got, l["message"].(string)+"="+l["level"].(string))
	}
	if strings.Join(got, ",") != "info=info,warn=warn,error=error,fatal=error,panic=error,other=info" {
		t.Fatalf("the levels (debug and trace do not go out in production): %v", got)
	}
}

func TestTheFatalWaitsForTheSendBeforeTheProcessEnds(t *testing.T) {
	ingest.Reset()
	// WithLevel writes the Fatal without ending the process, which is what zerolog does next
	logger := zerolog.New(fitazerolog.Writer())
	logger.WithLevel(zerolog.FatalLevel).Msg("it is over")
	if logs := ingest.Logs(); len(logs) != 1 || logs[0]["message"] != "it is over" {
		t.Fatalf("the log from Fatal is still in the queue: %v", logs)
	}
}

func TestTheTimeOfTheRecordInEachFormat(t *testing.T) {
	previous := zerolog.TimeFieldFormat
	t.Cleanup(func() { zerolog.TimeFieldFormat = previous })
	when := time.Date(2026, 12, 1, 10, 0, 0, 0, time.UTC)
	for format, value := range map[string]string{
		zerolog.TimeFormatUnix:      "1796119200",
		zerolog.TimeFormatUnixMs:    "1796119200000",
		zerolog.TimeFormatUnixMicro: "1796119200000000",
		zerolog.TimeFormatUnixNano:  "1796119200000000000",
		time.RFC3339:                `"2026-12-01T07:00:00-03:00"`,
		time.RFC1123Z:               `"` + when.Format(time.RFC1123Z) + `"`,
	} {
		ingest.Reset()
		zerolog.TimeFieldFormat = format
		_, _ = fitazerolog.Writer().Write([]byte(`{"level":"info","time":` + value + `,"message":"x"}`))
		fita.Flush(2 * time.Second)
		logs := ingest.Logs()
		if len(logs) != 1 || logs[0]["dt"] != "2026-12-01T10:00:00.000Z" || logs[0]["time"] != nil {
			t.Errorf("in the format %q: %v", format, logs)
		}
	}
	// a time that cannot be read stays in the field, and dt is the current one
	zerolog.TimeFieldFormat = zerolog.TimeFormatUnix
	for _, value := range []string{`"yesterday"`, `""`, `1.5`, `true`} {
		ingest.Reset()
		_, _ = fitazerolog.Writer().Write([]byte(`{"level":"info","time":` + value + `,"message":"x"}`))
		fita.Flush(2 * time.Second)
		if logs := ingest.Logs(); len(logs) != 1 || logs[0]["time"] == nil {
			t.Errorf("the time %s disappeared: %v", value, logs)
		}
	}
}

func TestWhatIsNotARecordNeverBecomesAnErrorInTheLogOfTheApp(t *testing.T) {
	ingest.Reset()
	w := fitazerolog.Writer().(zerolog.LevelWriter)
	for _, line := range []string{"not JSON", "null", "[1]", ""} {
		if n, err := w.Write([]byte(line)); n != len(line) || err != nil {
			t.Errorf("%q: %d, %v", line, n, err)
		}
	}
	if n, err := w.WriteLevel(zerolog.Disabled, []byte(`{"message":"x"}`)); n != 15 || err != nil {
		t.Errorf("the disabled level: %d, %v", n, err)
	}
	fita.Flush(2 * time.Second)
	if logs := ingest.Logs(); len(logs) != 0 {
		t.Fatalf("these went out: %v", logs)
	}
}

func TestTheHookGivesTheFieldsOfTheContextAndTheStepOfTheError(t *testing.T) {
	ingest.Reset()
	logger := zerolog.New(fitazerolog.Writer()).Hook(fitazerolog.Hook())
	ctx := fita.WithFields(context.Background(), fita.Fields{"tenant": "x", "order": 1, "password": "must-not-leak"})
	logger.Warn().Ctx(ctx).Int("order", 2).Msg("low stock")
	logger.Debug().Ctx(ctx).Msg("below Fita's level")
	fita.CaptureError(ctx, errors.New("x"), nil)
	fita.Flush(2 * time.Second)
	l := ingest.Logs()[0]
	if l["tenant"] != "x" || l["order"] != float64(2) || l["password"] != "[redacted]" || l["fita"] != nil {
		t.Fatalf("the log: %v", l)
	}
	crumbs := ingest.Errors()[0]["breadcrumbs"].(map[string]any)["values"].([]any)
	if step := crumbs[0].(map[string]any); len(crumbs) != 1 || step["message"] != "low stock" || step["level"] != "warning" {
		t.Fatalf("the steps: %v", crumbs)
	}
}
