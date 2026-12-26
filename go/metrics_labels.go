package fita

// The labels: how each one goes out (redacted, as text, cut), the identity of the series they form and the shortcut
// that avoids redacting a repeated call again.

import (
	"encoding/binary"
	"fmt"
	"math"
	"reflect"
	"slices"
	"strconv"
	"strings"
)

// A call with more labels than this, or with a key larger than this, does not become a shortcut.
const (
	shortcutLabels = 24
	shortcutBytes  = 1024
)

// metricLabel is a label as it goes out.
type metricLabel struct{ name, value string }

// cleanLabels are the labels as they go out: hidden by the redaction, as text, cut, up to the cap, and sorted by
// name.
func (a *aggregator) cleanLabels(labels Labels) []metricLabel {
	out := make([]metricLabel, 0, len(labels))
	for name, value := range labels {
		if name == "" || !isLabelValue(value) {
			continue
		}
		text := Redacted
		if !a.policy.isSecretName(name, kindOf(reflect.ValueOf(value))) {
			// the number becomes text before the redaction: a CPF as a number disappears like a written one
			text = a.policy.text(labelText(redact(value, a.policy)))
		}
		name = a.policy.text(name)
		out = append(out, metricLabel{truncate(name, a.limits.labelNameLength), truncate(text, a.limits.labelValueLength)})
	}
	slices.SortFunc(out, func(x, y metricLabel) int {
		if c := strings.Compare(x.name, y.name); c != 0 {
			return c
		}
		return strings.Compare(x.value, y.value)
	})
	// two names that became equal after the cut are a single label
	out = slices.CompactFunc(out, func(x, y metricLabel) bool { return x.name == y.name })
	if len(out) > a.limits.labels {
		out = out[:a.limits.labels]
	}
	return slices.Clip(out)
}

// isLabelValue says whether the value is a text, a number or a bool (or one of the app's types over them, like
// type Gateway string). nil, a list, a map and a struct are not labels, not even hidden ones.
func isLabelValue(v any) bool {
	if v == nil {
		return false
	}
	switch k := reflect.TypeOf(v).Kind(); k {
	case reflect.String, reflect.Bool:
		return true
	default:
		return k >= reflect.Int && k <= reflect.Float64
	}
}

// labelText is the text of a value: a number without an exponent, as a person would write it.
func labelText(v any) string {
	switch x := v.(type) {
	case string:
		return x
	case float64:
		return strconv.FormatFloat(x, 'f', -1, 64)
	}
	return fmt.Sprint(v)
}

// seriesKey is the identity of a series: the name and the labels, each piece with its size in front, so that two
// different pieces never give the same key.
func seriesKey(name string, labels []metricLabel) string {
	key := appendPiece(nil, name)
	for _, l := range labels {
		key = appendPiece(appendPiece(key, l.name), l.value)
	}
	return string(key)
}

// appendPiece puts a piece in the key with its size in front.
func appendPiece(key []byte, piece string) []byte {
	return append(binary.AppendUvarint(key, uint64(len(piece))), piece...)
}

// shortcutOf is the key of the call as it came, to avoid redacting a repeated one again. false when it cannot
// be built without calling the app's code (a type of its own) or when it is too large.
func shortcutOf(key []byte, name string, labels Labels) ([]byte, bool) {
	if len(labels) > shortcutLabels || len(name) > shortcutBytes {
		return nil, false
	}
	key = appendPiece(key, name)
	if len(labels) == 0 {
		return key, true
	}
	var names [shortcutLabels]string
	n := 0
	for label := range labels {
		i := n
		for ; i > 0 && names[i-1] > label; i-- {
			names[i] = names[i-1]
		}
		names[i] = label
		n++
	}
	for _, label := range names[:n] {
		key = appendPiece(key, label)
		switch v := labels[label].(type) {
		case string:
			if len(v) > shortcutBytes {
				return nil, false
			}
			key = appendPiece(append(key, 's'), v)
		case bool:
			key = strconv.AppendBool(append(key, 'b'), v)
		case int:
			key = append(strconv.AppendInt(append(key, 'i'), int64(v), 10), ';')
		case int64:
			key = append(strconv.AppendInt(append(key, 'i'), v, 10), ';')
		case int32:
			key = append(strconv.AppendInt(append(key, 'i'), int64(v), 10), ';')
		case float64:
			key = binary.LittleEndian.AppendUint64(append(key, 'f'), math.Float64bits(v))
		default:
			return nil, false
		}
		if len(key) > shortcutBytes {
			return nil, false
		}
	}
	return key, true
}

// requestKey is a request once it became labels: the known method, the route template and the status (0: the
// caller gave up before the response).
type requestKey struct {
	method, route string
	status        int
}

// requestKeyOf puts the method in OpenTelemetry's form: upper case, and an unknown one becomes _OTHER (the method
// comes from the caller, and each made-up one would be a series).
func requestKeyOf(method, route string, status int) requestKey {
	switch m := strings.ToUpper(method); m {
	case "GET", "HEAD", "POST", "PUT", "DELETE", "CONNECT", "OPTIONS", "TRACE", "PATCH":
		method = m
	default:
		method = "_OTHER"
	}
	return requestKey{method: method, route: route, status: status}
}

// requestLabels are the labels of http.server.request.duration: the route is the template; without it, the
// address is not sent.
func requestLabels(k requestKey) Labels {
	out := Labels{"http.request.method": k.method}
	if k.route != "" {
		out["http.route"] = k.route
	}
	if k.status > 0 {
		out["http.response.status_code"] = strconv.Itoa(k.status)
	}
	return out
}
