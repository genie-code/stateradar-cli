// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package input

import (
	"bytes"
	"context"
	"errors"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// zeros is an endless stream, so a test can offer more than the cap without
// holding it.
type zeros struct{}

func (zeros) Read(p []byte) (int, error) {
	clear(p)
	return len(p), nil
}

func TestRead_Cap(t *testing.T) {
	if MaxStateBytes != 256<<20 || maxBytes != MaxStateBytes {
		t.Fatalf("the cap is %d (applied %d), want 256 MiB", MaxStateBytes, maxBytes)
	}
	defer func(saved int64) { maxBytes = saved }(maxBytes)
	maxBytes = 1000

	if _, err := Read(context.Background(), Source{Path: "-", Stdin: zeros{}}); !errors.Is(err, ErrTooLarge) {
		t.Errorf("endless input: %v, want ErrTooLarge", err)
	}
	if _, err := Read(context.Background(), Source{Path: "-", Stdin: io.LimitReader(zeros{}, 1001)}); !errors.Is(err, ErrTooLarge) {
		t.Errorf("one byte over: %v, want ErrTooLarge", err)
	}
	data, err := Read(context.Background(), Source{Path: "-", Stdin: io.LimitReader(zeros{}, 1000)})
	if err != nil || len(data) != 1000 {
		t.Errorf("at the cap: %d bytes, %v", len(data), err)
	}
	path := filepath.Join(t.TempDir(), "big")
	if err := os.WriteFile(path, make([]byte, 1001), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := Read(context.Background(), Source{Path: path}); !errors.Is(err, ErrTooLarge) {
		t.Errorf("file over the cap: %v, want ErrTooLarge", err)
	}
}

func TestRead_Sources(t *testing.T) {
	path := filepath.Join(t.TempDir(), "state")
	if err := os.WriteFile(path, []byte("from file"), 0o600); err != nil {
		t.Fatal(err)
	}
	empty := filepath.Join(t.TempDir(), "empty")
	if err := os.WriteFile(empty, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	stdin := func() io.Reader { return bytes.NewBufferString("from stdin") }
	tests := []struct {
		name    string
		src     Source
		want    string
		wantErr error
	}{
		{"file", Source{Path: path, Stdin: stdin()}, "from file", nil},
		{"dash", Source{Path: "-", Stdin: stdin(), StdinIsTerminal: true}, "from stdin", nil},
		{"piped", Source{Stdin: stdin()}, "from stdin", nil},
		{"terminal", Source{Stdin: stdin(), StdinIsTerminal: true}, "", ErrNoInput},
		{"empty stdin", Source{Path: "-", Stdin: bytes.NewBuffer(nil)}, "", ErrEmpty},
		{"empty file", Source{Path: empty}, "", ErrEmpty},
		{"device", Source{Path: os.DevNull}, "", ErrNotStateFile},
		{"directory", Source{Path: t.TempDir()}, "", ErrNotStateFile},
		{"missing", Source{Path: filepath.Join(t.TempDir(), "missing")}, "", fs.ErrNotExist},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got, err := Read(context.Background(), tt.src)
			if string(got) != tt.want || !errors.Is(err, tt.wantErr) {
				t.Errorf("got %q, %v; want %q, %v", got, err, tt.want, tt.wantErr)
			}
			if err != nil && tt.src.Path != "" && strings.Contains(err.Error(), tt.src.Path) {
				t.Errorf("the error repeats the path: %v", err)
			}
		})
	}
}
