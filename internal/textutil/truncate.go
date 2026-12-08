package textutil

// TruncateRunes returns s unchanged when it contains at most n runes,
// otherwise its first n runes. It never splits a UTF-8 sequence.
func TruncateRunes(s string, n int) string {
	if n < 0 {
		n = 0
	}
	r := []rune(s)
	if len(r) <= n {
		return s
	}
	return string(r[:n])
}
