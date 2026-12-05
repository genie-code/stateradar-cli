// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package client

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"syscall"
	"time"
)

// A GET that failed in a way another try may fix is tried again, up to
// maxTries tries in all. Both kinds of failure draw on the same budget, and a
// 429 or 503 (the server's own wait, see send) does not.
const (
	maxTries = 3
	// retryBase is the wait after the first failed try; each one doubles it.
	// The wait is half of it plus a random part of the other half.
	retryBase = time.Second
)

// requestTimeoutError is the per-request timeout of do: the API did not
// answer within the time given for one request, while the run still had time.
type requestTimeoutError struct {
	after time.Duration
}

func (e *requestTimeoutError) Error() string {
	return fmt.Sprintf("the API did not answer within %s", e.after)
}

// transient returns why try (its answer a, or err when there is none) failed
// in a way that is worth another try, as a line for the progress output, or
// "" when the run should go on with what it got. Only a GET is tried again,
// and not once the run's context is done. The line never holds err's text,
// which can carry server text and addresses.
func transient(ctx context.Context, req request, a *answer, err error) string {
	if req.method != http.MethodGet || ctx.Err() != nil {
		return ""
	}
	if err != nil {
		return transportNote(err)
	}
	if a.status == http.StatusBadGateway || a.status == http.StatusGatewayTimeout {
		return answerNote(a)
	}
	return ""
}

// transportNote is the line for a transport error that is known to be
// transient, or "". The list is closed: an error nobody classified is not
// tried again, a refused connection and a name that does not exist included.
// A name lookup or a TLS handshake that times out, and a handshake the server
// closes or resets, reach the entries below and are tried again.
func transportNote(err error) string {
	if refusedForGood(err) {
		return ""
	}
	var timeout *requestTimeoutError
	var netErr net.Error
	switch {
	case errors.As(err, &timeout):
		return fmt.Sprintf("the API did not answer within %s", timeout.after)
	case errors.Is(err, syscall.ECONNRESET), errors.Is(err, syscall.ECONNABORTED), errors.Is(err, syscall.EPIPE):
		return "the connection was reset"
	case errors.Is(err, io.ErrUnexpectedEOF), errors.Is(err, io.EOF):
		return "the API closed the connection before answering"
	case errors.As(err, &netErr) && netErr.Timeout():
		return "the API did not answer in time"
	}
	return ""
}

// refusedForGood is an error that is never tried again, even when something
// else in its chain looks transient: a refused redirect, an answer that is too
// large, and a failure to verify the server's certificate, or a reply that is
// not TLS, whatever it is joined with. A TLS error alert the server sends is
// not in this list: it is not tried again because no entry of transportNote
// matches it (tls.AlertError is produced only for QUIC, not for a TCP
// connection).
func refusedForGood(err error) bool {
	var verification *tls.CertificateVerificationError
	var unknownAuthority x509.UnknownAuthorityError
	var hostname x509.HostnameError
	var invalid x509.CertificateInvalidError
	var record tls.RecordHeaderError
	return errors.Is(err, ErrRedirect) || errors.Is(err, ErrTooLarge) ||
		errors.As(err, &verification) || errors.As(err, &unknownAuthority) ||
		errors.As(err, &hostname) || errors.As(err, &invalid) ||
		errors.As(err, &record)
}

// backoff is the wait after the failed-th failed try: retryBase doubled once
// for each earlier failure, half of it fixed and the other half drawn by
// c.jitter, so clients that failed together do not come back together.
func (c *Client) backoff(failed int) time.Duration {
	base := retryBase << (failed - 1)
	return base/2 + c.jitter(base/2)
}
