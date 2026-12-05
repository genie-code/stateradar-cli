// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package redact

import (
	"bytes"
	"encoding/json"
	"reflect"
	"strings"
	"testing"
)

const secret = "sr_SECRETtoken0123456789abcdefghijklmnopqrstu"

// backslash is built from its code, so no editor or tool can turn the
// escapes below into the characters they stand for.
var backslash = string(rune(92))

// escaped spells the secret's "S" as a JSON escape.
var escaped = strings.Replace(secret, "S", backslash+"u0053", 1)

func TestEscapedFixtureIsAnEscape(t *testing.T) {
	if strings.Contains(escaped, secret) || !strings.Contains(escaped, backslash+"u0053") || len(escaped) != len(secret)+5 {
		t.Fatalf("escaped = %q", escaped)
	}
	var decoded string
	if err := json.Unmarshal([]byte(`"`+escaped+`"`), &decoded); err != nil || decoded != secret {
		t.Fatalf("the escape decodes to %q, %v", decoded, err)
	}
}

func TestString(t *testing.T) {
	tests := []struct {
		name, in, want string
		secrets        []string
	}{
		{"absent", "nothing here", "nothing here", []string{secret}},
		{"whole", "a " + secret + " b", "a [api token] b", []string{secret}},
		{"twice", secret + secret, "[api token][api token]", []string{secret}},
		// "abab" in "ababab" occurs at 0 and 2: replacing only the first
		// would leave "ab", half of the second.
		{"overlapping", "xababab!", "x[api token]!", []string{"abab"}},
		{"overlap then a gap", "abababXabab", "[api token]X[api token]", []string{"abab"}},
		{"several secrets", "one two", "[api token] [api token]", []string{"one", "two"}},
		{"empty secret ignored", "keep", "keep", []string{""}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if got := String(tt.in, tt.secrets...); got != tt.want {
				t.Errorf("String(%q) = %q, want %q", tt.in, got, tt.want)
			}
		})
	}
}

func TestJSON(t *testing.T) {
	tests := []struct {
		name, body string
		// want is what the strings decode to; "" means the body is redacted
		// as bytes.
		want string
	}{
		{"plain string", `{"error":"you sent ` + secret + `"}`, `{"error":"you sent [api token]"}`},
		{"escaped in a string", `{"error":"` + escaped + `"}`, `{"error":"[api token]"}`},
		{"in a key", `{"reasons":{"` + secret + `":["x"]}}`, `{"reasons":{"[api token]":["x"]}}`},
		{"escaped in a key", `{"reasons":{"` + escaped + `":["x"]}}`, `{"reasons":{"[api token]":["x"]}}`},
		{"deep in arrays", `{"a":[[{"b":"x` + escaped + `y"}]]}`, `{"a":[[{"b":"x[api token]y"}]]}`},
		{"a top-level string", `"` + escaped + `"`, `"[api token]"`},
		// The API decoders skip a field they do not know without parsing its
		// number, so a number beyond float64 must not make the body look
		// malformed and leave the escape in.
		{"a number beyond float64", `{"x":1e400,"error":"` + escaped + `"}`, `{"x":1e400,"error":"[api token]"}`},
		{"not JSON", `oops ` + secret, ``},
		{"trailing data", `{"a":"` + secret + `"} {}`, ``},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got := string(JSON([]byte(tt.body), secret))
			if strings.Contains(got, secret) || strings.Contains(got, escaped) {
				t.Fatalf("the secret survived: %s", got)
			}
			if tt.want == "" {
				if got != strings.ReplaceAll(tt.body, secret, Placeholder) {
					t.Errorf("got %s", got)
				}
				return
			}
			var gotValue, wantValue any
			if err := unmarshalNumbers([]byte(got), &gotValue); err != nil {
				t.Fatalf("%v: %s", err, got)
			}
			if err := unmarshalNumbers([]byte(tt.want), &wantValue); err != nil {
				t.Fatal(err)
			}
			if !reflect.DeepEqual(gotValue, wantValue) {
				t.Errorf("got %s, want %s", got, tt.want)
			}
		})
	}
}

func unmarshalNumbers(data []byte, into any) error {
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.UseNumber()
	return dec.Decode(into)
}

func TestJSON_HugeNumberFixtureDecodes(t *testing.T) {
	var known struct {
		Error string `json:"error"`
	}
	if err := json.Unmarshal([]byte(`{"x":1e400,"error":"`+escaped+`"}`), &known); err != nil || known.Error != secret {
		t.Fatalf("a struct decoder reads %q, %v", known.Error, err)
	}
}

// merged is decoded the way the API decoders decode: into structs, which
// take both copies of a key that occurs twice.
type merged struct {
	S struct {
		A string `json:"a"`
		B string `json:"b"`
	} `json:"s"`
	M map[string][]string `json:"m"`
}

func (m merged) holds(secret string) bool {
	if strings.Contains(m.S.A+m.S.B, secret) {
		return true
	}
	for key, values := range m.M {
		if strings.Contains(key+strings.Join(values, ""), secret) {
			return true
		}
	}
	return false
}

// A map keeps only the last copy of a duplicated key; a struct merges both.
// Whatever JSON returns must hold the secret in no copy.
func TestJSON_DuplicatedKeys(t *testing.T) {
	tests := map[string]string{
		"escaped, in the first copy":   `{"s":{"a":"` + escaped + `"},"s":{"b":"x"}}`,
		"plain, in the first copy":     `{"s":{"a":"` + secret + `"},"s":{"b":"x"}}`,
		"escaped, in the second copy":  `{"s":{"a":"x"},"s":{"a":"` + escaped + `"}}`,
		"escaped, in a key of a first": `{"m":{"` + escaped + `":["v"]},"m":{"k":["w"]}}`,
		"escaped, in a value of a map": `{"m":{"k":["` + escaped + `"]},"m":{"j":["w"]}}`,
		"escaped, three levels deep":   `{"s":{"a":"x"},"m":{"k":["y"]},"m":{"k":["` + escaped + `"]},"s":{"b":"z"}}`,
	}
	for name, body := range tests {
		t.Run(name, func(t *testing.T) {
			var before merged
			if err := json.Unmarshal([]byte(body), &before); err != nil || !before.holds(secret) {
				t.Fatalf("the fixture does not decode to the secret: %v", err)
			}
			got := JSON([]byte(body), secret)
			var after merged
			if err := json.Unmarshal(got, &after); err != nil {
				t.Fatalf("%v: %s", err, got)
			}
			if after.holds(secret) {
				t.Errorf("a struct decodes the secret from %s", got)
			}
		})
	}
}

func TestJSON_KeepsABodyWithoutTheSecret(t *testing.T) {
	for _, body := range []string{
		`{"id":18446744073709551615,"name":"caf` + backslash + `u00e9","x":1.50}`,
		`{"id":9007199254740993,"note":"no secret","s":{"a":"` + backslash + `u0041"},"s":{"b":"c"}}`,
		`[0,0,"` + backslash + `u003c"]`,
	} {
		if got := string(JSON([]byte(body), secret)); got != body {
			t.Errorf("JSON(%s) = %s, want it unchanged", body, got)
		}
	}
	// Redacting keeps numbers as written, above 2^53 too.
	body := `{"id":9007199254740993,"error":"` + secret + `"}`
	if got := string(JSON([]byte(body), secret)); !strings.Contains(got, `"id":9007199254740993`) {
		t.Errorf("numbers changed: %s", got)
	}
}

func TestStreamHolds_WellFormedness(t *testing.T) {
	tests := []struct {
		body                string
		wantFound, wantWell bool
	}{
		{`{"a":[1,{"b":{}},[]],"c":null}`, false, true},
		{`"x"`, false, true},
		{`1 2`, false, false},
		{`{"a":1}{"b":2}`, false, false},
		{`{"a":1`, false, false},
		{`{"a":"` + escaped + `"}`, true, true},
		{`{"` + escaped + `":1}`, true, true},
		{`[{"k":"v"},"` + escaped + `"]`, true, true},
	}
	for _, tt := range tests {
		found, well := streamHolds([]byte(tt.body), secret)
		if found != tt.wantFound || (well != tt.wantWell && !found) {
			t.Errorf("streamHolds(%s) = %v, %v; want %v, %v", tt.body, found, well, tt.wantFound, tt.wantWell)
		}
	}
}
