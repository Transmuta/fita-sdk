package fita

import (
	"encoding/json"
	"strings"
	"testing"
	"time"
)

func TestContractCommandLog(t *testing.T) {
	c := contract(t, "command_log.json")
	if len(list(c["texts"])) < 46 || len(list(c["items"])) < 15 || len(c["cuts"].([]any)) < 5 || len(list(c["cost"])) < 8 {
		t.Fatal("the file does not have every case")
	}
	p := makePolicy(RedactOptions{DisablePatterns: true, Allow: []string{"password"}})
	for _, tc := range list(c["texts"]) {
		t.Run(tc["name"].(string), func(t *testing.T) {
			for _, in := range []any{tc["input"], tc["expected"]} {
				if got := p.text(in.(string)); got != tc["expected"] {
					t.Fatalf("\n in %s\ngot %s\nnot %s", in, got, tc["expected"])
				}
			}
		})
	}
	for _, tc := range list(c["items"]) {
		t.Run("item "+tc["name"].(string), func(t *testing.T) {
			for _, in := range []any{tc["input"], tc["expected"]} {
				if got := redactItem(tc["type"].(string), in, p); !sameJSON(t, got, tc["expected"]) {
					t.Fatalf("got %s, want %s", asJSON(t, got), asJSON(t, tc["expected"]))
				}
			}
		})
	}
	const lead = "commandName find requestId 7 command "
	for _, document := range c["cuts"].([]any) {
		document := document.(string)
		for size := 1; size < len(document); size++ {
			cut := document[:size] + "..."
			if got := clean(map[string]any{"commandName": "find", "requestId": 7, "command": cut}).(map[string]any)["command"]; got != Redacted {
				t.Fatalf("%s\nleft %s", cut, got)
			}
			for _, in := range []string{cut, asJSON(t, cut)} {
				if got := p.text(lead + in + " serverPort 27017"); got != lead+Redacted {
					t.Fatalf("%s\nleft %s", in, got)
				}
			}
		}
	}
	c["cost_growth"] = contract(t, "driver_text.json")["cost_growth"]
	contractCost(t, c, "cost", p.text)
}

func TestWhatTheContractDoesNotSayOfACommandLog(t *testing.T) {
	const document, hidden = `{"find": "people", "filter": {"a\nb": "ana"}}`, `{"find": "people", "filter": {"?": "?"}}`
	for in, want := range map[string]string{
		// the characters written out
		`commandName find requestId 7 command "{\u0022find\u0022: \x22people\x22, \"a\": \"\ud83d\ude00 \ud83d\"}"`: `commandName find requestId 7 command "{\"find\": \"people\", \"a\": \"?\"}"`,
		`commandName find requestId 7 command "{\b\f\r\t\"find\": \u00zz \x"`:                                       `commandName find requestId 7 command [redacted]`,
		`commandName find requestId 7 command '{\n"find": "people"}'`:                                               "commandName find requestId 7 command '{\n\\\"find\\\": \\\"people\\\"}'",
		// Elixir's, with a colour, a word that ends in it, and one that is not its log
		"\x1b[36mCMD find \"people\" [a: 41] db=1ms":  "\x1b[36mCMD find \"people\" [redacted] db=1ms",
		`xCMD find "people" [a: 41] db=1ms`:           `xCMD find "people" [a: 41] db=1ms`,
		`CMD run - now; CMD find 7 [a: 41 db=x`:       `CMD run - now; CMD find 7 [redacted]`,
		`CMD ping - [a: 41 db=1ms] db=ana db=2.5e-3m`: `CMD ping - [redacted] db=1ms] db=ana db=2.5e-3m`,
		// what libmongoc writes by itself, with MONGODB_LOG_COMMAND
		`MONGODB_LOG Debug command { "message" : "Command started", "requestId" : 3, "commandName" : "insert", "command" : "{ \"insert\" : \"people\", \"documents\" : [ { \"name\" : \"ana\" } ] }" }`: `MONGODB_LOG Debug command { "message" : "?", "requestId" : "?", "commandName" : "?", "command" : "?" }`,
		// with a colour, which goes out of the log of a query
		"[0.1ms] [rows:1] \x1b[34mSELECT * FROM t WHERE a = 'ana' AND b = 'Command started a b {'": "[0.1ms] [rows:1] SELECT * FROM t WHERE a = '[redacted]' AND b = '[redacted]",
		// an id that starts with a number
		`commandName a requestId 7-b command {"c": "d"}`: `commandName a requestId 7-b command {"c": "d"}`,
		`commandName a requestId 7f command {"c": "d"}`:  `commandName a requestId 7f command {"c": "d"}`,
	} {
		if got := hideDriverText(in, known{}); got != want {
			t.Errorf("%s\nbecame %q\nnot    %q", in, got, want)
		}
	}
	if got, ok := hideDocument(document, "find"); !ok || got != hidden {
		t.Error(got)
	}
	// one text inside the other
	written := `{"find": "people", "filter": {"name": "ana"}}`
	want := `{"find": "people", "filter": {"name": "?"}}`
	for level := 1; level <= 5; level++ {
		written, want = asJSON(t, written), asJSON(t, want)
		if got := hideDriverText("commandName find requestId 7 command "+written, known{}); strings.Contains(got, "ana") || (level <= maxLevels && !strings.HasSuffix(got, want)) {
			t.Errorf("%d levels: %s", level, got)
		}
	}
	// longer than what goes out: what comes after it was not read
	command := `{"insert":"people","documents":[` + strings.Repeat("7,", 50_000) + `41771]}`
	if got := clean(map[string]any{"commandName": "insert", "requestId": 7, "command": command}).(map[string]any)["command"]; got != Redacted {
		t.Errorf("%.80s", got)
	}
	step := makePolicy(RedactOptions{}).logStep("info", `commandName insert requestId 7 command {"insert":"people","documents":[{"name":"ana"}],"note":"`+strings.Repeat("x", 400)+`"}`, "")
	if got := step["message"]; got != `commandName insert requestId 7 command {"insert":"people","documents":[{"name":"?"}],"note":"?"}` {
		t.Error(got)
	}
}

func TestTheFieldsOfACommandLog(t *testing.T) {
	for _, tc := range []struct {
		fields map[string]any
		want   string
	}{
		{map[string]any{"commandName": "find", "requestId": int64(7), "command": json.RawMessage(`{"find": "people"}`), "reply": `{"52998224725": 1, "token": "a"}`},
			`{"command":"[redacted]","commandName":"find","reply":"{\"[redacted]\": \"?\", \"token\": \"[redacted]\"}","requestId":7}`},
		{map[string]any{"commandName": "find", "requestId": "-7", "command": `{"find": "a"}`, "reply": []string{}},
			`{"command":"{\"find\": \"a\"}","commandName":"find","reply":[],"requestId":"-7"}`},
		{map[string]any{"commandName": "Pay", "requestId": 7.5, "command": "done", "reply": true}, `{"command":"done","commandName":"Pay","reply":true,"requestId":7.5}`},
		{map[string]any{"commandName": "Pay", "requestId": nil, "command": "done"}, `{"command":"done","commandName":"Pay","requestId":null}`},
	} {
		if got := asJSON(t, clean(tc.fields)); got != tc.want {
			t.Errorf("got  %s\nwant %s", got, tc.want)
		}
	}
}

func TestAColourInsideAnotherIsTakenOutOnce(t *testing.T) {
	for _, n := range []int{1, 2, 3000} {
		text := "QUERY OK db=0.5ms SELECT a FROM t WHERE b = 'ana' " + strings.Repeat("\x1b", n) + strings.Repeat("[0m", n) +
			` Command started find shop {"a": "bia"}`
		start := time.Now()
		got := hideDriverText(text, known{})
		if strings.Contains(got, "ana") || strings.Contains(got, "bia") || (got == Redacted) != (n > 1) {
			t.Errorf("%d: %.200q", n, got)
		}
		if took := time.Since(start); took > 2*time.Second {
			t.Errorf("%d colours took %s", n, took)
		}
	}
}
