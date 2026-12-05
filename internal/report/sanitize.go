// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

// Package report renders a scan's outcome as text or JSON, and neutralizes
// untrusted strings before they reach a terminal.
package report

import (
	"fmt"
	"strings"
	"unicode"
	"unicode/utf8"
)

// Sanitize makes s safe to print on a terminal. Server strings (error text,
// resource names and values, type names, reason codes) can come from live
// cloud resources and carry escape sequences, so every C0 and C1 control
// character, DEL, Unicode bidirectional control (which can make a line read
// as something else), line and paragraph separator (U+2028, U+2029, which a
// renderer may break a line at) and invalid UTF-8 byte is replaced by a
// visible escape:
// \x1b for a byte, \u009b for a rune.
func Sanitize(s string) string {
	var b strings.Builder
	b.Grow(len(s))
	for i := 0; i < len(s); {
		r, size := utf8.DecodeRuneInString(s[i:])
		switch {
		case r == utf8.RuneError && size == 1:
			fmt.Fprintf(&b, `\x%02x`, s[i])
		case r < 0x20 || r == 0x7f:
			fmt.Fprintf(&b, `\x%02x`, r)
		case (r >= 0x80 && r <= 0x9f) || r == 0x2028 || r == 0x2029 || unicode.Is(unicode.Bidi_Control, r):
			fmt.Fprintf(&b, `\u%04x`, r)
		default:
			b.WriteString(s[i : i+size])
		}
		i += size
	}
	return b.String()
}

// Truncate cuts s to at most limit runes, marking a cut with "...". It cuts
// on rune boundaries, before Sanitize, so an escape is never split.
func Truncate(s string, limit int) string {
	if utf8.RuneCountInString(s) <= limit {
		return s
	}
	runes := 0
	for i := range s {
		if runes == limit {
			return s[:i] + "..."
		}
		runes++
	}
	return s
}

// Clean truncates and then sanitizes s.
func Clean(s string, limit int) string {
	return Sanitize(Truncate(s, limit))
}
