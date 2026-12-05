// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

// Package api holds the StateRadar API's response shapes as this CLI reads
// them, and their decoding. The contract is the StateRadar API's answers on
// the routes a machine API token may call (the upload, the scan record and
// the drift record list), which DEVELOPMENT.md lists. Unknown fields are
// ignored, so a newer server stays readable, but a body that is not JSON,
// holds a field of the wrong type, or lacks a field a verdict depends on is
// an error: it must never read as "no drift".
package api

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
)

// ErrMalformed marks a response this CLI cannot trust.
var ErrMalformed = errors.New("malformed API response")

// envelope is the wrapper of every answer:
// {"success": bool, "message": string, "data": object, "error": string}.
type envelope struct {
	Success *bool           `json:"success"`
	Data    json.RawMessage `json:"data"`
	Error   string          `json:"error"`
}

// decodeData decodes the data object of a successful answer into into.
func decodeData(body []byte, into any) error {
	var env envelope
	if err := json.Unmarshal(body, &env); err != nil {
		return fmt.Errorf("%w: %w", ErrMalformed, err)
	}
	if env.Success == nil || !*env.Success {
		return fmt.Errorf("%w: success is not true", ErrMalformed)
	}
	if len(env.Data) == 0 || bytes.Equal(env.Data, []byte("null")) {
		return fmt.Errorf("%w: no data", ErrMalformed)
	}
	if err := json.Unmarshal(env.Data, into); err != nil {
		return fmt.Errorf("%w: %w", ErrMalformed, err)
	}
	return nil
}

// ErrorMessage returns the error text of an error answer, or "" when the body
// is not one. The text is the server's and untrusted: sanitize it before it
// reaches a terminal.
func ErrorMessage(body []byte) string {
	var env envelope
	if err := json.Unmarshal(body, &env); err != nil {
		return ""
	}
	return env.Error
}
