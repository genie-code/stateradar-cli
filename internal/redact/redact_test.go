package redact

import (
	"encoding/json"
	"reflect"
	"strings"
	"testing"
)

const secret = "sr_SECRETtoken0123456789abcdefghijklmnopqrstu"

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
	escaped := strings.Replace(secret, "S", `S`, 1)
	tests := []struct {
		name, body string
		// want is what the strings decode to; "" means the body is kept as is.
		want string
	}{
		{"plain string", `{"error":"you sent ` + secret + `"}`, `{"error":"you sent [api token]"}`},
		{"escaped in a string", `{"error":"` + escaped + `"}`, `{"error":"[api token]"}`},
		{"in a key", `{"reasons":{"` + secret + `":["x"]}}`, `{"reasons":{"[api token]":["x"]}}`},
		{"deep in arrays", `{"a":[[{"b":"x` + escaped + `y"}]]}`, `{"a":[[{"b":"x[api token]y"}]]}`},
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
			if err := json.Unmarshal([]byte(got), &gotValue); err != nil {
				t.Fatalf("%v: %s", err, got)
			}
			if err := json.Unmarshal([]byte(tt.want), &wantValue); err != nil {
				t.Fatal(err)
			}
			if !reflect.DeepEqual(gotValue, wantValue) {
				t.Errorf("got %s, want %s", got, tt.want)
			}
		})
	}
}

func TestJSON_KeepsABodyWithoutTheSecret(t *testing.T) {
	for _, body := range []string{
		`{"id":18446744073709551615,"name":"café","x":1.50}`,
		`{"id":9007199254740993,"note":"no secret"}`,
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
