// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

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
// object keys included.
//
// What it returns is what the API decoders read, so every string they can
// decode from it must have been examined. A plain search of the bytes is not
// enough, since JSON can spell a character as a \u escape, and a decoded tree
// is not enough either: a map keeps only the last copy of a key that occurs
// twice, while encoding/json decoding into a struct merges both copies. So
// the body is examined as a stream of tokens, which visits every key and
// every string, duplicates included, and builds nothing:
//
//   - nothing decodes to the secret: the body is returned as it is;
//   - something does: the body is decoded, redacted and encoded again, and
//     that is returned, never the original, even when the redacted tree no
//     longer shows where the secret was (a duplicate it dropped);
//   - the body is not exactly one JSON value, or cannot be rebuilt: it is
//     redacted as bytes. The decoders refuse such a body as a whole, so none
//     of its strings reaches the output.
func JSON(body []byte, secret string) []byte {
	if secret == "" {
		return body
	}
	if !bytes.Contains(body, []byte(secret)) && !bytes.Contains(body, []byte(`\u`)) {
		return body
	}
	found, wellFormed := streamHolds(body, secret)
	switch {
	case !wellFormed:
		return []byte(String(string(body), secret))
	case !found:
		return body
	}
	return rebuilt(body, secret)
}

// streamHolds reports whether any key or string of body decodes to
// something holding secret, and whether body is exactly one JSON value. It
// stops at the first find. Token returns keys as strings too, so the one
// check covers both.
func streamHolds(body []byte, secret string) (found, wellFormed bool) {
	dec := json.NewDecoder(bytes.NewReader(body))
	// Numbers are left unparsed: one out of float64's range would otherwise
	// fail here, while the API decoders skip it in a field they do not know.
	dec.UseNumber()
	depth, values := 0, 0
	for {
		tok, err := dec.Token()
		if errors.Is(err, io.EOF) {
			return false, values == 1
		}
		if err != nil {
			return false, false
		}
		switch t := tok.(type) {
		case json.Delim:
			if t == '{' || t == '[' {
				depth++
				continue
			}
			depth--
		case string:
			if strings.Contains(t, secret) {
				return true, true
			}
		}
		if depth == 0 {
			values++
		}
	}
}

// rebuilt decodes body, redacts every string and key, and encodes it again;
// it falls back to redacting the bytes when that fails.
func rebuilt(body []byte, secret string) []byte {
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
	out, err := json.Marshal(walk(value, secret))
	if err != nil {
		return []byte(String(string(body), secret))
	}
	return out
}

// walk redacts every string and key in a decoded JSON value.
func walk(value any, secret string) any {
	switch v := value.(type) {
	case string:
		return String(v, secret)
	case []any:
		for i, element := range v {
			v[i] = walk(element, secret)
		}
		return v
	case map[string]any:
		out := make(map[string]any, len(v))
		for key, element := range v {
			out[String(key, secret)] = walk(element, secret)
		}
		return out
	default:
		return value
	}
}
