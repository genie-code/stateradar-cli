// Package client talks to the StateRadar API with a machine API token: the
// state upload, the scan's status and the project's drift records, three of
// the four routes a token may call. It owns the HTTP rules: the token goes only to the
// configured origin, redirects are refused, every answer is read up to a
// bound, and 429 and 503 are retried as the server asks, within the run's
// deadline.
package client

import (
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
	// lines can hold server text, so the receiver sanitizes them.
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

func refuseRedirect(*http.Request, []*http.Request) error {
	return ErrRedirect
}
