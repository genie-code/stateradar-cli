// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package report

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"unicode"
	"unicode/utf8"
)

// WriteJSON writes the report as one JSON document. encoding/json escapes
// only the C0 controls and U+2028 and U+2029, and replaces invalid UTF-8 with
// U+FFFD; the document is then rewritten so that DEL, the C1 controls and
// the Unicode bidirectional controls are \u escapes too, and so is the
// first '#' of a "##[" (NeutralizeJSONCommands). Those runes appear only
// inside strings, and an escape decodes to the same rune, so the document
// means exactly what it did, none of the controls reaches a terminal that
// prints it, and no string completes a legacy workflow command.
func WriteJSON(w io.Writer, r Report) error {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetIndent("", "  ")
	if err := enc.Encode(r); err != nil {
		return err
	}
	_, err := io.WriteString(w, NeutralizeJSONCommands(string(escapeControls(buf.Bytes()))))
	return err
}

func escapeControls(doc []byte) []byte {
	out := make([]byte, 0, len(doc))
	for i := 0; i < len(doc); {
		r, size := utf8.DecodeRune(doc[i:])
		switch {
		case r == utf8.RuneError && size == 1:
			out = append(out, `\ufffd`...)
		case r == 0x7f || (r >= 0x80 && r <= 0x9f) || unicode.Is(unicode.Bidi_Control, r):
			out = fmt.Appendf(out, `\u%04x`, r)
		default:
			out = append(out, doc[i:i+size]...)
		}
		i += size
	}
	return out
}
