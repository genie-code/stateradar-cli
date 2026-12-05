// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package report

import (
	"strings"
	"unicode"
	"unicode/utf8"
)

// NeutralizeCommands keeps text from being read as workflow commands by a
// GitHub Actions runner, as actions/runner v2.338.2 parses them. The runner
// looks for a command in each line of a step's standard output and standard
// error that, after leading white space, starts with "::", or that holds
// "##[" anywhere (the legacy form); server strings could otherwise add
// annotations, masks or groups to a shared log. So the first colon of a "::"
// that starts a line is printed as \x3a, and the first '#' of a "##[" as
// \x23, in the visible style of Sanitize. Nothing else changes, so "::" after
// other text (an IPv6 address such as 2001:db8::1) is printed as it is.
//
// The runner looks for those prefixes with culture-sensitive string
// functions, which can pass over characters a collation ignores, so such
// characters are skipped before and between the characters of a prefix, and
// white space before it. A line break is any of \n, \r, \v, \f, U+0085,
// U+2028 and U+2029, more than the runner splits lines at.
func NeutralizeCommands(text string) string {
	return neutralize(text, `\x23`, `\x3a`)
}

// NeutralizeJSONCommands is NeutralizeCommands for a JSON document: the '#'
// becomes \u0023, an escape that decodes to the same character, so the
// document means exactly what it did. Only "##[" is rewritten: a '#' can only
// stand inside a string, and no line of a document that encoding/json wrote
// can start with "::", since it escapes \n and \r inside strings.
func NeutralizeJSONCommands(doc string) string {
	return neutralize(doc, `\u0023`, "")
}

// neutralize escapes the first '#' of every legacy prefix as hash and, when
// colon is not empty, the first colon of every "::" that starts a line.
func neutralize(s, hash, colon string) string {
	var b strings.Builder
	written := 0
	escape := func(at, size int, with string) {
		b.WriteString(s[written:at])
		b.WriteString(with)
		written = at + size
	}
	lineStart := true
	for i := 0; i < len(s); {
		r, size := utf8.DecodeRuneInString(s[i:])
		switch {
		case lineBreak(r):
			lineStart = true
		case lineStart && (space(r) || ignorable(r)):
		default:
			switch {
			case r == ':' && lineStart && colon != "" && followedBy(s, i+size, ':'):
				escape(i, size, colon)
			case r == '#' && legacyPrefixAt(s, i+size):
				escape(i, size, hash)
			}
			lineStart = false
		}
		i += size
	}
	if written == 0 {
		return s
	}
	b.WriteString(s[written:])
	return b.String()
}

// legacyPrefixAt reports whether the text from i, after a '#', completes
// "##[".
func legacyPrefixAt(s string, i int) bool {
	next, ok := significant(s, i)
	return ok && s[next] == '#' && followedBy(s, next+1, '[')
}

// followedBy reports whether the first significant rune at or after i is
// want.
func followedBy(s string, i int, want byte) bool {
	next, ok := significant(s, i)
	return ok && s[next] == want
}

// significant returns the offset of the first rune at or after i that is not
// ignorable, or false when the line or the text ends first.
func significant(s string, i int) (int, bool) {
	for i < len(s) {
		r, size := utf8.DecodeRuneInString(s[i:])
		if lineBreak(r) || !ignorable(r) {
			return i, !lineBreak(r)
		}
		i += size
	}
	return i, false
}

func lineBreak(r rune) bool {
	switch r {
	case '\n', '\r', '\v', '\f', 0x85, 0x2028, 0x2029:
		return true
	}
	return false
}

// space covers .NET's char.IsWhiteSpace, which the runner's TrimStart uses:
// the Z categories, \t to \r and U+0085.
func space(r rune) bool {
	return unicode.IsSpace(r) || unicode.Is(unicode.Z, r)
}

// ignorable stands for the characters an ICU collation may ignore: controls,
// format characters (soft hyphen, zero-width space and joiners, tags),
// variation selectors and the other default-ignorable code points. It is
// Unicode's list, not ICU's own table.
func ignorable(r rune) bool {
	return unicode.In(r, unicode.Cc, unicode.Cf, unicode.Variation_Selector, unicode.Other_Default_Ignorable_Code_Point)
}
