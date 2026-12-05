// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package client

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"strconv"
	"time"

	"github.com/genie-code/stateradar-cli/internal/api"
)

// Polling a scan: the first look after pollFirst, then twice as long each
// time up to pollMax, as the API's description of GET /scans/{id} asks. Right
// after the upload another instance may not know the scan yet (a rolling
// deploy), so a 404 is retried until the scan was seen once or for
// notFoundGrace.
const (
	pollFirst     = 2 * time.Second
	pollMax       = 10 * time.Second
	notFoundGrace = 30 * time.Second
)

// GetScan reads scan scanID of projectID.
func (c *Client) GetScan(ctx context.Context, projectID, scanID uint64) (api.Scan, error) {
	a, err := c.send(ctx, request{
		method:  http.MethodGet,
		path:    "/scans/" + strconv.FormatUint(scanID, 10),
		limit:   maxBodyBytes,
		timeout: c.requestTimeout,
	})
	if err != nil {
		return api.Scan{}, err
	}
	if a.status != http.StatusOK {
		return api.Scan{}, statusError(a, ErrScanNotFound)
	}
	return api.DecodeScan(a.body, projectID, scanID)
}

// WaitScan polls scan scanID until it ends, and returns its final record.
// observe is called with every record read.
func (c *Client) WaitScan(ctx context.Context, projectID, scanID uint64, observe func(api.Scan)) (api.Scan, error) {
	interval := pollFirst
	graceEnds := c.clock.Now().Add(notFoundGrace)
	seen := false
	for {
		if err := c.pollPause(ctx, interval); err != nil {
			return api.Scan{}, err
		}
		interval = min(interval*2, pollMax)
		scan, err := c.GetScan(ctx, projectID, scanID)
		if errors.Is(err, ErrScanNotFound) && !seen && c.clock.Now().Before(graceEnds) {
			c.progress(fmt.Sprintf("scan %d is not found yet; looking again", scanID))
			continue
		}
		if err != nil {
			return api.Scan{}, err
		}
		seen = true
		observe(scan)
		if api.Terminal(scan.Status) {
			return scan, nil
		}
	}
}

// pollPause waits d before the next poll, but never past ctx's deadline: the
// wait is cut to what is left of it, and once nothing is left it returns
// ErrTimeout instead of polling.
func (c *Client) pollPause(ctx context.Context, d time.Duration) error {
	if deadline, ok := ctx.Deadline(); ok {
		left := deadline.Sub(c.clock.Now())
		if left <= 0 {
			return ErrTimeout
		}
		d = min(d, left)
	}
	return c.clock.Sleep(ctx, d)
}
