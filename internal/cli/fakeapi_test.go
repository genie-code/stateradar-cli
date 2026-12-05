// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"maps"
	"net"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
)

// Sentinels that must never appear in any output: the token, and a secret
// held in the uploaded state.
const (
	testToken       = "sr_SENTINELtoken0123456789abcdefghijklmnopqrst"
	testProject     = 7
	stateSecret     = "STATE-SECRET-4711"
	testStateString = `{"version":4,"terraform_version":"1.15.0","serial":1,"lineage":"x","resources":[` +
		`{"mode":"managed","type":"aws_s3_bucket","name":"b","instances":[{"attributes":{"bucket":"b","password":"` + stateSecret + `"}}]}]}`
)

// reply is one scripted answer. A reply with drop set sends none: the
// connection is closed, with a reset when reset is set too.
type reply struct {
	status int
	header map[string]string
	body   string
	drop   bool
	reset  bool
}

// seen is one request the fake API received.
type seen struct {
	method, path, rawQuery string
	header                 http.Header
	body                   []byte
}

// maxFakeRequests is more requests than any run of a test makes.
const maxFakeRequests = 300

// fakeAPI is a scripted StateRadar API. Each route answers from its queue;
// the last reply repeats once the queue is down to it.
type fakeAPI struct {
	t      *testing.T
	server *httptest.Server
	mu     sync.Mutex
	upload []reply
	scans  []reply
	drift  []reply
	got    []seen
	// beforeScan runs before each GET /scans answer, with the request.
	beforeScan func(*http.Request)
}

func newFakeAPI(t *testing.T) *fakeAPI {
	t.Helper()
	f := &fakeAPI{t: t}
	f.server = httptest.NewServer(http.HandlerFunc(f.serve))
	t.Cleanup(f.server.Close)
	return f
}

func (f *fakeAPI) serve(w http.ResponseWriter, r *http.Request) {
	body, err := io.ReadAll(r.Body)
	if err != nil {
		f.t.Errorf("reading a request body: %v", err)
	}
	f.mu.Lock()
	f.got = append(f.got, seen{method: r.Method, path: r.URL.Path, rawQuery: r.URL.RawQuery, header: r.Header.Clone(), body: body})
	var next reply
	switch {
	case len(f.got) > maxFakeRequests:
		// A run that loops (a retry or wait bound that broke) ends here, in
		// a moment, instead of when the test binary times out.
		next = reply{status: http.StatusBadRequest, body: errorBody("the fake API's request cap was reached")}
		if len(f.got) == maxFakeRequests+1 {
			f.t.Errorf("more than %d requests: a retry or wait bound is broken", maxFakeRequests)
		}
	case r.Method == http.MethodPost && r.URL.Path == "/api/v1/drift/scan":
		next = pop(&f.upload)
	case r.Method == http.MethodGet && strings.HasPrefix(r.URL.Path, "/api/v1/scans/"):
		next = pop(&f.scans)
	case r.Method == http.MethodGet && r.URL.Path == "/api/v1/drift":
		next = pop(&f.drift)
	default:
		next = reply{status: http.StatusTeapot, body: errorBody("unexpected route")}
		f.t.Errorf("unexpected request %s %s", r.Method, r.URL.Path)
	}
	hook := f.beforeScan
	f.mu.Unlock()
	if hook != nil && strings.HasPrefix(r.URL.Path, "/api/v1/scans/") {
		hook(r)
	}
	if next.drop {
		f.dropConnection(w, next.reset)
		return
	}
	for name, value := range next.header {
		w.Header().Set(name, value)
	}
	// A connection is never kept, so net/http has no reason to send a request
	// again on a new one when a kept connection turned out dead, and the
	// requests a test counts are the ones the client chose to send.
	w.Header().Set("Connection", "close")
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(next.status)
	if _, err := io.WriteString(w, next.body); err != nil {
		f.t.Logf("writing a reply: %v", err)
	}
}

func (f *fakeAPI) dropConnection(w http.ResponseWriter, reset bool) {
	conn, _, err := w.(http.Hijacker).Hijack()
	if err != nil {
		f.t.Errorf("hijacking a connection: %v", err)
		return
	}
	if tcp, ok := conn.(*net.TCPConn); ok && reset {
		if err := tcp.SetLinger(0); err != nil {
			f.t.Errorf("setting linger: %v", err)
		}
	}
	if err := conn.Close(); err != nil {
		f.t.Logf("closing a connection: %v", err)
	}
}

func pop(queue *[]reply) reply {
	if len(*queue) == 0 {
		return reply{status: http.StatusInternalServerError, body: errorBody("no reply scripted")}
	}
	next := (*queue)[0]
	if len(*queue) > 1 {
		*queue = (*queue)[1:]
	}
	return next
}

// requests returns the requests received with the given method and path
// prefix.
func (f *fakeAPI) requests(method, pathPrefix string) []seen {
	f.mu.Lock()
	defer f.mu.Unlock()
	var out []seen
	for _, r := range f.got {
		if r.method == method && strings.HasPrefix(r.path, pathPrefix) {
			out = append(out, r)
		}
	}
	return out
}

func (f *fakeAPI) all() []seen {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]seen(nil), f.got...)
}

// scanJSON is a scan answer: the defaults of a fresh record of testProject,
// overridden by fields (a nil value is JSON null).
func scanJSON(id int, status string, fields map[string]any) string {
	record := map[string]any{
		"id": id, "project_id": testProject, "organization_id": 3, "provider": "aws",
		"status": status, "status_reason": nil, "total_resources": 0, "drifted_count": 0,
		"records_stored": 0, "records_new": nil, "records_resolved": nil,
		"types_total": nil, "types_checked": nil, "types_failed": nil, "types_unsupported": nil,
		"data_sources_skipped": nil, "unsupported_types": nil, "duration_ms": nil,
		"started_at": "2026-12-04T10:00:00Z", "finished_at": nil, "created_at": "2026-12-04T10:00:00Z",
	}
	maps.Copy(record, fields)
	return envelope(map[string]any{"scan": record})
}

// endedScan is a scan that ended, with coverage recorded.
func endedScan(id int, status string, drifted int, fields map[string]any) string {
	base := map[string]any{
		"total_resources": 12, "drifted_count": drifted, "records_new": drifted, "records_resolved": 1,
		"types_total": 5, "types_checked": 4, "types_failed": 0, "types_unsupported": 1,
		"data_sources_skipped": 2, "unsupported_types": map[string]any{"types": []string{"random_id"}, "truncated": false},
		"duration_ms": 1500, "finished_at": "2026-12-04T10:00:02Z",
	}
	maps.Copy(base, fields)
	return scanJSON(id, status, base)
}

func driftJSON(total int, records ...map[string]any) string {
	if records == nil {
		records = []map[string]any{}
	}
	return envelope(map[string]any{"drift_records": records, "count": len(records), "total": total, "page": 1, "per_page": 200})
}

// driftRecord is an open drift record, overridden by fields.
func driftRecord(id int, severity string, fields map[string]any) map[string]any {
	record := map[string]any{
		"id": id, "project_id": testProject, "resource_type": "aws_s3_bucket", "resource_name": "logs",
		"resource_id": "logs-bucket", "region": "eu-west-1", "drift_type": "modified", "severity": severity,
		"status": "detected", "detected_at": "2026-12-04T10:00:01Z", "last_seen_at": "2026-12-04T10:00:01Z",
		"expected_state": []map[string]string{{"field": "acl", "value": "private", "change_type": "modified"}},
		"actual_state":   []map[string]string{{"field": "acl", "value": "public-read", "change_type": "modified"}},
	}
	maps.Copy(record, fields)
	return record
}

func envelope(data any) string {
	encoded, err := json.Marshal(map[string]any{"success": true, "message": "ok", "data": data})
	if err != nil {
		panic(err)
	}
	return string(encoded)
}

func errorBody(message string) string {
	encoded, err := json.Marshal(map[string]any{"success": false, "error": message})
	if err != nil {
		panic(err)
	}
	return string(encoded)
}

func accepted(id int) reply {
	return reply{status: http.StatusAccepted, header: map[string]string{"Location": "/api/v1/scans/" + itoa(id)}, body: scanJSON(id, "queued", nil)}
}

func ok(body string) reply { return reply{status: http.StatusOK, body: body} }

func itoa(n int) string { return strconv.Itoa(n) }

// fakeClock advances only when slept on, and records every sleep.
type fakeClock struct {
	mu     sync.Mutex
	now    time.Time
	sleeps []time.Duration
}

func (c *fakeClock) Now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.now
}

func (c *fakeClock) Sleep(ctx context.Context, d time.Duration) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	c.sleeps = append(c.sleeps, d)
	c.now = c.now.Add(d)
	return nil
}

func (c *fakeClock) slept() []time.Duration {
	c.mu.Lock()
	defer c.mu.Unlock()
	return append([]time.Duration(nil), c.sleeps...)
}

// run options; zero values are the defaults: a waiting scan of testProject
// reading testStateString from standard input, with testToken.
type runOpts struct {
	args     []string
	env      map[string]string
	unset    []string
	stdin    string
	terminal bool
	ctx      context.Context
	// stdinReader replaces stdin when set.
	stdinReader io.Reader
	// stderr, when set, receives standard error instead of the result.
	stderr io.Writer
}

type result struct {
	code           int
	stdout, stderr string
	clock          *fakeClock
}

func (r result) output() string { return r.stdout + r.stderr }

func (f *fakeAPI) run(t *testing.T, opts runOpts) result {
	t.Helper()
	env := map[string]string{envAuth: testToken, envAPIURL: f.server.URL, envProject: itoa(testProject)}
	maps.Copy(env, opts.env)
	for _, name := range opts.unset {
		delete(env, name)
	}
	return runWith(t, env, opts)
}

func runWith(t *testing.T, env map[string]string, opts runOpts) result {
	t.Helper()
	args := opts.args
	if args == nil {
		args = []string{"scan", "--wait"}
	}
	stdin := opts.stdin
	if stdin == "" {
		stdin = testStateString
	}
	ctx := opts.ctx
	if ctx == nil {
		ctx = context.Background()
	}
	clock := &fakeClock{now: time.Now()}
	var stdout, stderr bytes.Buffer
	var stdinReader io.Reader = strings.NewReader(stdin)
	if opts.stdinReader != nil {
		stdinReader = opts.stdinReader
	}
	var stderrWriter io.Writer = &stderr
	if opts.stderr != nil {
		stderrWriter = opts.stderr
	}
	code := Run(ctx, Environment{
		Args: args,
		LookupEnv: func(name string) (string, bool) {
			value, ok := env[name]
			return value, ok
		},
		Stdin:           stdinReader,
		StdinIsTerminal: opts.terminal,
		Stdout:          &stdout,
		Stderr:          stderrWriter,
		Clock:           clock,
	})
	out := result{code: code, stdout: stdout.String(), stderr: stderr.String(), clock: clock}
	assertNoSecrets(t, out)
	return out
}

// assertNoSecrets fails a run whose output holds the token or the state.
func assertNoSecrets(t *testing.T, r result) {
	t.Helper()
	for _, secret := range []string{testToken, "SENTINELtoken", stateSecret, `"lineage":"x"`} {
		if strings.Contains(r.output(), secret) {
			t.Errorf("output holds %q:\nstdout:\n%s\nstderr:\n%s", secret, r.stdout, r.stderr)
		}
	}
}
