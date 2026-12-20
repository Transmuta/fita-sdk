package fita

// The object the app turned into text, through each door a text goes out by. The cases of the rule are in
// contract/redact.json; here, how Go writes its own.

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"strings"
	"testing"
	"time"

	"fita.sh/go/internal/hook"
)

type login struct {
	User     string
	Password string
	Tokens   []string
}

var someLogin = login{User: "ana", Password: "s3cret", Tokens: []string{"s3cret-a", "s3cret-b"}}

func TestTheWaysGoWritesAnObject(t *testing.T) {
	raw, _ := json.Marshal(someLogin)
	indented, _ := json.MarshalIndent(someLogin, "", "  ")
	p := makePolicy(RedactOptions{})
	for in, want := range map[string]string{
		fmt.Sprintf("%v", map[string]any{"id": 7, "password": "s3"}): "map[id:7 password:[redacted]]",
		fmt.Sprintf("%+v", someLogin):                                "{User:ana Password:[redacted] Tokens:[redacted]}",
		fmt.Sprintf("%#v", struct{ Password string }{"s3"}):          `struct { Password string }{Password:"[redacted]"}`,
		string(raw):      `{"User":"ana","Password":"[redacted]","Tokens":[redacted]}`,
		string(indented): "{\n  \"User\": \"ana\",\n  \"Password\": \"[redacted]\",\n  \"Tokens\": [redacted]\n}",
		fmt.Sprintf("%q", `{"Password":"s3","ID":7}`):                                    `"{\"Password\":\"[redacted]\",\"ID\":7}"`,
		fmt.Sprint(map[string][]string{"Authorization": {"Bearer abc123def456"}}):        "map[Authorization:[redacted]]",
		fmt.Sprint(map[string]string{"Authorization": "Bearer abc123def456", "Id": "7"}): "map[Authorization:[redacted] [redacted] Id:7]",
	} {
		if got := p.text(in); got != want {
			t.Errorf("%s\ngot  %s\nwant %s", in, got, want)
		}
	}
}

// Every text that leaves the app goes through the redaction, whichever door the object comes by.
func TestThePasswordOfAnObjectDoesNotLeaveByAnyDoor(t *testing.T) {
	f := newFakeIngest(t)
	asDefault(t, newClient())
	std.Init(Options{Key: testKey, Host: f.URL, Metrics: "app"})
	t.Cleanup(func() { std.Close(time.Second) })
	ctx := std.WithUser(bg, "u1")
	raw, _ := json.Marshal(someLogin)
	asText := fmt.Sprintf("login %+v %v %s", someLogin, map[string]string{"password": "s3cret"}, raw)

	Info(ctx, asText, Fields{"text": asText, "object": someLogin, "pointer": &someLogin, asText: 1, "list": []any{asText}, "error": errors.New(asText)})
	slog.New(SlogHandler(nil)).InfoContext(ctx, asText, "login", someLogin, "text", asText)
	hook.Log(ctx, "info", asText, map[string]any{"login": someLogin}, "zap", time.Now())
	CaptureError(ctx, fmt.Errorf("failed: %w", errors.New(asText)), Fields{"login": someLogin})
	Track(ctx, asText, Fields{"login": asText})
	Metric("logins "+asText, 1, Labels{"body": asText}, Counter)
	// the panic with an object does not have the names in its %v: it goes redacted by the fields
	for _, v := range []any{someLogin, &someLogin, map[string]any{"password": "s3cret"}, []any{someLogin}} {
		hook.Panic(context.Background(), v, "http")
	}
	Flush(2 * time.Second)

	all := ""
	for _, path := range []string{"/v1/logs", "/api/1/envelope/", "/v1/events", "/v1/metrics"} {
		if len(f.at(path)) == 0 {
			t.Fatalf("nothing arrived at %s", path)
		}
		for _, r := range f.at(path) {
			all += r.Body + "\n"
		}
	}
	if i := strings.Index(all, "s3cret"); i >= 0 {
		t.Fatalf("the password went out: %s", all[max(0, i-200):min(len(all), i+20)])
	}
	if n := len(f.at("/api/1/envelope/")); n != 5 {
		t.Fatalf("expected the five errors, got %d", n)
	}
}

func TestThePanicWithAnObjectSaysWhatItIs(t *testing.T) {
	asDefault(t, newClient())
	for want, v := range map[string]any{
		`{"Password":"[redacted]","Tokens":"[redacted]","User":"ana"}`: someLogin,
		`[7]`:      []int{7},
		`7`:        cents(7),
		`it broke`: "it broke",
		`true`:     true,
	} {
		if got := hook.PanicText(v); got != want {
			t.Errorf("got %s, want %s", got, want)
		}
	}
}

func TestTheCapOf200FieldsIsOnlyForTheFieldsOfTheApp(t *testing.T) {
	f := newFakeIngest(t)
	f.set(func(f *fakeIngest) { f.rules = []any{toggle("zebra", true)} })
	c, _ := testClient(t, f, Options{Service: "shop", Release: "1.2.3"})
	c.Ready(5 * time.Second)
	ctx := c.WithUser(bg, "u1")
	c.Flag(ctx, "zebra", false)
	fields := Fields{"level": "from the app"}
	for i := range 250 {
		fields[fmt.Sprintf("a%03d", i)] = i
	}
	c.log(ctx, "info", "the message", fields, "slog", time.Time{})
	c.Flush(2 * time.Second)
	l := f.items(t, "/v1/logs")[0]
	for name, want := range map[string]any{
		"message": "the message", "level": "info", "service": "shop", "env": "production", "release": "1.2.3",
		"user_id": "u1", "logger": "slog", "flag.zebra": "on",
	} {
		if l[name] != want {
			t.Errorf("%s: got %v, want %v", name, l[name], want)
		}
		delete(l, name)
	}
	if l["dt"] == nil {
		t.Error("the time is missing")
	}
	delete(l, "dt")
	if len(l) != maxKeys {
		t.Errorf("expected %d app fields, got %d", maxKeys, len(l))
	}
}

// Inside one of the app's fields, the cap counts all of them: level and message there are the app's.
func TestTheCapInsideAFieldCountsEveryName(t *testing.T) {
	inner := map[string]any{"level": 1, "message": 2}
	for i := range 250 {
		inner[fmt.Sprintf("a%03d", i)] = i
	}
	got := redactItem("log", map[string]any{"message": "m", "inner": inner}, makePolicy(RedactOptions{})).(map[string]any)
	if n := len(got["inner"].(map[string]any)); n != maxKeys {
		t.Fatalf("got %d", n)
	}
}
