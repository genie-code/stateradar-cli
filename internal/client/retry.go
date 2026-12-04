package client

import (
	"context"
	"fmt"
	"net/http"
	"strconv"
	"strings"
	"time"
)

// Waits for a 429 or 503. The API sends Retry-After with both; an answer
// without one, or with one that cannot be read, waits defaultRetryWait, and
// no wait is shorter than minRetryWait or longer than maxRetryWait, so a
// broken or hostile value can neither spin the client nor park it.
const (
	defaultRetryWait = 30 * time.Second
	minRetryWait     = time.Second
	maxRetryWait     = 120 * time.Second
)

// send sends req until the answer is neither 429 nor 503, waiting between
// attempts as the server asks. It gives up, with ErrTimeout, as soon as a
// wait would run past ctx's deadline, the run's --timeout.
func (c *Client) send(ctx context.Context, req request) (*answer, error) {
	for {
		a, err := c.do(ctx, req)
		if err != nil {
			return nil, err
		}
		if a.status != http.StatusTooManyRequests && a.status != http.StatusServiceUnavailable {
			return a, nil
		}
		wait := retryAfter(a.header, c.clock.Now())
		note := fmt.Sprintf("the API answered %d", a.status)
		if text := a.errorText(); text != "" {
			note += " (" + text + ")"
		}
		if err := c.pause(ctx, wait, note); err != nil {
			return nil, err
		}
	}
}

// pause waits d, saying why, unless that would run past ctx's deadline.
func (c *Client) pause(ctx context.Context, d time.Duration, why string) error {
	if deadline, ok := ctx.Deadline(); ok && c.clock.Now().Add(d).After(deadline) {
		return fmt.Errorf("%w: %s, and waiting %s more would pass it", ErrTimeout, why, d)
	}
	c.progress(fmt.Sprintf("%s; retrying in %s", why, d))
	return c.clock.Sleep(ctx, d)
}

// retryAfter reads a Retry-After header, seconds or an HTTP date (RFC 9110,
// section 10.2.3), bounded to [minRetryWait, maxRetryWait].
func retryAfter(header http.Header, now time.Time) time.Duration {
	value := strings.TrimSpace(header.Get("Retry-After"))
	wait := defaultRetryWait
	if seconds, err := strconv.ParseUint(value, 10, 32); err == nil {
		wait = time.Duration(seconds) * time.Second
	} else if at, err := http.ParseTime(value); err == nil {
		wait = at.Sub(now)
	}
	return min(max(wait, minRetryWait), maxRetryWait)
}
