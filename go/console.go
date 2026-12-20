package fita

// What the SDK tells the app: warnings on stderr, and never an error or a panic. It does not go through slog, so
// that the warning does not come back to Fita as a log.

import (
	"fmt"
	"io"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// prefix marks each line of the SDK in the app's stderr.
const prefix = "[fita]"

// warnFunc writes a warning; topic is its subject, so that the same one is not repeated.
type warnFunc = func(topic, message string)

// console writes the warnings, at most one per minute for each topic.
type console struct {
	stderr io.Writer // nil: the process's os.Stderr; the tests set another one
	// the project key, after Init: the text of an error may carry what caused it, and the key along with it
	secret atomic.Pointer[sealedKey]

	mu     sync.Mutex
	warned map[string]time.Time
}

// warn writes the warning, unless the topic already went out in the last minute.
func (c *console) warn(topic, message string) {
	now := time.Now()
	c.mu.Lock()
	if last, ok := c.warned[topic]; ok && now.Sub(last) < time.Minute {
		c.mu.Unlock()
		return
	}
	if c.warned == nil {
		c.warned = map[string]time.Time{}
	}
	c.warned[topic] = now
	c.mu.Unlock()
	c.print(message)
}

// print writes a line, without the key. A failing stderr is not the app's problem.
func (c *console) print(message string) {
	defer func() { _ = recover() }()
	if k := c.secret.Load(); k != nil {
		message = strings.ReplaceAll(message, k.reveal(), Redacted)
	}
	var out io.Writer = os.Stderr
	if c.stderr != nil {
		out = c.stderr
	}
	fmt.Fprintf(out, "%s %s\n", prefix, message)
}

// guard goes in a defer of every public call: a panic from inside the SDK becomes a warning, and the app goes on.
func (c *console) guard(name string) {
	if r := recover(); r != nil {
		c.warn("internal:"+name, fmt.Sprintf("internal error in %s, the app goes on: %v", name, r))
	}
}

// warnRefused returns the function that warns that Fita rejected a request (what: logs, errors, flags...), with what to do.
func warnRefused(warn warnFunc, what string) func(status int, code string) {
	return func(status int, code string) {
		var hint string
		switch status {
		case 401:
			hint = "the key was rejected; check FITA_KEY"
		case 403:
			hint = fmt.Sprintf("rejected (%s): the plan does not include the product, the workspace is suspended or the key is not valid for this", code)
		default:
			hint = fmt.Sprintf("rejected (%d %s)", status, code)
		}
		warn(fmt.Sprintf("refused:%s:%d", what, status), fmt.Sprintf("%s: %s. What was rejected is not sent again.", what, hint))
	}
}
