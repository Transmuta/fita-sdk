package fita

// A rule that takes whole pieces out of a text, before the ones that look for a statement and for what a driver says
// around it: a piece may have the very words that tell the others what the text is. insert … values ('ana', 'command
// {') - duplicate key, read after the cut, is no longer a statement.
//
// So the others read the text twice, as it came and without the pieces, and only what both of them leave stays. It is
// so for any rule, and none of them has to know the others.

import (
	"cmp"
	"slices"
	"strings"
)

// edit is a piece of a text and what goes in its place.
type edit struct {
	from, to int
	instead  string
	// isWhole is for a whole document: what starts inside it, as a sentence in one of its values, also ends inside it
	isWhole bool
}

type span struct{ from, to int }

// spansOf is which pieces of the text are not in hidden, where each one became the mark; ok is false when hidden is of
// another text.
func spansOf(text, hidden string) (spans []span, ok bool) {
	kept := strings.Split(hidden, Redacted)
	last := kept[len(kept)-1]
	kept = kept[:len(kept)-1]
	at := 0
	for i, piece := range kept {
		size := strings.Index(text[at:], piece)
		if size < 0 || (i == 0 && size > 0) {
			return nil, false
		}
		if i > 0 {
			spans = append(spans, span{at, at + size})
		}
		at += size + len(piece)
	}
	end := len(text) - len(last)
	if end < at || !strings.HasSuffix(text, last) || (len(kept) == 0 && end > 0) {
		return nil, false
	}
	if len(kept) > 0 {
		spans = append(spans, span{at, end})
	}
	return spans, true
}

// keepBoth is what the others leave of the text and of the text without the pieces that the rule takes. They are told
// whether it took any: a text with a database's log in it is not only the app's.
func keepBoth(text string, rule func(string) []edit, others func(text string, isFound bool) string) string {
	edits := rule(text)
	if len(edits) == 0 {
		return others(text, false)
	}
	var b strings.Builder
	done := 0
	ends := make([]int, len(edits)) // where each edit ends in the text without the pieces
	for i, e := range edits {
		b.WriteString(text[done:e.from])
		b.WriteString(e.instead)
		ends[i], done = b.Len(), e.to
	}
	without := rest(&b, text, done)

	read, readWithout := others(text, true), others(without, true)
	if read == text {
		return readWithout
	}
	spans, ok := spansOf(text, read)
	spansWithout, okWithout := spansOf(without, readWithout)
	if !ok || !okWithout {
		if plain, ok := plainOf(text); ok {
			return keepBoth(plain, rule, others)
		}
		return Redacted
	}
	more := moved(spans, edits, ends)
	if areIn(more, spansWithout) {
		return readWithout
	}
	return withoutSpans(without, append(spansWithout, more...))
}

// plainOf is the text without its colours, for a reading that took them out, as the one of a query's log does. ok is
// false when it had none, or when it still has one: one inside another leaves a new one, and taking them out one by one
// could take forever.
func plainOf(text string) (plain string, ok bool) {
	plain = withoutColors(text)
	return plain, plain != text && withoutColors(plain) == plain
}

// reading is what a rule left of the text it read: the one that came, or one of the same size, with some words blank.
type reading struct{ text, left string }

// hideAny hides what any of the readings of the text hides.
func hideAny(text string, read func(string) []reading) string {
	var all []span
	for _, r := range read(text) {
		spans, ok := spansOf(r.text, r.left)
		if !ok {
			if plain, ok := plainOf(text); ok {
				return hideAny(plain, read)
			}
			return Redacted
		}
		all = append(all, spans...)
	}
	return withoutSpans(text, all)
}

// blankHidden is the text with x in the place of each byte that a rule hid of it.
func blankHidden(text, left string) string {
	if left == text {
		return text // with the marks it came with
	}
	spans, ok := spansOf(text, left)
	if !ok {
		return text
	}
	var b strings.Builder
	at := 0
	for _, s := range spans {
		b.WriteString(text[at:s.from])
		b.WriteString(strings.Repeat("x", s.to-s.from))
		at = s.to
	}
	return rest(&b, text, at)
}

// moved is the pieces of the text where they are in the text without the edits, but for what is inside one of them.
func moved(spans []span, edits []edit, ends []int) []span {
	var out []span
	next := 0
	by := 0 // how further on a place after the edits already seen is
	add := func(from, to int) {
		if to > from {
			out = append(out, span{from + by, to + by})
		}
	}
	for _, s := range spans {
		at := s.from
		for ; next < len(edits) && edits[next].from < s.to; next++ {
			e := edits[next]
			add(at, e.from)
			if e.to > s.to {
				at = s.to
				break
			}
			by = ends[next] - e.to
			if e.isWhole && s.from >= e.from && s.from < e.to {
				at = s.to
			} else {
				at = max(at, e.to)
			}
		}
		add(at, s.to)
	}
	return out
}

// areIn says whether each of the spans is inside one of the others. Both are in order.
func areIn(spans, others []span) bool {
	for _, s := range spans {
		for len(others) > 0 && others[0].to < s.to {
			others = others[1:]
		}
		if len(others) == 0 || others[0].from > s.from {
			return false
		}
	}
	return true
}

// withoutSpans is the text with the mark in the place of the spans.
func withoutSpans(text string, spans []span) string {
	slices.SortStableFunc(spans, func(a, b span) int { return cmp.Compare(a.from, b.from) })
	var b strings.Builder
	end := 0
	for _, s := range spans {
		if s.from > end || b.Len() == 0 {
			b.WriteString(text[end:s.from])
			b.WriteString(Redacted)
		}
		end = max(end, s.to)
	}
	return rest(&b, text, end)
}
