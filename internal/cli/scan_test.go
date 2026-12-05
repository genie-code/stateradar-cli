// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"encoding/json"
	"net/http"
	"slices"
	"strings"
	"testing"
	"time"
)

func TestScan_HappyPathPollsAndReportsFindings(t *testing.T) {
	api := newFakeAPI(t)
	api.upload = []reply{accepted(42)}
	api.scans = []reply{
		ok(scanJSON(42, "queued", nil)),
		ok(scanJSON(42, "running", nil)),
		ok(endedScan(42, "completed", 2, nil)),
	}
	api.drift = []reply{ok(driftJSON(2,
		driftRecord(5, "medium", map[string]any{"resource_name": "assets"}),
		driftRecord(6, "critical", map[string]any{"resource_name": "logs"}),
	))}

	r := api.run(t, runOpts{})

	if r.code != ExitOK {
		t.Fatalf("exit %d, want 0; stderr:\n%s", r.code, r.stderr)
	}
	for _, want := range []string{
		"scan 42 of project 7: completed",
		"checked 4 of 5 resource types (0 failed, 1 unsupported)",
		"resources compared: 12, drifted: 2",
		"unsupported types: 1 (random_id)",
		"detected drift records of project 7 (from this scan and earlier ones; acknowledged ones are not listed): 2",
		"critical (1)\n  aws_s3_bucket logs [region eu-west-1, id logs-bucket]: modified\n    acl: private -> public-read\n",
		"medium (1)\n  aws_s3_bucket assets",
		"result: completed (exit 0)",
	} {
		if !strings.Contains(r.stdout, want) {
			t.Errorf("stdout lacks %q:\n%s", want, r.stdout)
		}
	}
	if strings.Index(r.stdout, "critical (1)") > strings.Index(r.stdout, "medium (1)") {
		t.Errorf("critical findings are not listed before medium ones:\n%s", r.stdout)
	}
	for _, want := range []string{"scan 42: queued", "scan 42: running", "scan 42: completed"} {
		if strings.Count(r.stderr, want+"\n") != 1 {
			t.Errorf("stderr should say %q once:\n%s", want, r.stderr)
		}
	}
	if got := len(api.requests(http.MethodGet, "/api/v1/scans/42")); got != 3 {
		t.Errorf("polled %d times, want 3", got)
	}
	drift := api.requests(http.MethodGet, "/api/v1/drift")
	if len(drift) != 1 || drift[0].rawQuery != "page=1&per_page=200&project_id=7&status=detected" {
		t.Errorf("drift requests %+v, want one for page 1 of open records", drift)
	}
}

func TestScan_PollBacksOffToTenSeconds(t *testing.T) {
	api := newFakeAPI(t)
	api.upload = []reply{accepted(1)}
	api.scans = []reply{
		ok(scanJSON(1, "queued", nil)), ok(scanJSON(1, "running", nil)), ok(scanJSON(1, "running", nil)),
		ok(scanJSON(1, "running", nil)), ok(scanJSON(1, "running", nil)), ok(endedScan(1, "completed", 0, nil)),
	}
	api.drift = []reply{ok(driftJSON(0))}

	r := api.run(t, runOpts{})

	want := []time.Duration{2 * time.Second, 4 * time.Second, 8 * time.Second, 10 * time.Second, 10 * time.Second, 10 * time.Second}
	if r.code != ExitOK || !slices.Equal(r.clock.slept(), want) {
		t.Errorf("exit %d, waits %v; want 0, %v", r.code, r.clock.slept(), want)
	}
}

func TestScan_NotFoundRightAfterUploadIsRetried(t *testing.T) {
	notFound := reply{status: http.StatusNotFound, body: errorBody("Scan not found")}

	t.Run("found after two misses", func(t *testing.T) {
		api := newFakeAPI(t)
		api.upload = []reply{accepted(1)}
		api.scans = []reply{notFound, notFound, ok(endedScan(1, "completed", 0, nil))}
		api.drift = []reply{ok(driftJSON(0))}
		if r := api.run(t, runOpts{}); r.code != ExitOK {
			t.Errorf("exit %d, want 0; stderr:\n%s", r.code, r.stderr)
		}
	})
	t.Run("gives up after the grace period", func(t *testing.T) {
		api := newFakeAPI(t)
		api.upload = []reply{accepted(1)}
		api.scans = []reply{notFound}
		r := api.run(t, runOpts{})
		polls := len(api.requests(http.MethodGet, "/api/v1/scans/"))
		if r.code != ExitError || !strings.Contains(r.stderr, "scan not found") || polls < 3 || polls > 10 {
			t.Errorf("exit %d after %d polls; want 1 with scan not found after a bounded number; stderr:\n%s", r.code, polls, r.stderr)
		}
	})
	t.Run("not after the scan was seen", func(t *testing.T) {
		api := newFakeAPI(t)
		api.upload = []reply{accepted(1)}
		api.scans = []reply{ok(scanJSON(1, "running", nil)), notFound}
		r := api.run(t, runOpts{})
		if polls := len(api.requests(http.MethodGet, "/api/v1/scans/")); r.code != ExitError || polls != 2 {
			t.Errorf("exit %d after %d polls; want 1 after 2", r.code, polls)
		}
	})
}

func TestScan_ExitCodes(t *testing.T) {
	tests := []struct {
		name        string
		status      string
		reason      any
		drifted     int
		failOnDrift bool
		wantCode    int
		wantOutcome string
	}{
		{"completed, no drift", "completed", nil, 0, false, ExitOK, outcomeCompleted},
		{"completed, drift, no gate", "completed", nil, 3, false, ExitOK, outcomeCompleted},
		{"completed, drift, gate", "completed", nil, 3, true, ExitDrift, outcomeDrift},
		{"completed, no drift, gate", "completed", nil, 0, true, ExitOK, outcomeCompleted},
		{"partial, no drift, no gate", "partial", nil, 0, false, ExitOK, outcomePartial},
		{"partial, no drift, gate", "partial", nil, 0, true, ExitIncomplete, outcomeIncomplete},
		{"partial, drift, gate", "partial", nil, 2, true, ExitDrift, outcomeDrift},
		{"failed", "failed", "credentials_rejected", 0, false, ExitIncomplete, outcomeFailed},
		{"failed, gate", "failed", "detection_failed", 0, true, ExitIncomplete, outcomeFailed},
		{"failed storing drift, gate", "failed", "storage_failed", 4, true, ExitDrift, outcomeDrift},
		{"cancelled", "cancelled", "superseded", 0, false, ExitIncomplete, outcomeCancelled},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			api := newFakeAPI(t)
			api.upload = []reply{accepted(9)}
			api.scans = []reply{ok(endedScan(9, tt.status, tt.drifted, map[string]any{"status_reason": tt.reason}))}
			api.drift = []reply{ok(driftJSON(0))}
			args := []string{"scan", "--wait", "--format", "json"}
			if tt.failOnDrift {
				args = append(args, "--fail-on-drift")
			}
			r := api.run(t, runOpts{args: args})
			var doc struct {
				ExitCode int    `json:"exit_code"`
				Outcome  string `json:"outcome"`
			}
			if err := json.Unmarshal([]byte(r.stdout), &doc); err != nil {
				t.Fatalf("stdout is not JSON: %v\n%s", err, r.stdout)
			}
			if r.code != tt.wantCode || doc.ExitCode != tt.wantCode || doc.Outcome != tt.wantOutcome {
				t.Errorf("exit %d, document %+v; want %d, %s", r.code, doc, tt.wantCode, tt.wantOutcome)
			}
			readFindings := tt.status == "completed" || tt.status == "partial"
			if got := len(api.requests(http.MethodGet, "/api/v1/drift")) == 1; got != readFindings {
				t.Errorf("read findings %v, want %v", got, readFindings)
			}
			if partialWarned := strings.Contains(r.stderr, "warning: scan 9 ended partial"); partialWarned != (tt.wantOutcome == outcomePartial) {
				t.Errorf("partial warning %v for outcome %s; stderr:\n%s", partialWarned, tt.wantOutcome, r.stderr)
			}
			uncertified := strings.Contains(r.stderr, "scan 9 ended partial: some resource types were not fully checked, so --fail-on-drift cannot certify that there is no drift")
			if uncertified != (tt.wantOutcome == outcomeIncomplete) {
				t.Errorf("incomplete explained %v for outcome %s; stderr:\n%s", uncertified, tt.wantOutcome, r.stderr)
			}
		})
	}
}

func TestScan_WithoutWaitExitsOnAcceptance(t *testing.T) {
	api := newFakeAPI(t)
	api.upload = []reply{accepted(11)}

	r := api.run(t, runOpts{args: []string{"scan"}})

	if r.code != ExitOK || !strings.Contains(r.stdout, "scan 11 of project 7: queued") {
		t.Errorf("exit %d, stdout:\n%s", r.code, r.stdout)
	}
	if polls := len(api.requests(http.MethodGet, "/")); polls != 0 {
		t.Errorf("sent %d GET requests without --wait", polls)
	}
}

func TestScan_FailOnDriftNeedsWait(t *testing.T) {
	api := newFakeAPI(t)
	r := api.run(t, runOpts{args: []string{"scan", "--fail-on-drift"}})
	if r.code != ExitError || !strings.Contains(r.stderr, "--fail-on-drift needs --wait") || len(api.all()) != 0 {
		t.Errorf("exit %d, %d requests, stderr:\n%s", r.code, len(api.all()), r.stderr)
	}
}

func TestScan_InterruptedIsUploadedAgainTwiceAtMost(t *testing.T) {
	interrupted := map[string]any{"status_reason": "interrupted", "types_total": nil, "types_checked": nil}

	t.Run("always interrupted", func(t *testing.T) {
		api := newFakeAPI(t)
		api.upload = []reply{accepted(1), accepted(2), accepted(3), accepted(4)}
		api.scans = []reply{ok(endedScan(1, "failed", 0, interrupted)), ok(endedScan(2, "failed", 0, interrupted)),
			ok(endedScan(3, "failed", 0, interrupted)), ok(endedScan(4, "failed", 0, interrupted))}
		r := api.run(t, runOpts{})
		if uploads := len(api.requests(http.MethodPost, "/")); r.code != ExitIncomplete || uploads != 3 {
			t.Errorf("exit %d after %d uploads; want 3 after 3", r.code, uploads)
		}
		if !strings.Contains(r.stdout, "scan 3 of project 7: failed") || !strings.Contains(r.stderr, "uploading it again (2 of 2)") {
			t.Errorf("stdout:\n%s\nstderr:\n%s", r.stdout, r.stderr)
		}
	})
	t.Run("interrupted once", func(t *testing.T) {
		api := newFakeAPI(t)
		api.upload = []reply{accepted(1), accepted(2)}
		api.scans = []reply{ok(endedScan(1, "failed", 0, interrupted)), ok(endedScan(2, "completed", 0, nil))}
		api.drift = []reply{ok(driftJSON(0))}
		r := api.run(t, runOpts{})
		uploads := api.requests(http.MethodPost, "/")
		if r.code != ExitOK || len(uploads) != 2 || uploadedState(t, uploads[1]) != testStateString {
			t.Errorf("exit %d after %d uploads; want 0 after 2 of the same state", r.code, len(uploads))
		}
		if !strings.Contains(r.stdout, "scan 2 of project 7: completed") {
			t.Errorf("stdout:\n%s", r.stdout)
		}
	})
}

func TestScan_OtherReasonsAreNotRetried(t *testing.T) {
	reasons := []struct{ code, sentence string }{
		{"credentials_rejected", "the cloud provider refused the project's credentials"},
		{"credentials_unavailable", "could not be resolved"},
		{"provider_unavailable", "could not be set up"},
		{"detection_failed", "drift detection failed as a whole"},
		{"storage_failed", "could not all be stored"},
		{"internal_error", "StateRadar failed internally"},
		{"access_revoked", "lost access before it ran"},
		{"project_deleted", "the project was deleted"},
		{"superseded", "a later upload for the project replaced this scan"},
	}
	for _, tt := range reasons {
		reason, sentence := tt.code, tt.sentence
		t.Run(reason, func(t *testing.T) {
			status := "failed"
			if reason == "access_revoked" || reason == "project_deleted" || reason == "superseded" {
				status = "cancelled"
			}
			api := newFakeAPI(t)
			api.upload = []reply{accepted(1), accepted(2)}
			api.scans = []reply{ok(endedScan(1, status, 0, map[string]any{"status_reason": reason}))}
			r := api.run(t, runOpts{})
			if uploads := len(api.requests(http.MethodPost, "/")); r.code != ExitIncomplete || uploads != 1 {
				t.Errorf("exit %d after %d uploads; want 3 after 1", r.code, uploads)
			}
			if !strings.Contains(r.stdout, "reason: "+reason+": ") || !strings.Contains(r.stdout, sentence) {
				t.Errorf("stdout lacks %q:\n%s", sentence, r.stdout)
			}
			if !strings.Contains(r.stderr, "scan 1 ended "+status+": "+reason) {
				t.Errorf("stderr lacks the reason:\n%s", r.stderr)
			}
		})
	}
}

func TestScan_NullCoverageIsNotRecorded(t *testing.T) {
	api := newFakeAPI(t)
	api.upload = []reply{accepted(1)}
	api.scans = []reply{ok(endedScan(1, "completed", 0, map[string]any{
		"types_total": nil, "types_checked": nil, "types_failed": nil, "types_unsupported": nil,
		"data_sources_skipped": nil, "unsupported_types": nil,
	}))}
	api.drift = []reply{ok(driftJSON(0))}

	r := api.run(t, runOpts{})

	if r.code != ExitOK || !strings.Contains(r.stdout, "coverage not recorded\n") || strings.Contains(r.stdout, "checked ") {
		t.Errorf("exit %d, stdout:\n%s", r.code, r.stdout)
	}
}

func TestScan_FailedTypesAndTruncatedFindings(t *testing.T) {
	api := newFakeAPI(t)
	api.upload = []reply{accepted(1)}
	api.scans = []reply{ok(endedScan(1, "partial", 1, map[string]any{
		"types_failed": 2,
		"failed_types": map[string]any{
			"types":   []string{"aws_lambda_function", "aws_sqs_queue"},
			"reasons": map[string][]string{"aws_lambda_function": {"throttled", "timeout"}, "aws_sqs_queue": {"access_denied"}},
		},
	}))}
	api.drift = []reply{ok(driftJSON(4, driftRecord(1, "high", nil)))}

	r := api.run(t, runOpts{})

	for _, want := range []string{
		"failed types:\n  aws_lambda_function (throttled, timeout)\n  aws_sqs_queue (access_denied)\n",
		"3 more detected drift records not shown",
	} {
		if !strings.Contains(r.stdout, want) {
			t.Errorf("stdout lacks %q:\n%s", want, r.stdout)
		}
	}
}

func TestScan_FindingsThatCannotBeReadFailACleanRun(t *testing.T) {
	broken := reply{status: http.StatusInternalServerError, body: errorBody("Failed to fetch drift records")}
	for _, tt := range []struct {
		name        string
		drifted     int
		failOnDrift bool
		want        int
	}{
		{"no drift", 0, false, ExitError},
		{"drift under the gate", 2, true, ExitDrift},
	} {
		t.Run(tt.name, func(t *testing.T) {
			api := newFakeAPI(t)
			api.upload = []reply{accepted(1)}
			api.scans = []reply{ok(endedScan(1, "completed", tt.drifted, nil))}
			api.drift = []reply{broken}
			args := []string{"scan", "--wait"}
			if tt.failOnDrift {
				args = append(args, "--fail-on-drift")
			}
			r := api.run(t, runOpts{args: args})
			if r.code != tt.want || !strings.Contains(r.stderr, "reading the detected drift records") {
				t.Errorf("exit %d, want %d; stderr:\n%s", r.code, tt.want, r.stderr)
			}
		})
	}
}

// The section lists open records only, each once, whatever the server sends.
func TestScan_FindingsAreOpenRecordsOnce(t *testing.T) {
	api := newFakeAPI(t)
	api.upload = []reply{accepted(1)}
	api.scans = []reply{ok(endedScan(1, "completed", 1, nil))}
	api.drift = []reply{ok(driftJSON(2,
		driftRecord(1, "low", nil),
		driftRecord(2, "high", map[string]any{"status": "resolved", "resource_name": "closed-bucket"}),
		driftRecord(1, "low", nil),
	))}

	r := api.run(t, runOpts{})

	if !strings.Contains(r.stdout, "low (1)") || strings.Contains(r.stdout, "closed-bucket") || strings.Contains(r.stdout, "high (") {
		t.Errorf("stdout:\n%s", r.stdout)
	}
}

func TestScan_DriftPagesAreBounded(t *testing.T) {
	page := make([]map[string]any, 200)
	api := newFakeAPI(t)
	api.upload = []reply{accepted(1)}
	api.scans = []reply{ok(endedScan(1, "completed", 1, nil))}
	var pages []reply
	for p := range 6 {
		for i := range page {
			page[i] = driftRecord(p*200+i+1, "low", nil)
		}
		pages = append(pages, ok(driftJSON(1500, page...)))
	}
	api.drift = pages

	r := api.run(t, runOpts{})

	if got := len(api.requests(http.MethodGet, "/api/v1/drift")); got != 5 {
		t.Errorf("read %d pages, want 5", got)
	}
	if !strings.Contains(r.stdout, "low (1000)") || !strings.Contains(r.stdout, "500 more detected drift records not shown") {
		t.Errorf("stdout tail:\n%s", r.stdout[max(0, len(r.stdout)-300):])
	}
}
