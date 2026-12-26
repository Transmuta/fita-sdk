package fita

// The row's values that Postgres puts beside its message ("Key (email)=(ana@example.com) already exists."). The message of
// pgx and of lib/pq does not bring them, but the app can: lib/pq's ErrorWithDetail, or a fmt.Errorf with err.Detail.

import (
	"reflect"
	"regexp"
	"strings"
)

// postgresRest is what comes after the message in the text Postgres's own tools write: the row's values, and a piece of
// the query with the values written in it.
var postgresRest = regexp.MustCompile(`(?s)\r?\n(?:DETAIL:  |CONTEXT: |LINE \d+: |STATEMENT:  ).*`)

// postgresRow is the same detail in the middle of a line, up to its last parenthesis: a value can have one inside.
var postgresRow = regexp.MustCompile(`(Key \([^()\n]*\)=|Failing row contains )\(.*\)`)

// withoutRows is the text of an error without what Postgres adds to it.
func withoutRows(text string) string {
	if strings.Contains(text, "\n") {
		text = postgresRest.ReplaceAllLiteralString(text, "")
	}
	if strings.Contains(text, ")=(") || strings.Contains(text, "Failing row contains (") {
		text = postgresRow.ReplaceAllString(text, "${1}("+Redacted+")")
	}
	return text
}

// withoutDetails takes out of the text what a driver's error in the chain keeps apart as the row's values.
func withoutDetails(text string, err error) string {
	for _, e := range causes(err) {
		for _, value := range rowValues(e) {
			text = strings.ReplaceAll(text, value, Redacted)
		}
	}
	return text
}

// rowValues are the texts with a row's values in a Postgres error: Detail and Where, in pgx and in lib/pq.
func rowValues(err error) (out []string) {
	defer func() { _ = recover() }()
	v := reflect.ValueOf(err)
	for v.Kind() == reflect.Pointer && !v.IsNil() {
		v = v.Elem()
	}
	if v.Kind() != reflect.Struct || !v.FieldByName("Code").IsValid() {
		return nil
	}
	for _, name := range []string{"Detail", "Where"} {
		if f := v.FieldByName(name); f.Kind() == reflect.String && len(f.String()) > 3 {
			out = append(out, f.String())
		}
	}
	return out
}
