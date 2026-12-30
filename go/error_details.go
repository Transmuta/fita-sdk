package fita

// What an error says besides its type and message (contract/error_details.json): the code and the names that the system
// and the database drivers put on it (ECONNREFUSED; 23505 and the constraint that was broken).
//
// A closed list, and never everything on the error: a driver also puts the row's values there (pgx's Detail), and an
// HTTP client, the whole request with its headers. The drivers are read by the names of their fields, without importing
// any of them: pgx's PgError, lib/pq's Error, go-sql-driver's MySQLError.

import (
	"math"
	"net"
	"os"
	"reflect"
	"syscall"
)

const (
	maxDetailText   = 200
	maxDetailErrors = 10
)

// detailFields are the names each detail goes by in the drivers, in the order they are looked for.
var detailFields = []struct {
	name   string
	fields []string
}{
	{"code", []string{"Code"}},
	{"errno", []string{"Errno", "Number"}},
	{"status", []string{"Status", "HTTPStatusCode"}},
	{"statusCode", []string{"StatusCode"}},
	{"severity", []string{"Severity"}},
	{"sqlState", []string{"SQLState"}},
	{"schema", []string{"SchemaName", "Schema"}},
	{"table", []string{"TableName", "Table"}},
	{"column", []string{"ColumnName", "Column"}},
	{"constraint", []string{"ConstraintName", "Constraint"}},
}

// errnoNames are the system's errors an app meets, by the name every language gives them.
var errnoNames = map[syscall.Errno]string{
	syscall.ECONNREFUSED: "ECONNREFUSED", syscall.ECONNRESET: "ECONNRESET", syscall.ECONNABORTED: "ECONNABORTED",
	syscall.ETIMEDOUT: "ETIMEDOUT", syscall.EPIPE: "EPIPE", syscall.EHOSTUNREACH: "EHOSTUNREACH",
	syscall.ENETUNREACH: "ENETUNREACH", syscall.EADDRINUSE: "EADDRINUSE", syscall.EADDRNOTAVAIL: "EADDRNOTAVAIL",
	syscall.ENOENT: "ENOENT", syscall.EACCES: "EACCES", syscall.EPERM: "EPERM", syscall.EEXIST: "EEXIST",
	syscall.ENOSPC: "ENOSPC", syscall.EMFILE: "EMFILE",
}

// ownDetails are the details on this error alone.
func ownDetails(err error) (out map[string]any) {
	out = map[string]any{}
	defer func() { _ = recover() }()
	set := func(name string, value any) {
		if v, ok := detailValue(value); ok && out[name] == nil {
			out[name] = v
		}
	}
	switch e := err.(type) {
	case syscall.Errno:
		set("errno", uint64(e))
		set("code", errnoNames[e])
		return out
	case *os.SyscallError:
		set("syscall", e.Syscall)
		return out
	case *net.DNSError:
		set("hostname", e.Name)
		return out
	case *net.OpError:
		if addr, ok := e.Addr.(*net.TCPAddr); ok && addr != nil {
			set("address", addr.IP.String())
			set("port", addr.Port)
		}
		return out
	}
	v := reflect.ValueOf(err)
	for v.Kind() == reflect.Pointer && !v.IsNil() {
		v = v.Elem()
	}
	if v.Kind() == reflect.Struct {
		for _, d := range detailFields {
			for _, field := range d.fields {
				// FieldByName goes into the embedded structs, and a nil one there panics
				if f, ok := v.Type().FieldByName(field); ok && f.IsExported() && len(f.Index) == 1 {
					set(d.name, v.FieldByIndex(f.Index).Interface())
				}
			}
		}
	}
	if m, ok := err.(interface{ ErrorCode() string }); ok { // the AWS SDK's
		set("code", m.ErrorCode())
	}
	if m, ok := err.(interface{ StatusCode() int }); ok {
		set("statusCode", m.StatusCode())
	}
	if m, ok := err.(interface{ HTTPStatusCode() int }); ok {
		set("statusCode", m.HTTPStatusCode())
	}
	if m, ok := err.(interface{ SQLState() string }); ok {
		// Postgres's drivers have it as the code; it only goes apart when the code is something else
		if state := m.SQLState(); out["code"] == nil {
			set("code", state)
		} else if out["code"] != state {
			set("sqlState", state)
		}
	}
	return out
}

// detailValue is a text or a number; anything else is not a detail, and neither is a zero, which in a struct is the
// field nobody filled.
func detailValue(value any) (any, bool) {
	v := reflect.ValueOf(value)
	switch {
	case !v.IsValid():
		return nil, false
	case v.Kind() == reflect.String:
		return truncate(v.String(), maxDetailText), v.Len() > 0
	case v.Kind() == reflect.Array && v.Type().Elem().Kind() == reflect.Uint8:
		// the SQL state of the MySQL driver is five bytes
		text := make([]byte, v.Len())
		reflect.Copy(reflect.ValueOf(text), v)
		return string(text), !v.IsZero()
	case v.CanInt():
		return v.Int(), v.Int() != 0
	case v.CanUint():
		return v.Uint(), v.Uint() != 0
	case v.CanFloat():
		f := v.Float()
		return f, f != 0 && !math.IsNaN(f) && !math.IsInf(f, 0)
	}
	return nil, false
}

// errorDetails are the details of the error and of what caused it, by name: the closest to the error the app saw wins.
func errorDetails(err error) map[string]any {
	out := map[string]any{}
	seen := map[any]bool{}
	waiting := []error{err}
	for count := 0; len(waiting) > 0 && count < maxDetailErrors; {
		current := waiting[0]
		waiting = waiting[1:]
		if current == nil || markSeen(seen, current) {
			continue
		}
		count++
		for name, value := range ownDetails(current) {
			if _, has := out[name]; !has {
				out[name] = value
			}
		}
		inside, cause := unwrapped(current)
		waiting = append(append(waiting, inside...), cause)
	}
	return out
}

// plainError is an error as a log's field: what it is, its details, what caused it and the errors inside.
func (p *policy) plainError(err error) map[string]any {
	out := ownDetails(err)
	out["name"], out["message"] = typeName(err), p.exceptionText(err)
	inside, cause := unwrapped(err)
	if cause != nil {
		out["cause"] = cause
	}
	if inside = withoutNil(inside); len(inside) > 0 {
		out["errors"] = inside[:min(len(inside), maxDetailErrors)]
	}
	return out
}

func withoutNil(list []error) []error {
	var out []error
	for _, e := range list {
		if e != nil {
			out = append(out, e)
		}
	}
	return out
}
