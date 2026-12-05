// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"net/http"
	"strings"
	"testing"
)

// An answer that cannot be trusted ends the run with exit 1, never with a
// clean result, however it fails.
func TestScan_UntrustworthyAnswersAreErrors(t *testing.T) {
	completed := endedScan(1, "completed", 0, nil)
	tests := []struct {
		name  string
		scan  string
		drift string
	}{
		{"scan not JSON", "<html>ok</html>", ""},
		{"drifted_count a string", strings.Replace(completed, `"drifted_count":0`, `"drifted_count":"0"`, 1), ""},
		{"drifted_count missing", strings.Replace(completed, `"drifted_count":0,`, ``, 1), ""},
		{"status unknown", strings.Replace(completed, `"status":"completed"`, `"status":"done"`, 1), ""},
		{"success false", strings.Replace(completed, `"success":true`, `"success":false`, 1), ""},
		{"another project's scan", strings.Replace(completed, `"project_id":7`, `"project_id":8`, 1), ""},
		{"oversize scan", strings.Replace(completed, `"provider":"aws"`, `"provider":"`+strings.Repeat("a", 1<<20)+`"`, 1), ""},
		{"drift page not JSON", completed, "{"},
		{"drift records a string", completed, envelope(map[string]any{"drift_records": "none", "total": 0})},
		{"drift total missing", completed, envelope(map[string]any{"drift_records": []any{}})},
		{"oversize drift page", completed, driftJSON(1, driftRecord(1, "low", map[string]any{"resource_name": strings.Repeat("n", 17<<20)}))},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			api := newFakeAPI(t)
			api.upload = []reply{accepted(1)}
			api.scans = []reply{ok(tt.scan)}
			api.drift = []reply{ok(tt.drift)}
			r := api.run(t, runOpts{args: []string{"scan", "--wait", "--format", "json"}})
			if r.code != ExitError {
				t.Errorf("exit %d, want 1; stdout:\n%.300s\nstderr:\n%.500s", r.code, r.stdout, r.stderr)
			}
			if strings.Contains(r.stdout, `"exit_code": 0`) {
				t.Errorf("the report reads as a clean result:\n%.300s", r.stdout)
			}
		})
	}
}

func TestUpload_UntrustworthyAcceptanceIsAnError(t *testing.T) {
	for name, body := range map[string]string{
		"not JSON":        "accepted",
		"no scan":         envelope(map[string]any{}),
		"another project": strings.Replace(scanJSON(1, "queued", nil), `"project_id":7`, `"project_id":9`, 1),
		"no id":           strings.Replace(scanJSON(1, "queued", nil), `"id":1,`, ``, 1),
	} {
		t.Run(name, func(t *testing.T) {
			api := newFakeAPI(t)
			api.upload = []reply{{status: http.StatusAccepted, body: body}}
			if r := api.run(t, runOpts{args: []string{"scan"}}); r.code != ExitError || !strings.Contains(r.stderr, "malformed API response") {
				t.Errorf("exit %d, stderr:\n%s", r.code, r.stderr)
			}
		})
	}
}
