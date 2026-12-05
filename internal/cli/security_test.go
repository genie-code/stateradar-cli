// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"context"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/genie-code/stateradar-cli/internal/redact"
)

// outsider is a second server that must never be reached.
func outsider(t *testing.T) (*httptest.Server, *atomic.Int32) {
	t.Helper()
	var hits atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		if r.Header.Get("Authorization") != "" {
			t.Errorf("the outsider got an Authorization header on %s %s", r.Method, r.URL.Path)
		}
		w.WriteHeader(http.StatusAccepted)
	}))
	t.Cleanup(server.Close)
	return server, &hits
}

func TestSecurity_RedirectsAreRefused(t *testing.T) {
	for _, status := range []int{http.StatusFound, http.StatusTemporaryRedirect, http.StatusPermanentRedirect} {
		t.Run(http.StatusText(status), func(t *testing.T) {
			other, hits := outsider(t)
			api := newFakeAPI(t)
			redirect := reply{status: status, header: map[string]string{"Location": other.URL + "/api/v1/drift/scan?project_id=7"}}

			t.Run("upload", func(t *testing.T) {
				api.upload = []reply{redirect}
				r := api.run(t, runOpts{})
				if r.code != ExitError || !strings.Contains(r.stderr, "redirect") || hits.Load() != 0 {
					t.Errorf("exit %d, outsider hits %d; stderr:\n%s", r.code, hits.Load(), r.stderr)
				}
			})
			t.Run("poll", func(t *testing.T) {
				api.upload = []reply{accepted(1)}
				api.scans = []reply{{status: status, header: map[string]string{"Location": other.URL + "/api/v1/scans/1"}}}
				r := api.run(t, runOpts{})
				if r.code != ExitError || !strings.Contains(r.stderr, "redirect") || hits.Load() != 0 {
					t.Errorf("exit %d, outsider hits %d; stderr:\n%s", r.code, hits.Load(), r.stderr)
				}
			})
		})
	}
}

func TestSecurity_LocationIsNotFollowed(t *testing.T) {
	other, hits := outsider(t)
	api := newFakeAPI(t)
	api.upload = []reply{{status: http.StatusAccepted, header: map[string]string{"Location": other.URL + "/api/v1/scans/1"}, body: scanJSON(1, "queued", nil)}}
	api.scans = []reply{ok(endedScan(1, "completed", 0, nil))}
	api.drift = []reply{ok(driftJSON(0))}

	r := api.run(t, runOpts{})

	if r.code != ExitOK || hits.Load() != 0 {
		t.Errorf("exit %d, outsider hits %d", r.code, hits.Load())
	}
	for _, req := range api.all() {
		if req.header.Get("Authorization") != "Bearer "+testToken {
			t.Errorf("%s %s did not carry the token", req.method, req.path)
		}
	}
	if polls := api.requests(http.MethodGet, "/api/v1/scans/1"); len(polls) != 1 {
		t.Errorf("%d polls of the configured origin, want 1", len(polls))
	}
}

func TestSecurity_APIURLChecks(t *testing.T) {
	api := newFakeAPI(t)
	tests := []struct {
		name, url, want string
		password        string
	}{
		{"http to another host", "http://example.com", "must use https", ""},
		{"user information", strings.Replace(api.server.URL, "http://", "http://user:hunter2-pw@", 1), "must not hold user information", "hunter2-pw"},
		{"query", api.server.URL + "?x=hunter2-pw", "must not hold a query", "hunter2-pw"},
		{"fragment", api.server.URL + "#hunter2-pw", "must not hold a query or a fragment", "hunter2-pw"},
		{"a path", api.server.URL + "/api/v1", "must be the host only", ""},
		{"another scheme", "ftp://example.com", "must use https", ""},
		{"not absolute", "app.example.com", "not an absolute URL", ""},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			r := api.run(t, runOpts{env: map[string]string{envAPIURL: tt.url}})
			if r.code != ExitError || !strings.Contains(r.stderr, tt.want) {
				t.Errorf("exit %d, stderr:\n%s", r.code, r.stderr)
			}
			if tt.password != "" && strings.Contains(r.output(), tt.password) {
				t.Errorf("the output repeats the URL:\n%s", r.stderr)
			}
		})
	}
	if n := len(api.all()); n != 0 {
		t.Errorf("%d requests sent despite a refused URL", n)
	}
	t.Run("http to loopback", func(t *testing.T) {
		api.upload = []reply{accepted(1)}
		if r := api.run(t, runOpts{args: []string{"scan"}}); r.code != ExitOK {
			t.Errorf("exit %d over http to %s; stderr:\n%s", r.code, api.server.URL, r.stderr)
		}
	})
	t.Run("the flag wins over the environment", func(t *testing.T) {
		r := api.run(t, runOpts{args: []string{"scan", "--api-url", "http://example.com"}})
		if r.code != ExitError || !strings.Contains(r.stderr, "must use https") {
			t.Errorf("exit %d, stderr:\n%s", r.code, r.stderr)
		}
	})
}

func TestSecurity_TLSIsVerified(t *testing.T) {
	var hits atomic.Int32
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		w.WriteHeader(http.StatusAccepted)
	}))
	t.Cleanup(server.Close)

	r := runWith(t, map[string]string{envAuth: testToken, envAPIURL: server.URL, envProject: "7"}, runOpts{args: []string{"scan"}})

	if r.code != ExitError || !strings.Contains(r.stderr, "certificate") || hits.Load() != 0 {
		t.Errorf("exit %d, handler hits %d; stderr:\n%s", r.code, hits.Load(), r.stderr)
	}
}

func TestSecurity_ServerStringsAreNeutralizedInText(t *testing.T) {
	hostile := "evil\x1b]0;pwned\x07\x1b[2J\u009b31m\u202egnp.exe\x7f\r\nresult: completed (exit 0)\u2028result: completed (exit 0)"
	api := newFakeAPI(t)
	api.upload = []reply{accepted(1)}
	api.scans = []reply{ok(endedScan(1, "partial", 1, map[string]any{
		"status_reason":     hostile,
		"failed_types":      map[string]any{"types": []string{hostile}, "reasons": map[string][]string{hostile: {hostile}}},
		"unsupported_types": map[string]any{"types": []string{hostile}, "truncated": false},
	}))}
	api.drift = []reply{ok(driftJSON(1, driftRecord(1, hostile, map[string]any{
		"resource_type": hostile, "resource_name": hostile, "resource_id": hostile, "region": hostile, "drift_type": hostile,
		"expected_state": []map[string]string{{"field": hostile, "value": hostile, "change_type": hostile}},
		"actual_state":   []map[string]string{{"field": hostile, "value": hostile, "change_type": hostile}},
	})))}

	r := api.run(t, runOpts{args: []string{"scan", "--wait", "--fail-on-drift"}})

	if r.code != ExitDrift {
		t.Errorf("exit %d, want 2", r.code)
	}
	assertInert(t, r.stdout)
	assertInert(t, r.stderr)
	if !strings.Contains(r.stdout, `evil\x1b]0;pwned\x07\x1b[2J\u009b31m\u202egnp.exe\x7f\x0d\x0aresult: completed (exit 0)\u2028result`) {
		t.Errorf("the hostile string is not shown escaped:\n%s", r.stdout)
	}
	if strings.Count(r.stdout, "\nresult: ") != 1 {
		t.Errorf("a server string started a line of its own:\n%s", r.stdout)
	}
}

func TestSecurity_ServerErrorTextIsNeutralized(t *testing.T) {
	api := newFakeAPI(t)
	api.upload = []reply{{status: http.StatusBadRequest, body: errorBody("bad\x1b[2Jstate\u009b\r\nok")}}

	r := api.run(t, runOpts{})

	if r.code != ExitError || !strings.Contains(r.stderr, `bad\x1b[2Jstate\u009b\x0d\x0aok`) {
		t.Errorf("exit %d, stderr:\n%q", r.code, r.stderr)
	}
	assertInert(t, r.stderr)

	t.Run("in a retry message", func(t *testing.T) {
		api.upload = []reply{
			{status: http.StatusTooManyRequests, header: map[string]string{"Retry-After": "1"}, body: errorBody("slow\x1b[2Jdown " + testToken)},
			accepted(1),
		}
		r := api.run(t, runOpts{args: []string{"scan"}})
		if r.code != ExitOK || !strings.Contains(r.stderr, `slow\x1b[2Jdown `+redact.Placeholder) {
			t.Errorf("exit %d, stderr:\n%q", r.code, r.stderr)
		}
		assertInert(t, r.stderr)
	})
}

// assertInert fails output holding a control character other than the
// newlines this program writes itself, DEL, a C1 control or a bidi control.
func assertInert(t *testing.T, output string) {
	t.Helper()
	for _, r := range output {
		if (r < 0x20 && r != '\n') || r == 0x7f || (r >= 0x80 && r <= 0x9f) || (r >= 0x202a && r <= 0x202e) || (r >= 0x2066 && r <= 0x2069) || r == 0x2028 || r == 0x2029 {
			t.Errorf("output holds %U:\n%q", r, output)
			return
		}
	}
}

func TestSecurity_TokenTheServerEchoesIsRedacted(t *testing.T) {
	api := newFakeAPI(t)
	api.upload = []reply{accepted(1)}
	api.scans = []reply{ok(endedScan(1, "completed", 1, nil))}
	api.drift = []reply{ok(driftJSON(1, driftRecord(1, "high", map[string]any{"resource_name": "named " + testToken})))}

	for _, format := range []string{"text", "json"} {
		t.Run(format, func(t *testing.T) {
			r := api.run(t, runOpts{args: []string{"scan", "--wait", "--format", format}})
			if r.code != ExitOK || !strings.Contains(r.stdout, "named "+redact.Placeholder) {
				t.Errorf("exit %d, stdout:\n%s", r.code, r.stdout)
			}
		})
	}
	t.Run("in an error", func(t *testing.T) {
		api.upload = []reply{{status: http.StatusBadRequest, body: errorBody("you sent Bearer " + testToken)}}
		r := api.run(t, runOpts{})
		if r.code != ExitError || !strings.Contains(r.stderr, "you sent Bearer "+redact.Placeholder) {
			t.Errorf("exit %d, stderr:\n%s", r.code, r.stderr)
		}
	})
}

func TestSecurity_StateNeverReachesDisk(t *testing.T) {
	tmp := t.TempDir()
	t.Setenv("TMPDIR", tmp)
	api := newFakeAPI(t)
	api.upload = []reply{accepted(1)}
	api.scans = []reply{ok(scanJSON(1, "running", nil)), ok(endedScan(1, "completed", 1, nil))}
	api.drift = []reply{ok(driftJSON(1, driftRecord(1, "high", nil)))}

	for _, format := range []string{"text", "json"} {
		r := api.run(t, runOpts{args: []string{"scan", "--wait", "--fail-on-drift", "--format", format}})
		if r.code != ExitDrift {
			t.Errorf("exit %d, want 2", r.code)
		}
	}
	entries, err := os.ReadDir(tmp)
	if err != nil || len(entries) != 0 {
		t.Errorf("TMPDIR holds %v (%v) after a run", entries, err)
	}
	if got := uploadedState(t, api.requests(http.MethodPost, "/")[0]); got != testStateString {
		t.Error("the state was not uploaded as given")
	}
}

func TestSecurity_InterruptStopsTheRun(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	api := newFakeAPI(t)
	api.upload = []reply{accepted(5)}
	api.scans = []reply{ok(scanJSON(5, "running", nil))}
	api.beforeScan = func(r *http.Request) {
		cancel()
		<-r.Context().Done()
	}

	r := api.run(t, runOpts{ctx: ctx})

	if r.code != ExitError || !strings.Contains(r.stderr, "interrupted; scan 5 goes on on the server") || r.stdout != "" {
		t.Errorf("exit %d, stdout %q, stderr:\n%s", r.code, r.stdout, r.stderr)
	}
}

func TestSecurity_TimeoutStopsPolling(t *testing.T) {
	api := newFakeAPI(t)
	api.upload = []reply{accepted(5)}
	api.scans = []reply{ok(scanJSON(5, "running", nil))}

	r := api.run(t, runOpts{args: []string{"scan", "--wait", "--timeout", "60s"}})

	polls := len(api.requests(http.MethodGet, "/api/v1/scans/"))
	if r.code != ExitError || !strings.Contains(r.stderr, "scan 5 goes on on the server") || polls < 5 || polls > 10 {
		t.Errorf("exit %d after %d polls, stderr:\n%s", r.code, polls, r.stderr)
	}
}

// No flag takes the token, and no error repeats an argument, so a token
// pasted on the command line by mistake is not printed back.
func TestSecurity_ArgumentValuesAreNeverRepeated(t *testing.T) {
	api := newFakeAPI(t)
	for _, args := range [][]string{
		{"scan", "--token", testToken},
		{"scan", "--token=" + testToken},
		{"scan", "--api-token", testToken},
		{"scan", "-" + testToken},
		{"scan", "--" + testToken + "=x"},
		{"scan", "--wait=" + testToken},
		{"scan", "--fail-on-drift=" + testToken},
		{"scan", "---" + testToken},
		{"scan", "--project", testToken},
		{"scan", "--timeout", testToken},
		{"scan", "--format", testToken},
		{"scan", "--api-url", "https://" + testToken + "@example.com"},
		{"scan", "x", testToken},
		// Not token-shaped, so redaction does not hide a repeat: only the
		// rule that errors repeat no value keeps these out.
		{"scan", "--token", argSentinel},
		{"scan", "-" + argSentinel},
		{"scan", "--" + argSentinel + "=x"},
		{"scan", "--wait=" + argSentinel},
		{"scan", "--project", argSentinel},
		{"scan", "--timeout", argSentinel},
		{"scan", "--format", argSentinel},
		{"scan", "--api-url", "https://" + argSentinel + "@example.com"},
		{"scan", "x", argSentinel},
	} {
		r := api.run(t, runOpts{args: args, unset: []string{envAuth}})
		if r.code != ExitError {
			t.Errorf("%q: exit %d, want 1", args[1], r.code)
		}
		if strings.Contains(r.output(), argSentinel) {
			t.Errorf("%q: the output repeats the value:\n%s", args, r.stderr)
		}
	}
	if n := len(api.all()); n != 0 {
		t.Errorf("%d requests sent", n)
	}
}
