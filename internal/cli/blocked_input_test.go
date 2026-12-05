// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"context"
	"io"
	"strings"
	"sync"
	"testing"
	"time"
)

// blockedStdin is standard input that never sends anything: a pipe whose
// writer stays open. It gives up after a few seconds, or when the test ends,
// so a run that does not abandon the read fails slowly instead of hanging.
type blockedStdin struct {
	release chan struct{}
	once    sync.Once
}

func newBlockedStdin(t *testing.T) *blockedStdin {
	t.Helper()
	b := &blockedStdin{release: make(chan struct{})}
	timer := time.AfterFunc(5*time.Second, b.unblock)
	t.Cleanup(func() {
		timer.Stop()
		b.unblock()
	})
	return b
}

func (b *blockedStdin) unblock() { b.once.Do(func() { close(b.release) }) }

func (b *blockedStdin) Read([]byte) (int, error) {
	<-b.release
	return 0, io.EOF
}

// The --timeout deadline covers reading the state: a pipe that never closes
// ends the run at the deadline.
func TestInput_TimeoutEndsABlockedRead(t *testing.T) {
	api := newFakeAPI(t)
	start := time.Now()
	r := api.run(t, runOpts{args: []string{"scan", "--timeout", "300ms"}, stdinReader: newBlockedStdin(t)})
	elapsed := time.Since(start)
	if r.code != ExitError || !strings.Contains(r.stderr, "stateradar scan: timed out after 300ms (--timeout)") || len(api.all()) != 0 {
		t.Errorf("exit %d, %d requests, stderr:\n%s", r.code, len(api.all()), r.stderr)
	}
	if elapsed > 3*time.Second {
		t.Errorf("the run took %s", elapsed)
	}
}

// A signal while the state is read ends the run at once.
func TestInput_InterruptEndsABlockedRead(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	timer := time.AfterFunc(100*time.Millisecond, cancel)
	defer timer.Stop()
	api := newFakeAPI(t)
	start := time.Now()
	r := api.run(t, runOpts{args: []string{"scan"}, stdinReader: newBlockedStdin(t), ctx: ctx})
	elapsed := time.Since(start)
	if r.code != ExitError || !strings.Contains(r.stderr, "stateradar scan: interrupted\n") || len(api.all()) != 0 {
		t.Errorf("exit %d, %d requests, stderr:\n%s", r.code, len(api.all()), r.stderr)
	}
	if elapsed > 3*time.Second {
		t.Errorf("the run took %s", elapsed)
	}
}
