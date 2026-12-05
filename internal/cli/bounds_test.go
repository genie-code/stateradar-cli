// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"errors"
	"net/http"
	"strings"
	"testing"
	"time"
	"unicode/utf8"
)

// A line on standard error is cut at maxLineRunes, whatever the server sent.
func TestPrinter_LinesAreBounded(t *testing.T) {
	api := newFakeAPI(t)
	api.upload = []reply{{status: http.StatusBadRequest, body: errorBody(strings.Repeat("e", 5000))}}
	r := api.run(t, runOpts{})
	if r.code != ExitError || !strings.Contains(r.stderr, "eee...\n") {
		t.Errorf("exit %d, stderr:\n%s", r.code, r.stderr)
	}
	for line := range strings.SplitSeq(r.stderr, "\n") {
		if n := utf8.RuneCountInString(line); n > maxLineRunes+len("...") {
			t.Errorf("a line of %d runes", n)
		}
	}
}

// failingWriter refuses every write.
type failingWriter struct{}

func (failingWriter) Write([]byte) (int, error) { return 0, errors.New("broken pipe") }

// A run that could not write everything it had to say does not end with 0.
func TestScan_FailedStandardErrorFailsACleanRun(t *testing.T) {
	api := newFakeAPI(t)
	api.upload = []reply{accepted(1)}
	if r := api.run(t, runOpts{args: []string{"scan"}}); r.code != ExitOK {
		t.Fatalf("the run itself exits %d", r.code)
	}
	if r := api.run(t, runOpts{args: []string{"scan"}, stderr: failingWriter{}}); r.code != ExitError {
		t.Errorf("exit %d with standard error failing, want 1", r.code)
	}
}

// No poll waits past --timeout: the last wait is cut to what is left.
func TestScan_PollsNeverWaitPastTheTimeout(t *testing.T) {
	api := newFakeAPI(t)
	api.upload = []reply{accepted(5)}
	api.scans = []reply{ok(scanJSON(5, "running", nil))}

	r := api.run(t, runOpts{args: []string{"scan", "--wait", "--timeout", "60s"}})

	sleeps := r.clock.slept()
	var total time.Duration
	for _, d := range sleeps {
		total += d
	}
	// The fake clock started a moment before the deadline was set.
	if r.code != ExitError || total > 61*time.Second || len(sleeps) == 0 || sleeps[len(sleeps)-1] >= 10*time.Second {
		t.Errorf("exit %d, waits %v (%s in all)", r.code, sleeps, total)
	}
}

func TestScan_FindingsCounts(t *testing.T) {
	full := make([]map[string]any, 200)
	for i := range full {
		full[i] = driftRecord(i+1, "low", nil)
	}
	tests := []struct {
		name      string
		page      string
		wantPages int
		want      []string
		notWant   []string
	}{
		{"one record not shown", driftJSON(2, driftRecord(1, "low", nil)), 1,
			[]string{"acknowledged ones are not listed): 2\n", "1 more detected drift record not shown\n"}, []string{"records not shown"}},
		{"a full page that is all of them", driftJSON(200, full...), 1,
			[]string{"acknowledged ones are not listed): 200\n", "low (200)"}, []string{"not shown"}},
		{"a total below what was sent", driftJSON(1, driftRecord(1, "low", nil), driftRecord(2, "low", nil), driftRecord(3, "low", nil)), 1,
			[]string{"acknowledged ones are not listed): 3\n", "low (3)"}, []string{"not shown"}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			api := newFakeAPI(t)
			api.upload = []reply{accepted(1)}
			api.scans = []reply{ok(endedScan(1, "completed", 1, nil))}
			api.drift = []reply{ok(tt.page)}
			r := api.run(t, runOpts{})
			if got := len(api.requests(http.MethodGet, "/api/v1/drift")); got != tt.wantPages {
				t.Errorf("read %d pages, want %d", got, tt.wantPages)
			}
			for _, want := range tt.want {
				if !strings.Contains(r.stdout, want) {
					t.Errorf("stdout lacks %q:\n%s", want, r.stdout)
				}
			}
			for _, notWant := range tt.notWant {
				if strings.Contains(r.stdout, notWant) {
					t.Errorf("stdout holds %q:\n%s", notWant, r.stdout)
				}
			}
		})
	}
}
