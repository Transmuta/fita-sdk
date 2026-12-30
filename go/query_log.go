package fita

// The queries an ORM logs, without the values in them (contract/driver_text.json, query_logs): the query stays, and its
// parameters, written after it, go away, with the values the app wrote by hand.
//
// What says that a text is one of them is its shape: what the ORM writes before the query, or a whole statement at the
// beginning of the text or of a line. "User Load balancer (2ms)" and "args=(1, 2)" are the app's own words.

import (
	"slices"
	"strings"

	"fita.sh/go/internal/querytext"
	"fita.sh/go/internal/secrets"
)

// ahead is the next place where something starts. It only goes forward, and is not looked for again.
type ahead struct {
	at     int
	starts func(s string, at int) bool
}

func (a *ahead) next(s string, from int) int {
	if a.at < from {
		for a.at = min(from, len(s)); a.at < len(s) && !a.starts(s, a.at); a.at++ {
		}
	}
	return a.at
}

// ----- what comes after it -----

// startsCaller is where the query was called from, in the next line (↳ app/models/user.rb:12), or the stack.
func startsCaller(s string, at int) bool {
	switch {
	case s[at] == '\n':
		at++
	case s[at] == '\\' && strings.HasPrefix(s[at:], `\n`):
		at += 2
	default:
		return false
	}
	end := spacesEnd(s, at, 20)
	return strings.HasPrefix(s[end:], "↳") || (end > at && strings.HasPrefix(s[end:], "at "))
}

// startsValues is right before Sequelize's parameters.
func startsValues(s string, at int) bool {
	if s[at] != ';' || !strings.HasPrefix(s[at:], "; ") || at+2 == len(s) {
		return false
	}
	at += len("; ")
	// in a JSON, the quote has backslashes before it
	quote := runOf(s, at, func(c byte) bool { return c == '\\' })
	return strings.HasPrefix(s[quote:], `"`) || isDigit(s[at]) || strings.IndexByte("{[-", s[at]) >= 0 || len(places{at}.one(s, "null", "true", "false").whole(s)) > 0
}

const (
	djangoArgs  = "; args="
	djangoAlias = "; alias="
)

// isAlias says whether what comes after it is the database's name, which ends the line in the newer ones: in the older
// ones, it may be written in a value.
func isAlias(s string) bool {
	name := strings.TrimRightFunc(s, querytext.IsSpace)
	return name != "" && !strings.ContainsAny(name, `'"()[]{},;`) && !strings.ContainsFunc(name, querytext.IsSpace)
}

func startsArgs(s string, at int) bool {
	return s[at] == ';' && strings.HasPrefix(s[at:], djangoArgs) && opensGroup(s, at+len(djangoArgs))
}

func opensGroup(s string, i int) bool { return i < len(s) && strings.IndexByte("[({", s[i]) >= 0 }

// startsDriverError is the dash or the colon before what a driver says, and not the rest of a subtraction (a - b and).
func startsDriverError(s string, at int) bool {
	if s[at] == ':' {
		return strings.HasPrefix(s[at:], ": ") && isDatabaseError(s[at+len(": "):])
	}
	if s[at] != ' ' || !strings.HasPrefix(s[at:], dash) {
		return false
	}
	start := at + len(dash)
	if start == len(s) || !isLower(s[start]|0x20) {
		return false
	}
	end := runOf(s, start, func(c byte) bool { return isWordChar(c) || strings.IndexByte(`."$?:`, c) >= 0 })
	isJoined := func(i int) bool {
		return len(places{i}.one(s, "and", "or", "from", "as", "then", "where", "order", "group", "limit").whole(s)) > 0
	}
	for i := start + 1; i < end; i++ {
		if isJoined(i) {
			return false
		}
	}
	after := end
	for size := spaceAt(s, after); size > 0; size = spaceAt(s, after) {
		after += size
	}
	return after < len(s) && strings.IndexByte(",)=<>;+*/|-", s[after]) < 0 && !isJoined(after)
}

// engineEnd is where what SQLAlchemy writes before the parameters ends, in a log of their own, [generated in 0.00012s]
// ('ana', 41), or 0.
func engineEnd(s string, at int) int {
	if s[at] != '[' {
		return 0
	}
	i := -1
	for _, start := range []string{"generated in", "cached since", "insertmanyvalues", "no key", "caching disabled", "raw sql"} {
		if strings.HasPrefix(s[at+1:], start) {
			i = at + 1 + len(start)
		}
	}
	if strings.HasPrefix(s[at+1:], "dialect ") {
		const what = " does not support caching"
		from := at + len("[dialect ")
		name := strings.Index(s[from:min(len(s), from+400+len(what))], what)
		if name > 0 && atMost(s[from:from+name], 100) && !strings.ContainsFunc(s[from:from+name], querytext.IsSpace) {
			i = from + name + len(what)
		}
	}
	if i < 0 || i == len(s) {
		return 0
	}
	if s[i] == ' ' {
		end := runOf(s, i, func(c byte) bool { return c != ']' && c != '\n' })
		if end == i+1 || !atMost(s[i+1:end], 200) {
			return 0
		}
		i = end
	}
	if !strings.HasPrefix(s[i:], "] ") || !opensGroup(s, i+len("] ")) {
		return 0
	}
	return i + len("] ")
}

// ----- a whole statement -----

var afterInto = []string{"values", "select", "default", "overriding", "set"}

// isWhole says whether a statement is there with nothing else to say so: more of it than startsAt asks.
func isWhole(s string, at int) bool {
	p := places{at}
	switch s[at] | 0x20 {
	case 'i', 'r':
		into := p.into(s)
		into = into.or(into.gap(s).one(s, "as").gap(s).reach(s, maxAlias, aliasUnit)).maybe(s)
		columns := into.one(s, "(").reach(s, 2000, inParentheses).one(s, ")").maybe(s)
		return len(into.or(columns).one(s, afterInto...).whole(s)) > 0
	case 'u':
		table := p.updateWords(s).tables(s).alias(s)
		return slices.ContainsFunc(table, func(at int) bool { return setsColumn(s, at) }) ||
			table.gap(s).joined(s).isBefore(s, setsColumn)
	case 'd':
		after := p.deleteFrom(s).tables(s).alias(s).gap(s)
		return after.hasCondition(s) || len(after.one(s, "using").whole(s)) > 0 || len(p.doCall(s)) > 0
	case 'm':
		using := p.one(s, "merge").gap(s).one(s, "into").gap(s).tables(s).alias(s).gap(s).one(s, "using")
		on := using.gap(s).tables(s).alias(s).gap(s).one(s, "on").whole(s)
		return len(using.maybe(s).one(s, "(").maybe(s).one(s, "select", "values", "with").whole(s)) > 0 ||
			on.isBefore(s, func(s string, at int) bool { return s[at] == '=' })
	case 'w':
		return len(p.withTable(s).maybe(s).one(s, "select", "insert", "update", "delete", "values").whole(s)) > 0
	}
	return false
}

// aliasUnit is what an alias after the as of an insert has: a word, between double quotes or not.
func aliasUnit(s string, i int) int {
	if s[i] == '"' {
		return 1
	}
	return wordUnit(s, i)
}

// joined is what comes after the on, or the using, of a join that starts there.
func (p places) joined(s string) places {
	for range 3 {
		p = p.or(p.one(s, "left", "right", "full", "inner", "outer", "cross", "natural").gap(s))
	}
	return p.one(s, "join").gap(s).tables(s).alias(s).gap(s).one(s, "on", "using").whole(s)
}

// isBefore says whether it starts after up to 300 characters of the same line, and at least one. It reads no more than
// that: a text can have the same beginning thousands of times.
func (p places) isBefore(s string, starts func(s string, at int) bool) bool {
	for i, from := range p {
		last := i == len(p)-1
		for at, n := from, 0; at < len(s) && s[at] != '\n' && n < 300 && (last || at < p[i+1]); n++ {
			if at += charAt(s, at); at < len(s) && starts(s, at) {
				return true
			}
		}
	}
	return false
}

// hasCondition says whether there is a where, with a comparison near it.
func (p places) hasCondition(s string) bool {
	for _, from := range p.one(s, "where").gap(s) {
		for at, n := from, 0; at < len(s) && s[at] != '\n' && n <= 300; at, n = at+charAt(s, at), n+1 {
			if strings.IndexByte("=<>", s[at]) >= 0 {
				return true
			}
			if isWordChar(s[at]) && (at == 0 || !isWordChar(s[at-1])) && compares(s, places{at}) {
				return true
			}
		}
	}
	return false
}

func compares(s string, p places) bool {
	return len(p.one(s, "in").maybe(s).one(s, "(")) > 0 || len(p.one(s, "like", "ilike", "between").whole(s)) > 0 ||
		len(p.one(s, "is").gap(s).or(p.one(s, "is").gap(s).one(s, "not").gap(s)).one(s, "null").whole(s)) > 0
}

// readsTable says whether what starts there, from its space on, follows the columns of a select in a statement, and not
// in a sentence ("select a plan from the list").
func readsTable(s string, at int) bool {
	table := places{at}.gap(s).one(s, "from").gap(s).tables(s).alias(s)
	after := table.gap(s)
	if after.hasCondition(s) || len(table.one(s, ",").maybe(s).one(s, "(").maybe(s).one(s, "values").maybe(s).one(s, "(")) > 0 {
		return true
	}
	if len(after.joined(s)) > 0 || len(after.one(s, "order", "group").gap(s).one(s, "by").whole(s)) > 0 {
		return true
	}
	return slices.ContainsFunc(after.one(s, "limit", "offset").gap(s), func(i int) bool {
		return i < len(s) && (isDigit(s[i]) || strings.IndexByte("$?:@", s[i]) >= 0)
	})
}

func startsFrom(s string, at int) bool {
	return gapAt(s, at) > 0 && len(places{at}.gap(s).one(s, "from").gap(s)) > 0
}

// opensText says whether a statement may be whole there: at the beginning, in a line of its own, or after what a logger
// writes (DEBUG: , [db] ). With isJoined, also after what a program writes between two errors, or before one that is in
// a list, an object or brackets.
func opensText(s string, at int, isJoined bool) bool {
	signs := "\n:])>|"
	if isJoined {
		signs += ";,([\"'`"
	}
	for range 5 {
		if at == 0 || strings.IndexByte(signs, s[at-1]) >= 0 {
			return true
		}
		if isJoined && ((s[at-1] == '-' && spaceBefore(s, at-1) > 0) || endsWithFold(s[:at], "caused by")) {
			return true
		}
		if before := s[:at]; strings.HasSuffix(before, `\n`) || strings.HasSuffix(before, "*/") {
			return true
		}
		size := spaceBefore(s, at)
		if size == 0 {
			return false
		}
		at -= size
	}
	return false
}

func endsWithFold(s, end string) bool {
	return len(s) >= len(end) && strings.EqualFold(s[len(s)-len(end):], end)
}

// isRepeated says whether what comes before the statement is what a library writes in its error, which says where it
// ends.
func isRepeated(s string, at int) bool {
	before := s[:at]
	return strings.HasSuffix(before, "[SQL: ") || strings.HasSuffix(before, "### SQL: ") || strings.HasSuffix(before, "Failed query: ")
}

// wholeStatement is where the next whole statement starts, with nothing before it that says so, or the end of the text.
func wholeStatement(s string, at int, isJoined bool) int {
	from := ahead{at: -1, starts: startsFrom}
	for i := firstWord(s, at); i < len(s); i = firstWord(s, i+1) {
		if !opensText(s, i, isJoined) || isRepeated(s, i) {
			continue
		}
		if s[i]|0x20 != 's' {
			if isWhole(s, i) {
				return i
			}
		} else if at := from.next(s, i); at < len(s) && readsTable(s, at) {
			return i
		}
	}
	return len(s)
}

// ----- the log -----

// verbs are the words a query starts with, for a log that is known to be of one.
var verbs = []string{
	"select", "insert", "replace", "merge", "update", "delete", "with", "call", "do", "create", "alter", "drop", "set",
	"show", "explain", "pragma", "truncate", "values", "exec", "execute", "begin",
}

func startsVerb(s string, at int) bool {
	for size := spaceAt(s, at); size > 0; size = spaceAt(s, at) {
		at += size
	}
	return len(places{at}.one(s, verbs...).whole(s)) > 0
}

// misspelt are the words a database repeats when it does not know them, and the ORM logs: selct 'ana'.
var misspelt = []string{"select", "insert", "update", "delete"}

// isMisspelt says whether the first word is one letter away from one of them. It only says something where something else
// says that the text is a query: elect, invert and updated are words of an app.
func isMisspelt(s string, at int) bool {
	at = spacesEnd(s, at, 20)
	end := runOf(s, at, func(c byte) bool { return isLower(c | 0x20) })
	if end-at < 5 || end-at > 7 || spaceAt(s, end) == 0 {
		return false
	}
	word := strings.ToLower(s[at:end])
	return word != "elect" && word != "invert" && word != "inset" && slices.ContainsFunc(misspelt, func(other string) bool {
		return isNear(word, other) && (len(word) == len(other) || !strings.HasPrefix(word, other) || strings.IndexByte("sdr", word[len(other)]) < 0)
	})
}

// isNear says whether the word is the other with one letter missing, added or changed, or with two neighbours swapped.
func isNear(word, other string) bool {
	if word == other {
		return false
	}
	i := 0
	for i < min(len(word), len(other)) && word[i] == other[i] {
		i++
	}
	switch len(word) - len(other) {
	case -1:
		return word[i:] == other[i+1:]
	case 1:
		return word[i+1:] == other[i:]
	case 0:
		if word[i+1:] == other[i+1:] {
			return true
		}
		return i+1 < len(word) && word[i] == other[i+1] && word[i+1] == other[i] && word[i+2:] == other[i+2:]
	}
	return false
}

// found is where an ORM writes what comes before a query, or before its parameters (engine).
type found struct {
	at, end  int
	kind     lead
	isEngine bool
}

// logged is the reading of one log.
type logged struct {
	values
	k      known
	st     *statements
	seek   seeker
	caller ahead
	failed ahead
	after  ahead
	args   ahead
	lead   found
}

// hideQueryLog is the log of a query without its values. k.query is when the logger's name says that it is one.
func hideQueryLog(text string, k known, mysql *dialect, first *sequence) string {
	s := withoutColors(text)
	l := newLogged(s, k, mysql)
	if !l.hide(first.of(s)) && l.last == 0 {
		return text // with its colours
	}
	return l.done()
}

// hideQueryLeads is the same for what comes after a lead, and nothing else: neither a whole statement nor a query at the
// start of the text.
func hideQueryLeads(text string, k known, mysql *dialect) string {
	var none *sequence
	s := withoutColors(text)
	l := newLogged(s, k, mysql)
	if !l.hideLeads(0, none.of(s)) && l.last == 0 {
		return text // with its colours
	}
	return l.done()
}

// hideEachStatement hides the values of every whole statement of the text, and not only of the first one: errors come
// one inside another, and a log may have many. Each ends where the driver says something, at the start of a log, or at
// the quote it is between. isJoined says that the text has something of a database's already: only then does a dash or a
// semicolon start another one, as in an app's own "job 7 - insert …" it does not.
func hideEachStatement(s string, k known, mysql *dialect, isJoined bool) string {
	k.query = false
	l := newLogged(s, k, mysql)
	l.texts = k.gorm
	for at := wholeStatement(s, 0, isJoined); at < len(s); {
		quote := quoteAround(s, at)
		end, to := at, at
		for {
			to = min(quote, l.nextLead(end).at, l.caller.next(s, end), l.failed.next(s, end))
			if to < end {
				break
			}
			if end = l.hideFrom(at, end, to); end <= to {
				break
			}
		}
		at = wholeStatement(s, max(to, at+1), isJoined)
	}
	return l.done()
}

// quoteAround is where the quote that opens right before the statement closes, with its backslashes, or the end of the
// text.
func quoteAround(s string, at int) int {
	if at == 0 || strings.IndexByte("\"'`", s[at-1]) < 0 {
		return len(s)
	}
	open := at - 1
	for ; open > max(0, at-12) && s[open-1] == '\\'; open-- {
	}
	if end := secrets.ClosingQuote(s, at, s[open:at]); end >= 0 {
		return end - (at - open)
	}
	return len(s)
}

func newLogged(s string, k known, mysql *dialect) *logged {
	return &logged{
		values: values{text: s, mysql: mysql, log: true, unclosed: toTheEnd(s)},
		k:      k, st: newStatements(s), seek: seeker{text: s},
		caller: ahead{-1, startsCaller}, failed: ahead{-1, startsDriverError},
		after: ahead{-1, startsValues}, args: ahead{-1, startsArgs}, lead: found{at: -1},
	}
}

// openingOf is what is inside the bracket that opens the text of a query's logger, when no lead comes before it: with
// isWhole, only when the text is just that.
func openingOf(s string, isWhole bool) (from, to int, ok bool) {
	// the brackets of what is already hidden open and close nothing
	plain := strings.ReplaceAll(s, Redacted, strings.Repeat("x", len(Redacted)))
	row := rowStart(plain)
	if row == len(s) || (isWhole && !isWholeRow(plain, row)) {
		return 0, 0, false
	}
	lead := newLogged(s, known{query: true}, nil).nextLead(0).at
	if lead < len(s) && (!isWhole || lead <= row) {
		return 0, 0, false
	}
	return row + 1, lastCloser(plain, row, len(s)), true
}

// hideRow is for a text that is only a row, or the parameters alone: ('ana', 41).
func hideRow(s string) (string, bool) {
	from, to, ok := openingOf(s, true)
	if !ok {
		return s, false
	}
	return s[:from] + Redacted + s[to:], true
}

// hideOpening hides what the text of a query's logger has between the brackets it starts with: "[db] select …". It goes
// after everything else, or a statement and a driver's sentence that come later in the text would lose what says what
// they are.
func hideOpening(s string) string {
	if from, to, ok := openingOf(s, false); ok {
		return s[:from] + Redacted + s[to:]
	}
	return s
}

// hide hides the queries of the log, in order, and says whether there was one. What comes first is what the text is: a
// lead further on may be in a value.
func (l *logged) hide(isAfter func(from, query int) bool) bool {
	s := l.text
	lead := l.nextLead(0).at
	at, isQuery := 0, false
	l.texts = l.k.gorm
	if start := l.pastComments(0); l.k.query && lead > 0 && (startsVerb(s, start) || isMisspelt(s, start)) {
		at, isQuery = l.hideQuery(0, nil, false, true), true
	} else if whole := wholeStatement(s, 0, false); whole < lead && !isAfter(0, whole) {
		at, isQuery = l.hideQuery(whole, nil, true, true), true
	}
	return l.hideLeads(at, isAfter) || isQuery
}

// hideLeads hides the queries that something before them, or before their parameters, says are ones, from a place on.
func (l *logged) hideLeads(at int, isAfter func(from, query int) bool) bool {
	s, isQuery := l.text, false
	for next := l.nextLead(at); next.at < len(s); next = l.nextLead(at) {
		if isAfter(at, next.at) {
			return isQuery
		}
		isQuery = true
		if next.isEngine {
			at = lastCloser(s, next.end, indexFrom(s, "\n", next.end))
			l.cover(next.end+1, at)
			continue
		}
		var parameters *ahead
		switch next.kind {
		case sequelizeLead:
			parameters = &l.after
		case djangoLead:
			parameters = &l.args
		}
		// GORM's, which on SQLite writes its values between double quotes
		l.texts = l.k.gorm || strings.Contains(s[next.at:next.end], "[rows:")
		at = l.hideQuery(next.end, parameters, false, false)
	}
	return isQuery
}

// nextLead is the first one from there on, which only goes forward, or the end of the text.
func (l *logged) nextLead(from int) found {
	if l.lead.at >= from {
		return l.lead
	}
	s := l.text
	for at := from; at < len(s); at++ {
		if kind, end := leadAt(s, at); kind != noLead {
			if l.startsQuery(kind, end) {
				l.lead = found{at: at, end: end, kind: kind}
				return l.lead
			}
			at = end - 1
		} else if end := engineEnd(s, at); end > 0 {
			l.lead = found{at: at, end: end, isEngine: true}
			return l.lead
		}
	}
	l.lead = found{at: len(s)}
	return l.lead
}

// startsQuery says whether what comes after the lead is a query: an app may write some of them too.
func (l *logged) startsQuery(kind lead, end int) bool {
	s := l.text
	if isRepeated(s, end) {
		return false
	}
	if kind == certainLead {
		return true
	}
	start := l.pastComments(end)
	has := func(mark string) bool { return kind == djangoLead && l.seek.next(mark, start) < len(s) }
	return l.st.startsAt(start, len(s)) || isMisspelt(s, start) || has(djangoAlias) ||
		((l.k.query || kind == sequelizeLead || kind == sqliteLead || has(djangoArgs)) && startsVerb(s, start))
}

// rowStart is where the parameters of a query, or a row it read, open in a text that starts with them, or the end of the
// text.
func rowStart(s string) int {
	open := spacesEnd(s, 0, len(s))
	if end, ok := wordAt(s, open, "row "); ok {
		open = end
	}
	if opensGroup(s, open) {
		return open
	}
	return len(s)
}

// isWholeRow says whether the text is only that, from the start to the end: "[app] (0.001) SELECT …" is not.
func isWholeRow(s string, open int) bool {
	end := strings.TrimRightFunc(s, querytext.IsSpace)
	if last := len(end) - 1; last <= open || lastCloser(s, open, len(s)) != last {
		return false
	}
	at := spacesEnd(s, open+1, len(s))
	if at == len(s) {
		return false
	}
	name := runOf(s, at, isWordChar)
	return isDigit(s[at]) || strings.IndexByte("\"'[({<-", s[at]) >= 0 || (name > at && strings.HasPrefix(s[name:], "(")) ||
		len(places{at}.one(s, "none", "true", "false", "nil", "null")) > 0
}

// hideQuery hides the values of the query that starts there, up to where it was called from, and the parameters after
// it, and says where it stopped. What looks like any of them inside a value is not one. isBare is when nothing before
// the query says that it is one: what comes after it may be what the driver says. isFirst is when it is before any lead:
// it ends at the next one.
func (l *logged) hideQuery(at int, parameters *ahead, isBare, isFirst bool) int {
	s, first := l.text, at
	for {
		to, opens := l.caller.next(s, at), len(s)
		if parameters != nil {
			opens = parameters.next(s, at)
			to = min(to, opens)
		}
		if isBare {
			to = min(to, l.failed.next(s, at))
		}
		if isFirst {
			to = min(to, l.nextLead(at).at)
		}
		if at = l.hideFrom(first, at, to); at > to {
			continue
		}
		if to == len(s) || to != opens {
			return to
		}
		if !strings.HasPrefix(s[opens:], djangoArgs) {
			l.cover(opens+len("; "), len(s))
			return len(s)
		}
		open := opens + len(djangoArgs)
		end := indexFrom(s, "\n", open)
		to = end
		if alias := strings.LastIndex(s[open:end], djangoAlias); alias > 0 && isAlias(s[open+alias+len(djangoAlias):end]) {
			to = open + alias
		}
		l.cover(open+1, lastCloser(s, open, to))
		return end
	}
}

// pastComments is what comes after the comments there: Rails and sqlcommenter write some before the statement.
func (l *logged) pastComments(at int) int {
	for {
		open := spacesEnd(l.text, at, 20)
		if !strings.HasPrefix(l.text[open:], "/*") {
			return at
		}
		end := l.seek.next("*/", open+len("/*"))
		if end == len(l.text) {
			return at
		}
		at = end + len("*/")
	}
}

// lastCloser is what closes the group that opens there: the last one before to, since a value has them too.
func lastCloser(s string, open, to int) int {
	closing := byte(']')
	switch s[open] {
	case '(':
		closing = ')'
	case '{':
		closing = '}'
	}
	if at := strings.LastIndexByte(s[open+1:to], closing); at >= 0 {
		return open + 1 + at
	}
	return to
}

// withoutColors is the text without the colours of a terminal, also written out: Rails, GORM and TypeORM put them in the
// middle of the query.
func withoutColors(s string) string {
	var b strings.Builder
	last := 0
	for at := indexFrom(s, "[", 0); at < len(s); at = indexFrom(s, "[", at+1) {
		if start, end := secrets.ColorAt(s, at); end > 0 && start >= last {
			b.WriteString(s[last:start])
			last = end
		}
	}
	return rest(&b, s, last)
}
