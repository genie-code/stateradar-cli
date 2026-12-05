// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"net/http"
	"testing"
	"time"
)

// The exit numbers are an interface: CI jobs test for them. They are written
// out here as the README documents them, not taken from the constants.
func TestExitNumbersAreTheDocumentedOnes(t *testing.T) {
	tests := []struct {
		name  string
		args  []string
		scan  reply
		drift int
		want  int
	}{
		{"accepted without --wait", []string{"scan"}, reply{}, 0, 0},
		{"completed without drift", []string{"scan", "--wait", "--fail-on-drift"}, ok(endedScan(1, "completed", 0, nil)), 0, 0},
		{"partial without the gate", []string{"scan", "--wait"}, ok(endedScan(1, "partial", 0, nil)), 0, 0},
		{"a usage error", []string{"scan", "--fail-on-drift"}, reply{}, 0, 1},
		{"drift under the gate", []string{"scan", "--wait", "--fail-on-drift"}, ok(endedScan(1, "completed", 2, nil)), 2, 2},
		{"failed", []string{"scan", "--wait"}, ok(endedScan(1, "failed", 0, map[string]any{"status_reason": "internal_error"})), 0, 3},
		{"cancelled", []string{"scan", "--wait"}, ok(endedScan(1, "cancelled", 0, map[string]any{"status_reason": "superseded"})), 0, 3},
		{"partial under the gate", []string{"scan", "--wait", "--fail-on-drift"}, ok(endedScan(1, "partial", 0, nil)), 0, 3},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			api := newFakeAPI(t)
			api.upload = []reply{accepted(1)}
			api.scans = []reply{tt.scan}
			api.drift = []reply{ok(driftJSON(tt.drift))}
			if r := api.run(t, runOpts{args: tt.args}); r.code != tt.want {
				t.Errorf("exit %d, want %d; stderr:\n%s", r.code, tt.want, r.stderr)
			}
		})
	}
}

// A 404 for the scan is waited out for 30 seconds after the upload, no more
// and no less. Polls come at 2, 6, 14, 24 and 34 seconds.
func TestScan_NotFoundGraceIsThirtySeconds(t *testing.T) {
	notFound := reply{status: http.StatusNotFound, body: errorBody("Scan not found")}
	found := ok(endedScan(1, "completed", 0, nil))
	tests := []struct {
		name   string
		misses int
		want   int
	}{
		{"found at 34 s after misses up to 24 s", 4, 0},
		{"a miss at 34 s ends the wait", 5, 1},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			api := newFakeAPI(t)
			api.upload = []reply{accepted(1)}
			for range tt.misses {
				api.scans = append(api.scans, notFound)
			}
			api.scans = append(api.scans, found)
			api.drift = []reply{ok(driftJSON(0))}
			if r := api.run(t, runOpts{}); r.code != tt.want {
				t.Errorf("exit %d, want %d; stderr:\n%s", r.code, tt.want, r.stderr)
			}
		})
	}
}

// Without --timeout a run waits 15 minutes in all, and not longer.
func TestScan_DefaultTimeoutIsFifteenMinutes(t *testing.T) {
	api := newFakeAPI(t)
	api.upload = []reply{accepted(5)}
	api.scans = []reply{ok(scanJSON(5, "running", nil))}

	r := api.run(t, runOpts{args: []string{"scan", "--wait"}})

	var total time.Duration
	for _, d := range r.clock.slept() {
		total += d
	}
	if r.code != 1 || total < 15*time.Minute-time.Second || total > 15*time.Minute+time.Second {
		t.Errorf("exit %d after waiting %s, want 1 after 15m", r.code, total)
	}
}
