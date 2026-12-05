// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package input

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"runtime"
	"strings"
	"testing"
	"time"
)

func TestUnder_GivesUpWhenTheContextEnds(t *testing.T) {
	release := make(chan struct{})
	defer close(release)
	ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
	defer cancel()
	start := time.Now()
	_, err := Under(ctx, func() ([]byte, error) {
		<-release
		return []byte("late"), nil
	})
	if !errors.Is(err, context.DeadlineExceeded) || time.Since(start) > 2*time.Second {
		t.Errorf("error %v after %s", err, time.Since(start))
	}
}

func TestUnder_DoesNotStartAfterTheContextEnded(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	started := make(chan struct{})
	_, err := Under(ctx, func() (int, error) {
		close(started)
		return 1, nil
	})
	if !errors.Is(err, context.Canceled) {
		t.Errorf("error %v, want context.Canceled", err)
	}
	select {
	case <-started:
		t.Error("the read started after the context had ended")
	case <-time.After(200 * time.Millisecond):
	}
}

// A read that ends leaves no goroutine behind.
func TestUnder_LeavesNoGoroutineAfterANormalRead(t *testing.T) {
	before := runtime.NumGoroutine()
	for range 100 {
		data, err := Read(context.Background(), Source{Path: "-", Stdin: strings.NewReader("state")})
		if err != nil || string(data) != "state" {
			t.Fatalf("got %q, %v", data, err)
		}
	}
	deadline := time.Now().Add(2 * time.Second)
	for runtime.NumGoroutine() > before && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	if after := runtime.NumGoroutine(); after > before {
		t.Errorf("%d goroutines before, %d after", before, after)
	}
}

func TestFileError_NeverRepeatsThePath(t *testing.T) {
	const path = "/home/someone/PATH-SENTINEL"
	pathErr := &fs.PathError{Op: "open", Path: path, Err: fs.ErrNotExist}
	for _, err := range []error{pathErr, fmt.Errorf("wrapped: %w", pathErr), errors.New("open " + path + ": odd")} {
		got := FileError("the token file", err)
		if strings.Contains(got.Error(), "PATH-SENTINEL") {
			t.Errorf("FileError(%v) = %v", err, got)
		}
	}
	if got := FileError("the token file", pathErr); !errors.Is(got, fs.ErrNotExist) || got.Error() != "reading the token file: file does not exist" {
		t.Errorf("the cause is lost: %v", got)
	}
}
