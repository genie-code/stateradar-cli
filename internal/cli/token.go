package cli

import (
	"bufio"
	"errors"
	"fmt"
	"io"
	"os"
	"runtime"
	"strings"
)

// The shape of an API token (stateradar-api internal/auth/apitoken.go): the
// prefix and 43 characters of unpadded base64url.
const (
	tokenPrefix     = "sr_"
	tokenBodyLength = 43
	// maxTokenFileBytes bounds what is read from a token file.
	maxTokenFileBytes = 4096
)

// readToken returns the API token: the first line of tokenFile when one is
// given, else STATERADAR_API_TOKEN. warn receives a warning about a token
// file others can read. No error and no warning holds the token.
func readToken(tokenFile string, lookup func(string) string, warn func(string)) (string, error) {
	var token, source string
	if tokenFile != "" {
		read, err := readTokenFile(tokenFile, warn)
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

func readTokenFile(path string, warn func(string)) (string, error) {
	f, err := os.Open(path) //nolint:gosec // reason: reading the file the user named is what --token-file is for
	if err != nil {
		return "", fmt.Errorf("reading the token file: %w", err)
	}
	line, readErr := firstLine(f, warn)
	closeErr := f.Close()
	if readErr != nil {
		return "", readErr
	}
	if closeErr != nil {
		return "", fmt.Errorf("closing the token file: %w", closeErr)
	}
	return line, nil
}

// firstLine reads the first line of a token file, warning when the file can
// be read by its group or by others. The mode comes from the open file, so it
// is the file that is read.
func firstLine(f *os.File, warn func(string)) (string, error) {
	info, err := f.Stat()
	if err != nil {
		return "", fmt.Errorf("reading the token file: %w", err)
	}
	if runtime.GOOS != "windows" && info.Mode().Perm()&0o077 != 0 {
		warn("warning: the token file can be read by other users; restrict it with chmod 600")
	}
	line, err := bufio.NewReader(io.LimitReader(f, maxTokenFileBytes)).ReadString('\n')
	if err != nil && !errors.Is(err, io.EOF) {
		return "", fmt.Errorf("reading the token file: %w", err)
	}
	return line, nil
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
