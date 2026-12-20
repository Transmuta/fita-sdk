package fita

// CPF, CNPJ and card in the middle of a text, by the format and by the check digits: an order number with 11
// digits stays whole.

import "strings"

// luhn checks the check digit of a card.
func luhn(digits []byte) bool {
	total := 0
	for i := 0; i < len(digits); i++ {
		d := int(digits[len(digits)-1-i] - '0')
		if i%2 == 1 {
			d *= 2
			if d > 9 {
				d -= 9
			}
		}
		total += d
	}
	return total%10 == 0
}

func allSame(d []byte) bool {
	for _, c := range d {
		if c != d[0] {
			return false
		}
	}
	return true
}

// cpfOK checks the two check digits of a CPF.
func cpfOK(d []byte) bool {
	if allSame(d) {
		return false
	}
	check := func(size int) bool {
		total := 0
		for i := 0; i < size; i++ {
			total += int(d[i]-'0') * (size + 1 - i)
		}
		r := (total * 10) % 11
		if r == 10 {
			r = 0
		}
		return r == int(d[size]-'0')
	}
	return check(9) && check(10)
}

// cnpjOK checks the two check digits of a CNPJ.
func cnpjOK(d []byte) bool {
	if allSame(d) {
		return false
	}
	check := func(size int) bool {
		weights := []int{5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2}
		if size == 13 {
			weights = []int{6, 5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2}
		}
		total := 0
		for i := 0; i < size; i++ {
			total += int(d[i]-'0') * weights[i]
		}
		r := total % 11
		want := 11 - r
		if r < 2 {
			want = 0
		}
		return want == int(d[size]-'0')
	}
	return check(12) && check(13)
}

func isDigit(c byte) bool { return c >= '0' && c <= '9' }

// isAlnum says whether the byte is a digit or an ASCII letter: a document number does not touch either of
// them.
func isAlnum(c byte) bool { return isDigit(c) || (c|0x20 >= 'a' && c|0x20 <= 'z') }

// isRunSeparator is what may come between two digits of a document written with punctuation.
func isRunSeparator(c byte) bool { return c == ' ' || c == '.' || c == '/' || c == '-' }

// documentSecret says whether the digits are those of a CPF, a CNPJ or a card.
func documentSecret(digits []byte) bool {
	n := len(digits)
	return (n == 11 && cpfOK(digits)) ||
		(n == 14 && cnpjOK(digits)) ||
		// digits that are all the same (a zeroed UUID) pass Luhn, and are not a card
		(n >= 13 && n <= 19 && !allSame(digits) && luhn(digits))
}

// runAt looks, from start (a digit), for the run of 11 to 19 digits with at most one dot, hyphen, slash
// or space between them, that touches neither an ASCII letter nor a digit: the longest one that ends
// before a byte that is neither of them. It returns the end (exclusive) and the digits, or -1. It does what
// the expression (^|[^0-9A-Za-z])([0-9](?:[ ./-]?[0-9]){10,18})(?![0-9A-Za-z]) does in the other SDKs,
// without the lookahead that RE2 lacks. So the release's SHA, a UUID and a hexadecimal id are not
// documents. The cost: a CPF stuck to a letter ("CPF52998224725") is not found through the text (a field
// with a sensitive name is still hidden by its name).
func runAt(s string, start int) (int, []byte) {
	digits := []byte{s[start]}
	end := start + 1
	bestEnd, bestCount := -1, 0
	for {
		if len(digits) >= 11 && (end >= len(s) || !isAlnum(s[end])) {
			bestEnd, bestCount = end, len(digits)
		}
		if len(digits) == 19 || end >= len(s) {
			break
		}
		if isDigit(s[end]) {
			digits = append(digits, s[end])
			end++
			continue
		}
		if isRunSeparator(s[end]) && end+1 < len(s) && isDigit(s[end+1]) {
			digits = append(digits, s[end+1])
			end += 2
			continue
		}
		break
	}
	if bestEnd < 0 {
		return -1, nil
	}
	return bestEnd, digits[:bestCount]
}

// redactDocuments hides each document in the text, in a single pass.
func redactDocuments(s string) string {
	var b strings.Builder
	last := 0 // up to where the text was already written
	pos := 0  // where the search starts again: the end of the previous run, matched or not
	changed := false
	for r := 0; r < len(s); r++ {
		// the run starts at the beginning of the text or after a byte that is neither a digit nor an ASCII
		// letter and that was not read yet
		if !isDigit(s[r]) || (r > 0 && (r-1 < pos || isAlnum(s[r-1]))) {
			continue
		}
		end, digits := runAt(s, r)
		if end < 0 {
			continue
		}
		if documentSecret(digits) {
			b.WriteString(s[last:r])
			b.WriteString(Redacted)
			last = end
			changed = true
		}
		pos = end
		r = end - 1
	}
	if !changed {
		return s
	}
	b.WriteString(s[last:])
	return b.String()
}
