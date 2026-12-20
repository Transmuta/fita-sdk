package fita

// The JSON and the time as Fita reads them, the same in everything that goes out.

import (
	"bytes"
	"encoding/json"
	"time"
)

// dumps is compact JSON, like JSON.stringify: no spaces, accents and emoji in UTF-8, without escaping
// <, > and &.
func dumps(v any) ([]byte, error) {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(v); err != nil {
		return nil, err
	}
	return bytes.TrimRight(buf.Bytes(), "\n"), nil
}

// decodeNumbers reads JSON with each number as it came (json.Number): float64 would lose the digits of a long id,
// and the flags compare by the text of the number.
func decodeNumbers(raw []byte, into any) error {
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.UseNumber()
	return dec.Decode(into)
}

// nowISO is the time in UTC, with milliseconds, like JS's toISOString.
func nowISO(t time.Time) string {
	return t.UTC().Format("2006-01-02T15:04:05.000Z")
}
