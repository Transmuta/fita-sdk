package fita

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"strings"
	"testing"
	"time"
)

// cases redacts each text, twice: nothing after the arrow means that it stays as it is.
func cases(t *testing.T, k known, texts [][2]string) {
	t.Helper()
	p := makePolicy(RedactOptions{DisablePatterns: true})
	for _, tc := range texts {
		want := tc[1]
		if want == "" {
			want = tc[0]
		}
		got := p.textOf(tc[0], k)
		if got != want {
			t.Errorf("%q\n got %q\nwant %q", tc[0], got, want)
		}
		if again := p.textOf(got, k); again != got {
			t.Errorf("a second time, %q became %q", got, again)
		}
	}
}

// What GORM's own loggers wrote, run on SQLite, Postgres and MySQL. For SQLite it puts the values between double quotes.
func TestTheValuesOfGormsLogOnEachDatabase(t *testing.T) {
	const at = "/app/main.go:81 SLOW SQL >= 200ms\n[0.194ms] [rows:1] "
	cases(t, known{}, [][2]string{
		{at + "UPDATE `people` SET `age`=41,`name`=\"ana -- no\" WHERE id = 1", at + "UPDATE `people` SET `age`=[redacted],`name`=\"[redacted]\" WHERE id = [redacted]"},
		{at + "INSERT INTO `people` (`name`,`email`) VALUES (\"o'hara \"\"x\"\" (y), \\ ]; z\",\"ana@example.com\") RETURNING `id`", at + "INSERT INTO `people` (`name`,`email`) VALUES (\"[redacted]\",\"[redacted]\") RETURNING `id`"},
		{at + `update people set age = "ana" where name = "bia"`, at + `update people set age = "[redacted]" where name = "[redacted]"`},
		{at + `selct * from people where email in ("ana", "bia")`, at + `selct * from people where email in ("[redacted]", "[redacted]")`},
		{at + `insert into people values ("ana", 41)`, at + `insert into people values ("[redacted]", [redacted])`},
		{at + `select * from people where name like "ana"`, at + `select * from people where name like "[redacted]"`},
		// Postgres: a name is between double quotes, and a value never
		{at + `UPDATE "people" SET "age"=41,"name"='ana' WHERE "people"."id" = 1`, at + `UPDATE "people" SET "age"=[redacted],"name"='[redacted]' WHERE "people"."id" = [redacted]`},
		{at + `SELECT * FROM "a" JOIN "b" ON "a"."id" = "b"."id" ON CONFLICT ("id") DO UPDATE SET "name"="excluded"."name"`, ""},
		// two queries in one text, each with its own quotes
		{"[1ms] [rows:1] select \"name\" from \"people\"\n\tat x\n[1ms] [rows:1] select `name` from t where a = \"ana\"", "[1ms] [rows:1] select \"name\" from \"people\"\n\tat x\n[1ms] [rows:1] select `name` from t where a = \"[redacted]\""},
	})
}

func TestTheFieldsOfGormAndOfTheDrivers(t *testing.T) {
	for _, tc := range []struct {
		what   string
		fields map[string]any
		want   string
	}{
		{"GORM's slog logger", map[string]any{"trace": map[string]any{"duration": "0.387ms", "rows": 2, "sql": `selct * from people where name = "ana" or name = '[0.1ms] [rows:1] bia'`}},
			`{"trace":{"duration":"0.387ms","rows":2,"sql":"selct * from people where name = \"[redacted]\" or name = '[redacted]'"}}`},
		{"a field called sql that is not GORM's", map[string]any{"sql": `the "ana" of sql`, "duration": "a while"}, `{"duration":"a while","sql":"the \"ana\" of sql"}`},
		{"pgx's tracelog", map[string]any{"sql": "select * from people where name = $1", "args": []any{"ana", 41}, "pid": 7, "time": "1.5ms"},
			`{"args":"[redacted]","pid":7,"sql":"select * from people where name = $1","time":"1.5ms"}`},
		{"with nothing in the parameters", map[string]any{"sql": "select 1 from people", "args": []any{}}, `{"args":[],"sql":"select [redacted] from people"}`},
		{"MongoDB's driver", map[string]any{"commandName": "find", "requestId": 7, "command": `{"find": "people", "filter": {"name": "ana"}}`, "reply": `{"ok": 1}`},
			`{"command":"{\"find\": \"people\", \"filter\": {\"name\": \"?\"}}","commandName":"find","reply":"{\"ok\": \"?\"}","requestId":7}`},
		{"a command of the app", map[string]any{"command": "make build", "args": []any{"x"}}, `{"args":["x"],"command":"make build"}`},
		{"the parameters of the app", map[string]any{"args": []any{1, 2}, "query": "red shoes", "values": 3}, `{"args":[1,2],"query":"red shoes","values":3}`},
	} {
		if got := asJSON(t, clean(tc.fields)); got != tc.want {
			t.Errorf("%s:\n got %s\nwant %s", tc.what, got, tc.want)
		}
	}
}

// The number in the middle of a token is not a value of the statement: without it, the rest would no longer look like one.
func TestATokenInsideAStatementGoesWhole(t *testing.T) {
	for _, token := range []string{"Bearer abcd-4932-efgh-77-ij", "eyJab-4932-cd.eyJef-77-gh.ij-41-kl"} {
		const hidden = "[redacted]"
		want := hidden
		if strings.HasPrefix(token, "Bearer") {
			want = "Bearer " + hidden
		}
		in := "select * from t where a = " + token + " and b = 1"
		out := "select * from t where a = " + want + " and b = " + hidden
		cases(t, known{}, [][2]string{{in, out}, {"[0.1ms] [rows:1] " + in, "[0.1ms] [rows:1] " + out}})
		cases(t, known{query: true}, [][2]string{{in, out}, {"updaet t set a = " + token, "updaet t set a = " + want}})
		if got := makePolicy(RedactOptions{}).logStep("info", in, "")["message"]; got != out {
			t.Errorf("in a step: %s", got)
		}
		if got := makePolicy(RedactOptions{}).exceptionText(errors.New(in)); got != out {
			t.Errorf("in an error: %s", got)
		}
		fields := map[string]any{"sql": "select 1 from t", "where": "a = " + token + " and b = 1"}
		if got := asJSON(t, clean(fields)); got != `{"sql":"select `+hidden+` from t","where":"a = `+want+` and b = `+hidden+`"}` {
			t.Errorf("in the where of a query: %s", got)
		}
	}
}

// The message of an error is cleaned before the rest of its event, and the names the app added count there too.
func TestTheAppsOwnNamesCountInTheMessageOfAnError(t *testing.T) {
	p := makePolicy(RedactOptions{Fields: []string{"voucher"}})
	in := errors.New("select * from t where voucher = ab-4932-cd and b = 1")
	if got := p.text(p.exceptionText(in)); got != "select * from t where voucher = [redacted] and b = [redacted]" {
		t.Error(got)
	}
}

// The logger's name says that more goes, and never that less does.
func TestTheLoggersNameNeverHidesLess(t *testing.T) {
	cases(t, known{query: true}, [][2]string{
		{`[db] select * from t where a = 'ana'`, `[[redacted]] select * from t where a = '[redacted]'`},
		{`(pool 1) update t set a = 'ana' where b = 41`, `([redacted]) update t set a = '[redacted]' where b = [redacted]`},
		{"[db] select * from t where a = 'ana'\nLINE 1: select * from t where a = 'ana'", "[[redacted]] select * from t where a = '[redacted]'\nLINE [redacted]: [redacted]"},
	})
	item := map[string]any{"message": "SQL executed", "logger": "gorm", "trace": map[string]any{"duration": "0.1ms", "rows": 0, "sql": `select * from people where email = "ana"`}}
	want := `{"logger":"gorm","message":"SQL executed","trace":{"duration":"0.1ms","rows":0,"sql":"select * from people where email = \"[redacted]\""}}`
	if got := asJSON(t, redactItem("log", item, makePolicy(RedactOptions{}))); got != want {
		t.Errorf("got %s\nwant %s", got, want)
	}
}

func TestWhatPgxPrints(t *testing.T) {
	cases(t, known{}, [][2]string{
		{`Query map[args:[41 o'hara "x"] [bia zoe]] commandTag:INSERT 0 1 pid:7 sql:insert into people values ($1, $2) time:2.1ms]`, `Query map[args:[[redacted]] commandTag:INSERT 0 1 pid:7 sql:insert into people values ($1, $2) time:[redacted]]`},
		{`Query map[args:[ana] pid: 7 sql:x] err:ERROR: no (SQLSTATE 22P02) pid:7 sql:nope 'bia' time:1ms]`, `Query map[args:[[redacted]] err:ERROR: no (SQLSTATE 22P02) pid:7 sql:nope '[redacted]' time:1ms]`},
		{`Query map[args:[] commandTag:SELECT 0 pid:7 sql:select 1 time:1ms]`, `Query map[args:[] commandTag:SELECT 0 pid:7 sql:select [redacted] time:1ms]`},
		{`Prepare map[name:stmt_1 pid:7 sql:select 'ana'::text`, `Prepare map[name:stmt_1 pid:7 sql:select '[redacted]'::text`},
		{`Query map[args:[ana sql:`, ""},
		{`the args map[args:[1 2] sql:none]`, ""},
		{`failed to encode args[1]: unable to encode struct { A string }{A:"ana"} into text format for text (OID 25): cannot find encode plan`, `failed to encode args[1]: unable to encode [redacted] into text format for text (OID 25): cannot find encode plan`},
		{`unable to encode "ana x" into binary format for int4 (OID 23): cannot find encode plan`, `unable to encode [redacted] into binary format for int4 (OID 23): cannot find encode plan`},
	})
}

// A log of the app is not a query's, even with the words of one.
func TestAnOrdinaryLogStays(t *testing.T) {
	cases(t, known{}, [][2]string{
		{"User Load balancer (2ms)", ""}, {"called f with args=(1, 2)", ""}, {"[12ms] [rows: 3] done", ""},
		{"Query: 5 results for 'red shoes'", ""}, {"select a plan from our list of 5", ""}, {"updated 5 users in 'shop'", ""},
		{"elect 'ana' as 1", ""}, {"Executed 5 jobs (12ms)", ""}, {"Hibernate: the laptop slept for 5 hours", ""},
		{"insert 5 coins into the 'machine'", ""}, {"delete 3 files from 'tmp'", ""}, {"map[id:7 name:ana]", ""},
		{"unable to encode the video 5 of 'ana'", ""}, {"value: 12 of 'x' [generated in the 5th try]", ""},
		{"QUERY OK for 'ana' 5", ""}, {"(0.5ms) 5 'x'", ""}, {"[INFO] [\"a\", 1] and 5", ""},
	})
}

// The logger's name says that a text is a query, in the log and in the steps of a request.
func TestTheLoggersNameReachesTheTextAndTheSteps(t *testing.T) {
	const text, want = "selct * from t where a = 'ana'", "selct * from t where a = '[redacted]'"
	for _, name := range []string{"logger", "zap.logger"} {
		f := newFakeIngest(t)
		c, _ := testClient(t, f, Options{})
		ctx := context.Background()
		handler := slog.New(c.Logger().Handler())
		handler.InfoContext(ctx, text, name, "gorm.io/x")
		handler.InfoContext(ctx, text, name, "gorm")
		handler.InfoContext(ctx, text, name, "gorman")
		c.Close(2 * time.Second)
		var got []string
		for _, item := range f.items(t, "/v1/logs") {
			if m, _ := item["message"].(string); strings.HasPrefix(m, "selct") {
				got = append(got, m)
			}
		}
		if len(got) != 3 || got[0] != want || got[1] != want || got[2] != text {
			b, _ := json.Marshal(got)
			t.Errorf("%s: got %s", name, b)
		}
	}
	if got := makePolicy(RedactOptions{}).logStep("info", text, "gorm")["message"]; got != want {
		t.Errorf("the step is %q", got)
	}
}

// A space that is not ASCII, before a value, is still a space.
func TestAnUnusualSpaceBeforeAValueOfAStatement(t *testing.T) {
	cases(t, known{}, [][2]string{
		{"[SQL: select a from t where cpf =\u00a052998224725]\n", "[SQL: select a from t where cpf =\u00a0[redacted]]\n"},
		{"select * from t where a =\u2003'ana'\u00a0and b =\ufeff5", "select * from t where a =\u2003'[redacted]'\u00a0and b =\ufeff[redacted]"},
	})
}

// An object with a query turned into text, by json.Marshal or a %+v.
func TestAQueryInAnObjectInTheText(t *testing.T) {
	cases(t, known{}, [][2]string{
		{`{"sql":"select 1 from t","args":-1.5}`, `{"sql":"select [redacted] from t","args":[redacted]}`},
		{`{"raw":"select a from t where b = 'an`, `{"raw":"select a from t where b = '[redacted]`},
		{`{"params":["ana"],"query":"select a from t where b = ?","values":["bia"]}`, `{"params":[[redacted]],"query":"select a from t where b = ?","values":[[redacted]]}`},
		{"(statement => `select a from t where b = 'ana'`, binds => [ ], bind: 'bia')", "(statement => `select a from t where b = '[redacted]'`, binds => [ ], bind: '[redacted]')"},
		{`{"sql":"UPDATE ` + "`t` SET `a`=\\\"an\\\\\\\"a\\\" WHERE b = \\\"bia\\\"" + `"}`, `{"sql":"UPDATE ` + "`t` SET `a`=\\\"[redacted]\\\" WHERE b = \\\"[redacted]\\\"" + `"}`},
		// not a field, not a query, or with nothing in it
		{`{"mysql":"select a","args":}`, ""}, {`{"sql:"select a from t",args:x}`, ""}, {`{"sql":"","args":[7]}`, ""},
		{`{"args":[7],"rows":3}`, ""}, {`{sql = "select a", args`, ""}, {`{args:`, ""}, {`{args:-x}`, ""},
	})
}

func TestAQueryInTheMessageAndItsParametersBesideIt(t *testing.T) {
	const query = `"message":"select a from t where b = ?"`
	for _, tc := range []struct {
		fields map[string]any
		want   string
	}{
		{map[string]any{"message": "select a from t where b = ?", "0": "ana", "context": map[int]string{0: "ana"}}, `{"0":"[redacted]","context":"[redacted]",` + query + `}`},
		{map[string]any{"message": "select a from t where b = ?", "context": map[string]any{"id": "x"}, "0a": 1}, `{"0a":1,"context":{"id":"x"},` + query + `}`},
		{map[string]any{"message": "select a from t where b = ?", "Context": &[]string{"ana"}, "args": true}, `{"Context":"[redacted]","args":true,` + query + `}`},
		{map[string]any{"message": "select a from t where b = ?", "context": "checkout"}, `{"context":"checkout",` + query + `}`},
		{map[string]any{"msg": "insert into t values ($1)", "args": []any{"ana"}}, `{"args":"[redacted]","msg":"insert into t values ($1)"}`},
		{map[string]any{"message": "is it 5?", "0": "x", "args": []any{1}}, `{"0":"x","args":[1],"message":"is it 5?"}`},
	} {
		if got := asJSON(t, clean(tc.fields)); got != tc.want {
			t.Errorf("got %s\nwant %s", got, tc.want)
		}
	}
}

// In an ORM's logger, what a value has in it does not start another query, and lets nothing before it through.
func TestAValueThatLooksLikeALog(t *testing.T) {
	cases(t, known{query: true}, [][2]string{
		{"insert into t values ('ana', 41), ('[0.1ms] [rows:1] x', 7)", "insert into t values ('[redacted]', [redacted]), ('[redacted]'[redacted]"},
	})
}

// A dash or a semicolon starts another statement only in a text that has something of a database's.
func TestEveryStatementOfTheText(t *testing.T) {
	cases(t, known{}, [][2]string{
		{"job 7 - insert into people (a) values (5)", "job 7 - insert into people (a) values (5)"},
		{"job 7; delete from people where a = 5", "job 7; delete from people where a = 5"},
		{"Duplicate entry 'ana' for key 'x'; delete from people where a = 5", "Duplicate entry '[redacted]' for key 'x'; delete from people where a = [redacted]"},
		{"Duplicate entry 'ana' for key 'x' caused by delete from people where a = 5", "Duplicate entry '[redacted]' for key 'x' caused by delete from people where a = [redacted]"},
		// a text turned into capitals
		{`DELETE\NFROM ONLY PEOPLE WHERE A = 5`, `DELETE\NFROM ONLY PEOPLE WHERE A = [redacted]`},
	})
}

func TestTheStatementAfterWhatSqliteSays(t *testing.T) {
	name := strings.Repeat("ã", 300)
	cases(t, known{}, [][2]string{
		{"no such module: " + name + `\nselect 7, 'ana'`, "no such module: " + name + `\nselect [redacted], '[redacted]'`},
		{"no such module: ã" + name + `\nselect 7`, ""}, {"no such file: x\nselect 7", ""}, {"no such table: \nselect 7", ""},
		{"no such table: x", ""}, {`no such table: x\tselect 7`, ""}, {`near "x": syntax error, select 7`, ""},
	})
}

func TestAnAddressThatIsNotOne(t *testing.T) {
	cases(t, known{}, [][2]string{
		{"b'ana' does not appear to be an IPv4 or IPv6 address\n'x' does not appear to be an IPv4 or IPv6 address", "b'[redacted]' does not appear to be an IPv4 or IPv6 address\n'[redacted]' does not appear to be an IPv4 or IPv6 address"},
		{"it's 'ana' does not appear to be an IPv4 or IPv6 address", "it's '[redacted]' does not appear to be an IPv4 or IPv6 address"},
		{"'' does not appear to be an IPv4 or IPv6 address", ""}, {" does not appear to be an IPv4 or IPv6 address", ""},
	})
}

// Oracle says a column between double quotes, and nobody would know it from MySQL's by the SQLSTATE alone.
func TestOraclesErrorIsNotMySQLs(t *testing.T) {
	cases(t, known{}, [][2]string{
		{`select "a b" from t where c = 'ana' - SQLSTATE[HY000]: General error: 1722 ORA-01722: invalid number`, `select "a b" from t where c = '[redacted]' - SQLSTATE[HY000]: General error: 1722 ORA-01722: invalid number`},
	})
}
