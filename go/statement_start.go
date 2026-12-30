package fita

// How a statement starts. The first word is not enough: "select a plan" and "update the app" are not one.
//
// It is written by hand, and not as an expression, because a text can have the same beginning thousands of times. Each
// piece takes the places where the previous one may have ended, and gives those where it may end: one pass over the
// text, whatever way of reading it is the right one.

import (
	"slices"
	"strings"
	"unicode/utf8"

	"fita.sh/go/internal/querytext"
)

// firstWords are what a statement starts with.
var firstWords = []string{"insert", "replace", "merge", "update", "delete", "with", "do", "call", "create", "alter", "select"}

// firstWord is where the next first word of a statement is, or the end of the text.
func firstWord(s string, at int) int {
	for ; at < len(s); at++ {
		if strings.IndexByte("irmudwcas", s[at]|0x20) < 0 {
			continue
		}
		for _, word := range firstWords {
			if end, ok := wordAt(s, at, word); ok && gapAt(s, end) > 0 {
				return at
			}
		}
	}
	return len(s)
}

// wordAt is what comes after the word, in any case, when it is there.
func wordAt(s string, at int, word string) (int, bool) {
	end := at + len(word)
	if end > len(s) {
		return end, false
	}
	for i := range len(word) {
		if c := s[at+i]; c != word[i] && (c|0x20 != word[i] || !isLower(word[i])) {
			return end, false
		}
	}
	return end, true
}

// gapAt is the size of the space there, a real one or one written out (\n, \r or \t, in any case, as in a text turned
// into capitals), or 0.
func gapAt(s string, i int) int {
	if i+1 < len(s) && s[i] == '\\' && strings.IndexByte("nrt", s[i+1]|0x20) >= 0 {
		return 2
	}
	return spaceAt(s, i)
}

// places are the ones where a piece may end, in order.
type places []int

// reach is where at most that many units, and at least one, may end. unit is the size of the one there, or 0.
func (p places) reach(s string, most int, unit func(s string, i int) int) places {
	var out places
	// the last ones first: whoever arrives at one that was read goes no further than it did
	for k := len(p) - 1; k >= 0; k-- {
		next := k + 1
		for at, n := p[k], 0; n < most && at < len(s); n++ {
			size := unit(s, at)
			if size == 0 {
				break
			}
			at += size
			out = append(out, at)
			for next < len(p) && p[next] < at {
				next++
			}
			if next < len(p) && p[next] == at {
				break
			}
		}
	}
	return out.sorted()
}

func (p places) sorted() places {
	if !slices.IsSorted(p) {
		slices.Sort(p)
	}
	return slices.Compact(p)
}

func (p places) or(others ...places) places {
	if len(others) == 1 && len(others[0]) == 0 {
		return p
	}
	return slices.Concat(append(others, p)...).sorted()
}

// How long each piece is, at most.
const (
	maxGap   = 20
	maxAlias = 60
	maxWord  = 20
)

func (p places) gap(s string) places   { return p.reach(s, maxGap, gapAt) }
func (p places) maybe(s string) places { return p.or(p.gap(s)) }

// one is what comes after one of the words, or of the signs.
func (p places) one(s string, words ...string) places {
	var out places
	for _, at := range p {
		for _, word := range words {
			if end, ok := wordAt(s, at, word); ok {
				out = append(out, end)
			}
		}
	}
	return out.sorted()
}

// whole are the ones where a word ends, and not only a piece of it.
func (p places) whole(s string) places {
	return slices.DeleteFunc(p, func(at int) bool { return at < len(s) && isWordChar(s[at]) })
}

func isWordChar(c byte) bool { return isAlnum(c) || c == '_' }

func wordUnit(s string, i int) int {
	if isWordChar(s[i]) {
		return 1
	}
	return 0
}

func dottedUnit(s string, i int) int {
	if s[i] == '.' {
		return 1
	}
	return wordUnit(s, i)
}

// tableUnit is a piece of a table's name: "public"."full name", users, `shop`.`users`, [users].
func tableUnit(s string, i int) int {
	switch s[i] {
	case '"', '`', '[':
		return quotedName(s, i, 100)
	case '(':
		return 0
	}
	if spaceAt(s, i) > 0 {
		return 0
	}
	return charAt(s, i)
}

func (p places) tables(s string) places { return p.reach(s, maxName, tableUnit) }

// alias is an alias that may come after a table: users u, users as u, "users" "u".
func (p places) alias(s string) places {
	gap := p.gap(s)
	start := gap.or(gap.one(s, "as").gap(s))
	return p.or(start.reach(s, maxAlias, wordUnit), start.reach(s, 1, quotedAlias))
}

func quotedAlias(s string, i int) int {
	if s[i] != '"' && s[i] != '`' && s[i] != '[' {
		return 0
	}
	return quotedName(s, i, maxAlias)
}

// quotedName is the size of a name between double quotes, ` or [ ], of at most that many characters, or 0.
func quotedName(s string, i, most int) int {
	closing := s[i]
	if closing == '[' {
		closing = ']'
	}
	near := s[i+1 : min(len(s), i+2+utf8.UTFMax*most)]
	size := strings.IndexByte(near, closing)
	if size < 1 || !atMost(near[:size], most) || strings.IndexByte(near[:size], '\n') >= 0 {
		return 0
	}
	return size + 2
}

// assigned is the column of an update: what is neither a space nor =.
func assigned(s string, i int) int {
	if s[i] == '=' || spaceAt(s, i) > 0 {
		return 0
	}
	return charAt(s, i)
}

func inParentheses(s string, i int) int {
	if s[i] == '(' || s[i] == ')' {
		return 0
	}
	return charAt(s, i)
}

// statements says where the statements of one text start.
type statements struct {
	text  string
	table int   // the next from with a table
	set   ahead // in an update
	word  ahead // in a create user
}

// follows says whether it starts after up to 300 characters of the same line, and at least one.
func (a *ahead) follows(s string, from int) bool {
	if from == len(s) {
		return false
	}
	least := from + charAt(s, from)
	at := a.next(s, least)
	return at < len(s) && strings.IndexByte(s[from:at], '\n') < 0 && atMost(s[from:at], 300)
}

// setsColumn says whether  set a = starts there, from its space on.
func setsColumn(s string, at int) bool {
	if gapAt(s, at) == 0 {
		return false
	}
	set := places{at}.gap(s).one(s, "set")
	return len(set) > 0 && len(set.gap(s).reach(s, 300, assigned).maybe(s).one(s, "=")) > 0
}

func setsPassword(s string, at int) bool {
	return len(places{at}.one(s, "password", "identified").whole(s)) > 0
}

func newStatements(text string) *statements {
	return &statements{text: text, table: -1, set: ahead{-1, setsColumn}, word: ahead{-1, setsPassword}}
}

// startsAt says whether a statement starts there. The table of a select comes before what follows the statement.
func (st *statements) startsAt(at, before int) bool {
	s := st.text
	for _, start := range (places{at}).maybe(s) {
		if start == len(s) {
			continue
		}
		p := places{start}
		var found places
		switch s[start] | 0x20 {
		case 'i', 'r':
			into := p.into(s).maybe(s)
			found = into.one(s, "(").or(into.one(s, "as", "values", "select", "with", "default", "set", "overriding").whole(s))
		case 'm':
			found = p.one(s, "merge").gap(s).one(s, "into").gap(s).tables(s).alias(s).gap(s).one(s, "using").whole(s)
		case 'u':
			for _, from := range p.one(s, "update").gap(s) {
				if st.set.follows(s, from) {
					return true
				}
			}
		case 'd':
			found = p.deleteFrom(s).tables(s).alias(s).gap(s).
				one(s, "where", "using", "order", "limit", "returning").whole(s)
			found = found.or(p.doCall(s))
		case 'w':
			found = p.withTable(s)
		case 'c', 'a':
			found = p.one(s, "call").gap(s).reach(s, 300, dottedUnit).one(s, "(")
			for _, from := range p.one(s, "create", "alter").gap(s).one(s, "user", "role").gap(s) {
				if st.word.follows(s, from) {
					return true
				}
			}
		case 's':
			if end, ok := wordAt(s, start, "select"); ok && gapAt(s, end) > 0 {
				return st.selects(end, before)
			}
		}
		if len(found) > 0 {
			return true
		}
	}
	return false
}

// updateWords is what comes after an update, with the words that MySQL, SQLite and Postgres take before the table:
// update or ignore t, update low_priority ignore t, update only t.
func (p places) updateWords(s string) places {
	gap := p.one(s, "update").gap(s)
	for range 2 {
		or := gap.one(s, "or").gap(s).one(s, querytext.OrWords...)
		gap = gap.or(gap.one(s, querytext.UpdateWords...).or(or).gap(s))
	}
	return gap
}

// deleteFrom is what comes after a delete from, a delete quick from or a delete from only.
func (p places) deleteFrom(s string) places {
	word := p.one(s, "delete")
	for range 3 {
		word = word.or(word.gap(s).one(s, "low_priority", "quick", "ignore"))
	}
	gap := word.gap(s).one(s, "from").gap(s)
	return gap.or(gap.one(s, "only").gap(s))
}

// into is what comes after the table of an insert into t, an insert or ignore into t or a replace into t.
func (p places) into(s string) places { return p.beforeTable(s).tables(s) }

// beforeTable is where that table starts.
func (p places) beforeTable(s string) places {
	gap := p.one(s, "insert").gap(s)
	replace := p.one(s, "replace")
	into := gap.or(replace.or(replace.gap(s).one(s, "low_priority", "delayed")).gap(s))
	for range 3 {
		gap = gap.reach(s, maxWord, wordUnit).gap(s)
		into = into.or(gap)
	}
	return into.one(s, "into").gap(s)
}

// blankWords is the text with x in the place of the first word of a merge, and of the statements with more words than
// the plain ones.
func blankWords(s string) string {
	var b strings.Builder
	last := 0
	for at := firstWord(s, 0); at < len(s); at = firstWord(s, at+1) {
		if at > 0 && isWordChar(s[at-1]) {
			continue
		}
		if size := longerWord(s, at); size > 0 {
			b.WriteString(s[last:at])
			b.WriteString(strings.Repeat("x", size))
			last = at + size
		}
	}
	return rest(&b, s, last)
}

// longerWord is the size of the first word of one of those statements, or 0.
func longerWord(s string, at int) int {
	p := places{at}
	var found bool
	switch s[at] | 0x20 {
	case 'm':
		found = len(p.one(s, "merge").gap(s).one(s, "into").whole(s)) > 0
	case 'r':
		found = len(p.one(s, "replace").gap(s).one(s, "low_priority", "delayed").whole(s)) > 0
	case 'd':
		gap := p.one(s, "delete").gap(s)
		only := gap.one(s, "from").gap(s).one(s, "only")
		found = len(gap.one(s, "low_priority", "quick", "ignore").or(only).whole(s)) > 0
	case 'u':
		gap := p.one(s, "update").gap(s)
		found = len(gap.one(s, "or", "low_priority", "ignore", "only").whole(s)) > 0 || gap.isBefore(s, startsJoin)
	case 'i':
		found = len(p.beforeTable(s).reach(s, maxName, notSpace).gap(s).one(s, "as").whole(s)) > 0
	}
	if !found {
		return 0
	}
	return runOf(s, at, isWordChar) - at
}

func startsJoin(s string, at int) bool {
	return !isWordChar(s[at-1]) && len(places{at}.one(s, "join").whole(s)) > 0
}

func notSpace(s string, i int) int {
	if spaceAt(s, i) > 0 {
		return 0
	}
	return charAt(s, i)
}

// withTable is what comes after with t as (.
func (p places) withTable(s string) places {
	gap := p.one(s, "with").gap(s)
	table := gap.or(gap.one(s, "recursive").gap(s)).tables(s).maybe(s)
	columns := table.one(s, "(").reach(s, maxColumns, inParentheses).one(s, ")").maybe(s)
	as := table.or(columns).one(s, "as").maybe(s)
	materialized := as.or(as.one(s, "not").gap(s)).one(s, "materialized").maybe(s)
	return as.or(materialized).one(s, "(")
}

// doCall is MySQL's do sleep(, do cast( and the like.
func (p places) doCall(s string) places {
	name := p.one(s, "do").gap(s)
	return name.one(s, "cast", "convert", "sleep", "get_lock", "release_lock").
		or(name.one(s, "json_").reach(s, 30, wordUnit)).one(s, "(")
}

// selects says whether what comes after the word is of a select: a literal, a function or an operation, when it reads
// from no table, or a table before the end of the statement.
func (st *statements) selects(at, before int) bool {
	s := st.text
	for _, i := range (places{at}).gap(s) {
		if selectsValue(s, i) {
			return true
		}
	}
	if st.table < at {
		st.table = tableFrom(s, at)
	}
	return st.table < before
}

func isQuoteOr(s string, i int, also string) bool {
	return i < len(s) && (s[i] == '\'' || s[i] == '"' || strings.IndexByte(also, s[i]) >= 0)
}

func selectsValue(s string, i int) bool {
	if isQuoteOr(s, i, "$") || (i < len(s) && s[i] == '\\' && isQuoteOr(s, i+1, "$")) {
		return true
	}
	if i == len(s) {
		return false
	}
	if s[i] == '(' {
		inside := places{i + 1}.maybe(s)
		if len(inside.one(s, "select").whole(s)) > 0 {
			return true
		}
		return slices.ContainsFunc(inside, func(at int) bool { return isQuoteOr(s, at, "(0123456789") })
	}
	if !isWordChar(s[i]) && s[i] != '.' {
		return false
	}
	// any piece of the word may be the one before the sign, but only its end has one after it
	end := runOf(s, i, func(c byte) bool { return isWordChar(c) || c == '.' })
	if isDigit(s[i]) && end-i <= 301 {
		gap := places{end}.gap(s)
		if len(gap.or(places{end}).one(s, ",", ")", "::")) > 0 || len(gap.one(s, "as").whole(s)) > 0 {
			return true
		}
		signs := gap.one(s, "-", "+", "*", "/", "%").gap(s)
		if slices.ContainsFunc(signs, func(at int) bool { return isQuoteOr(s, at, "0123456789") }) {
			return true
		}
	}
	if end-i > 300 {
		return false
	}
	gap := places{end}.gap(s)
	return len(gap.or(places{end}).one(s, ",", "(", "=", "<", ">", "|", "!=", "::")) > 0 ||
		len(gap.one(s, "+", "*", "/", "%", "~").gap(s)) > 0
}

// tableFrom is where the next from with a table after it is, or the end of the text.
func tableFrom(s string, at int) int {
	for ; at < len(s); at++ {
		size := gapAt(s, at)
		if size == 0 {
			continue
		}
		if end, ok := wordAt(s, at+size, "from"); ok && slices.ContainsFunc(places{end}.gap(s), func(i int) bool {
			return i < len(s) && (strings.IndexByte("\"`[(\\_", s[i]) >= 0 || (querytext.InWord(s[i]) && !isDigit(s[i])))
		}) {
			return at
		}
	}
	return len(s)
}
