package fita

// What MongoDB's own drivers log of each command, with their log at debug (contract/command_log.json): the whole of it
// in command, and what came back in reply, each a document in JSON. The command and the names of the fields stay, as in
// a span's query, and each value becomes ?. The driver cuts a long one, and nothing there says where a value ends: a
// document that is not whole goes whole.
//
// The names come from MongoDB's specification, which every driver follows. An app also has a command of its own: what
// says that it is this log is commandName beside a requestId that is a number.

import (
	"encoding/json"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"unicode/utf16"
	"unicode/utf8"

	"fita.sh/go/internal/querytext"
	"fita.sh/go/internal/secrets"
)

// hideDocument is the document without its values; ok is false for one that is not whole.
func hideDocument(document, command string) (hidden string, ok bool) {
	if !json.Valid([]byte(document)) {
		return "", false
	}
	return querytext.HideDocument(document, command)
}

// ----- as fields -----

// commandOf is the name of the command in the fields of the log, or "" when it is another log.
func commandOf(entries []entry) string {
	command, isNumbered := "", false
	for _, e := range entries {
		switch strings.ToLower(e.key) {
		case "commandname":
			command, _ = e.value().(string)
		case "requestid":
			isNumbered = isWholeNumber(e)
		}
	}
	if !isNumbered {
		return ""
	}
	return command
}

func isWholeNumber(e entry) bool {
	text, isText := e.value().(string)
	if !isText {
		if kindOf(e.val) != secrets.Number {
			return false
		}
		text = keyText(e.val)
	}
	digits := strings.TrimPrefix(text, "-")
	return digits != "" && runOf(digits, 0, isDigit) == len(digits)
}

// isDocumentField says whether the field is one with a document. .NET writes it with a capital.
func isDocumentField(name string) bool {
	return strings.EqualFold(name, "command") || strings.EqualFold(name, "reply")
}

// documentField is what goes out of that field. The event the app listens to has the document as an object, which goes
// whole.
func (p *policy) documentField(value any, command string) string {
	document, _ := value.(string)
	hidden, ok := hideDocument(document, command)
	if !ok {
		return Redacted
	}
	return p.text(hidden) // a name in it may be a document's number, or one the app hides
}

// ----- as a text -----

// between is what is between a name and its value: command: '{, command{, and \\\"command\\\":\\\"{, some levels down.
const between = `[ :=>"'\x60\\\]]`

// What comes right before a document.
const (
	// command: '{…, "reply":"{\"…, command{…, and Command reply: {…
	fieldLead = `(?:command|reply)` + between + `{0,40}`
	// .NET, the values alone: … Command started insert shop {…, and with how long it took
	dotnetLead = `Command (?:started|succeeded) [^\s{]{1,300} [^\s{]{1,300} (?:[\d.,E+-]{1,30} )?\\{0,20}["']?`
	// Ruby: localhost:27017 req:7 conn:1:1 sconn:9 | shop.insert | STARTED | {"insert"=>…
	rubyLead = ` \| STARTED \| `
)

// lazy compiles the expression only when a log of a command comes: together they would weigh on every app that starts.
func lazy(expression string) func() *regexp.Regexp {
	return sync.OnceValue(func() *regexp.Regexp { return regexp.MustCompile(expression) })
}

var (
	// a number, and not an id that starts with one
	numberedRequest = lazy(`(?i)requestid(?:` + between + `{1,40}-?\d{1,20}(?:[^\w-]|$)|-?\d)`)
	// the spec's sentence, which is Java's: Command "insert" started on … The request ID is 7 and … Command: {…
	requestSentence = lazy(`The request ?ID is -?\d`)
	dotnetLog       = lazy(dotnetLead)
	rubyLog         = lazy(`\breq:\d{1,20} [^|\n]{0,300}\|[^|\n]{0,300}` + rubyLead)
	// Elixir's driver has a log of its own: CMD insert "people" [documents: […]] db=0.4ms
	elixirLog = lazy(`^CMD [A-Za-z]{1,40} (?:\\{0,20}"[^"\n]{0,300}"|-|\d{1,20}) \[`)
	elixirEnd = lazy(`^ db=\d[\d.e+-]*ms`)
	inColor   = lazy(`\[\d{1,3}m$`)
	bars      = lazy(`\\*["'\x60]$`)
)

// documentLeads are the leads the text has, by the signs of each.
var documentLeads = [8]func() *regexp.Regexp{
	1: documentLead(fieldLead),
	2: documentLead(dotnetLead),
	3: documentLead(fieldLead, dotnetLead),
	4: documentLead(rubyLead),
	5: documentLead(fieldLead, rubyLead),
	6: documentLead(dotnetLead, rubyLead),
	7: documentLead(fieldLead, dotnetLead, rubyLead),
}

func documentLead(leads ...string) func() *regexp.Regexp {
	return lazy(`(?i)(?:` + strings.Join(leads, "|") + `)\{`)
}

// hasAnyCase says whether the text has one of the words, in any case.
func hasAnyCase(s string, words ...string) bool {
	for at := range len(s) {
		for _, word := range words {
			if s[at]|0x20 == word[0] {
				if _, ok := wordAt(s, at, word); ok {
					return true
				}
			}
		}
	}
	return false
}

// commandEdits is the documents of the command in the text, without their values.
func commandEdits(s string) []edit {
	if strings.IndexByte(s, '{') < 0 || !hasAnyCase(s, "command", "started") {
		return nil
	}
	which := 0
	if (hasAnyCase(s, "commandname") && numberedRequest().MatchString(s)) ||
		(strings.Contains(s, "The request") && requestSentence().MatchString(s)) {
		which |= 1
	}
	if strings.Contains(s, "Command s") && dotnetLog().MatchString(s) {
		which |= 2
	}
	if strings.Contains(s, " | STARTED | ") && rubyLog().MatchString(s) {
		which |= 4
	}
	if which == 0 {
		return nil
	}
	return documentEdits(s, documentLeads[which]())
}

// documentEdits hides the values of each document. After one that is not whole, everything goes: where the values end,
// nobody knows.
func documentEdits(s string, lead *regexp.Regexp) (edits []edit) {
	for done := 0; ; {
		found := lead.FindStringIndex(s[done:])
		if found == nil {
			return edits
		}
		from := done + found[1] - 1
		mark := bars().FindString(s[done+found[0] : from])
		to := 0
		if mark != "" {
			to = secrets.ClosingQuote(s, from, mark) - len(mark)
		} else {
			to = documentEnd(s, from)
		}
		hidden, ok := "", false
		if to > from {
			hidden, ok = hideEscaped(s[from:to], mark)
		}
		if !ok {
			return append(edits, edit{from: from - len(mark), to: len(s), instead: Redacted})
		}
		edits = append(edits, edit{from: from, to: to, instead: hidden, isWhole: true})
		done = to
	}
}

// documentEnd is where the document that opens there, with no quotes around it, ends, or the end of the text.
func documentEnd(s string, at int) int {
	if isEscaped(s[at:min(len(s), at+20)]) {
		return secrets.ClosingBracket(s, at)
	}
	depth, isText := 0, false
	for i := at; i < len(s); i++ {
		switch c := s[i]; {
		case c == '"':
			isText = !isText
		case isText:
			if c == '\\' {
				i++
			}
		case c == '{':
			depth++
		case c == '}':
			if depth--; depth == 0 {
				return i + 1
			}
		}
	}
	return len(s)
}

// isEscaped is for {\"insert\"…: whatever is around the document, its own quotes have backslashes.
func isEscaped(document string) bool {
	return strings.HasPrefix(strings.TrimLeftFunc(document[1:], querytext.IsSpace), `\`)
}

// maxLevels is how many texts there may be one inside the other: a line of JSON in a field of another.
const maxLevels = 4

// hideEscaped is for the document as it is in a text inside another, with the backslashes of each: it goes out the same
// way.
func hideEscaped(written, mark string) (string, bool) {
	quote := byte('"')
	if !isEscaped(written) {
		quote = 0
		if mark != "" {
			quote = mark[len(mark)-1]
		}
	}
	s := written
	for level := range maxLevels + 1 {
		if hidden, ok := hideDocument(s, ""); ok {
			for range level {
				hidden = escape(hidden, quote)
			}
			return hidden, true
		}
		if strings.IndexByte(s, '\\') < 0 {
			break
		}
		s = unescape(s)
	}
	return "", false
}

func escape(s string, quote byte) string {
	var b strings.Builder
	for i := range len(s) {
		if s[i] == '\\' || s[i] == quote {
			b.WriteByte('\\')
		}
		b.WriteByte(s[i])
	}
	return b.String()
}

// unescape takes one level of backslashes out of the text.
func unescape(s string) string {
	b := make([]byte, 0, len(s))
	for i := 0; i < len(s); i++ {
		if s[i] != '\\' || i+1 == len(s) {
			b = append(b, s[i])
			continue
		}
		i++
		switch c := s[i]; c {
		case 'u', 'x':
			size := 4
			if c == 'x' {
				size = 2
			}
			code, ok := hexAt(s, i+1, size)
			if !ok {
				b = append(b, c)
				continue
			}
			i += size
			if utf16.IsSurrogate(code) && strings.HasPrefix(s[i+1:], `\u`) {
				if low, ok := hexAt(s, i+3, size); ok && utf16.DecodeRune(code, low) != utf8.RuneError {
					code = utf16.DecodeRune(code, low)
					i += 6
				}
			}
			b = utf8.AppendRune(b, code)
		case 'n':
			b = append(b, '\n')
		case 'r':
			b = append(b, '\r')
		case 't':
			b = append(b, '\t')
		case 'b':
			b = append(b, '\b')
		case 'f':
			b = append(b, '\f')
		default:
			b = append(b, c)
		}
	}
	return string(b)
}

func hexAt(s string, at, size int) (rune, bool) {
	if at+size > len(s) {
		return 0, false
	}
	code, err := strconv.ParseUint(s[at:at+size], 16, 32)
	return rune(code), err == nil
}

// elixirEdits is the arguments of the command that Elixir's driver logs.
func elixirEdits(s string) []edit {
	for from := 0; ; {
		size := strings.Index(s[from:], "CMD ")
		if size < 0 {
			return nil
		}
		at := from + size
		from = at + 1
		if at > 0 && s[at-1] != '"' && s[at-1] != '\'' && spaceBefore(s, at) == 0 && !inColor().MatchString(s[max(0, at-5):at]) {
			continue
		}
		log := elixirLog().FindString(s[at:])
		if log == "" {
			continue
		}
		start := at + len(log) - 1
		// what comes last: a value may have one too
		for end := len(s); ; {
			i := strings.LastIndex(s[start:end], " db=")
			if i < 0 {
				return []edit{{from: start, to: len(s), instead: Redacted}}
			}
			end = start + i
			if elixirEnd().MatchString(s[end:]) {
				return []edit{{from: start, to: end, instead: Redacted}}
			}
		}
	}
}
