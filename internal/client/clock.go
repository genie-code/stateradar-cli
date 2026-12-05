// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package client

import (
	"context"
	"time"
)

// Clock is the time the client waits by: waits between retries and polls go
// through Sleep, so tests can run them without sleeping.
type Clock interface {
	Now() time.Time
	// Sleep waits d, or until ctx ends, and then returns ctx's error.
	Sleep(ctx context.Context, d time.Duration) error
}

// RealClock is the wall clock.
type RealClock struct{}

// Now returns the current time.
func (RealClock) Now() time.Time { return time.Now() }

// Sleep waits d or until ctx is done.
func (RealClock) Sleep(ctx context.Context, d time.Duration) error {
	timer := time.NewTimer(d)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-timer.C:
		return nil
	}
}
