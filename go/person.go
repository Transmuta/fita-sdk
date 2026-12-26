package fita

// Who the user is, as the app says it (WithUser, Identify), and the two things made of it (contract/person.json): what
// decides a flag and what Identify sends to be kept in Analytics.

import (
	"encoding/json"
	"maps"
	"reflect"
	"slices"
	"strconv"
	"strings"
)

// what an app that has nobody signed in writes by accident, fmt.Sprint(session.UserID) with a nil pointer included
var nobody = map[string]bool{"": true, "undefined": true, "null": true, "NaN": true, "<nil>": true}

// personID is the user's id, or "" for nobody: a visitor without a sign-in must not become the user "<nil>", with
// everyone else in it.
func personID(id string) string {
	if nobody[strings.TrimSpace(id)] {
		return ""
	}
	return id
}

// readTraits are the traits with only the properties a flag can compare: a text, a number or a bool.
func readTraits(t Traits) Traits {
	var properties Fields
	for name, value := range t.Properties {
		if v, ok := propertyValue(value); ok {
			if properties == nil {
				properties = Fields{}
			}
			properties[name] = v
		}
	}
	t.Properties = properties
	return t
}

// propertyValue is the value as the flags compare it, the app's types (type Plan string) included. A number has the
// type it has in the rules.
func propertyValue(value any) (any, bool) {
	v := reflect.ValueOf(value)
	for v.Kind() == reflect.Pointer && !v.IsNil() {
		v = v.Elem()
	}
	switch {
	case v.Kind() == reflect.String:
		return v.String(), true
	case v.Kind() == reflect.Bool:
		return v.Bool(), true
	case v.CanInt():
		return json.Number(strconv.FormatInt(v.Int(), 10)), true
	case v.CanUint():
		return json.Number(strconv.FormatUint(v.Uint(), 10)), true
	case v.CanFloat():
		number, err := json.Marshal(v.Float())
		return json.Number(number), err == nil // NaN and infinity are not numbers in JSON
	}
	return nil, false
}

// merge adds what the app says now to what it had said: a new property joins the ones that were there.
func (t Traits) merge(more Traits) Traits {
	t.Email, t.Company, t.Device = first(more.Email, t.Email), first(more.Company, t.Company), first(more.Device, t.Device)
	if len(more.Properties) > 0 {
		all := maps.Clone(t.Properties)
		if all == nil {
			all = Fields{}
		}
		maps.Copy(all, more.Properties)
		t.Properties = all
	}
	return t
}

// flagContext is the user as the flag evaluation reads it. device is the request's, for when the app did not say one.
func flagContext(id string, t Traits, device string) map[string]any {
	context := map[string]any{}
	if d := first(t.Device, device); d != "" {
		context["device"] = d
	}
	if id == "" {
		return context
	}
	context["id"] = id
	if t.Email != "" {
		context["email"] = t.Email
	}
	if t.Company != "" {
		context["company"] = t.Company
	}
	if len(t.Properties) > 0 {
		context["properties"] = t.Properties
	}
	return context
}

// keptTraits is what Identify sends: of the properties, only those the app chose to keep.
func keptTraits(t Traits, keep []string) map[string]any {
	out := map[string]any{}
	if t.Email != "" {
		out["email"] = t.Email
	}
	if t.Company != "" {
		out["company"] = t.Company
	}
	properties := map[string]any{}
	for name, value := range t.Properties {
		if slices.Contains(keep, name) {
			properties[name] = value
		}
	}
	if len(properties) > 0 {
		out["properties"] = properties
	}
	return out
}

// keepNames is the KeepProperties option, without the spaces around and the empty ones.
func keepNames(names []string) []string {
	var out []string
	for _, n := range names {
		if n = strings.TrimSpace(n); n != "" {
			out = append(out, n)
		}
	}
	return out
}
