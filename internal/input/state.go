// Package input reads the Terraform or OpenTofu state to upload. The state
// can hold secrets, so it is only ever held in memory: never written to disk
// or a temporary file, and never printed.
package input

import (
	"errors"
	"fmt"
	"io"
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
)

// Source says where the state comes from: Path, or standard input when Path
// is "-", or when Path is empty and standard input is not a terminal.
type Source struct {
	Path            string
	Stdin           io.Reader
	StdinIsTerminal bool
}

// Read returns the whole state, at most MaxStateBytes.
func Read(src Source) ([]byte, error) {
	switch {
	case src.Path == "-", src.Path == "" && !src.StdinIsTerminal:
		return readCapped(src.Stdin)
	case src.Path == "":
		return nil, ErrNoInput
	}
	f, err := os.Open(src.Path)
	if err != nil {
		return nil, fmt.Errorf("reading the state file: %w", err)
	}
	data, readErr := readCapped(f)
	closeErr := f.Close()
	if readErr != nil {
		return nil, readErr
	}
	if closeErr != nil {
		return nil, fmt.Errorf("closing the state file: %w", closeErr)
	}
	return data, nil
}

func readCapped(r io.Reader) ([]byte, error) {
	data, err := io.ReadAll(io.LimitReader(r, maxBytes+1))
	if err != nil {
		return nil, fmt.Errorf("reading the state: %w", err)
	}
	switch {
	case int64(len(data)) > maxBytes:
		return nil, ErrTooLarge
	case len(data) == 0:
		return nil, ErrEmpty
	}
	return data, nil
}
