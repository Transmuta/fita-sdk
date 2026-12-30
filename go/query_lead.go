package fita

// What the ORMs write before a query in their logs (contract/driver_text.json, query_logs).

import (
	"strings"
	"unicode/utf8"

	"fita.sh/go/internal/secrets"
)

type lead int

const (
	noLead        lead = iota
	certainLead        // what follows is a query, and nothing else
	sqliteLead         // it did not understand the statement, which comes next
	sequelizeLead      // the parameters come after the query with nothing around them: …; "ana", 41
	djangoLead         // (0.001) SELECT …; args=('ana',); alias=default
	maybeLead          // an app may write it too: only before a statement
)

// leadAt is what an ORM writes before a query, when it starts there, and where it ends.
func leadAt(s string, at int) (kind lead, end int) {
	rest := s[at:]
	startsWord := at == 0 || !isWordChar(s[at-1])
	switch s[at] {
	case 'Q':
		if end := ectoEnd(s, at); end > 0 {
			return certainLead, end
		}
		fallthrough
	case 'q':
		if size := queryLabel(rest); size > 0 && startsWord {
			return maybeLead, at + size
		}
	case '[':
		if end := gormEnd(s, at); end > 0 {
			return certainLead, end
		}
		if strings.HasPrefix(rest, "[Hibernate] ") {
			return maybeLead, at + len("[Hibernate] ")
		}
	case '"':
		if after, ok := strings.CutPrefix(rest, `": syntax error`); ok {
			if size := lineBreakAt(after); size > 0 {
				return sqliteLead, len(s) - len(after) + size
			}
		}
	case 'w':
		const start = "while executing `" // GRDB
		if startsWord && strings.HasPrefix(rest, start) {
			return sqliteLead, at + len(start)
		}
	case 'n':
		if end := noSuchEnd(s, at); end > 0 && startsWord {
			return maybeLead, end
		}
	case 'p':
		if strings.HasPrefix(rest, "prisma:query ") {
			return certainLead, at + len("prisma:query ")
		}
	case 't':
		for _, start := range []string{"typeorm:query:log ", "typeorm:query:error ", "typeorm:query:slow "} {
			if strings.HasPrefix(rest, start) {
				return certainLead, at + len(start)
			}
		}
	case 'C':
		if number, ok := strings.CutPrefix(rest, "CommandTimeout='"); ok {
			if end := numberEnd(number, 0); end > 0 && strings.HasPrefix(number[end:], "']") {
				return certainLead, spacesEnd(s, len(s)-len(number)+end+len("']"), 4)
			}
		}
	case '_':
		if end := knexEnd(s, at); end > 0 {
			return certainLead, end
		}
	case 'E':
		if end := sequelizeEnd(s, at); end > 0 {
			return sequelizeLead, end
		}
	case '(':
		return tookLead(s, at)
	case 'H':
		if strings.HasPrefix(rest, "Hibernate: ") {
			return maybeLead, at + len("Hibernate: ")
		}
	case 'S':
		const start, unit = "Slow query took ", " milliseconds ["
		if startsWord && strings.HasPrefix(rest, start) {
			end := runOf(s, at+len(start), isDigit)
			if size := end - at - len(start); size > 0 && size <= 18 && strings.HasPrefix(s[end:], unit) {
				return maybeLead, end + len(unit)
			}
		}
		const start5, unit5 = "SlowQuery: ", " milliseconds. SQL: '" // Hibernate 5
		if startsWord && strings.HasPrefix(rest, start5) {
			end := runOf(s, at+len(start5), isDigit)
			if size := end - at - len(start5); size > 0 && size <= 18 && strings.HasPrefix(s[end:], unit5) {
				return maybeLead, end + len(unit5)
			}
		}
	}
	return noLead, 0
}

// lineBreakAt is the size of the line break the text starts with, a real one or one written out, or 0.
func lineBreakAt(s string) int {
	if strings.HasPrefix(s, "\n") {
		return 1
	}
	if strings.HasPrefix(s, `\n`) {
		return 2
	}
	return 0
}

// noSuchEnd is where the line of SQLite's no such function: pg_sleep ends, with the statement in the next one, or 0.
func noSuchEnd(s string, at int) int {
	after, ok := strings.CutPrefix(s[at:], "no such ")
	if !ok {
		return 0
	}
	what, name, ok := strings.Cut(after[:min(len(after), len("function: ")+(300+1)*utf8.UTFMax)], ": ")
	if !ok || (what != "function" && what != "table" && what != "column" && what != "module") {
		return 0
	}
	end := strings.IndexAny(name, "\n\\")
	if end <= 0 || !atMost(name[:end], 300) {
		return 0
	}
	from := at + len("no such ") + len(what) + len(": ") + end
	if size := lineBreakAt(s[from:]); size > 0 {
		return from + size
	}
	return 0
}

// queryLabel is the size of TypeORM's and Drizzle's query: , query failed: and query is slow: , or 0.
func queryLabel(s string) int {
	after, ok := strings.CutPrefix(s[1:], "uery")
	if !ok {
		return 0
	}
	after = strings.TrimPrefix(strings.TrimPrefix(after, " failed"), " is slow")
	if !strings.HasPrefix(after, ": ") {
		return 0
	}
	return len(s) - len(after) + len(": ")
}

// tookLead is Django's (0.001) and Rails's (0.5ms).
func tookLead(s string, at int) (lead, int) {
	whole := numberEnd(s, at+1)
	if whole < 0 {
		return noLead, 0
	}
	end := whole
	if s[whole:] != "" && s[whole] == '.' {
		if end = numberEnd(s, whole+1); end < 0 {
			return noLead, 0
		}
		if end == whole+4 && strings.HasPrefix(s[end:], ") ") {
			return djangoLead, end + len(") ")
		}
	}
	if strings.HasPrefix(s[end:], "ms)") {
		if after := end + len("ms)"); spaceAt(s, after) > 0 {
			return maybeLead, spacesEnd(s, after, 4)
		}
	}
	return noLead, 0
}

// gormEnd is where GORM's [1.190ms] [rows:3] ends, or 0.
func gormEnd(s string, at int) int {
	end := numberEnd(s, at+1)
	if end > 0 && end < len(s) && s[end] == '.' {
		end = numberEnd(s, end+1)
	}
	if end < 0 {
		return 0
	}
	after, ok := strings.CutPrefix(s[end:], "ms] [rows:")
	if !ok {
		return 0
	}
	after = strings.TrimPrefix(after, "-")
	size := runOf(after, 0, isDigit)
	if size > 18 || !strings.HasPrefix(after[size:], "] ") {
		return 0
	}
	return len(s) - len(after) + size + len("] ")
}

// ectoEnd is where the line before Ecto's query ends, QUERY OK source="users" db=0.5ms idle=12.3ms, or 0. The query is
// in the next line, or in the same one.
func ectoEnd(s string, at int) int {
	start := at + len("QUERY OK")
	if !strings.HasPrefix(s[at:], "QUERY OK") {
		if start = at + len("QUERY ERROR"); !strings.HasPrefix(s[at:], "QUERY ERROR") {
			return 0
		}
	}
	line := s[start:min(len(s), start+500*4)]
	if end := strings.IndexByte(line, '\n'); end >= 0 {
		line = line[:end+1]
	}
	db := -1
	for i := strings.Index(line, " db="); i >= 0 && db < 0; {
		if after := i + len(" db="); after < len(line) && isDigit(line[after]) {
			db = i
			break
		}
		next := strings.Index(line[i+1:], " db=")
		if next < 0 {
			break
		}
		i += 1 + next
	}
	if db < 0 || !atMost(line[:db], 300) {
		return 0
	}
	for i := range len(line) {
		size := 0
		switch {
		case line[i] == '\n' || line[i] == '\\':
			size = lineBreakAt(line[i:])
		case line[i] == ' ' && startsAny(s, start+i+1, "select", "insert", "update", "delete", "with"):
			size = 1
		}
		if size > 0 {
			if !atMost(line[:i], 500) {
				return 0
			}
			return start + i + size
		}
	}
	return 0
}

// startsAny says whether one of the words is there, in any case, with a space after it.
func startsAny(s string, at int, words ...string) bool {
	for _, word := range words {
		if end, ok := wordAt(s, at, word); ok && spaceAt(s, end) > 0 {
			return true
		}
	}
	return false
}

// sequelizeEnd is where Sequelize's Executing (default):  ends, or 0. A transaction has its id there.
func sequelizeEnd(s string, at int) int {
	after, ok := strings.CutPrefix(s[at:], "Execut")
	if !ok {
		return 0
	}
	if after, ok = strings.CutPrefix(after, "ing ("); !ok {
		if after, ok = strings.CutPrefix(after, "ed ("); !ok {
			return 0
		}
	}
	if rest, isDefault := strings.CutPrefix(after, "default"); isDefault {
		after = rest
	} else if size := runOf(after, 0, func(c byte) bool { return isDigit(c) || c == '-' || (c >= 'a' && c <= 'f') }); size == 36 {
		after = after[size:]
	} else {
		return 0
	}
	if !strings.HasPrefix(after, "): ") {
		return 0
	}
	return len(s) - len(after) + len("): ")
}

// knexEnd is where knex's __knexQueryUid: '…', sql: ' ends, in an inspect or in a JSON, or 0.
func knexEnd(s string, at int) int {
	start, ok := strings.CutPrefix(s[at:], "__knexQueryUid")
	if !ok {
		return 0
	}
	i := len(s) - len(start)
	// a mark is a quote, which a JSON inside another escaped
	mark := func(i int, quotes string) int {
		if i < len(s) && s[i] == '\\' {
			i++
		}
		if i < len(s) && strings.IndexByte(quotes, s[i]) >= 0 {
			return i + 1
		}
		return -1
	}
	colon := func(i int) int {
		if after := mark(i, `"'`); after > 0 {
			i = after
		}
		if i == len(s) || s[i] != ':' {
			return -1
		}
		if i++; i < len(s) && s[i] == ' ' {
			i++
		}
		return i
	}
	if i = colon(i); i < 0 {
		return 0
	}
	if i = mark(i, `"'`); i < 0 {
		return 0
	}
	end := runOf(s, i, secrets.IsNameByte)
	if end == i || end-i > 50 {
		return 0
	}
	if i = mark(end, `"'`); i < 0 || i == len(s) || s[i] != ',' {
		return 0
	}
	i = spacesEnd(s, i+1, 20)
	if after := mark(i, `"'`); after > 0 {
		i = after
	}
	if !strings.HasPrefix(s[i:], "sql") {
		return 0
	}
	if i = colon(i + len("sql")); i < 0 {
		return 0
	}
	return max(0, mark(i, "\"'`"))
}

// spacesEnd is where at most that many spaces end.
func spacesEnd(s string, i, most int) int {
	for range most {
		i += spaceAt(s, i)
	}
	return i
}
