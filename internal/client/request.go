// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package client

import (
	"context"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"time"

	"github.com/genie-code/stateradar-cli/internal/api"
	"github.com/genie-code/stateradar-cli/internal/redact"
)

// Bounds on the answers read into memory: a drift record page holds up to
// 200 records of up to 1000 changed fields each, every other answer one
// record.
const (
	maxBodyBytes     = 1 << 20
	maxListBodyBytes = 16 << 20
)

// request is one API call. Only a path and a query can be given, so every
// request goes to the client's own origin.
type request struct {
	method string
	// path is below /api/v1.
	path  string
	query url.Values
	// body returns a fresh reader for each attempt; nil for no body.
	body          func() io.Reader
	contentLength int64
	contentType   string
	limit         int64
	timeout       time.Duration
}

// answer is a response read in full.
type answer struct {
	status int
	header http.Header
	body   []byte
}

// errorText is the server's error message in an error answer, or "".
func (a *answer) errorText() string {
	return api.ErrorMessage(a.body)
}

// do sends req once and reads its answer.
func (c *Client) do(parent context.Context, req request) (*answer, error) {
	ctx, cancel := context.WithTimeout(parent, req.timeout)
	defer cancel()

	target := c.base
	target.Path = "/api/v1" + req.path
	target.RawQuery = req.query.Encode()
	var body io.Reader
	if req.body != nil {
		body = req.body()
	}
	httpReq, err := http.NewRequestWithContext(ctx, req.method, target.String(), body)
	if err != nil {
		return nil, fmt.Errorf("building the request: %w", err)
	}
	if req.body != nil {
		httpReq.ContentLength = req.contentLength
		httpReq.Header.Set("Content-Type", req.contentType)
	}
	httpReq.Header.Set("Authorization", "Bearer "+c.token)
	httpReq.Header.Set("Accept", "application/json")
	httpReq.Header.Set("User-Agent", c.userAgent)

	resp, err := c.http.Do(httpReq)
	if err != nil {
		if parent.Err() == nil && ctx.Err() != nil {
			return nil, &requestTimeoutError{after: req.timeout}
		}
		return nil, err
	}
	data, readErr := io.ReadAll(io.LimitReader(resp.Body, req.limit+1))
	closeErr := resp.Body.Close()
	if readErr != nil {
		return nil, fmt.Errorf("reading the API's answer: %w", readErr)
	}
	if closeErr != nil {
		return nil, fmt.Errorf("closing the API's answer: %w", closeErr)
	}
	if int64(len(data)) > req.limit {
		return nil, ErrTooLarge
	}
	// First, before any of it is decoded, cut, escaped or printed: a server
	// can send the token back in any string, and a cut one is no longer found.
	data = redact.JSON(data, c.token)
	return &answer{status: resp.StatusCode, header: resp.Header, body: data}, nil
}

// statusError is the error for an answer the caller does not handle;
// notFound is what a 404 means for this request.
func statusError(a *answer, notFound error) error {
	switch {
	case a.status == http.StatusUnauthorized:
		return ErrTokenRejected
	case a.status == http.StatusNotFound:
		return notFound
	// net/http hands back a 307 or 308 to a request whose body it cannot
	// send again instead of calling CheckRedirect.
	case a.status >= 300 && a.status < 400:
		return ErrRedirect
	default:
		return &APIError{Status: a.status, Message: a.errorText()}
	}
}
