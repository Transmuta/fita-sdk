package fita

// The stack of an error. A Go error does not keep its own: it is the stack of whoever called CaptureError (or of where
// the panic happened), read by runtime.Callers. No variable values and no source code: only the file, the line, the
// function and the package.

import (
	"runtime"
	"runtime/debug"
	"strings"
)

const (
	maxFrames = 50
	ownPrefix = "fita.sh/go"
)

// appModule is the app's module, to tell its code from the libraries'.
var appModule = func() string {
	if info, ok := debug.ReadBuildInfo(); ok {
		return info.Main.Path
	}
	return ""
}()

// splitFunction splits "github.com/x/y.(*T).F" into package ("github.com/x/y") and function ("(*T).F").
func splitFunction(name string) (string, string) {
	slash := strings.LastIndex(name, "/")
	dot := strings.Index(name[slash+1:], ".")
	if dot < 0 {
		return "", name
	}
	at := slash + 1 + dot
	return name[:at], name[at+1:]
}

// inApp says whether the package belongs to the app: its module or, when the binary does not tell it, whatever is not
// from the standard library or from the SDK.
func inApp(pkg string) bool {
	if pkg == "main" {
		return true
	}
	if within(pkg, ownPrefix) {
		return false
	}
	// the standard library has no dot in the first part (net/http, runtime)
	if first, _, _ := strings.Cut(pkg, "/"); !strings.Contains(first, ".") {
		return false
	}
	if appModule == "" || appModule == ownPrefix {
		return true
	}
	return within(pkg, appModule)
}

// within says whether pkg is the module or one of its packages.
func within(pkg, module string) bool {
	return pkg == module || strings.HasPrefix(pkg, module+"/")
}

// callers reads the current frames, from newest to oldest.
func callers() []runtime.Frame {
	pcs := make([]uintptr, 128)
	n := runtime.Callers(2, pcs)
	iter := runtime.CallersFrames(pcs[:n])
	var out []runtime.Frame
	for {
		f, more := iter.Next()
		out = append(out, f)
		if !more {
			return out
		}
	}
}

// afterPanic removes from the top of the stack what came after the panic (the defers, the SDK itself) and the frames
// the runtime raises it with.
func afterPanic(frames []runtime.Frame) []runtime.Frame {
	start := 0
	for i, f := range frames {
		if f.Function == "runtime.gopanic" {
			start = i + 1
		}
	}
	for start < len(frames) && strings.HasPrefix(frames[start].Function, "runtime.") {
		start++
	}
	return frames[start:]
}

// withoutOwn removes the SDK's own frames from the top of the stack. Its tests play the role of the app.
func withoutOwn(frames []runtime.Frame) []runtime.Frame {
	for i, f := range frames {
		pkg, _ := splitFunction(f.Function)
		own := within(pkg, ownPrefix) && !strings.HasSuffix(f.File, "_test.go")
		if !own && pkg != "" {
			return frames[i:]
		}
	}
	return nil
}

// stackFrames reads the caller's stack, from the oldest frame to the newest, with at most the 50 closest
// to the error. It leaves out the SDK's own frames at the top; in a panic, it starts from where the panic
// happened (fromPanic).
func stackFrames(fromPanic bool) []map[string]any {
	raw := callers()
	if fromPanic {
		raw = afterPanic(raw)
	}
	raw = withoutOwn(raw)
	if len(raw) > maxFrames {
		raw = raw[:maxFrames]
	}
	out := make([]map[string]any, 0, len(raw))
	for i := len(raw) - 1; i >= 0; i-- {
		f := raw[i]
		if f.Function == "runtime.goexit" {
			continue
		}
		pkg, fn := splitFunction(f.Function)
		entry := map[string]any{
			"filename": f.File,
			"abs_path": f.File,
			"function": fn,
			"lineno":   f.Line,
			"in_app":   inApp(pkg),
		}
		if pkg != "" {
			entry["module"] = pkg
		}
		out = append(out, entry)
	}
	return out
}
