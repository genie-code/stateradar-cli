// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

// Package input reads the Terraform or OpenTofu state to upload. The state
// can hold secrets, so it is only ever held in memory: never written to disk
// or a temporary file, and never printed.
package input

import (
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
)

// MaxStateBytes bounds what is read into memory. The server refuses uploads
// above its own MAX_UPLOAD_SIZE_MB, which is smaller; this cap only keeps a
// wrong input (a device, a huge file) from exhausting the runner's memory.
const MaxStateBytes = 256 << 20

// maxBytes is the cap readCapped applies: MaxStateBytes, lowered only by tests
// so they need not allocate 256 MiB.
var maxBytes int64 = MaxStateBytes

var (
	// ErrNoInput is no STATEFILE with a terminal on standard input.
	ErrNoInput = errors.New("no state given: pass STATEFILE, or - to read the state from standard input (for example terraform state pull | stateradar scan -)")
	// ErrEmpty is an input with no bytes in it.
	ErrEmpty = errors.New("the state input is empty")
	// ErrTooLarge is an input over MaxStateBytes.
	ErrTooLarge = fmt.Errorf("the state input is larger than %d MiB", MaxStateBytes>>20)
	// ErrNotStateFile is a STATEFILE that is neither a regular file nor a
	// pipe, such as a directory or a device.
	ErrNotStateFile = errors.New("the state file is not a regular file or a pipe")
)

// Source says where the state comes from: Path, or standard input when Path
// is "-", or when Path is empty and standard input is not a terminal.
type Source struct {
	Path            string
	Stdin           io.Reader
	StdinIsTerminal bool
}

// Read returns the whole state, at most MaxStateBytes. It gives up with ctx's
// error when ctx ends first, however long the input takes (see Under). A
// STATEFILE may be a regular file or a pipe, so process substitution
// (<(terraform state pull)) works; anything else is refused before it is
// opened. No error repeats the path.
func Read(ctx context.Context, src Source) ([]byte, error) {
	switch {
	case src.Path == "-", src.Path == "" && !src.StdinIsTerminal:
		return Under(ctx, func() ([]byte, error) { return readCapped(src.Stdin) })
	case src.Path == "":
		return nil, ErrNoInput
	}
	info, err := os.Stat(src.Path)
	if err != nil {
		return nil, FileError("the state file", err)
	}
	if !stateFileMode(info.Mode()) {
		return nil, ErrNotStateFile
	}
	return Under(ctx, func() ([]byte, error) { return readStateFile(src.Path) })
}

func stateFileMode(mode fs.FileMode) bool {
	return mode.IsRegular() || mode&fs.ModeNamedPipe != 0
}

// readStateFile opens, checks and reads the state file. The check is
// repeated on the open file, which may not be the file Read looked at.
func readStateFile(path string) ([]byte, error) {
	f, err := os.Open(path) //nolint:gosec // reason: reading the file the user named is what STATEFILE is for
	if err != nil {
		return nil, FileError("the state file", err)
	}
	data, err := checkAndRead(f)
	closeErr := f.Close()
	if err != nil {
		return nil, err
	}
	if closeErr != nil {
		return nil, FileError("the state file", closeErr)
	}
	return data, nil
}

func checkAndRead(f *os.File) ([]byte, error) {
	info, err := f.Stat()
	if err != nil {
		return nil, FileError("the state file", err)
	}
	if !stateFileMode(info.Mode()) {
		return nil, ErrNotStateFile
	}
	return readCapped(f)
}

func readCapped(r io.Reader) ([]byte, error) {
	data, err := io.ReadAll(io.LimitReader(r, maxBytes+1))
	if err != nil {
		return nil, FileError("the state", err)
	}
	switch {
	case int64(len(data)) > maxBytes:
		return nil, ErrTooLarge
	case len(data) == 0:
		return nil, ErrEmpty
	}
	return data, nil
}

// Under runs read in a goroutine of its own and returns its result, or ctx's
// error as soon as ctx ends. A read blocked on a pipe, a FIFO or a terminal,
// or an open of a FIFO nobody writes to, cannot be interrupted, so it is left
// behind to finish or to end with the process; read must therefore keep to
// memory of its own, and it never blocks on handing over its result.
func Under[T any](ctx context.Context, read func() (T, error)) (T, error) {
	var zero T
	if err := ctx.Err(); err != nil {
		return zero, err
	}
	type result struct {
		value T
		err   error
	}
	done := make(chan result, 1)
	go func() {
		value, err := read()
		done <- result{value, err}
	}()
	select {
	case r := <-done:
		return r.value, r.err
	case <-ctx.Done():
		return zero, ctx.Err()
	}
}

// FileError restates an error about a file the user named without the path,
// which can be anything that was typed in its place, such as a token: what
// is the file it is about, and the cause is kept (errors.Is still matches
// fs.ErrNotExist and fs.ErrPermission).
func FileError(what string, err error) error {
	var pathErr *fs.PathError
	if errors.As(err, &pathErr) {
		return fmt.Errorf("reading %s: %w", what, pathErr.Err)
	}
	return fmt.Errorf("%s could not be read", what)
}
