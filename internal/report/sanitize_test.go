// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package report

import "testing"

func TestSanitize(t *testing.T) {
	tests := []struct {
		name, in, want string
	}{
		{"plain", "aws_s3_bucket.logs", "aws_s3_bucket.logs"},
		{"non-ASCII text", "Bucket für Lögs 日本", "Bucket für Lögs 日本"},
		{"ESC sequence", "a\x1b[31mred", `a\x1b[31mred`},
		{"OSC title", "\x1b]0;pwned\x07", `\x1b]0;pwned\x07`},
		{"newline and CR", "one\r\ntwo", `one\x0d\x0atwo`},
		{"tab and NUL", "a\tb\x00", `a\x09b\x00`},
		{"DEL", "a\x7fb", `a\x7fb`},
		{"C1 CSI", "a\u009b31m", `a\u009b31m`},
		{"C1 NEL and ST", "\u0085\u009c", `\u0085\u009c`},
		{"bidi override", "user\u202etxt.exe", `user\u202etxt.exe`},
		{"bidi isolate", "\u2066x\u2069", `\u2066x\u2069`},
		{"invalid UTF-8", "a\xffb\xc3", `a\xffb\xc3`},
		{"8-bit CSI byte", "a\x9b31m", `a\x9b31m`},
		{"backslash kept", `C:\path`, `C:\path`},
		{"last C0 and first printable", "\x1f ", `\x1f `},
		{"last C1 and first after it", "\u009f\u00a0", `\u009f` + "\u00a0"},
		{"first C1", "~\u0080", `~\u0080`},
		{"line separator", "x\u2028result: completed", `x\u2028result: completed`},
		{"paragraph separator", "x\u2029y", `x\u2029y`},
		{"just around the separators", "\u2027\u202a", "\u2027" + `\u202a`},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if got := Sanitize(tt.in); got != tt.want {
				t.Errorf("Sanitize(%q) = %q, want %q", tt.in, got, tt.want)
			}
		})
	}
}

func TestTruncate(t *testing.T) {
	tests := []struct {
		in    string
		limit int
		want  string
	}{
		{"short", 80, "short"},
		{"exactly", 7, "exactly"},
		{"exactly!", 7, "exactly..."},
		{"", 0, ""},
		{"x", 0, "..."},
		{"abcdefgh", 3, "abc..."},
		{"äöüß", 2, "äö..."},
		{"a\x1bbc", 2, "a\x1b..."},
	}
	for _, tt := range tests {
		if got := Truncate(tt.in, tt.limit); got != tt.want {
			t.Errorf("Truncate(%q, %d) = %q, want %q", tt.in, tt.limit, got, tt.want)
		}
	}
	if got := Clean("\x1b[31m"+string(make([]byte, 100)), 3); got != `\x1b[3...` {
		t.Errorf("Clean cut %q", got)
	}
}
