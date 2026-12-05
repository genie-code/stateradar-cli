// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package report

import (
	"encoding/json"
	"reflect"
	"strings"
	"testing"
	"unicode"
	"unicode/utf8"
)

func TestNeutralizeCommands(t *testing.T) {
	tests := []struct {
		name, in, want string
	}{
		{"the review's probe", "::error title=StateRadar::forged annotation (1)", `\x3a:error title=StateRadar::forged annotation (1)`},
		{"after spaces", "  ::add-mask::x y", `  \x3a:add-mask::x y`},
		{"after a tab", "\t::warning::x", "\t" + `\x3a:warning::x`},
		{"after a no-break space", "\u00a0::error::x", "\u00a0" + `\x3a:error::x`},
		{"after an em space", "\u2003::error::x", "\u2003" + `\x3a:error::x`},
		{"after an ideographic space", "\u3000::error::x", "\u3000" + `\x3a:error::x`},
		{"after mixed white space", " \t\u3000 \u00a0::group::x", " \t\u3000 \u00a0" + `\x3a:group::x`},
		{"after a soft hyphen", "\u00ad::error::x", "\u00ad" + `\x3a:error::x`},
		{"soft hyphen between the colons", ":\u00ad:error::x", `\x3a` + "\u00ad:error::x"},
		{"zero-width space between the colons", " :\u200b:error::x", ` \x3a` + "\u200b:error::x"},
		{"tag character between the colons", ":\U000e0001:error::x", `\x3a` + "\U000e0001:error::x"},
		{"second line", "ok\n::error::x", "ok\n" + `\x3a:error::x`},
		{"after a carriage return", "ok\r::error::x", "ok\r" + `\x3a:error::x`},
		{"after CR LF", "ok\r\n  ::error::x", "ok\r\n  " + `\x3a:error::x`},
		{"after a vertical tab", "ok\v::x", "ok\v" + `\x3a:x`},
		{"after a form feed", "ok\f::x", "ok\f" + `\x3a:x`},
		{"after a next line", "ok\u0085::x", "ok\u0085" + `\x3a:x`},
		{"after a line separator", "ok\u2028::x", "ok\u2028" + `\x3a:x`},
		{"after a paragraph separator", "ok\u2029::x", "ok\u2029" + `\x3a:x`},
		{"a line of only two colons", "a\n::\nb", "a\n" + `\x3a:` + "\nb"},
		{"two colons and nothing else", "::", `\x3a:`},
		{"three colons", ":::", `\x3a::`},
		{"four colons", "::::", `\x3a:::`},
		{"one colon", ":", ":"},
		{"colon space colon", ": :x", ": :x"},
		{"empty", "", ""},
		{"no trailing newline", "a\n ::b", "a\n " + `\x3a:b`},
		{"legacy prefix", "##[error]x", `\x23#[error]x`},
		{"legacy prefix mid-line", "see ##[error]x", `see \x23#[error]x`},
		{"three hashes", "###[error]x", `#\x23#[error]x`},
		{"four hashes", "####[x", `##\x23#[x`},
		{"twice in a line", "a##[b]c##[d]", `a\x23#[b]c\x23#[d]`},
		{"soft hyphen between the hashes", "#\u00ad#[error]x", `\x23` + "\u00ad#[error]x"},
		{"zero-width space before the bracket", "##\u200b[error]x", `\x23#` + "\u200b[error]x"},
		{"both forms in a line", "::a ##[b", `\x3a:a \x23#[b`},
		{"IPv6 loopback mid-line", "address ::1", "address ::1"},
		{"IPv6 address", "2001:db8::1", "2001:db8::1"},
		{"IPv6 with a zone", "fe80::1%eth0", "fe80::1%eth0"},
		{"colons mid-word", "a::b", "a::b"},
		{"colons mid-line", "x :: y\nz ::", "x :: y\nz ::"},
		{"one hash", "#[x]", "#[x]"},
		{"space between the hashes", "# #[", "# #["},
		{"no bracket", "## x", "## x"},
		{"bracket first", "[##]", "[##]"},
		{"line break inside the prefix", "#\n#[x", "#\n#[x"},
		{"line break between the colons", ":\n:x", ":\n:x"},
		{"letter before the colons", "x::error::y", "x::error::y"},
		{"escape text already there", `\x3a:x`, `\x3a:x`},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if got := NeutralizeCommands(tt.in); got != tt.want {
				t.Errorf("NeutralizeCommands(%q) = %q, want %q", tt.in, got, tt.want)
			}
		})
	}
}

// Every character .NET's TrimStart removes can stand before a command, so
// every one of them must count as white space before "::".
func TestNeutralizeCommands_DotNetWhiteSpace(t *testing.T) {
	var spaces []rune
	for _, table := range []*unicode.RangeTable{unicode.Zs, unicode.Zl, unicode.Zp} {
		for _, r16 := range table.R16 {
			for r := rune(r16.Lo); r <= rune(r16.Hi); r += rune(r16.Stride) {
				spaces = append(spaces, r)
			}
		}
	}
	spaces = append(spaces, '\t', '\n', '\v', '\f', '\r', 0x85)
	for _, r := range spaces {
		in := "x\n" + string(r) + string(r) + "::error::y"
		if got := NeutralizeCommands(in); runnerSees(got) || !strings.Contains(got, `\x3a:error::y`) {
			t.Errorf("U+%04X: %q", r, got)
		}
	}
}

// Characters an ICU collation may skip are skipped before and inside a prefix.
func TestNeutralizeCommands_IgnorableCharacters(t *testing.T) {
	for _, r := range []rune{0x00, 0x1b, 0xad, 0x34f, 0x61c, 0x180e, 0x200b, 0x200c, 0x200d, 0x2060, 0xfe0f, 0xfeff, 0xe0001, 0xe0100} {
		ign := string(r)
		cases := map[string]string{
			ign + "::x":              ign + `\x3a:x`,
			":" + ign + ":x":         `\x3a` + ign + ":x",
			"#" + ign + "#[x":        `\x23` + ign + "#[x",
			"##" + ign + "[x":        `\x23#` + ign + "[x",
			"a" + ign + "::x":        "a" + ign + "::x",
			"#" + ign + " #[x":       "#" + ign + " #[x",
			ign + " " + ":: x":       ign + " " + `\x3a: x`,
			"2001:db8:" + ign + ":1": "2001:db8:" + ign + ":1",
		}
		for in, want := range cases {
			if got := NeutralizeCommands(in); got != want {
				t.Errorf("U+%04X: NeutralizeCommands(%q) = %q, want %q", r, in, got, want)
			}
		}
	}
}

// commandAlphabet holds every character that matters to the guard or the
// runner, and one that does not.
var commandAlphabet = []string{":", "#", "[", "\n", "\r", " ", "\t", "\u00a0", "\u3000", "\u00ad", "\u200b", "x"}

// commandMotifs are longer pieces that make the interesting cases likely.
var commandMotifs = []string{"::", "##[", "\r\n", "::error::x", "2001:db8::1", "#\u00ad#", ":\u200b:", "\u3000 ", "y"}

// eachCommandCase calls check with every string of up to four characters of
// commandAlphabet, and every sequence of three pieces of both lists.
func eachCommandCase(check func(string)) {
	var walk func(prefix string, depth int)
	walk = func(prefix string, depth int) {
		check(prefix)
		if depth == 0 {
			return
		}
		for _, c := range commandAlphabet {
			walk(prefix+c, depth-1)
		}
	}
	walk("", 4)
	pieces := append(append([]string{}, commandAlphabet...), commandMotifs...)
	for _, a := range pieces {
		for _, b := range pieces {
			for _, c := range pieces {
				check(a + b + c)
			}
		}
	}
}

// unescapeGuard undoes the guard's escapes; the alphabet holds no backslash,
// so on its strings this gives back the input exactly when the guard changed
// nothing but the escaped characters.
func unescapeGuard(s string) string {
	return strings.NewReplacer(`\x3a`, ":", `\x23`, "#", `\u0023`, "#").Replace(s)
}

func TestNeutralizeCommands_NoLineIsLeftACommand(t *testing.T) {
	eachCommandCase(func(in string) {
		got := NeutralizeCommands(in)
		switch {
		case runnerSees(got):
			t.Errorf("NeutralizeCommands(%q) = %q, still a command", in, got)
		case !runnerSees(in) && got != in:
			t.Errorf("NeutralizeCommands(%q) = %q, changed a text with no command", in, got)
		case unescapeGuard(got) != in:
			t.Errorf("NeutralizeCommands(%q) = %q, changed more than the escaped characters", in, got)
		case NeutralizeCommands(got) != got:
			t.Errorf("NeutralizeCommands(%q) = %q, not idempotent: %q", in, got, NeutralizeCommands(got))
		}
	})
}

// The rewrite of a JSON document never changes what it decodes to.
func TestNeutralizeJSONCommands_DecodesAlike(t *testing.T) {
	eachCommandCase(func(s string) {
		doc, err := json.MarshalIndent(map[string][]string{s: {s, "k"}, "k": {s}}, "", "  ")
		if err != nil {
			t.Fatal(err)
		}
		got := NeutralizeJSONCommands(string(escapeControls(doc)))
		var before, after any
		if err := json.Unmarshal(doc, &before); err != nil {
			t.Fatal(err)
		}
		if err := json.Unmarshal([]byte(got), &after); err != nil {
			t.Fatalf("%q: not JSON after the rewrite: %v\n%s", s, err, got)
		}
		switch {
		case !reflect.DeepEqual(before, after):
			t.Errorf("%q: decodes to %v, before the rewrite %v", s, after, before)
		case runnerSees(got):
			t.Errorf("%q: still a command:\n%s", s, got)
		case NeutralizeJSONCommands(got) != got:
			t.Errorf("%q: not idempotent", s)
		}
	})
}

func TestNeutralizeJSONCommands(t *testing.T) {
	tests := []struct{ in, want string }{
		{`"##[error]x"`, `"\u0023#[error]x"`},
		{`"###[x"`, `"#\u0023#[x"`},
		{"\"#\u00ad#[x\"", "\"\\u0023\u00ad#[x\""},
		{`"a\\##[b"`, `"a\\\u0023#[b"`},
		{`  "::error::x": "2001:db8::1"`, `  "::error::x": "2001:db8::1"`},
		{`"#[x] [##]"`, `"#[x] [##]"`},
	}
	for _, tt := range tests {
		if got := NeutralizeJSONCommands(tt.in); got != tt.want {
			t.Errorf("NeutralizeJSONCommands(%q) = %q, want %q", tt.in, got, tt.want)
		}
	}
	var a, b string
	if err := json.Unmarshal([]byte(`"a\\##[b"`), &a); err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal([]byte(`"a\\\u0023#[b"`), &b); err != nil || a != b {
		t.Errorf("%q and %q differ: %v", a, b, err)
	}
}

func FuzzNeutralizeCommands(f *testing.F) {
	for _, seed := range append(append([]string{}, commandProbes...),
		"", "::", ":::", "###[", "a\r::b", "x\n\u3000::y", "2001:db8::1", "#\u200b#\u00ad[", "\xff::", "::\xff##[") {
		f.Add(seed)
	}
	f.Fuzz(func(t *testing.T, in string) {
		got := NeutralizeCommands(in)
		if runnerSees(got) {
			t.Errorf("NeutralizeCommands(%q) = %q, still a command", in, got)
		}
		if NeutralizeCommands(got) != got {
			t.Errorf("NeutralizeCommands(%q) = %q, not idempotent", in, got)
		}
		if !strings.Contains(in, `\`) && unescapeGuard(got) != in {
			t.Errorf("NeutralizeCommands(%q) = %q, changed more than the escaped characters", in, got)
		}
		if !utf8.ValidString(in) {
			return
		}
		doc, err := json.Marshal([]string{in})
		if err != nil {
			t.Fatal(err)
		}
		var before, after []string
		rewritten := NeutralizeJSONCommands(string(doc))
		if err := json.Unmarshal(doc, &before); err != nil {
			t.Fatal(err)
		}
		if err := json.Unmarshal([]byte(rewritten), &after); err != nil || !reflect.DeepEqual(before, after) || runnerSees(rewritten) {
			t.Errorf("JSON of %q: %q, %v", in, rewritten, err)
		}
	})
}
