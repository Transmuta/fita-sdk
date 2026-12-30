package fita

// What pgx's tracelog gives its logger, printed whole (log.Printf("%s %v", msg, data)), as Go writes a map: the
// parameters in it have nothing around them. In the fields of a log they go by hasQuery.

import "strings"

// hidePgx hides the parameters and the values of the query in Query map[args:[41 ana] commandTag:… pid:7 sql:… time:1ms].
func hidePgx(s string) string {
	_, inside, ok := strings.Cut(s, " map[")
	if !ok {
		return s
	}
	// the last mark of each kind: a value may have one too
	from := len(s) - len(inside)
	query := strings.LastIndex(s, " sql:")
	if query < from || strings.LastIndex(s[from-1:query], " pid:") < 0 {
		return s
	}
	v := values{text: s, log: true, unclosed: toTheEnd(s)}
	if strings.HasPrefix(inside, "args:[") {
		end := -1
		for _, next := range []string{"] commandTag:", "] err:", "] pid:"} {
			if end < 0 {
				end = strings.LastIndex(s[from:query], next)
			}
		}
		if open := from + len("args:["); from+end > open {
			v.cover(open, from+end)
		}
	}
	at := query + len(" sql:")
	end := len(s)
	if size := strings.LastIndex(s[at:], " time:"); size >= 0 {
		end = at + size
	}
	v.hideIn(at, end)
	return v.done()
}
