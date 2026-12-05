// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"bytes"
	"errors"
	"io"
	"mime"
	"mime/multipart"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"
)

// uploadedState checks an upload is the form the API reads, exactly one
// tfstate part with a filename, and returns the part's content.
func uploadedState(t *testing.T, upload seen) string {
	t.Helper()
	mediaType, params, err := mime.ParseMediaType(upload.header.Get("Content-Type"))
	if err != nil || mediaType != "multipart/form-data" {
		t.Fatalf("Content-Type %q is not multipart/form-data", upload.header.Get("Content-Type"))
	}
	form := multipart.NewReader(bytes.NewReader(upload.body), params["boundary"])
	var parts []string
	var content []byte
	for {
		part, err := form.NextPart()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			t.Fatalf("reading the upload: %v", err)
		}
		parts = append(parts, part.FormName()+"|"+part.FileName())
		if content, err = io.ReadAll(part); err != nil {
			t.Fatalf("reading the part: %v", err)
		}
	}
	if !slices.Equal(parts, []string{"tfstate|terraform.tfstate"}) {
		t.Fatalf("parts %v, want only tfstate with filename terraform.tfstate", parts)
	}
	return string(content)
}

func TestUpload_MultipartShape(t *testing.T) {
	api := newFakeAPI(t)
	api.upload = []reply{accepted(1)}

	r := api.run(t, runOpts{args: []string{"scan"}})

	uploads := api.requests(http.MethodPost, "/api/v1/drift/scan")
	if r.code != ExitOK || len(uploads) != 1 {
		t.Fatalf("exit %d, %d uploads", r.code, len(uploads))
	}
	upload := uploads[0]
	if got := uploadedState(t, upload); got != testStateString {
		t.Errorf("uploaded state differs from the input:\n%s", got)
	}
	if upload.rawQuery != "project_id=7" {
		t.Errorf("query %q, want project_id=7 only", upload.rawQuery)
	}
	if upload.header.Get("Authorization") != "Bearer "+testToken {
		t.Error("the upload does not carry the token as a bearer credential")
	}
	if ua := upload.header.Get("User-Agent"); !strings.HasPrefix(ua, "stateradar-cli/") || strings.Contains(ua, "SENTINEL") {
		t.Errorf("User-Agent %q", ua)
	}
}

func TestUpload_StateFromFileAndStdin(t *testing.T) {
	path := filepath.Join(t.TempDir(), "state.json")
	if err := os.WriteFile(path, []byte(testStateString), 0o600); err != nil {
		t.Fatal(err)
	}
	tests := []struct {
		name     string
		args     []string
		stdin    string
		terminal bool
		wantCode int
		wantErr  string
	}{
		{"file", []string{"scan", path}, "ignored stdin", false, ExitOK, ""},
		{"dash reads stdin", []string{"scan", "-"}, "", true, ExitOK, ""},
		{"no file and piped stdin", []string{"scan"}, "", false, ExitOK, ""},
		{"no file and a terminal", []string{"scan"}, "", true, ExitError, "no state given"},
		{"missing file", []string{"scan", path + ".missing"}, "", false, ExitError, "reading the state file"},
		{"two files", []string{"scan", path, path}, "", false, ExitError, "at most one STATEFILE"},
		{"flag after the file", []string{"scan", path, "--wait"}, "", false, ExitError, "flags go before it"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			api := newFakeAPI(t)
			api.upload = []reply{accepted(1)}
			r := api.run(t, runOpts{args: tt.args, stdin: tt.stdin, terminal: tt.terminal})
			if r.code != tt.wantCode || !strings.Contains(r.stderr, tt.wantErr) {
				t.Fatalf("exit %d, want %d with %q; stderr:\n%s", r.code, tt.wantCode, tt.wantErr, r.stderr)
			}
			uploads := api.requests(http.MethodPost, "/")
			if tt.wantCode == ExitOK && (len(uploads) != 1 || uploadedState(t, uploads[0]) != testStateString) {
				t.Errorf("%d uploads, or not of the state", len(uploads))
			}
			if tt.wantCode != ExitOK && len(uploads) != 0 {
				t.Errorf("uploaded after a refusal")
			}
		})
	}
}

func TestUpload_EmptyInputIsRefused(t *testing.T) {
	api := newFakeAPI(t)
	empty := filepath.Join(t.TempDir(), "empty")
	if err := os.WriteFile(empty, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	r := api.run(t, runOpts{args: []string{"scan", empty}})
	if r.code != ExitError || !strings.Contains(r.stderr, "the state input is empty") || len(api.all()) != 0 {
		t.Errorf("exit %d, stderr:\n%s", r.code, r.stderr)
	}
	r = api.run(t, runOpts{args: []string{"scan", os.DevNull}})
	if r.code != ExitError || !strings.Contains(r.stderr, "the state file is not a regular file or a pipe") || len(api.all()) != 0 {
		t.Errorf("a device: exit %d, stderr:\n%s", r.code, r.stderr)
	}
}

func TestUpload_ConflictIsUploadedAgainTwiceAtMost(t *testing.T) {
	conflict := reply{status: http.StatusConflict, body: errorBody("A scan of the project observed later is queued")}

	t.Run("always conflicting", func(t *testing.T) {
		api := newFakeAPI(t)
		api.upload = []reply{conflict}
		r := api.run(t, runOpts{})
		if uploads := len(api.requests(http.MethodPost, "/")); r.code != ExitError || uploads != 3 {
			t.Errorf("exit %d after %d uploads; want 1 after 3; stderr:\n%s", r.code, uploads, r.stderr)
		}
		if !strings.Contains(r.stderr, "409") {
			t.Errorf("stderr:\n%s", r.stderr)
		}
	})
	t.Run("conflicting once", func(t *testing.T) {
		api := newFakeAPI(t)
		api.upload = []reply{conflict, accepted(4)}
		r := api.run(t, runOpts{args: []string{"scan"}})
		uploads := api.requests(http.MethodPost, "/")
		if r.code != ExitOK || len(uploads) != 2 || uploadedState(t, uploads[1]) != testStateString {
			t.Errorf("exit %d after %d uploads; want 0 after 2 of the same state", r.code, len(uploads))
		}
	})
}

func TestUpload_RetryAfterIsHonouredAndCapped(t *testing.T) {
	tests := []struct {
		name       string
		status     int
		retryAfter string
		wantWait   time.Duration
	}{
		{"429 seconds", http.StatusTooManyRequests, "7", 7 * time.Second},
		{"503 seconds", http.StatusServiceUnavailable, "30", 30 * time.Second},
		{"absurd value capped", http.StatusTooManyRequests, "3600", 120 * time.Second},
		{"missing", http.StatusServiceUnavailable, "", 30 * time.Second},
		{"garbage", http.StatusTooManyRequests, "soon", 30 * time.Second},
		{"zero", http.StatusTooManyRequests, "0", time.Second},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			api := newFakeAPI(t)
			header := map[string]string{}
			if tt.retryAfter != "" {
				header["Retry-After"] = tt.retryAfter
			}
			api.upload = []reply{{status: tt.status, header: header, body: errorBody("Rate limit exceeded")}, accepted(1)}
			r := api.run(t, runOpts{args: []string{"scan"}})
			if r.code != ExitOK || !slices.Equal(r.clock.slept(), []time.Duration{tt.wantWait}) {
				t.Errorf("exit %d, waits %v; want 0 after %v", r.code, r.clock.slept(), tt.wantWait)
			}
			if !strings.Contains(r.stderr, "Rate limit exceeded") || !strings.Contains(r.stderr, "retrying in") {
				t.Errorf("stderr does not explain the wait:\n%s", r.stderr)
			}
		})
	}
}

func TestUpload_WaitsStopAtTheTimeout(t *testing.T) {
	t.Run("one wait past it", func(t *testing.T) {
		api := newFakeAPI(t)
		api.upload = []reply{{status: http.StatusTooManyRequests, header: map[string]string{"Retry-After": "100"}, body: errorBody("busy")}}
		r := api.run(t, runOpts{args: []string{"scan", "--timeout", "60s"}})
		if uploads := len(api.requests(http.MethodPost, "/")); r.code != ExitError || uploads != 1 || len(r.clock.slept()) != 0 {
			t.Errorf("exit %d after %d uploads and waits %v; want 1 after 1 and none", r.code, uploads, r.clock.slept())
		}
		if !strings.Contains(r.stderr, "--timeout budget ran out") {
			t.Errorf("stderr:\n%s", r.stderr)
		}
	})
	t.Run("many waits", func(t *testing.T) {
		api := newFakeAPI(t)
		api.upload = []reply{{status: http.StatusServiceUnavailable, header: map[string]string{"Retry-After": "30"}, body: errorBody("busy")}}
		r := api.run(t, runOpts{args: []string{"scan", "--timeout", "5m"}})
		// At 0, 30, ... 300 s: the clock starts before the run's deadline is
		// set, so a wait ending at 300 s is still within it.
		if uploads := len(api.requests(http.MethodPost, "/")); r.code != ExitError || uploads != 11 {
			t.Errorf("exit %d after %d uploads; want 1 after 11 (5 minutes of 30 s waits)", r.code, uploads)
		}
	})
}

func TestUpload_ErrorAnswers(t *testing.T) {
	tests := []struct {
		name     string
		reply    reply
		want     string
		mustNot  string
		attempts int
	}{
		{"401 has one fixed text", reply{status: http.StatusUnauthorized, body: errorBody("server text \x1b[31m")},
			"token rejected or expired, create a new one", "server text", 1},
		{"404 is the project", reply{status: http.StatusNotFound, body: errorBody("Project not found")},
			"project not found, or the API token is not a token of this project", "", 1},
		{"400 says why", reply{status: http.StatusBadRequest, body: errorBody("Invalid state file: unsupported state format version")},
			"the API answered 400 Bad Request: Invalid state file: unsupported state format version", "", 1},
		{"500 fails", reply{status: http.StatusInternalServerError, body: errorBody("Failed to check the token")},
			"the API answered 500", "", 1},
		{"502 without a body", reply{status: http.StatusBadGateway, body: "<html>bad gateway</html>"},
			"the API answered 502 Bad Gateway", "html", 1},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			api := newFakeAPI(t)
			api.upload = []reply{tt.reply}
			r := api.run(t, runOpts{})
			if uploads := len(api.requests(http.MethodPost, "/")); r.code != ExitError || uploads != tt.attempts {
				t.Errorf("exit %d after %d uploads", r.code, uploads)
			}
			if !strings.Contains(r.stderr, tt.want) || (tt.mustNot != "" && strings.Contains(r.stderr, tt.mustNot)) || r.stdout != "" {
				t.Errorf("stderr:\n%s\nstdout:\n%s", r.stderr, r.stdout)
			}
		})
	}
}
