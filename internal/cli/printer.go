package cli

import (
	"fmt"
	"io"
	"strings"

	"github.com/genie-code/stateradar-cli/internal/report"
)

// maxLineRunes bounds one line on standard error.
const maxLineRunes = 1000

// printer writes progress, warnings and errors to standard error. Every line
// is truncated and sanitized, since lines carry server text.
type printer struct {
	w io.Writer
	// token is the API token once it was read; redact takes it out of every
	// line, since a line can repeat what a server sent back.
	token string
	// failed records a write that failed, so the run does not end with
	// exit 0 after it could not say everything it had to.
	failed bool
}

func (p *printer) say(format string, args ...any) {
	p.write(report.Clean(redact(fmt.Sprintf(format, args...), p.token), maxLineRunes) + "\n")
}

// usage writes one of this program's own help texts, as it is.
func (p *printer) usage(text string) {
	p.write(text)
}

func (p *printer) write(text string) {
	if _, err := io.WriteString(p.w, text); err != nil {
		p.failed = true
	}
}

// redactedToken stands in for the API token wherever output would repeat it.
const redactedToken = "[api token]"

// redact replaces every occurrence of token in text.
func redact(text, token string) string {
	if token == "" {
		return text
	}
	return strings.ReplaceAll(text, token, redactedToken)
}
