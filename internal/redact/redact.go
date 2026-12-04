// Package redact takes the API token out of text before anything else
// happens to it. A server can send the token back inside any string (a
// resource value that holds it, an error message), and once such a string is
// cut, escaped or reformatted a plain search no longer finds all of it, so
// redaction comes first: on every answer body as it arrives, and again on
// everything the CLI writes.
package redact

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"strings"
)

// Placeholder stands in for a redacted secret.
const Placeholder = "[api token]"

// String replaces every occurrence of each secret in s with Placeholder.
// Occurrences that overlap are replaced as one, so no part of either is
// left. Empty secrets are ignored.
func String(s string, secrets ...string) string {
	for _, secret := range secrets {
		s = one(s, secret)
	}
	return s
}

func one(s, secret string) string {
	if secret == "" || !strings.Contains(s, secret) {
		return s
	}
	var b strings.Builder
	written := 0
	runStart, runEnd := -1, -1
	for from := 0; from <= len(s)-len(secret); {
		i := strings.Index(s[from:], secret)
		if i < 0 {
			break
		}
		i += from
		if runEnd >= 0 && i < runEnd {
			runEnd = i + len(secret)
		} else {
			if runEnd >= 0 {
				b.WriteString(s[written:runStart])
				b.WriteString(Placeholder)
				written = runEnd
			}
			runStart, runEnd = i, i+len(secret)
		}
		from = i + 1
	}
	b.WriteString(s[written:runStart])
	b.WriteString(Placeholder)
	b.WriteString(s[runEnd:])
	return b.String()
}

// JSON returns body with secret taken out of every string it decodes to,
// object keys included. JSON can spell a character as a \u escape, so a
// search of the raw bytes is not enough: a body that holds an escape is
// decoded, redacted and encoded again. A body that is not one JSON value is
// redacted as bytes; the caller refuses it anyway. The body is returned
// unchanged when nothing in it decodes to the secret.
func JSON(body []byte, secret string) []byte {
	if secret == "" {
		return body
	}
	if !bytes.Contains(body, []byte(secret)) && !bytes.Contains(body, []byte(`\u`)) {
		return body
	}
	dec := json.NewDecoder(bytes.NewReader(body))
	// Numbers stay as written, so ids above 2^53 survive the round trip.
	dec.UseNumber()
	var value any
	if err := dec.Decode(&value); err != nil {
		return []byte(String(string(body), secret))
	}
	if _, err := dec.Token(); !errors.Is(err, io.EOF) {
		return []byte(String(string(body), secret))
	}
	redacted, changed := walk(value, secret)
	if !changed {
		return body
	}
	out, err := json.Marshal(redacted)
	if err != nil {
		return []byte(String(string(body), secret))
	}
	return out
}

// walk redacts every string in a decoded JSON value and reports whether it
// changed any.
func walk(value any, secret string) (any, bool) {
	switch v := value.(type) {
	case string:
		r := String(v, secret)
		return r, r != v
	case []any:
		changed := false
		for i, element := range v {
			var c bool
			v[i], c = walk(element, secret)
			changed = changed || c
		}
		return v, changed
	case map[string]any:
		changed := false
		out := make(map[string]any, len(v))
		for key, element := range v {
			r, c := walk(element, secret)
			k := String(key, secret)
			out[k] = r
			changed = changed || c || k != key
		}
		return out, changed
	default:
		return value, false
	}
}
