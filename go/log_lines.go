package fita

// A log line the app wrote as JSON (contract/log-lines.json): the object becomes a log with its own message, level and
// fields, instead of a text with nothing to filter. It comes from the log package through slog.

import (
	"encoding/json"
	"math"
	"strings"
)

// lines over this stay as text, unread: the parsing is paid in the app's process
const maxLineBytes = 65536

// levelOfName is Fita's level for each logger's level name.
var levelOfName = map[string]string{
	"debug": "debug", "dbug": "debug", "trace": "debug", "verbose": "debug", "silly": "debug",
	"fine": "debug", "finer": "debug", "finest": "debug",
	"info": "info", "information": "info", "informational": "info", "notice": "info", "http": "info",
	"log": "info", "config": "info",
	"warn": "warn", "warning": "warn",
	"error": "error", "eror": "error", "err": "error", "severe": "error", "fatal": "error", "panic": "error",
	"dpanic": "error", "crit": "error", "critical": "error", "alert": "error", "emerg": "error", "emergency": "error",
}

// The names loggers give the message, the level and the time, in the order they are looked for. The log already has
// them by other means, and they do not become fields.
var (
	messageNames = []string{"message", "msg", "@m", "short_message"}
	levelNames   = []string{"level", "severity", "lvl", "levelname", "loglevel", "@l", "log.level"}
	timeNames    = []string{"timestamp", "time", "ts", "@t", "@timestamp"}
)

type logLine struct {
	message, level string
	fields         map[string]any
}

// readLogLine is the log in a JSON line; ok is false when the line is not one, and stays as text. level is the one the
// line came with.
func readLogLine(line, level string) (out logLine, ok bool) {
	text := strings.TrimSpace(line)
	if len(text) > maxLineBytes || !strings.HasPrefix(text, "{") || !strings.HasSuffix(text, "}") || !json.Valid([]byte(text)) {
		return logLine{}, false
	}
	var record map[string]any
	if decodeNumbers([]byte(text), &record) != nil {
		return logLine{}, false
	}
	out = logLine{message: text, level: level, fields: record}
	for _, name := range messageNames {
		if m, _ := record[name].(string); m != "" {
			out.message = m
			break
		}
	}
	for _, name := range levelNames {
		if l := lineLevel(record[name]); l != "" {
			out.level = l
			break
		}
	}
	for _, names := range [][]string{messageNames, levelNames, timeNames} {
		for _, name := range names {
			delete(record, name)
		}
	}
	return out, true
}

// lineLevel is Fita's level for a logger's, by name or by pino's number; "" when it is not one.
func lineLevel(raw any) string {
	switch v := raw.(type) {
	case string:
		return levelOfName[strings.ToLower(v)]
	case json.Number:
		n, err := v.Float64()
		switch {
		case err != nil || math.IsNaN(n):
			return ""
		case n >= 50:
			return "error"
		case n >= 40:
			return "warn"
		case n >= 30:
			return "info"
		}
		return "debug"
	}
	return ""
}
