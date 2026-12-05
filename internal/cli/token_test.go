// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"errors"
	"flag"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"unicode/utf8"
)

const otherToken = "sr_OTHERtoken0123456789abcdefghijklmnopqrstu"

// dashedValue is well formed and uses both characters base64url adds to the
// alphanumerics.
const dashedValue = "sr_DASHED-token_0123-4567_89abcdefghijklmnopqr"

func writeTokenFile(t *testing.T, content string, mode os.FileMode) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "token")
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(path, mode); err != nil {
		t.Fatal(err)
	}
	return path
}

func authHeaders(api *fakeAPI) []string {
	var headers []string
	for _, r := range api.all() {
		headers = append(headers, r.header.Get("Authorization"))
	}
	return headers
}

func TestToken_FromTheEnvironment(t *testing.T) {
	api := newFakeAPI(t)
	api.upload = []reply{accepted(1)}
	api.scans = []reply{ok(endedScan(1, "completed", 0, nil))}
	api.drift = []reply{ok(driftJSON(0))}

	r := api.run(t, runOpts{env: map[string]string{envAuth: "  " + testToken + "\n"}})

	if got := authHeaders(api); r.code != ExitOK || len(got) != 3 || slices.ContainsFunc(got, func(h string) bool { return h != "Bearer "+testToken }) {
		t.Errorf("exit %d, Authorization headers %d, all the token: %v", r.code, len(got), !slices.ContainsFunc(got, func(h string) bool { return h != "Bearer "+testToken }))
	}
}

func TestToken_FromAFile(t *testing.T) {
	tests := []struct {
		name     string
		content  string
		mode     os.FileMode
		wantWarn bool
	}{
		{"first line of a private file", testToken + "\nsecond line\n", 0o600, false},
		{"without a newline", testToken, 0o400, false},
		{"with CRLF", testToken + "\r\n", 0o600, false},
		{"readable by others", testToken + "\n", 0o644, true},
		{"readable by the group", testToken + "\n", 0o640, true},
		{"then more than the cap", testToken + "\n" + strings.Repeat("junk ", maxTokenFileBytes), 0o600, false},
		{"a line just under the cap", strings.Repeat(" ", maxTokenFileBytes-len(testToken)-1) + testToken + "\n", 0o600, false},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			path := writeTokenFile(t, tt.content, tt.mode)
			api := newFakeAPI(t)
			api.upload = []reply{accepted(1)}
			r := api.run(t, runOpts{args: []string{"scan", "--token-file", path}, env: map[string]string{envAuth: otherToken}})
			if got := authHeaders(api); r.code != ExitOK || !slices.Equal(got, []string{"Bearer " + testToken}) {
				t.Errorf("exit %d, file token sent %v; stderr:\n%s", r.code, len(got) == 1 && got[0] == "Bearer "+testToken, r.stderr)
			}
			if warned := strings.Contains(r.stderr, "the token file can be read by other users"); warned != tt.wantWarn {
				t.Errorf("warned %v, want %v; stderr:\n%s", warned, tt.wantWarn, r.stderr)
			}
			if strings.Contains(r.output(), "OTHERtoken") {
				t.Error("the output holds the environment's token")
			}
		})
	}
}

// body43 is a token body of exactly 43 bytes ending in bad, so the length
// check passes and only the alphabet check can refuse it.
func body43(bad string) string {
	return tokenPrefix + "SENTINEL" + strings.Repeat("q", tokenBodyLength-len("SENTINEL")-len(bad)) + bad
}

func TestToken_RefusedLocally(t *testing.T) {
	malformed := []struct{ name, token string }{
		{"a dot, 43 long", body43(".q")},
		{"padding, 43 long", body43("=")},
		{"a space inside, 43 long", body43(" q")},
		{"non-ASCII, 43 bytes", body43("\u00e9")},
		{"a plus, 43 long", body43("+q")},
		{"short", "sr_SENTINELshort"},
		{"long", testToken + "x"},
		{"no prefix", "xx_SENTINELtoken0123456789abcdefghijklmnopqrst"},
		{"the body alone, 43 long", strings.TrimPrefix(testToken, tokenPrefix)},
		{"a JWT", "eyJhbGciOiJIUzI1NiJ9.SENTINELpayload.sig"},
		{"padding", "sr_SENTINELtoken0123456789abcdefghijklmnopqr="},
		{"space inside", "sr_SENTINELtoken0123456789abcdefgh ijklmnopqr"},
	}
	for _, tt := range malformed {
		t.Run(tt.name, func(t *testing.T) {
			if strings.HasSuffix(tt.name, "43 long") || strings.HasSuffix(tt.name, "43 bytes") {
				if body, _ := strings.CutPrefix(tt.token, tokenPrefix); len(body) != tokenBodyLength {
					t.Fatalf("the body is %d bytes, want %d", len(body), tokenBodyLength)
				}
			}
			for _, source := range []string{"env", "file"} {
				api := newFakeAPI(t)
				opts := runOpts{env: map[string]string{envAuth: tt.token}}
				if source == "file" {
					opts = runOpts{args: []string{"scan", "--token-file", writeTokenFile(t, tt.token+"\n", 0o600)}, unset: []string{envAuth}}
				}
				r := api.run(t, opts)
				if r.code != ExitError || !strings.Contains(r.stderr, "is not well formed") || len(api.all()) != 0 {
					t.Errorf("%s: exit %d, %d requests; stderr:\n%s", source, r.code, len(api.all()), r.stderr)
				}
				if strings.Contains(r.output(), "SENTINEL") || strings.Contains(r.output(), "ijklmnopqr") {
					t.Errorf("%s: the output repeats the value:\n%s", source, r.stderr)
				}
			}
		})
	}
}

func TestToken_RefusedBeforeAnyRequest(t *testing.T) {
	t.Run("missing", func(t *testing.T) {
		api := newFakeAPI(t)
		r := api.run(t, runOpts{unset: []string{envAuth}})
		if r.code != ExitError || !strings.Contains(r.stderr, "no API token: set STATERADAR_API_TOKEN or pass --token-file") {
			t.Errorf("exit %d, stderr:\n%s", r.code, r.stderr)
		}
	})
	t.Run("unreadable file", func(t *testing.T) {
		api := newFakeAPI(t)
		r := api.run(t, runOpts{args: []string{"scan", "--token-file", filepath.Join(t.TempDir(), "absent")}})
		if r.code != ExitError || !strings.Contains(r.stderr, "reading the token file: no such file or directory") || len(api.all()) != 0 {
			t.Errorf("exit %d, stderr:\n%s", r.code, r.stderr)
		}
	})
	t.Run("a directory", func(t *testing.T) {
		api := newFakeAPI(t)
		r := api.run(t, runOpts{args: []string{"scan", "--token-file", t.TempDir()}})
		if r.code != ExitError || !strings.Contains(r.stderr, "the token file is not a regular file") || len(api.all()) != 0 {
			t.Errorf("exit %d, stderr:\n%s", r.code, r.stderr)
		}
	})
	t.Run("a device", func(t *testing.T) {
		api := newFakeAPI(t)
		r := api.run(t, runOpts{args: []string{"scan", "--token-file", os.DevNull}})
		if r.code != ExitError || !strings.Contains(r.stderr, "the token file is not a regular file") || len(api.all()) != 0 {
			t.Errorf("exit %d, stderr:\n%s", r.code, r.stderr)
		}
	})
	t.Run("a first line longer than the cap", func(t *testing.T) {
		api := newFakeAPI(t)
		path := writeTokenFile(t, strings.Repeat("x", maxTokenFileBytes+500), 0o600)
		r := api.run(t, runOpts{args: []string{"scan", "--token-file", path}})
		if r.code != ExitError || !strings.Contains(r.stderr, "the token file's first line is longer than 4096 bytes") || len(api.all()) != 0 {
			t.Errorf("exit %d, stderr:\n%s", r.code, r.stderr)
		}
	})
}

// The scan command's flags are exactly these: none takes the token, and a new
// flag has to be added here, in the help text and in README.md.
func TestFlags_NoFlagTakesTheToken(t *testing.T) {
	var names []string
	scanFlagSet(&scanFlags{}).VisitAll(func(f *flag.Flag) { names = append(names, f.Name) })
	want := []string{"api-url", "fail-on-drift", "format", "project", "timeout", "token-file", "wait"}
	if !slices.Equal(names, want) {
		t.Errorf("flags %v, want %v", names, want)
	}
	for _, name := range want {
		if !strings.Contains(scanUsage, "--"+name) {
			t.Errorf("the help text does not document --%s", name)
		}
	}
}

func TestFlags_Errors(t *testing.T) {
	tests := []struct {
		args []string
		want string
	}{
		{[]string{"scan", "--token", "x"}, "unknown flag --token"},
		{[]string{"scan", "-sr_abc"}, "unknown flag (see"},
		{[]string{"scan", "--wait=maybe"}, "invalid value for --wait"},
		{[]string{"scan", "--project"}, "flag --project needs a value"},
		{[]string{"scan", "---x"}, "invalid flags"},
		{[]string{"scan", "--format", "yaml"}, "--format must be text or json"},
		{[]string{"scan", "--timeout", "-5s"}, "--timeout must be a positive duration"},
		{[]string{"scan", "--timeout", "-1s"}, "--timeout must be a positive duration"},
		{[]string{"scan", "--timeout", "0"}, "--timeout must be a positive duration"},
		{[]string{"scan", "--timeout", "0s"}, "--timeout must be a positive duration"},
		{[]string{"scan", "--project", "0"}, "the project id must be a positive whole number"},
		{[]string{"scan", "--project", "seven"}, "the project id must be a positive whole number"},
	}
	api := newFakeAPI(t)
	for _, tt := range tests {
		r := api.run(t, runOpts{args: tt.args})
		if r.code != ExitError || !strings.Contains(r.stderr, tt.want) {
			t.Errorf("%v: exit %d, stderr:\n%s", tt.args, r.code, r.stderr)
		}
	}
	t.Run("no project", func(t *testing.T) {
		r := api.run(t, runOpts{unset: []string{envProject}})
		if r.code != ExitError || !strings.Contains(r.stderr, "no project: pass --project or set STATERADAR_PROJECT_ID") {
			t.Errorf("exit %d, stderr:\n%s", r.code, r.stderr)
		}
	})
	if n := len(api.all()); n != 0 {
		t.Errorf("%d requests sent", n)
	}
}

func TestFlags_ProjectFlagWinsOverTheEnvironment(t *testing.T) {
	api := newFakeAPI(t)
	api.upload = []reply{{status: http.StatusAccepted, body: strings.Replace(scanJSON(1, "queued", nil), `"project_id":7`, `"project_id":8`, 1)}}

	r := api.run(t, runOpts{args: []string{"scan", "--project", "8"}})

	uploads := api.requests(http.MethodPost, "/")
	if r.code != ExitOK || len(uploads) != 1 || uploads[0].rawQuery != "project_id=8" {
		t.Errorf("exit %d, uploads %+v; stderr:\n%s", r.code, uploads, r.stderr)
	}
}

func TestCommands_HelpAndVersion(t *testing.T) {
	tests := []struct {
		args       []string
		code       int
		stdoutHas  string
		stderrHas  string
		stdoutNone bool
	}{
		{[]string{"version"}, ExitOK, "stateradar ", "", false},
		{[]string{"help"}, ExitOK, "stateradar scan [flags] [STATEFILE]", "", false},
		{[]string{"--help"}, ExitOK, "stateradar scan [flags] [STATEFILE]", "", false},
		{[]string{"scan", "--help"}, ExitOK, "Exit codes:", "", false},
		{[]string{"scan", "-h"}, ExitOK, "--fail-on-drift", "", false},
		{[]string{}, ExitError, "", "Usage:", true},
		{[]string{"upload"}, ExitError, "", "unknown command", true},
	}
	for _, tt := range tests {
		r := runWith(t, map[string]string{}, runOpts{args: tt.args})
		if r.code != tt.code || !strings.Contains(r.stdout, tt.stdoutHas) || !strings.Contains(r.stderr, tt.stderrHas) || (tt.stdoutNone && r.stdout != "") {
			t.Errorf("%v: exit %d, stdout:\n%s\nstderr:\n%s", tt.args, r.code, r.stdout, r.stderr)
		}
	}
}

func TestToken_DashAndUnderscoreAreAccepted(t *testing.T) {
	for _, source := range []string{"env", "file"} {
		t.Run(source, func(t *testing.T) {
			api := newFakeAPI(t)
			api.upload = []reply{accepted(1)}
			opts := runOpts{args: []string{"scan"}, env: map[string]string{envAuth: dashedValue}}
			if source == "file" {
				opts = runOpts{args: []string{"scan", "--token-file", writeTokenFile(t, dashedValue+"\n", 0o600)}, unset: []string{envAuth}}
			}
			r := api.run(t, opts)
			if got := authHeaders(api); r.code != ExitOK || !slices.Equal(got, []string{"Bearer " + dashedValue}) {
				t.Errorf("exit %d, %d requests; stderr:\n%s", r.code, len(got), r.stderr)
			}
		})
	}
}

// endless hands out bytes for ever, but fails once more than limit were
// taken, so a reader without a bound fails instead of filling memory.
type endless struct {
	taken, limit int
}

func (e *endless) Read(p []byte) (int, error) {
	if e.taken > e.limit {
		return 0, errors.New("read past the bound")
	}
	for i := range p {
		p[i] = 'x'
	}
	e.taken += len(p)
	return len(p), nil
}

func TestToken_FileReadIsBounded(t *testing.T) {
	r := &endless{limit: 1 << 20}
	_, err := firstLineOf(r)
	if !errors.Is(err, errTokenLineTooLong) || r.taken > maxTokenFileBytes+1 {
		t.Errorf("error %v after %d bytes, want errTokenLineTooLong after at most %d", err, r.taken, maxTokenFileBytes+1)
	}
}

// The help texts fit a terminal 80 columns wide.
func TestUsage_LinesFitEightyColumns(t *testing.T) {
	for name, text := range map[string]string{"main": mainUsage, "scan": scanUsage} {
		for i, line := range strings.Split(text, "\n") {
			if n := utf8.RuneCountInString(line); n > 80 {
				t.Errorf("%s help, line %d is %d columns: %q", name, i+1, n, line)
			}
		}
	}
}
