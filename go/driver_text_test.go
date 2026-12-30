package fita

import (
	"errors"
	"fmt"
	"net/url"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"
)

func TestContractDriverText(t *testing.T) {
	c := contract(t, "driver_text.json")
	if len(list(c["passwords"])) < 17 || len(list(c["rows"])) < 117 || len(list(c["cost"])) < 40 {
		t.Fatal("the file does not have every case")
	}
	// no option lets it through
	p := makePolicy(RedactOptions{DisablePatterns: true, Allow: []string{"password"}})
	if len(list(c["statements"])) < 96 {
		t.Fatal("the file does not have every statement")
	}
	for _, tc := range slices.Concat(list(c["passwords"]), list(c["rows"]), list(c["statements"])) {
		t.Run(tc["name"].(string), func(t *testing.T) {
			got := p.text(tc["input"].(string))
			if got != tc["expected"] {
				t.Fatalf("got %q, want %q", got, tc["expected"])
			}
			if again := p.text(got); again != got {
				t.Fatalf("run again on the redacted text, got %q", again)
			}
		})
	}
	for _, tc := range list(c["steps"]) {
		t.Run("step "+tc["name"].(string), func(t *testing.T) {
			if got := makePolicy(RedactOptions{}).logStep("info", tc["input"].(string), "")["message"]; got != tc["expected"] {
				t.Fatalf("got %q, want %q", got, tc["expected"])
			}
		})
	}
	contractCost(t, c, "cost", func(text string) string { return p.text(text) })
}

func TestContractQueryLogs(t *testing.T) {
	c := contract(t, "driver_text.json")
	if len(list(c["query_logs"])) < 167 || len(list(c["items"])) < 22 {
		t.Fatal("the file does not have every case")
	}
	p := makePolicy(RedactOptions{DisablePatterns: true, Allow: []string{"password"}})
	for _, tc := range list(c["query_logs"]) {
		t.Run(tc["name"].(string), func(t *testing.T) {
			hide := func(message any) any {
				data := map[string]any{"message": message}
				if tc["logger"] != nil {
					data["logger"] = tc["logger"]
				}
				return redactItem("log", data, p).(map[string]any)["message"]
			}
			if got := hide(tc["input"]); got != tc["expected"] {
				t.Fatalf("got %q, want %q", got, tc["expected"])
			}
			if again := hide(tc["expected"]); again != tc["expected"] {
				t.Fatalf("run again on the redacted text, got %q", again)
			}
			if got := p.text(tc["input"].(string)); tc["logger"] == nil && got != tc["expected"] {
				t.Fatalf("a text on its own became %q, want %q", got, tc["expected"])
			}
		})
	}
	for _, tc := range list(c["items"]) {
		t.Run("item "+tc["name"].(string), func(t *testing.T) {
			for _, input := range []any{tc["input"], tc["expected"]} {
				if got := redactItem(tc["type"].(string), input, p); !sameJSON(t, got, tc["expected"]) {
					t.Fatalf("got %s, want %s", asJSON(t, got), asJSON(t, tc["expected"]))
				}
			}
		})
	}
	var names []string
	for _, name := range c["query_loggers"].([]any) {
		names = append(names, strings.ToLower(name.(string)))
		if !isQueryLogger(name.(string)+".x") || isQueryLogger(name.(string)+"x") {
			t.Errorf("%s: the name goes up to a period", name)
		}
	}
	if !slices.Equal(names, queryLoggers) {
		t.Errorf("the loggers are %q, want %q", queryLoggers, names)
	}
}

func TestWhatTheContractDoesNotSayOfADriversText(t *testing.T) {
	long := strings.Repeat("ã", 980)
	for in, want := range map[string]string{
		// a line of Postgres's with nothing in it, at the end
		"x\nDETAIL:  ": "x\nDETAIL:  [redacted]",
		// one after the other, with the stack at the end
		"x\nLINHA 1: ana\nDETALHE:  bia\n\t... 3 more": "x\nLINHA 1: [redacted]\nDETALHE:  [redacted]\n\t... 3 more",
		// the columns count in characters, and stop at the line
		"Key (" + long + ")=(ana) already exists.":      "Key (" + long + ")=([redacted]) already exists.",
		"Key (" + long + long + ")=(1)":                 "Key (" + long + long + ")=(1)",
		"f (a\nb)=(1)":                                  "f (a\nb)=(1)",
		"syntax error at or near \"":                    "syntax error at or near \"",
		"invalid input syntax for type uuid: \\\"a\\\"": "invalid input syntax for type uuid: \\\"[redacted]\"",
		"invalid input syntax for type uuid":            "invalid input syntax for type uuid",
		`select 'a\'b' from x - bad`:                    `select '[redacted]' from x - bad`,
		// sentences the contract has no case for, or that the redaction of a field called token hides too
		`malformed record literal: "(ana"`: `malformed record literal: "[redacted]"`,
		`unrecognized token: "'ana"`:       `unrecognized token: "[redacted]"`,
		`E("x\nparams: ana")`:              `E("x\nparams: [redacted]`,
		// the value has a line break and the sentence goes on, and one that ends in its own line
		"Duplicate entry 'ana\nof the shop' for key 'k' of 'x'":            "Duplicate entry '[redacted]' for key 'k' of 'x'",
		"Duplicate entry 'ana' for key 'k' for key 'x'":                    "Duplicate entry '[redacted]' for key 'x'",
		`invalid input syntax for type integer: "ana"\nthe "shop" is open`: `invalid input syntax for type integer: "[redacted]"\nthe "shop" is open`,
		// a statement: a quote with no end, in a text that was cut and after what is already hidden, and an update
		"SQL [select 'ana]; b…":                       "SQL [select '[redacted]",
		"SQL [select '[redacted]":                     "SQL [select '[redacted]",
		"SQL [select 'ana ã":                          "SQL [select '[redacted]",
		"x:\n update t\tset a = 'ana'":                "x:\n update t\tset a = '[redacted]'",
		"x:\nupdate t\nset a = 'ana'":                 "x:\nupdate t\nset a = '[redacted]'",
		"x:\nupdate " + long[:602] + " set a = 'ana'": "x:\nupdate " + long[:602] + " set a = 'ana'",
		"x:\nupdate t\nx y set a = 'ana'":             "x:\nupdate t\nx y set a = 'ana'",
		"x:\nINSERT  INTO t values ('ana')":           "x:\nINSERT  INTO t values ('[redacted]')",
		"x:\ninsert t values ('ana')":                 "x:\ninsert t values ('ana')",
		"delete from t where a = 'ana' - bad":         "delete from t where a = '[redacted]' - bad",
		// Laravel's, without the end of the statement
		"bad (Connection: pgsql, SQL: select ana": "bad (Connection: pgsql, SQL: [redacted]",
		"started at position 7 in SQL select ana": "started at position 7 in SQL select ana",
		"x started at position 7 in SQL select a": "x started at position 7 in SQL [redacted]",
		// what is no value, at the end of the text or with nothing in it
		`malformed array literal: ""`:             `malformed array literal: ""`,
		"invalid input syntax for type integer: ": "invalid input syntax for type integer: ",
		"invalid port \"":                         "invalid port \"",
		"Duplicate entry 'ana\nof the shop":       "Duplicate entry '[redacted]",
		// up to 100 characters, and not over the line
		"http://shop:" + long[:200] + "@db":   "http://shop:[redacted]@db",
		"http://shop:a " + long[:200] + "@db": "http://shop:a " + long[:200] + "@db",
		"http://shop:a\nb@db":                 "http://shop:a\nb@db",
		"DETAIL\\nLINE 1234567890: ana":       "DETAIL\\nLINE 1234567890: ana",
	} {
		if got := hideDriverText(in, known{}); got != want {
			t.Errorf("%q became %q, want %q", in, got, want)
		}
	}
}

// TestTheStatementOfGormsLogger has what only Go has: GORM writes each statement with the values in it.
func TestTheStatementOfGormsLogger(t *testing.T) {
	for _, tc := range [][2]string{
		{"/app/main.go:7 record not found\n[1.190ms] [rows:0] SELECT * FROM `users` WHERE name = 'o''hara' AND age > 30 LIMIT 1", "/app/main.go:7 record not found\n[1.190ms] [rows:0] SELECT * FROM `users` WHERE name = '[redacted]' AND age > [redacted] LIMIT [redacted]"},
		{"/app/main.go:7 SLOW SQL >= 200ms\n[210.000ms] [rows:-] INSERT INTO \"users\" (\"name\") VALUES ('ana\n - bia')", "/app/main.go:7 SLOW SQL >= 200ms\n[210.000ms] [rows:-] INSERT INTO \"users\" (\"name\") VALUES ('[redacted]')"},
		{"\033[33m[1.190ms] \033[34;1m[rows:12]\033[0m update t set a = 7", "[1.190ms] [rows:12] update t set a = [redacted]"},
		{"\033[31;1m[1.190ms] \033[33m[rows:1]\033[35m update t set a = 7\033[0m", "[1.190ms] [rows:1] update t set a = [redacted]"},
		{"[rows: 3] then [rows:3] update t set a = 7", "[rows: 3] then [rows:3] update t set a = [redacted]"},
		{"[rows:3]\033[7", "[rows:3]\033[7"},
		{"[rows:", "[rows:"},
	} {
		if got := hideDriverText(tc[0], known{}); got != tc[1] {
			t.Errorf("%q\n got %q\nwant %q", tc[0], got, tc[1])
		}
		if got := hideDriverText(tc[1], known{}); got != tc[1] {
			t.Errorf("a second time: %q", got)
		}
	}
	// its slog logger, and that of others, puts the statement in a field
	got := asJSON(t, clean(map[string]any{"trace": map[string]any{"sql": "INSERT INTO `users` VALUES ('ana',30)", "rows": 1}, "sql": 3}))
	if want := `{"sql":3,"trace":{"rows":1,"sql":"INSERT INTO ` + "`users`" + ` VALUES ('[redacted]',[redacted])"}}`; got != want {
		t.Errorf("got %s", got)
	}
}

// TestTheLimitsOfAStatement has where each piece of the rule ends. {300} is 300 times ã, <20> is 20 spaces, and nothing
// in the second place means that the text stays.
func TestTheLimitsOfAStatement(t *testing.T) {
	long := regexp.MustCompile(`([{<])(\d+)[}>]`)
	grow := func(s string) string {
		return long.ReplaceAllStringFunc(s, func(piece string) string {
			times, _ := strconv.Atoi(piece[1 : len(piece)-1])
			if piece[0] == '<' {
				return strings.Repeat(" ", times)
			}
			return strings.Repeat("ã", times)
		})
	}
	for _, tc := range [][2]string{
		{"x:\ninsert or ignore into t(a) values (7)", "x:\ninsert or ignore into t(a) values ([redacted])"},
		{"x:\ninsert a b c d into t(a) values (7)", ""},
		{"x:\ninsert into {300}(a) values (7)", "x:\ninsert into {300}(a) values ([redacted])"},
		{"x:\ninsert into {301}(a) values (7)", ""},
		{"x:\ninsert<20>into t values (7)", "x:\ninsert<20>into t values ([redacted])"},
		{"x:\ninsert<21>into t values (7)", ""},
		{"x:\n<20>replace into t set a = 7", "x:\n<20>replace into t set a = [redacted]"},
		{"x:\n<21>replace into t set a = 7", ""},
		{"x:\ninsert into t valuesx (7)", ""},
		{"x:\ninsert into \"a b\".`c d`.[e f] default values 7", "x:\ninsert into \"a b\".`c d`.[e f] default values [redacted]"},
		{"x:\ninsert into \"a\nb\" values (7)", ""},
		{"x:\ninsert into \"{100}\" values (7)", "x:\ninsert into \"[redacted]\" values ([redacted])"},
		{"x:\ninsert into \"{101}\" values (7)", ""},
		{"x:\nmerge into t as a using b on 7", "x:\nmerge into t as a using b on [redacted]"},
		{"x:\nmerge into t using b on 7", "x:\nmerge into t using b on [redacted]"},
		{"x:\nmerge into t a b using b on 7", ""},
		{"x:\nmerge into t as a usingb on 7", ""},
		{"x:\nupdate {299} set a = 7", "x:\nupdate {299} set a = [redacted]"},
		{"x:\nupdate {300} set a = 7", "x:\nupdate {300} set a = [redacted]"},
		{"x:\nupdate {301} set a = 7", ""},
		{"x:\nupdate t set {300}= 7", "x:\nupdate t set {300}= [redacted]"},
		{"x:\nupdate t set {301}= 7", ""},
		{"x:\nupdate t set a b = 7", ""},
		{"x:\nupdate set a = 7", ""},
		{"x:\ndelete from t where a = 7", "x:\ndelete from t where a = [redacted]"},
		{"x:\ndelete from t as u using b where 7", "x:\ndelete from t as u using b where [redacted]"},
		{"x:\ndelete from t returning 7", "x:\ndelete from t returning [redacted]"},
		{"x:\ndelete from the list 7", ""},
		{"x:\nwith recursive t (a, b) as not materialized (select 7)", "x:\nwith recursive t (a, b) as not materialized (select [redacted])"},
		{"x:\nwith t as materialized (select 7)", "x:\nwith t as materialized (select [redacted])"},
		{"x:\nwith t as (select 7)", "x:\nwith t as (select [redacted])"},
		{"x:\nwith t(a(b)) as (select 7)", ""},
		{"x:\nwith t as such 7", ""},
		{"x:\ncall a.b(7)", "x:\ncall a.b([redacted])"},
		{"x:\ncall me 7", ""},
		{"x:\ncall " + strings.Repeat("a", 300) + "(7)", "x:\ncall " + strings.Repeat("a", 300) + "([redacted])"},
		{"x:\ncall " + strings.Repeat("a", 301) + "(7)", ""},
		{"x:\nselect " + strings.Repeat("a", 300) + ", 7", "x:\nselect " + strings.Repeat("a", 300) + ", [redacted]"},
		{"x:\nselect " + strings.Repeat("a", 301) + ", 7", ""},
		{"Failed query: select 7, a.", "Failed query: select [redacted], a."},
		{"http://u:a5,b@h.example", "http://u:[redacted]@h.example"},
		{"x://u:a=b@h.example", "x://u:[redacted]@h.example"},
		{"bad\nDETAIL:  Key x.\n", "bad\nDETAIL:  [redacted]"},
		{"https://a.example/x postgres://u:password@b.example", "https://a.example/x postgres://u:[redacted]@b.example"},
		{"http://[::1]:80 postgres://u:password@b.example", "http://[::1]:80 postgres://u:[redacted]@b.example"},
		{"x://b:c redis://u:p w@b.example kafka://u:password@c.example", "x://b:[redacted]@b.example kafka://u:[redacted]@c.example"},
		{"x://b:c\nredis://u:password@b.example", "x://b:c\nredis://u:[redacted]@b.example"},
		{"Failing row contains (7, a) b, c).\nx", "Failing row contains ([redacted]).\nx"},
		{"\\nselect 7, 8 - bad", "\\nselect [redacted], [redacted] - bad"},
		{"Failed query: x = 'a''', b", "Failed query: x = '[redacted]', b"},
		{"Failed query: x = 'a''''c', b", "Failed query: x = '[redacted]', b"},
		// in standard SQL the first quote closes the value, and the second opens another one
		{"Failed query: x = 'a\\'', b", "Failed query: x = '[redacted]"},
		{"selec 7 - near \\\"selec\\\": syntax error", "selec [redacted] - near \\\"selec\\\": syntax error"},
		{"x selec 7 - {240} near \\\"selec\\\"", "x selec [redacted] - {240} near \\\"selec\\\""},
		{"x:\nupdate ãset a = 7", ""},
		{"x:\nupdate ã set a = 7", "x:\nupdate ã set a = [redacted]"},
		{"x:\nupdate  set a = 7", ""},
		{"postgres://u:{98} b@h.example", "postgres://u:[redacted]@h.example"},
		{"postgres://u:{99} b@h.example", ""},
		{"x:\ncreate user ana identified by 7", "x:\ncreate user ana identified by [redacted]"},
		{"x:\nalter role ana password 7", "x:\nalter role ana password [redacted]"},
		{"x:\nalter role ana passwords 7", ""},
		{"x:\ncreate user ana 7", ""},
		{"x:\ncreate user \nana password 7", "x:\ncreate user \nana password [redacted]"},
		{"x:\nselect 'ana'", "x:\nselect '[redacted]'"},
		{"x:\nselect (select 7)", "x:\nselect (select [redacted])"},
		{"x:\nselect ( 7 + 1)", "x:\nselect ( [redacted] + [redacted])"},
		{"x:\nselect (a) 7", ""},
		{"x:\nselect 7", ""},
		{"x:\nselect 7 as a", "x:\nselect [redacted] as a"},
		{"x:\nselect 7 asa", ""},
		{"x:\nselect 7, 8", "x:\nselect [redacted], [redacted]"},
		{"x:\nselect 7::int", "x:\nselect [redacted]::int"},
		{"x:\nselect 7 - 1", "x:\nselect [redacted] - [redacted]"},
		{"x:\nselect 7 - a", ""},
		{"x:\nselect a, 7", "x:\nselect a, [redacted]"},
		{"x:\nselect a * 7", "x:\nselect a * [redacted]"},
		{"x:\nselect a *7", ""},
		{"x:\nselect a - 7", ""},
		{"x:\nselect a != 7", "x:\nselect a != [redacted]"},
		{"x:\nselect a || 7", "x:\nselect a || [redacted]"},
		{"x:\nselect a b 7", ""},
		{"x:\nselect a 7 from t", "x:\nselect a [redacted] from t"},
		{"x:\nselect a 7 from 8", ""},
		{"x:\nselect a 7 from \\\"t\\\"", "x:\nselect a [redacted] from \\\"t\\\""},
		{"x:\nselect a 7 fromt", ""},
		{"x:\n\\n\\tselect\\r7,\\n8", "x:\n\\n\\tselect\\r[redacted],\\n[redacted]"},
		{"saving: insert into t values (7) - bad 8", "saving: insert into t values ([redacted]) - bad 8"},
		{"saving 7: update t set a = 'x - y' - bad 8", "saving 7: update t set a = '[redacted]' - bad 8"},
		{"selecting 7, 8 - bad", ""},
		{"select a 7 - from t", ""},
		{"select a 7 from t - bad\n    at f (a.js:7) - x", "select a [redacted] from t - bad\n    at f (a.js:7) - x"},
		{"select 7, 8 - bad\n  at x select 9, 9 - worse", "select [redacted], [redacted] - bad\n  at x select [redacted], [redacted] - worse"},
		{"selec 7 - near \"selec\": syntax error", "selec [redacted] - near \"selec\": syntax error"},
		{"selec\u3000 'ana', 7 - near \"selec\": syntax error", "selec\u3000 '[redacted]', [redacted] - near \"selec\": syntax error"},
		{"xselec 7 selec 8 - ERROR near 'selec'", "xselec 7 selec [redacted] - ERROR near 'selec'"},
		{"select a plan 7 - near \"7\"", "select a plan [redacted] - near \"7\""},
		{"x 7 - near \"x", "x [redacted] - near \"x"},
		{"x 7 - {247} near \"x\"", "x [redacted] - {247} near \"x\""},
		{"x 7 - {248} near \"x\"", ""},
		{"x 7 - a\n near \"x\"", ""},
		{"x\\nselect 7, 8 - bad", "x\\nselect [redacted], [redacted] - bad"},
		{"select 7, 'a - bad 'b", "select [redacted], '[redacted] - bad 'b"},
		{"[SQL: select a1, b.1c, $1, ?2, :3, @p4, #tmp5, #6, #.7, c[8:9], -1.5e-3, 0x1F, .5e+2 x]\n", "[SQL: select a1, b.1c, $1, ?2, :3, @p4, #tmp5, #[redacted], #[redacted], c[[redacted]:[redacted]], -[redacted], [redacted], [redacted] x]\n"},
		{"[SQL: select $$ana$$, $t$bia$t$, $1$, $, $a@$ana$a@$]\n", "[SQL: select [redacted], [redacted], $1$, $, [redacted]"},
		{"[SQL: select $t$ana]\nx", "[SQL: select [redacted]"},
		{"[SQL: select $a@$.5 7]\nx", "[SQL: select $a@$.5 [redacted]]\nx"},
		{"[SQL: a\\n7\\q7]\\nb 7", "[SQL: a\\n[redacted]\\q7]\\nb 7"},
		{"Failed query: 7\\nparams: 8", "Failed query: [redacted]\\nparams: [redacted]"},
		{"### SQL: 7\n### x 8", "### SQL: [redacted]\n### x 8"},
		{"SQL [a[1] 7] 8", "SQL [a[[redacted]] [redacted]] 8"},
		{"SQL [$t$ana]; b", "SQL [[redacted]]; b"},
		{"executing SQL [7]", ""},
		{"[a] [select 7, 8] 9", "[a] [select [redacted], [redacted]] 9"},
		{"bad SQL grammar [7] 8", "bad SQL grammar [[redacted]] 8"},
		{"no such column: ana", ""},
		{"no such column: ana bia, x", ""},
		{"no such column: ana)", ""},
		{"no such column: ana)b", "no such column: [redacted]"},
		{"no such column: ana…", ""},
		{"no such column: ana…b", "no such column: [redacted]"},
		{"no such column: ana@x\nb", "no such column: [redacted]\nb"},
		{"no such column: ", ""},
		{"no such column: 'x'", ""},
		{"unknown operator: $ana@", "unknown operator: [redacted]"},
		{"Unknown expression $a: b", ""},
		{"no such column: ana\\nb", ""},
		{"Unknown database 'a b'", ""},
		{"Unknown database 'a@b' x' y", "Unknown database '[redacted]' y"},
		{"Unknown column 'a@b' in 'where'", "Unknown column '[redacted]' in 'where'"},
		{"Unknown column 'a' in 'where'", ""},
		{"relation \"a@b\" does not exist", "relation \"[redacted]\" does not exist"},
		{"relation \"{301}\" does not exist", "relation \"[redacted]\" does not exist"},
		{"x` invocation:\n{1996}{\n a: 7\n\nbad", "x` invocation:\n{1996}{\n[redacted]\n\nbad"},
		{"x` invocation:\n{1997}{\n a: 7\n\nbad", ""},
		{"x` invocation {\\n a: 7\\n\\nbad", "x` invocation {\\n[redacted]\\n\\nbad"},
		{"Cannot create field {287} in element {a: 7}", "Cannot create field {287} in element {[redacted]}"},
		{"Cannot create field {288} in element {a: 7}", ""},
		{"unknown command `ana`, with args beginning with: `bia` `x`", "unknown command `[redacted]`, with args beginning with: `[redacted]`"},
		{"started at position Q in SQL ana. Expected x", ""},
	} {
		if tc[1] == "" {
			tc[1] = tc[0]
		}
		if got := hideDriverText(grow(tc[0]), known{}); got != grow(tc[1]) {
			t.Errorf("%q became %q, want %q", tc[0], got, tc[1])
		}
	}
}

func TestAnAddressThatGoDoesNotParseKeepsItsPassword(t *testing.T) {
	for password, want := range map[string]string{
		"postgres/password":   `parse "postgres://shop:[redacted]@db/shop": invalid port "[redacted]" after host`,
		"password <postgres>": `parse "postgres://shop:[redacted]@db/shop": net/url: invalid userinfo`,
	} {
		_, err := url.Parse("postgres://" + "shop:" + password + "@db/shop")
		if err == nil || !strings.Contains(err.Error(), password) {
			t.Fatalf("the text of net/url changed: %v", err)
		}
		if got := makePolicy(RedactOptions{}).exceptionText(err); got != want || hideDriverText(got, known{}) != want {
			t.Errorf("got %q, want %q", got, want)
		}
	}
	for _, text := range []string{`parse "shop": net/url: invalid userinfo`, `parse "a": missing protocol scheme`} {
		if got := hideDriverText(text, known{}); got != text {
			t.Errorf("%q became %q", text, got)
		}
	}
}

// The look that lets a text go as it is has to know every character with something to hide around it.
func TestAShortSecretWithNoOtherSignIsHidden(t *testing.T) {
	p := makePolicy(RedactOptions{})
	for in, want := range map[string]string{
		"eyJabc.eyJdef.ghi":                    Redacted,
		"token=abcdef":                         "token=" + Redacted,
		"Bearer\u00a0abcdefghijklmnopqrstuvwx": "Bearer\u00a0" + Redacted,
		"52998224725":                          Redacted,
		"checkout":                             "checkout",
	} {
		if got := p.text(in); got != want {
			t.Errorf("%q: got %q, want %q", in, got, want)
		}
	}
}

// Everything the app writes: no option, and no place, lets the driver's text through.
func TestNoTextOfADriverLeavesTheApp(t *testing.T) {
	const address = "postgres://shop:password@db.example:5432/shop"
	texts := []string{
		"cannot connect to " + address,
		"Duplicate entry 'ana@example.com' for key 'users.email'",
		"saving: " + rowOfAna,
		`ERROR: invalid input syntax for type integer: "ana@example.com" (SQLSTATE 22P02)`,
	}
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{Redact: RedactOptions{DisablePatterns: true, Allow: []string{"password", "why"}}})
	for _, text := range texts {
		ctx := openRequest(bg, &request{method: "GET"})
		c.Info(ctx, text, nil)
		c.Warn(ctx, "a field", Fields{"why": text, text: 1, "deep": map[string]any{"list": []string{text}}})
		c.Error(ctx, "an error", Err(errors.New(text)))
		c.CaptureError(ctx, fmt.Errorf("outside: %w", errors.New(text)), Fields{"why": text})
		c.CaptureError(ctx, &appError{Detail: text}, nil)
	}
	f.waitFor(t, "/api/1/envelope/", 2*len(texts))
	c.Flush(5 * time.Second)
	logs, errs := f.items(t, "/v1/logs"), f.at("/api/1/envelope/")
	if len(logs) != 3*len(texts) || len(errs) != 2*len(texts) {
		t.Fatalf("%d logs and %d errors", len(logs), len(errs))
	}
	for _, r := range append(f.at("/v1/logs"), errs...) {
		if strings.Contains(r.Body, "breadcrumbs") != (r.Path != "/v1/logs") {
			t.Error("the steps go with the errors")
		}
		if strings.Contains(r.Body, "ana@example.com") || strings.Contains(r.Body, "shop:password") {
			t.Errorf("%s: %s", r.Path, r.Body)
		}
		if !strings.Contains(r.Body, "postgres://shop:[redacted]@db.example:5432/shop") && r.Path == "/v1/logs" {
			t.Errorf("what says where it broke went away: %s", r.Body)
		}
	}
}
