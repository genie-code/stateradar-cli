// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"fmt"
	"io"
	"regexp"
	"strconv"

	"github.com/genie-code/stateradar-cli/internal/redact"
	"github.com/genie-code/stateradar-cli/internal/report"
)

// maxLineRunes bounds one line on standard error.
const maxLineRunes = 1000

// printer writes progress, warnings and errors to standard error. Every line
// is redacted, then truncated and sanitized, since lines carry server text,
// and everything written passes report.NeutralizeCommands last.
type printer struct {
	w io.Writer
	// secrets are the API token once it was read, and anything that looks
	// like a token in the environment or on the command line before that;
	// they are taken out of every line, since a line can repeat what a server
	// sent back or what a mistyped command line held.
	secrets []string
	// failed records a write that failed, so the run does not end with
	// exit 0 after it could not say everything it had to.
	failed bool
}

func (p *printer) say(format string, args ...any) {
	p.write(report.Clean(redact.String(fmt.Sprintf(format, args...), p.secrets...), maxLineRunes) + "\n")
}

// usage writes one of this program's own help texts, which the command
// guard leaves as they are.
func (p *printer) usage(text string) {
	p.write(text)
}

func (p *printer) write(text string) {
	if _, err := io.WriteString(p.w, report.NeutralizeCommands(text)); err != nil {
		p.failed = true
	}
}

// addSecret has every later line redact secret.
func (p *printer) addSecret(secret string) {
	if secret != "" {
		p.secrets = append(p.secrets, secret)
	}
}

// tokenShaped finds what looks like an API token anywhere in a string.
var tokenShaped = regexp.MustCompile(tokenPrefix + `[A-Za-z0-9_-]{` + strconv.Itoa(tokenBodyLength) + `}`)

// addTokenShaped has every later line redact anything in values that looks
// like an API token, before any of them was checked.
func (p *printer) addTokenShaped(values ...string) {
	for _, value := range values {
		for _, match := range tokenShaped.FindAllString(value, -1) {
			p.addSecret(match)
		}
	}
}
