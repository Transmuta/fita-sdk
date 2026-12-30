package fita

// The redaction of any value from the app: it walks maps, lists and structs, and returns a copy that can become
// JSON. The app puts whatever it has at hand in a log, and none of it may bring the app down: the cycle, the String()
// that panics, the function.

import (
	"encoding"
	"encoding/json"
	"fmt"
	"math"
	"reflect"
	"sort"
	"strconv"
	"time"

	"fita.sh/go/internal/secrets"
)

const (
	maxDepth = 10
	maxKeys  = 200 // fields in an object
	maxItems = 100 // items in a list
)

// skip marks a value that disappears (a function, a channel): in an object, the field goes away; in a list, it becomes null.
type skip struct{}

var (
	errorType     = reflect.TypeFor[error]()
	stringerType  = reflect.TypeFor[fmt.Stringer]()
	marshalerType = reflect.TypeFor[json.Marshaler]()
	textType      = reflect.TypeFor[encoding.TextMarshaler]()
	numberType    = reflect.TypeFor[json.Number]()
)

// walker is one pass over the value.
type walker struct {
	p    *policy
	seen map[uintptr]bool // the pointers open above where the pass is
	// uncounted says, in the outer object, which fields do not count toward the cap; nil: all of them count
	uncounted func(name string) bool
	known     known // what the item, or the object it is in, says of its texts
}

func newWalker(p *policy) *walker { return &walker{p: p, seen: map[uintptr]bool{}} }

// redact returns a copy of the value that can become JSON, already without what cannot go out. It never
// panics: what cannot be read (a String that panics, a cycle, a strange type) becomes text or disappears.
func redact(value any, p *policy) any { return newWalker(p).clean(value) }

func (w *walker) text(value string) string { return w.p.textOf(value, w.known) }

func (w *walker) clean(value any) any {
	out := w.walk(value, 0)
	if _, gone := out.(skip); gone {
		return nil
	}
	return out
}

// number is the number as JSON accepts it: NaN and infinity become text.
func number(f float64) any {
	if math.IsNaN(f) || math.IsInf(f, 0) {
		return strconv.FormatFloat(f, 'g', -1, 64)
	}
	return f
}

// walk redacts a value. It goes from the most common to the rarest: the simple value, the one with nothing inside,
// the one that knows how to write itself and, last, the one that has to be walked.
func (w *walker) walk(v any, depth int) (out any) {
	defer func() {
		if recover() != nil {
			out = "[unreadable]"
		}
	}()
	if out, ok := w.plain(v); ok {
		return out
	}
	rv := reflect.ValueOf(v)
	t := rv.Type()
	if out, ok := w.scalar(rv, t); ok {
		return out
	}
	k := t.Kind()
	if (k == reflect.Pointer || k == reflect.Map || k == reflect.Slice) && rv.IsNil() {
		return nil
	}
	if depth >= maxDepth {
		return "[…]"
	}
	// the cycle: the same pointer, map or list inside itself
	if k == reflect.Pointer || k == reflect.Map || (k == reflect.Slice && rv.Len() > 0) {
		ptr := rv.Pointer()
		if w.seen[ptr] {
			return "[circular]"
		}
		w.seen[ptr] = true
		defer delete(w.seen, ptr)
	}
	switch {
	case t.Implements(errorType):
		return w.walk(w.p.plainError(v.(error)), depth)
	case t.Implements(marshalerType) || t.Implements(textType):
		return w.viaJSON(v, depth)
	case t.Implements(stringerType):
		return w.text(v.(fmt.Stringer).String())
	}
	switch k {
	case reflect.Pointer:
		return w.walk(rv.Elem().Interface(), depth)
	case reflect.Map:
		return w.object(rv, depth)
	case reflect.Slice, reflect.Array:
		if t.Elem().Kind() == reflect.Uint8 {
			return fmt.Sprintf("[%d bytes]", rv.Len())
		}
		return w.list(rv, depth)
	case reflect.Struct:
		return w.viaJSON(v, depth)
	}
	return fmt.Sprint(v) // a complex number, which JSON does not have
}

// plain redacts the language's types, which are almost everything a log carries, without reflection.
func (w *walker) plain(v any) (any, bool) {
	switch x := v.(type) {
	case nil, bool, int, int8, int16, int32, int64, uint, uint8, uint16, uint32, uint64, uintptr, json.Number:
		return x, true
	case float64:
		return number(x), true
	case float32:
		return number(float64(x)), true
	case string:
		return w.text(x), true
	case []byte:
		return fmt.Sprintf("[%d bytes]", len(x)), true
	case time.Time:
		return x.UTC().Format(time.RFC3339Nano), true
	case time.Duration:
		return x.String(), true
	}
	return nil, false
}

// scalar redacts one of the app's types over a simple type (type Status int) and what is not data. One that knows how
// to write itself (a Status with String) goes by its text, which says more than the number.
func (w *walker) scalar(rv reflect.Value, t reflect.Type) (any, bool) {
	if t.Implements(errorType) {
		return nil, false // syscall.ENOENT is a number, and its message is what tells what happened
	}
	k := t.Kind()
	switch k {
	case reflect.Func, reflect.Chan, reflect.UnsafePointer:
		return skip{}, true
	case reflect.Bool:
		return rv.Bool(), true
	case reflect.Float32, reflect.Float64:
		return number(rv.Float()), true
	}
	named := t.Implements(stringerType)
	switch {
	case k == reflect.String && !named:
		return w.text(rv.String()), true
	case rv.CanInt() && !named:
		return rv.Int(), true
	case rv.CanUint() && !named:
		return rv.Uint(), true
	}
	return nil, false
}

// viaJSON reads the value as encoding/json would write it (with the app's json tags), and redacts the result.
func (w *walker) viaJSON(v any, depth int) any {
	raw, err := json.Marshal(v)
	if err != nil {
		return "[unreadable]"
	}
	var decoded any
	if decodeNumbers(raw, &decoded) != nil {
		return "[unreadable]"
	}
	return w.walk(decoded, depth)
}

// list redacts a list, up to the item cap.
func (w *walker) list(rv reflect.Value, depth int) any {
	n := min(rv.Len(), maxItems)
	out := make([]any, 0, n)
	for i := 0; i < n; i++ {
		clean := w.walk(rv.Index(i).Interface(), depth+1)
		if _, gone := clean.(skip); gone {
			clean = nil
		}
		out = append(out, clean)
	}
	return out
}

// entry is a field of an object.
type entry struct {
	key string
	val reflect.Value
}

// object redacts a map. The keys go in order (Go's map has none), and the cap of 200 fields keeps the
// first ones.
func (w *walker) object(rv reflect.Value, depth int) any {
	entries := make([]entry, 0, rv.Len())
	iter := rv.MapRange()
	for iter.Next() {
		entries = append(entries, entry{keyText(iter.Key()), iter.Value()})
	}
	sort.Slice(entries, func(i, j int) bool { return entries[i].key < entries[j].key })
	outside := w.known
	defer func() { w.known = outside }()
	mysql := outside.mysql || isMySQLError(entries)
	isQuery := outside.query || hasQuery(entries)
	isGORM, command := isGORM(entries), commandOf(entries)
	areListed := depth == 0 && waitsForParameters(entries)
	out := make(map[string]any, min(len(entries), maxKeys))
	counted := 0
	for _, e := range entries {
		if w.uncounted == nil || depth > 0 || !w.uncounted(e.key) {
			if counted++; counted > maxKeys {
				continue
			}
		}
		// the field name is the app's text as much as the value; the one from before decides whether it hides
		name := w.p.text(e.key)
		if (w.p.IsSecretName(e.key, secrets.Other) && w.p.IsSecretName(e.key, kindOf(e.val))) || isConsidered(e.key) ||
			((((isQuery || areListed) && isBind(e.key)) || (areListed && isListed(e))) && !saysNothing(e.val)) {
			out[name] = Redacted
			continue
		}
		value := e.val.Interface()
		if command != "" && isDocumentField(e.key) && !saysNothing(e.val) {
			out[name] = w.p.documentField(value, command)
			continue
		}
		if piece, ok := value.(string); ok && isQuery && e.key == "where" {
			// a database's sentence in it is read before the statement takes the number that tells which database it is
			value = w.p.around(piece, func(s string) string { return hideStatement(hideDriverText(s, known{mysql: mysql})) })
		}
		// only the query's own fields are read as one, and in an ORM's logger the message too
		w.known = known{mysql: mysql, query: outside.query || (isQuery && isQueryField(e.key)), gorm: isQuery && isGORM && e.key == "sql"}
		clean := w.walk(value, depth+1)
		if _, gone := clean.(skip); !gone {
			out[name] = clean
		}
	}
	return out
}

// isConsidered says whether the field is one with a value, in what MongoDB says of a document that does not pass the
// collection's validation.
func isConsidered(name string) bool {
	return name == "failingDocumentId" || name == "consideredValue" || name == "consideredValues"
}

// saysNothing says whether a query's parameters have no value in them: nil, true or false, and an empty list.
func saysNothing(v reflect.Value) bool {
	for (v.Kind() == reflect.Interface || v.Kind() == reflect.Pointer) && !v.IsNil() {
		v = v.Elem()
	}
	switch v.Kind() {
	case reflect.Slice, reflect.Array:
		return v.Len() == 0
	case reflect.Interface, reflect.Pointer, reflect.Map:
		return v.IsNil()
	case reflect.Invalid, reflect.Bool:
		return true
	}
	return false
}

// keyText is the field name: the key of a map can be of any type.
func keyText(k reflect.Value) (s string) {
	defer func() {
		if recover() != nil {
			s = "?"
		}
	}()
	if k.Kind() == reflect.Interface {
		k = k.Elem()
	}
	if k.Kind() == reflect.String {
		return k.String()
	}
	return fmt.Sprint(k.Interface())
}

// kindOf is what the value is for the redaction: a count and a bool may stay under a secret's name. One that writes
// itself (time.Duration, a Status with String) goes as text, and is not a number.
func kindOf(v reflect.Value) secrets.Kind {
	for (v.Kind() == reflect.Interface || v.Kind() == reflect.Pointer) && !v.IsNil() {
		v = v.Elem()
	}
	if !v.IsValid() {
		return secrets.Other
	}
	t := v.Type()
	switch {
	case t == numberType:
		return secrets.Number
	case v.Kind() == reflect.Bool:
		return secrets.Bool
	case t.Implements(stringerType) || t.Implements(errorType) || t.Implements(textType) || t.Implements(marshalerType):
		return secrets.Other
	case v.CanInt() || v.CanUint() || v.CanFloat():
		return secrets.Number
	}
	return secrets.Other
}
