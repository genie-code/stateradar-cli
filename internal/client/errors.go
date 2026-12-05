// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package client

import (
	"errors"
	"fmt"
	"net/http"
)

var (
	// ErrTokenRejected is every 401: the API gives one answer for an unknown,
	// malformed, revoked or expired token, and for a token whose project or
	// organization was deleted.
	ErrTokenRejected = errors.New("token rejected or expired, create a new one")
	// ErrProjectNotFound is a 404 for the project: it does not exist, or the
	// token belongs to another project, which the API answers alike.
	ErrProjectNotFound = errors.New("project not found, or the API token is not a token of this project")
	// ErrScanNotFound is a 404 for the scan.
	ErrScanNotFound = errors.New("scan not found")
	// ErrRedirect is an answer that redirects. The API never redirects, and
	// following one could carry the token or the state somewhere else.
	ErrRedirect = errors.New("the API answered with a redirect, which is never followed")
	// ErrTooLarge is an answer larger than any the API sends.
	ErrTooLarge = errors.New("the API's answer is larger than expected")
	// ErrTimeout is a wait that would run past the run's --timeout.
	ErrTimeout = errors.New("the --timeout budget ran out")
)

// APIError is an answer with a status this CLI does not handle itself.
// Message is the server's error text, untrusted: sanitize it before printing.
type APIError struct {
	Status  int
	Message string
}

func (e *APIError) Error() string {
	text := fmt.Sprintf("the API answered %d %s", e.Status, http.StatusText(e.Status))
	if e.Message != "" {
		text += ": " + e.Message
	}
	return text
}
