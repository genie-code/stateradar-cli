// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"context"
	"net/http"
	"net/url"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/genie-code/stateradar-cli/internal/redact"
)

var (
	badGateway     = reply{status: http.StatusBadGateway, body: errorBody("upstream down")}
	gatewayTimeout = reply{status: http.StatusGatewayTimeout, body: errorBody("upstream too slow")}
	closedByServer = reply{drop: true}
	resetByServer  = reply{drop: true, reset: true}
)

// withinWait fails a wait that is not in [low, high].
func withinWait(t *testing.T, got, low, high time.Duration) {
	t.Helper()
	if got < low || got > high {
		t.Errorf("wait %v, want one in [%v, %v]", got, low, high)
	}
}

func TestRetry_APollIsTriedAgainAfter502And504(t *testing.T) {
	api := newFakeAPI(t)
	api.upload = []reply{accepted(5)}
	api.scans = []reply{badGateway, gatewayTimeout, ok(endedScan(5, "completed", 0, nil))}
	api.drift = []reply{ok(driftJSON(0))}

	r := api.run(t, runOpts{})

	if r.code != ExitOK || !strings.Contains(r.stdout, "scan 5 of project 7: completed") {
		t.Fatalf("exit %d; stderr:\n%s\nstdout:\n%s", r.code, r.stderr, r.stdout)
	}
	if got := len(api.requests(http.MethodGet, "/api/v1/scans/5")); got != 3 {
		t.Errorf("%d polls, want 3", got)
	}
	waits := r.clock.slept()
	if len(waits) != 3 || waits[0] != 2*time.Second {
		t.Fatalf("waits %v, want the first poll wait and two retry waits", waits)
	}
	withinWait(t, waits[1], 500*time.Millisecond, time.Second)
	withinWait(t, waits[2], time.Second, 2*time.Second)
	for _, want := range []string{
		"the API answered 502 (upstream down) on try 1 of 3; retrying in ",
		"the API answered 504 (upstream too slow) on try 2 of 3; retrying in ",
	} {
		if !strings.Contains(r.stderr, want) {
			t.Errorf("stderr lacks %q:\n%s", want, r.stderr)
		}
	}
}

func TestRetry_APollGivesUpAfterThreeTries(t *testing.T) {
	api := newFakeAPI(t)
	api.upload = []reply{accepted(5)}
	api.scans = []reply{badGateway}

	r := api.run(t, runOpts{})

	if got := len(api.requests(http.MethodGet, "/api/v1/scans/5")); r.code != ExitError || got != 3 {
		t.Errorf("exit %d after %d polls, want 1 after 3; stderr:\n%s", r.code, got, r.stderr)
	}
	if !strings.Contains(r.stderr, "the API answered 502 Bad Gateway: upstream down; scan 5 goes on on the server") || r.stdout != "" {
		t.Errorf("stderr:\n%s\nstdout:\n%s", r.stderr, r.stdout)
	}
}

func TestRetry_OneFailureCostsOneMoreRequest(t *testing.T) {
	api := newFakeAPI(t)
	api.upload = []reply{accepted(5)}
	api.scans = []reply{badGateway, ok(endedScan(5, "completed", 0, nil))}
	api.drift = []reply{ok(driftJSON(0))}

	r := api.run(t, runOpts{})

	if got := len(api.requests(http.MethodGet, "/api/v1/scans/5")); r.code != ExitOK || got != 2 {
		t.Errorf("exit %d after %d polls, want 0 after 2; stderr:\n%s", r.code, got, r.stderr)
	}
}

func TestRetry_TheDriftListIsTriedAgain(t *testing.T) {
	scan := ok(endedScan(5, "completed", 1, nil))

	t.Run("502, 504, then the list", func(t *testing.T) {
		api := newFakeAPI(t)
		api.upload = []reply{accepted(5)}
		api.scans = []reply{scan}
		api.drift = []reply{badGateway, gatewayTimeout, ok(driftJSON(1, driftRecord(1, "high", nil)))}
		r := api.run(t, runOpts{})
		if got := len(api.requests(http.MethodGet, "/api/v1/drift")); r.code != ExitOK || got != 3 {
			t.Errorf("exit %d after %d requests, want 0 after 3; stderr:\n%s", r.code, got, r.stderr)
		}
		if !strings.Contains(r.stdout, "high (1)") {
			t.Errorf("stdout:\n%s", r.stdout)
		}
	})
	t.Run("three failures leave the scan's verdict", func(t *testing.T) {
		api := newFakeAPI(t)
		api.upload = []reply{accepted(5)}
		api.scans = []reply{scan}
		api.drift = []reply{badGateway}
		r := api.run(t, runOpts{})
		if got := len(api.requests(http.MethodGet, "/api/v1/drift")); r.code != ExitError || got != 3 {
			t.Errorf("exit %d after %d requests, want 1 after 3; stderr:\n%s", r.code, got, r.stderr)
		}
		if !strings.Contains(r.stderr, "reading the detected drift records: the API answered 502 Bad Gateway") {
			t.Errorf("stderr:\n%s", r.stderr)
		}
	})
	t.Run("a failure between two pages", func(t *testing.T) {
		first := make([]map[string]any, 200)
		for i := range first {
			first[i] = driftRecord(i+1, "low", nil)
		}
		second := make([]map[string]any, 50)
		for i := range second {
			second[i] = driftRecord(i+201, "low", nil)
		}
		api := newFakeAPI(t)
		api.upload = []reply{accepted(5)}
		api.scans = []reply{scan}
		api.drift = []reply{ok(driftJSON(250, first...)), badGateway, closedByServer, ok(driftJSON(250, second...))}
		r := api.run(t, runOpts{})
		drift := api.requests(http.MethodGet, "/api/v1/drift")
		if r.code != ExitOK || len(drift) != 4 || !strings.Contains(drift[3].rawQuery, "page=2") {
			t.Fatalf("exit %d after %d requests; stderr:\n%s", r.code, len(drift), r.stderr)
		}
		if !strings.Contains(r.stdout, "low (250)") {
			t.Errorf("stdout:\n%s", r.stdout)
		}
	})
}

func TestRetry_ATransportErrorIsTriedAgainAndNamedByAFixedPhrase(t *testing.T) {
	for _, tt := range []struct {
		name   string
		drop   reply
		phrase string
	}{
		{"closed connection", closedByServer, "the API closed the connection before answering"},
		{"reset connection", resetByServer, "the connection was reset"},
	} {
		t.Run(tt.name, func(t *testing.T) {
			api := newFakeAPI(t)
			api.upload = []reply{accepted(5)}
			api.scans = []reply{tt.drop, tt.drop, ok(endedScan(5, "completed", 0, nil))}
			api.drift = []reply{ok(driftJSON(0))}

			r := api.run(t, runOpts{})

			if got := len(api.requests(http.MethodGet, "/api/v1/scans/5")); r.code != ExitOK || got != 3 {
				t.Fatalf("exit %d after %d polls, want 0 after 3; stderr:\n%s", r.code, got, r.stderr)
			}
			for _, want := range []string{tt.phrase + " on try 1 of 3; retrying in ", tt.phrase + " on try 2 of 3; retrying in "} {
				if !strings.Contains(r.stderr, want) {
					t.Errorf("stderr lacks %q:\n%s", want, r.stderr)
				}
			}
			address, err := url.Parse(api.server.URL)
			if err != nil {
				t.Fatal(err)
			}
			if strings.Contains(r.stderr, address.Host) || strings.Contains(r.stderr, "/api/v1") {
				t.Errorf("a retry note names the request:\n%s", r.stderr)
			}
		})
	}

	t.Run("after three failures the error is the run's", func(t *testing.T) {
		api := newFakeAPI(t)
		api.upload = []reply{accepted(5)}
		api.scans = []reply{closedByServer}
		r := api.run(t, runOpts{})
		if got := len(api.requests(http.MethodGet, "/api/v1/scans/5")); r.code != ExitError || got != 3 {
			t.Errorf("exit %d after %d polls, want 1 after 3; stderr:\n%s", r.code, got, r.stderr)
		}
		if !strings.Contains(r.stderr, "EOF; scan 5 goes on on the server") {
			t.Errorf("stderr:\n%s", r.stderr)
		}
	})
}

func TestRetry_TheUploadIsNeverTriedAgain(t *testing.T) {
	for _, tt := range []struct {
		name  string
		reply reply
	}{
		{"502", badGateway},
		{"504", gatewayTimeout},
		{"closed connection", closedByServer},
		{"reset connection", resetByServer},
	} {
		t.Run(tt.name, func(t *testing.T) {
			api := newFakeAPI(t)
			api.upload = []reply{tt.reply, accepted(1)}
			r := api.run(t, runOpts{})
			if uploads := len(api.requests(http.MethodPost, "/")); r.code != ExitError || uploads != 1 || len(r.clock.slept()) != 0 {
				t.Errorf("exit %d after %d uploads and waits %v, want 1 after 1 and none; stderr:\n%s", r.code, uploads, r.clock.slept(), r.stderr)
			}
			if strings.Contains(r.stderr, "retrying") {
				t.Errorf("stderr:\n%s", r.stderr)
			}
		})
	}
}

func TestRetry_OtherFailuresEndTheRunAtOnce(t *testing.T) {
	for _, tt := range []struct {
		name  string
		reply reply
		want  string
	}{
		{"400", reply{status: http.StatusBadRequest, body: errorBody("bad")}, "the API answered 400"},
		{"401", reply{status: http.StatusUnauthorized, body: errorBody("no")}, "token rejected or expired"},
		{"500", reply{status: http.StatusInternalServerError, body: errorBody("broken")}, "the API answered 500"},
		{"501", reply{status: http.StatusNotImplemented, body: errorBody("later")}, "the API answered 501"},
		{"302", reply{status: http.StatusFound, header: map[string]string{"Location": "/elsewhere"}}, "redirect"},
		{"307", reply{status: http.StatusTemporaryRedirect, header: map[string]string{"Location": "/elsewhere"}}, "redirect"},
	} {
		t.Run("poll "+tt.name, func(t *testing.T) {
			api := newFakeAPI(t)
			api.upload = []reply{accepted(5)}
			api.scans = []reply{tt.reply, ok(endedScan(5, "completed", 0, nil))}
			r := api.run(t, runOpts{})
			if got := len(api.requests(http.MethodGet, "/api/v1/scans/5")); r.code != ExitError || got != 1 {
				t.Errorf("exit %d after %d polls, want 1 after 1; stderr:\n%s", r.code, got, r.stderr)
			}
			if !slices.Equal(r.clock.slept(), []time.Duration{2 * time.Second}) || !strings.Contains(r.stderr, tt.want) {
				t.Errorf("waits %v; stderr:\n%s", r.clock.slept(), r.stderr)
			}
		})
		t.Run("drift "+tt.name, func(t *testing.T) {
			api := newFakeAPI(t)
			api.upload = []reply{accepted(5)}
			api.scans = []reply{ok(endedScan(5, "completed", 0, nil))}
			api.drift = []reply{tt.reply, ok(driftJSON(0))}
			r := api.run(t, runOpts{})
			if got := len(api.requests(http.MethodGet, "/api/v1/drift")); r.code != ExitError || got != 1 {
				t.Errorf("exit %d after %d requests, want 1 after 1; stderr:\n%s", r.code, got, r.stderr)
			}
			if !slices.Equal(r.clock.slept(), []time.Duration{2 * time.Second}) || !strings.Contains(r.stderr, tt.want) {
				t.Errorf("waits %v; stderr:\n%s", r.clock.slept(), r.stderr)
			}
		})
	}

	t.Run("404 for the project on the drift list", func(t *testing.T) {
		api := newFakeAPI(t)
		api.upload = []reply{accepted(5)}
		api.scans = []reply{ok(endedScan(5, "completed", 0, nil))}
		api.drift = []reply{{status: http.StatusNotFound, body: errorBody("Project not found")}, ok(driftJSON(0))}
		r := api.run(t, runOpts{})
		if got := len(api.requests(http.MethodGet, "/api/v1/drift")); r.code != ExitError || got != 1 {
			t.Errorf("exit %d after %d requests, want 1 after 1; stderr:\n%s", r.code, got, r.stderr)
		}
	})
}

func TestRetry_ServerTextInTheNoteIsRedactedAndNeutralized(t *testing.T) {
	api := newFakeAPI(t)
	api.upload = []reply{accepted(5)}
	api.scans = []reply{
		{status: http.StatusBadGateway, body: errorBody("slow\x1b[2Jdown\u009b\r\nresult: completed (exit 0) " + testToken)},
		ok(endedScan(5, "completed", 0, nil)),
	}
	api.drift = []reply{ok(driftJSON(0))}

	r := api.run(t, runOpts{})

	want := `the API answered 502 (slow\x1b[2Jdown\u009b\x0d\x0aresult: completed (exit 0) ` + redact.Placeholder + `) on try 1 of 3; retrying in `
	if r.code != ExitOK || !strings.Contains(r.stderr, want) {
		t.Errorf("exit %d, stderr:\n%q", r.code, r.stderr)
	}
	assertInert(t, r.stderr)
}

func TestRetry_NoTryOnceTheRunWasInterrupted(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	api := newFakeAPI(t)
	api.upload = []reply{accepted(5)}
	api.scans = []reply{badGateway, ok(endedScan(5, "completed", 0, nil))}
	api.beforeScan = func(*http.Request) { cancel() }

	r := api.run(t, runOpts{ctx: ctx})

	if got := len(api.requests(http.MethodGet, "/api/v1/scans/5")); r.code != ExitError || got != 1 {
		t.Errorf("exit %d after %d polls, want 1 after 1; stderr:\n%s", r.code, got, r.stderr)
	}
	if !strings.Contains(r.stderr, "interrupted; scan 5 goes on on the server") || strings.Contains(r.stderr, "retrying") {
		t.Errorf("stderr:\n%s", r.stderr)
	}
}
