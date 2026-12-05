// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

//go:build unix

package cli

import (
	"errors"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"
)

// makeFIFO creates a named pipe. When the test ends, anything left blocked
// opening it is let go by opening the other end once.
func makeFIFO(t *testing.T) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "fifo")
	if err := syscall.Mkfifo(path, 0o600); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		for _, flag := range []int{os.O_WRONLY, os.O_RDONLY} {
			f, err := os.OpenFile(path, flag|syscall.O_NONBLOCK, 0) //nolint:gosec // reason: the test's own FIFO
			if errors.Is(err, syscall.ENXIO) {
				continue // no reader to let go
			}
			if err != nil {
				t.Logf("releasing the FIFO: %v", err)
				continue
			}
			if err := f.Close(); err != nil {
				t.Logf("closing the FIFO: %v", err)
			}
		}
	})
	return path
}

// A FIFO as token file is refused before it is opened, which would block
// until something writes to it.
func TestToken_FIFOIsRefused(t *testing.T) {
	api := newFakeAPI(t)
	start := time.Now()
	r := api.run(t, runOpts{args: []string{"scan", "--timeout", "2s", "--token-file", makeFIFO(t)}})
	if r.code != ExitError || !strings.Contains(r.stderr, "the token file is not a regular file") || len(api.all()) != 0 {
		t.Errorf("exit %d, stderr:\n%s", r.code, r.stderr)
	}
	if elapsed := time.Since(start); elapsed > time.Second {
		t.Errorf("refusing took %s", elapsed)
	}
}

// A FIFO as STATEFILE is read, as process substitution needs, under the
// same deadline as everything else.
func TestInput_FIFOStateFile(t *testing.T) {
	t.Run("nobody writes", func(t *testing.T) {
		api := newFakeAPI(t)
		start := time.Now()
		r := api.run(t, runOpts{args: []string{"scan", "--timeout", "300ms", makeFIFO(t)}})
		if r.code != ExitError || !strings.Contains(r.stderr, "timed out after 300ms (--timeout)") || len(api.all()) != 0 {
			t.Errorf("exit %d, stderr:\n%s", r.code, r.stderr)
		}
		if elapsed := time.Since(start); elapsed > 3*time.Second {
			t.Errorf("the run took %s", elapsed)
		}
	})
	t.Run("written", func(t *testing.T) {
		path := makeFIFO(t)
		written := make(chan error, 1)
		go func() {
			f, err := os.OpenFile(path, os.O_WRONLY, 0) //nolint:gosec // reason: the test's own FIFO
			if err != nil {
				written <- err
				return
			}
			_, err = f.WriteString(testStateString)
			written <- errors.Join(err, f.Close())
		}()
		api := newFakeAPI(t)
		api.upload = []reply{accepted(1)}
		r := api.run(t, runOpts{args: []string{"scan", "--timeout", "10s", path}})
		select {
		case err := <-written:
			if err != nil {
				t.Fatal(err)
			}
		case <-time.After(2 * time.Second):
			t.Fatalf("nobody read the FIFO; exit %d, stderr:\n%s", r.code, r.stderr)
		}
		uploads := api.requests(http.MethodPost, "/")
		if r.code != ExitOK || len(uploads) != 1 || uploadedState(t, uploads[0]) != testStateString {
			t.Errorf("exit %d, %d uploads, stderr:\n%s", r.code, len(uploads), r.stderr)
		}
	})
}
