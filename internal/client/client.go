// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

// Package client talks to the StateRadar API with a machine API token: the
// state upload, the scan's status and the project's drift records, three of
// the five routes a token may call (DEVELOPMENT.md names the other two). It
// owns the HTTP rules: the token goes only to the configured origin,
// redirects are refused, every answer is read up to a bound, and 429 and 503
// are retried as the server asks, within the run's deadline. A GET is also
// tried again, up to 3 tries in all, after a 502 or 504 or a transport error
// known to be transient.
package client

import (
	"math/rand/v2"
	"net/http"
	"net/url"
	"time"
)

const (
	// defaultRequestTimeout bounds a GET.
	defaultRequestTimeout = 30 * time.Second
	// defaultUploadTimeout bounds an upload. The server gives a request body
	// 2 minutes and its answer 30 seconds more, so a longer wait would only
	// wait for a connection the server already gave up.
	defaultUploadTimeout = 3 * time.Minute
)

// Options configure a Client.
type Options struct {
	// BaseURL is the deployment's origin, as ParseBaseURL returns it.
	BaseURL *url.URL
	// Token is the API token; it is sent only in the Authorization header of
	// requests to BaseURL.
	Token     string
	UserAgent string
	// Clock is RealClock unless a test sets one.
	Clock Clock
	// Progress receives a line for each wait and retry; nil drops them. The
	// lines can hold server text, so the receiver sanitizes them. A line about
	// a transport error holds a fixed phrase, never the error's own text.
	Progress func(string)
	// RequestTimeout and UploadTimeout default to 30 seconds and 3 minutes.
	RequestTimeout time.Duration
	UploadTimeout  time.Duration
}

// Client is a StateRadar API client for one deployment and one token.
type Client struct {
	base           url.URL
	token          string
	userAgent      string
	http           *http.Client
	clock          Clock
	progress       func(string)
	requestTimeout time.Duration
	uploadTimeout  time.Duration
	// jitter returns a duration in [0, limit]; tests replace it.
	jitter func(limit time.Duration) time.Duration
}

// New returns a client for opts.
func New(opts Options) *Client {
	c := &Client{
		base:           url.URL{Scheme: opts.BaseURL.Scheme, Host: opts.BaseURL.Host},
		token:          opts.Token,
		userAgent:      opts.UserAgent,
		clock:          opts.Clock,
		progress:       opts.Progress,
		requestTimeout: opts.RequestTimeout,
		uploadTimeout:  opts.UploadTimeout,
		jitter:         randomJitter,
	}
	if c.clock == nil {
		c.clock = RealClock{}
	}
	if c.progress == nil {
		c.progress = func(string) {}
	}
	if c.requestTimeout <= 0 {
		c.requestTimeout = defaultRequestTimeout
	}
	if c.uploadTimeout <= 0 {
		c.uploadTimeout = defaultUploadTimeout
	}
	// The default transport's proxy settings (HTTPS_PROXY, NO_PROXY) and TLS
	// verification stay as they are; nothing here can turn verification off.
	c.http = &http.Client{
		Transport:     http.DefaultTransport.(*http.Transport).Clone(),
		Timeout:       max(c.requestTimeout, c.uploadTimeout),
		CheckRedirect: refuseRedirect,
	}
	return c
}

// randomJitter is a whole number of milliseconds in [0, limit].
func randomJitter(limit time.Duration) time.Duration {
	//nolint:gosec // jitter between retries, not security
	return jitterBetween(rand.Int64N, limit)
}

// jitterBetween scales draw, which returns a number in [0, n), to whole
// milliseconds in [0, limit]; a limit under a millisecond gives 0.
func jitterBetween(draw func(n int64) int64, limit time.Duration) time.Duration {
	if limit < time.Millisecond {
		return 0
	}
	return time.Duration(draw(int64(limit/time.Millisecond)+1)) * time.Millisecond
}

func refuseRedirect(*http.Request, []*http.Request) error {
	return ErrRedirect
}
