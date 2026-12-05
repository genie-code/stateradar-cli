// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"strings"
	"testing"

	"github.com/genie-code/stateradar-cli/internal/redact"
	"github.com/genie-code/stateradar-cli/internal/report"
)

// leakedPart returns a piece of token, six characters or more, that output
// holds, or "". A cut through the token leaves such a piece.
func leakedPart(output, token string) string {
	for i := 0; i+6 <= len(token); i++ {
		if strings.Contains(output, token[i:i+6]) {
			return token[i : i+6]
		}
	}
	return ""
}

// jsonEscapedToken is escapedToken (duplicates_test.go).
var jsonEscapedToken = escapedToken

// A server string holding the token is cut for display (names at 200 runes,
// values at 80, a line on standard error at 1000). Wherever the cut falls,
// no piece of the token may be shown: it is redacted before anything is cut.
func TestSecurity_TokenCutForDisplayIsStillRedacted(t *testing.T) {
	var records []map[string]any
	for n := 150; n <= 200; n++ {
		value := strings.Repeat("b", n-120) + testToken
		records = append(records, driftRecord(n, "low", map[string]any{
			"resource_name":  strings.Repeat("a", n) + testToken + "z",
			"resource_id":    strings.Repeat("i", n) + testToken,
			"expected_state": []map[string]string{{"field": "f", "value": value, "change_type": "modified"}},
			"actual_state":   []map[string]string{{"field": "f", "value": value, "change_type": "modified"}},
		}))
	}
	page := driftJSON(len(records), records...)
	for _, spelled := range []struct{ name, body string }{
		{"plain", page},
		{"escaped", strings.ReplaceAll(page, testToken, jsonEscapedToken)},
	} {
		if spelled.name == "escaped" && strings.Contains(spelled.body, testToken) {
			t.Fatal("the escaped body still holds the token")
		}
		for _, format := range []string{"text", "json"} {
			t.Run(spelled.name+" "+format, func(t *testing.T) {
				api := newFakeAPI(t)
				api.upload = []reply{accepted(1)}
				api.scans = []reply{ok(endedScan(1, "completed", 1, nil))}
				api.drift = []reply{{status: http.StatusOK, body: spelled.body}}
				r := api.run(t, runOpts{args: []string{"scan", "--wait", "--format", format}})
				if r.code != ExitOK || !strings.Contains(r.stdout, redact.Placeholder) {
					t.Fatalf("exit %d, stdout:\n%s", r.code, r.stdout)
				}
				if part := leakedPart(r.output(), testToken); part != "" {
					t.Errorf("the output holds %q of the token", part)
				}
			})
		}
	}

	t.Run("standard error", func(t *testing.T) {
		api := newFakeAPI(t)
		for k := 850; k <= 1000; k++ {
			message := strings.Repeat("c", k) + testToken
			body := errorBody(message)
			if k%2 == 1 {
				body = strings.ReplaceAll(body, testToken, jsonEscapedToken)
			}
			api.upload = []reply{{status: http.StatusBadRequest, body: body}}
			r := api.run(t, runOpts{})
			if r.code != ExitError {
				t.Fatalf("k=%d: exit %d", k, r.code)
			}
			if part := leakedPart(r.stderr, testToken); part != "" {
				t.Fatalf("k=%d: standard error holds %q of the token:\n%s", k, part, r.stderr)
			}
		}
	})
}

// The last pass over what is written: a report or a line holding the token
// is redacted even when nothing redacted it before.
func TestSecurity_OutputIsRedactedOnItsWayOut(t *testing.T) {
	errs := &printer{w: &bytes.Buffer{}}
	errs.addSecret(testToken)
	rep := report.Report{
		Scan:     report.Scan{ID: 1, ProjectID: 7, Status: "completed", FailedTypes: []report.FailedType{}},
		Waited:   true,
		Findings: &report.Findings{Total: 1, Records: []report.Finding{{ResourceName: "x " + testToken, Changes: []report.Change{}}}},
	}
	for _, format := range []string{formatText, formatJSON} {
		var out bytes.Buffer
		if code := writeReport(&out, format, rep, errs); code != ExitOK {
			t.Fatalf("%s: exit %d", format, code)
		}
		if strings.Contains(out.String(), testToken) || !strings.Contains(out.String(), "x "+redact.Placeholder) {
			t.Errorf("%s:\n%s", format, out.String())
		}
	}

	var line bytes.Buffer
	errs = &printer{w: &line}
	errs.addSecret(testToken)
	errs.say("%s", strings.Repeat("d", maxLineRunes-20)+testToken)
	if part := leakedPart(line.String(), testToken); part != "" {
		t.Errorf("a cut line holds %q of the token:\n%s", part, line.String())
	}
}

// What looks like a token in the environment or among the arguments is
// redacted from the first line written, before any of it was checked.
func TestSecurity_TokenShapedValuesAreRedactedFromTheStart(t *testing.T) {
	var line bytes.Buffer
	errs := &printer{w: &line}
	errs.addTokenShaped("--x="+pastedValue+"y", "nothing")
	errs.say("echo %s", pastedValue)
	if strings.Contains(line.String(), pastedValue) || !strings.Contains(line.String(), "echo "+redact.Placeholder) {
		t.Errorf("got %q", line.String())
	}
}

// pastedValue is a well-formed token other than testToken, as if pasted
// where a path or another value goes.
const pastedValue = "sr_PASTEDtoken0123456789abcdefghijklmnopqrstuv"

// argSentinel is a value that does not look like a token, so only the rule that
// no error repeats an argument keeps it out of the output.
const argSentinel = "ARG-SECRET-0815"

// A token or a path pasted where a path goes is not printed back, whether
// or not another token is configured.
func TestSecurity_PathsAreNeverRepeated(t *testing.T) {
	tests := []struct {
		name   string
		args   []string
		secret string
		want   string
	}{
		{"token as --token-file", []string{"scan", "--token-file", pastedValue}, pastedValue, "reading the token file: no such file or directory"},
		{"token as STATEFILE", []string{"scan", pastedValue}, pastedValue, ""},
		{"path as --token-file", []string{"scan", "--token-file", "/nonexistent/" + argSentinel}, argSentinel, "reading the token file: no such file or directory"},
		{"path as STATEFILE", []string{"scan", "/nonexistent/" + argSentinel}, argSentinel, ""},
	}
	for _, tt := range tests {
		for _, env := range []string{"with a token in the environment", "with no token in the environment"} {
			t.Run(tt.name+" "+env, func(t *testing.T) {
				api := newFakeAPI(t)
				opts := runOpts{args: tt.args}
				want := tt.want
				if env == "with no token in the environment" {
					opts.unset = []string{envAuth}
				} else if want == "" {
					want = "reading the state file: no such file or directory"
				}
				if want == "" {
					want = "no API token"
				}
				r := api.run(t, opts)
				if r.code != ExitError || len(api.all()) != 0 || !strings.Contains(r.stderr, want) {
					t.Errorf("exit %d, %d requests, stderr:\n%s", r.code, len(api.all()), r.stderr)
				}
				if strings.Contains(r.output(), tt.secret) || leakedPart(r.output(), pastedValue) != "" {
					t.Errorf("the output repeats the argument:\nstdout:\n%s\nstderr:\n%s", r.stdout, r.stderr)
				}
			})
		}
	}
}

func TestFixtures_TokensAreWellFormed(t *testing.T) {
	for _, token := range []string{testToken, pastedValue, dashedValue} {
		if !wellFormedToken(token) {
			t.Errorf("%q is not a well-formed token", token)
		}
	}
}

// A token read from a file, so neither the environment nor the arguments
// hold it, is redacted from what the server sends back too.
func TestSecurity_TokenFromAFileIsRedacted(t *testing.T) {
	api := newFakeAPI(t)
	api.upload = []reply{accepted(1)}
	api.scans = []reply{ok(endedScan(1, "completed", 1, nil))}
	api.drift = []reply{ok(driftJSON(1, driftRecord(1, "high", map[string]any{"resource_name": "named " + testToken})))}
	path := writeTokenFile(t, testToken+"\n", 0o600)
	for _, format := range []string{"text", "json"} {
		r := api.run(t, runOpts{args: []string{"scan", "--wait", "--format", format, "--token-file", path}, unset: []string{envAuth}})
		if r.code != ExitOK || !strings.Contains(r.stdout, "named "+redact.Placeholder) {
			t.Errorf("%s: exit %d, stdout:\n%s", format, r.code, r.stdout)
		}
	}
	api.upload = []reply{{status: http.StatusBadRequest, body: errorBody("you sent " + testToken)}}
	r := api.run(t, runOpts{args: []string{"scan", "--token-file", path}, unset: []string{envAuth}})
	if r.code != ExitError || !strings.Contains(r.stderr, "you sent "+redact.Placeholder) {
		t.Errorf("exit %d, stderr:\n%s", r.code, r.stderr)
	}
}

// rawServer answers every request with line instead of an HTTP status
// line.
func rawServer(t *testing.T, line string) string {
	t.Helper()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if err := listener.Close(); err != nil {
			t.Logf("closing the listener: %v", err)
		}
	})
	go func() {
		for {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			go func() {
				defer func() {
					if err := conn.Close(); err != nil {
						t.Logf("closing a connection: %v", err)
					}
				}()
				// The whole request is read first, so the client is not cut
				// off while it still sends the state.
				req, err := http.ReadRequest(bufio.NewReader(conn))
				if err != nil {
					t.Logf("reading the request: %v", err)
					return
				}
				if _, err := io.Copy(io.Discard, req.Body); err != nil {
					t.Logf("reading the request body: %v", err)
					return
				}
				if _, err := io.WriteString(conn, line+"\r\n\r\n"); err != nil {
					t.Logf("writing the answer: %v", err)
				}
			}()
		}
	}()
	return "http://" + listener.Addr().String()
}

// net/http quotes a malformed status line in its error, so a server can put
// text into an error without any answer body. With the token read from a
// file, nothing in the environment or the arguments holds it: only the
// printer knowing the token it read keeps it out.
func TestSecurity_TokenInATransportErrorIsRedacted(t *testing.T) {
	url := rawServer(t, "NOTHTTP"+testToken)
	path := writeTokenFile(t, testToken+"\n", 0o600)
	r := runWith(t, map[string]string{envAPIURL: url, envProject: "7"}, runOpts{args: []string{"scan", "--token-file", path}})
	if r.code != ExitError || !strings.Contains(r.stderr, "NOTHTTP"+redact.Placeholder) {
		t.Errorf("exit %d, stderr:\n%s", r.code, r.stderr)
	}
}

// Reading the token file runs under the run's context: once it ended,
// nothing is read.
func TestToken_FileReadFollowsTheContext(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	path := writeTokenFile(t, testToken+"\n", 0o600)
	token, err := readToken(ctx, path, func(string) string { return "" }, func(string) {})
	if !errors.Is(err, context.Canceled) || token != "" {
		t.Errorf("got %q, %v; want context.Canceled", token, err)
	}
}

// The token file is read under --timeout: once the run's deadline passed,
// it is not read at all. The warning about its permissions comes only from
// a read, so it shows whether one happened; the failure message alone does
// not, since a run past its deadline reports the timeout whatever failed.
func TestScan_TokenFileIsReadUnderTheRunDeadline(t *testing.T) {
	api := newFakeAPI(t)
	path := writeTokenFile(t, testToken+"\n", 0o644)
	r := api.run(t, runOpts{args: []string{"scan", "--timeout", "1ns", "--token-file", path}})
	if r.code != ExitError || strings.Contains(r.stderr, "other users") || !strings.Contains(r.stderr, "timeout") {
		t.Errorf("exit %d, stderr:\n%s", r.code, r.stderr)
	}
	if n := len(api.all()); n != 0 {
		t.Errorf("%d requests sent", n)
	}
}
