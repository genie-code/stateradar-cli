// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"runtime"
	"strings"

	"github.com/genie-code/stateradar-cli/internal/input"
)

// The shape of a StateRadar machine API token, as the API issues it: the
// prefix and 43 characters of unpadded base64url.
const (
	tokenPrefix     = "sr_"
	tokenBodyLength = 43
	// maxTokenFileBytes bounds what is read from a token file; a first line
	// longer than that is refused.
	maxTokenFileBytes = 4096
)

var (
	errTokenFileNotRegular = errors.New("the token file is not a regular file")
	errTokenLineTooLong    = fmt.Errorf("the token file's first line is longer than %d bytes", maxTokenFileBytes)
)

// readToken returns the API token: the first line of tokenFile when one is
// given, else STATERADAR_API_TOKEN. warn receives a warning about a token
// file others can read. No error and no warning holds the token or the path.
// Reading the file gives up when ctx ends.
func readToken(ctx context.Context, tokenFile string, lookup func(string) string, warn func(string)) (string, error) {
	var token, source string
	if tokenFile != "" {
		read, err := readTokenFile(ctx, tokenFile, warn)
		if err != nil {
			return "", err
		}
		token, source = read, "the token file"
	} else {
		token, source = lookup(envAuth), envAuth
	}
	token = strings.TrimSpace(token)
	if token == "" {
		return "", fmt.Errorf("no API token: set %s or pass --token-file", envAuth)
	}
	if !wellFormedToken(token) {
		return "", fmt.Errorf("the API token in %s is not well formed: an API token is %s followed by %d characters of A-Z, a-z, 0-9, - and _",
			source, tokenPrefix, tokenBodyLength)
	}
	return token, nil
}

// readTokenFile returns the first line of a token file. Only a regular file
// is read: a FIFO or a device could block or never end. The check runs
// before the file is opened, since opening a FIFO blocks, and again on the
// open file.
func readTokenFile(ctx context.Context, path string, warn func(string)) (string, error) {
	info, err := os.Stat(path)
	if err != nil {
		return "", input.FileError("the token file", err)
	}
	if !info.Mode().IsRegular() {
		return "", errTokenFileNotRegular
	}
	read, err := input.Under(ctx, func() (tokenFileRead, error) { return firstLine(path) })
	if err != nil {
		return "", err
	}
	if runtime.GOOS != "windows" && read.perm&0o077 != 0 {
		warn("warning: the token file can be read by other users; restrict it with chmod 600")
	}
	return read.line, nil
}

// tokenFileRead is what firstLine found: the line, and the mode of the file
// it came from, so the warning is about the file that was read.
type tokenFileRead struct {
	line string
	perm fs.FileMode
}

func firstLine(path string) (tokenFileRead, error) {
	f, err := os.Open(path) //nolint:gosec // reason: reading the file the user named is what --token-file is for
	if err != nil {
		return tokenFileRead{}, input.FileError("the token file", err)
	}
	read, err := readFirstLine(f)
	closeErr := f.Close()
	if err != nil {
		return tokenFileRead{}, err
	}
	if closeErr != nil {
		return tokenFileRead{}, input.FileError("the token file", closeErr)
	}
	return read, nil
}

func readFirstLine(f *os.File) (tokenFileRead, error) {
	info, err := f.Stat()
	if err != nil {
		return tokenFileRead{}, input.FileError("the token file", err)
	}
	if !info.Mode().IsRegular() {
		return tokenFileRead{}, errTokenFileNotRegular
	}
	line, err := firstLineOf(f)
	if err != nil {
		return tokenFileRead{}, err
	}
	return tokenFileRead{line: line, perm: info.Mode().Perm()}, nil
}

// firstLineOf reads at most maxTokenFileBytes and one byte more from r, and
// returns the first line, refusing one that does not end within them.
func firstLineOf(r io.Reader) (string, error) {
	data, err := io.ReadAll(io.LimitReader(r, maxTokenFileBytes+1))
	if err != nil {
		return "", input.FileError("the token file", err)
	}
	line, _, found := bytes.Cut(data, []byte("\n"))
	if !found && len(data) > maxTokenFileBytes {
		return "", errTokenLineTooLong
	}
	return string(line), nil
}

func wellFormedToken(token string) bool {
	body, ok := strings.CutPrefix(token, tokenPrefix)
	if !ok || len(body) != tokenBodyLength {
		return false
	}
	for _, c := range body {
		if !isBase64URL(c) {
			return false
		}
	}
	return true
}

func isBase64URL(c rune) bool {
	return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-' || c == '_'
}
