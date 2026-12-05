// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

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

// send sends req and returns its answer. A 429 or 503 is sent again after the
// wait the server asks for, as often as the run's deadline allows. A GET that
// failed in a way another try may fix (see transient) is sent again after a
// short backoff, up to maxTries tries in all; the last failure is returned as
// it came. Either way it gives up, with ErrTimeout, as soon as a wait would
// run past ctx's deadline, the run's --timeout.
func (c *Client) send(ctx context.Context, req request) (*answer, error) {
	failed := 0
	for {
		a, err := c.do(ctx, req)
		if err == nil && (a.status == http.StatusTooManyRequests || a.status == http.StatusServiceUnavailable) {
			if err := c.pause(ctx, retryAfter(a.header, c.clock.Now()), answerNote(a)); err != nil {
				return nil, err
			}
			continue
		}
		why := transient(ctx, req, a, err)
		if why == "" {
			return a, err
		}
		failed++
		if failed == maxTries {
			return a, err
		}
		if err := c.pause(ctx, c.backoff(failed), fmt.Sprintf("%s on try %d of %d", why, failed, maxTries)); err != nil {
			return nil, err
		}
	}
}

// answerNote says what an answer was, with the server's error text when it
// sent one. The text is untrusted: the receiver of the progress line
// sanitizes it.
func answerNote(a *answer) string {
	note := fmt.Sprintf("the API answered %d", a.status)
	if text := a.errorText(); text != "" {
		note += " (" + text + ")"
	}
	return note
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
