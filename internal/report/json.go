package report

import (
	"encoding/json"
	"io"
)

// WriteJSON writes the report as one JSON document. The encoder escapes
// control characters in server strings and replaces invalid UTF-8.
func WriteJSON(w io.Writer, r Report) error {
	enc := json.NewEncoder(w)
	enc.SetIndent("", "  ")
	return enc.Encode(r)
}
