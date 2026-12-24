// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"os"
	"slices"
	"strings"
	"testing"
)

// The address decides who receives the token and the state, so one that is
// given but empty must stop the scan, not select the default deployment.

const (
	emptyFlagError     = "--api-url is empty: give the address of your StateRadar deployment, or leave the flag out to use STATERADAR_API_URL or the default https://app.stateradar.io"
	emptyVariableError = "STATERADAR_API_URL is set but empty: set it to the address of your StateRadar deployment, or unset it to use the default https://app.stateradar.io"
)

// readCounter counts the reads of a state that is never given.
type readCounter struct{ reads int }

func (r *readCounter) Read([]byte) (int, error) {
	r.reads++
	return 0, os.ErrClosed
}

// The refusal is the only line of standard error, which shows that the run
// went no further: a token file others can read gives a warning as soon as it
// is read, and an upload is announced before its request, whatever its address.
func TestAPIAddress_EmptyIsRefusedBeforeAnythingIsRead(t *testing.T) {
	const dedicated = "https://drift.example.com"
	tests := []struct {
		name     string
		args     []string
		variable string // STATERADAR_API_URL, always set
		want     string
	}{
		{"variable", nil, "", emptyVariableError},
		{"flag, over an address in the variable", []string{"--api-url", ""}, dedicated, emptyFlagError},
		{"flag with =, over an address in the variable", []string{"--api-url="}, dedicated, emptyFlagError},
		{"both", []string{"--api-url", ""}, "", emptyFlagError},
		{"the last flag", []string{"--api-url", dedicated, "--api-url", ""}, dedicated, emptyFlagError},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			state := &readCounter{}
			args := append([]string{"scan", "--token-file", writeTokenFile(t, testToken+"\n", 0o644)}, tt.args...)
			env := map[string]string{envProject: itoa(testProject), envAPIURL: tt.variable}

			r := runWith(t, env, runOpts{args: args, stdinReader: state})

			if want := "stateradar scan: " + tt.want + "\n"; r.code != ExitError || r.stderr != want || r.stdout != "" {
				t.Errorf("exit %d, stdout %q, stderr:\n%s\nwant exit 1 and only:\n%s", r.code, r.stdout, r.stderr, want)
			}
			if state.reads != 0 {
				t.Errorf("the state was read %d times", state.reads)
			}
		})
	}

	// The same run with an address leaves each of the traces above.
	t.Run("an address goes further", func(t *testing.T) {
		api := newFakeAPI(t)
		api.upload = []reply{accepted(1)}
		r := api.run(t, runOpts{args: []string{"scan", "--token-file", writeTokenFile(t, testToken+"\n", 0o644)}})
		if r.code != ExitOK || !strings.Contains(r.stderr, "the token file can be read by other users") || !strings.Contains(r.stderr, "uploading the state") {
			t.Errorf("exit %d, stderr:\n%s", r.code, r.stderr)
		}
	})
}

func TestAPIAddress_FlagWinsOverAnEmptyVariable(t *testing.T) {
	api := newFakeAPI(t)
	api.upload = []reply{accepted(1)}

	r := api.run(t, runOpts{args: []string{"scan", "--api-url", api.server.URL}, env: map[string]string{envAPIURL: ""}})

	if r.code != ExitOK || len(api.all()) != 1 {
		t.Errorf("exit %d, %d requests; stderr:\n%s", r.code, len(api.all()), r.stderr)
	}
}

// Only the selection is checked, so no request is made whatever it selects.
func TestAPIAddress_Selection(t *testing.T) {
	const (
		fromFlag     = "https://flag.example.com"
		fromVariable = "https://variable.example.com"
		notAbsolute  = "the API URL is not an absolute URL"
	)
	tests := []struct {
		name     string
		args     []string
		variable map[string]string
		want     string
		wantErr  string
	}{
		{name: "neither", want: "https://app.stateradar.io"},
		{name: "variable", variable: map[string]string{envAPIURL: fromVariable}, want: fromVariable},
		{name: "flag", args: []string{"--api-url", fromFlag}, want: fromFlag},
		{name: "flag over variable", args: []string{"--api-url", fromFlag}, variable: map[string]string{envAPIURL: fromVariable}, want: fromFlag},
		{name: "a later flag over an empty one", args: []string{"--api-url", "", "--api-url", fromFlag}, want: fromFlag},
		{name: "white space in the variable", variable: map[string]string{envAPIURL: " \t"}, wantErr: notAbsolute},
		{name: "a line break in the variable", variable: map[string]string{envAPIURL: "\n"}, wantErr: notAbsolute},
		{name: "white space in the flag", args: []string{"--api-url", " "}, variable: map[string]string{envAPIURL: fromVariable}, wantErr: notAbsolute},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			flags, err := parseScanFlags(append([]string{"--project", itoa(testProject)}, tt.args...))
			if err != nil {
				t.Fatal(err)
			}
			cfg, err := resolveScanConfig(flags, func(name string) (string, bool) {
				value, set := tt.variable[name]
				return value, set
			})
			if tt.wantErr != "" {
				if err == nil || !strings.Contains(err.Error(), tt.wantErr) {
					t.Errorf("error %v, want %q", err, tt.wantErr)
				}
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			if got := cfg.baseURL.String(); got != tt.want {
				t.Errorf("selected %s, want %s", got, tt.want)
			}
		})
	}
}

// Runs in the process's own environment, as main starts them, which keeps an
// empty variable apart from one that is not set.
func TestAPIAddress_FromTheProcessEnvironment(t *testing.T) {
	t.Setenv(envAPIURL, "")
	t.Setenv(envProject, itoa(testProject))
	t.Setenv(envAuth, testToken)
	run := func(t *testing.T, stdin io.Reader) result {
		var stdout, stderr bytes.Buffer
		env := System([]string{"scan"})
		env.Stdin, env.StdinIsTerminal, env.Stdout, env.Stderr = stdin, false, &stdout, &stderr
		code := Run(t.Context(), env)
		r := result{code: code, stdout: stdout.String(), stderr: stderr.String()}
		assertNoSecrets(t, r)
		return r
	}

	t.Run("set but empty", func(t *testing.T) {
		r := run(t, &readCounter{})
		if r.code != ExitError || r.stderr != "stateradar scan: "+emptyVariableError+"\n" {
			t.Errorf("exit %d, stderr:\n%s", r.code, r.stderr)
		}
	})
	t.Run("not set", func(t *testing.T) {
		if err := os.Unsetenv(envAPIURL); err != nil {
			t.Fatal(err)
		}
		dialed := recordDials(t)
		r := run(t, strings.NewReader(testStateString))
		if want := []string{"app.stateradar.io:443"}; r.code != ExitError || !slices.Equal(*dialed, want) {
			t.Errorf("exit %d, dialed %q, want exit 1 and %q; stderr:\n%s", r.code, *dialed, want, r.stderr)
		}
	})
}

// recordDials replaces the transport the client clones, until the test ends,
// with one that notes the address of each connection and never opens one. So
// a run that selects the default deployment sends nothing, with or without the
// guard of loopback_only_test.go.
func recordDials(t *testing.T) *[]string {
	t.Helper()
	var dialed []string
	original := http.DefaultTransport
	t.Cleanup(func() { http.DefaultTransport = original })
	http.DefaultTransport = &http.Transport{DialContext: func(_ context.Context, _, address string) (net.Conn, error) {
		dialed = append(dialed, address)
		return nil, errors.New("no connection is opened in this test")
	}}
	return &dialed
}

func TestAPIAddress_FlagWithoutAValue(t *testing.T) {
	r := runWith(t, map[string]string{envProject: itoa(testProject)}, runOpts{args: []string{"scan", "--api-url"}})
	if r.code != ExitError || !strings.Contains(r.stderr, "flag --api-url needs a value") {
		t.Errorf("exit %d, stderr:\n%s", r.code, r.stderr)
	}
}
