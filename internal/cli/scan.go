// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"context"
	"errors"
	"fmt"
	"io"
	"strings"

	"github.com/genie-code/stateradar-cli/internal/api"
	"github.com/genie-code/stateradar-cli/internal/client"
	"github.com/genie-code/stateradar-cli/internal/input"
	"github.com/genie-code/stateradar-cli/internal/redact"
	"github.com/genie-code/stateradar-cli/internal/report"
	"github.com/genie-code/stateradar-cli/internal/version"
)

// maxInterruptedRetries is how often the state is uploaded again after its
// scan ended failed as interrupted, when the instance holding the state in
// memory stopped first.
const maxInterruptedRetries = 2

func runScan(ctx context.Context, env Environment, args []string, errs *printer) int {
	// Defence in depth, from the first line written: whatever looks like a
	// token on the command line or in the environment. No message repeats an
	// argument or a variable, so these only matter if that rule breaks.
	errs.addTokenShaped(args...)
	errs.addTokenShaped(env.getenv(envAuth))
	flags, err := parseScanFlags(args)
	if errors.Is(err, errHelp) {
		return writeOut(env.Stdout, scanUsage, errs)
	}
	if err != nil {
		errs.say("stateradar scan: %v (see stateradar scan --help)", err)
		return ExitError
	}
	cfg, err := resolveScanConfig(flags, env.LookupEnv)
	if err != nil {
		errs.say("stateradar scan: %v", err)
		return ExitError
	}

	// The deadline is in force before anything is read: a token file or a
	// state that never ends must not outlast --timeout or a signal.
	runCtx, cancel := context.WithTimeout(ctx, cfg.timeout)
	defer cancel()
	s := &scanRun{cfg: cfg, errs: errs}
	token, err := readToken(runCtx, cfg.tokenFile, env.getenv, func(warning string) { errs.say("%s", warning) })
	if err != nil {
		errs.say("stateradar scan: %s", s.failure(ctx, runCtx, err))
		return ExitError
	}
	// Answer bodies are redacted as they arrive, but an error of net/http can
	// quote what a server sent outside any body (a malformed status line),
	// and a token read from a file is nowhere else the printer would find it.
	errs.addSecret(token)
	s.state, err = input.Read(runCtx, input.Source{Path: cfg.stateFile, Stdin: env.Stdin, StdinIsTerminal: env.StdinIsTerminal})
	if err != nil {
		errs.say("stateradar scan: %s", s.failure(ctx, runCtx, err))
		return ExitError
	}

	s.client = client.New(client.Options{
		BaseURL:   cfg.baseURL,
		Token:     token,
		UserAgent: "stateradar-cli/" + version.String(),
		Clock:     env.Clock,
		Progress:  func(line string) { errs.say("%s", line) },
	})
	rep, err := s.run(runCtx)
	if err != nil {
		errs.say("stateradar scan: %s", s.failure(ctx, runCtx, err))
		return ExitError
	}
	code := writeReport(env.Stdout, cfg.format, rep, errs)
	if errs.failed && code == ExitOK {
		return ExitError
	}
	return code
}

// scanRun is one scan command after its configuration was checked.
type scanRun struct {
	cfg    scanConfig
	state  []byte
	client *client.Client
	errs   *printer
	// scanID is the latest scan the upload queued, and running says it may
	// not have ended, for the message of a run that stops early.
	scanID     uint64
	running    bool
	lastStatus string
}

func (s *scanRun) run(ctx context.Context) (report.Report, error) {
	scan, err := s.upload(ctx)
	if err != nil {
		return report.Report{}, err
	}
	if !s.cfg.wait {
		return report.Report{Scan: report.FromScan(scan), ExitCode: ExitOK, Outcome: outcomeAccepted}, nil
	}
	final, err := s.wait(ctx, scan)
	if err != nil {
		return report.Report{}, err
	}
	code, outcome := verdict(final, s.cfg.failOnDrift)
	rep := report.Report{Scan: report.FromScan(final), Waited: true, ExitCode: code, Outcome: outcome}
	if final.Status == api.StatusCompleted || final.Status == api.StatusPartial {
		if err := s.addFindings(ctx, &rep); err != nil {
			return report.Report{}, err
		}
	}
	s.explain(final, outcome)
	return rep, nil
}

func (s *scanRun) upload(ctx context.Context) (api.Scan, error) {
	s.errs.say("uploading the state (%d bytes) for a scan of project %d", len(s.state), s.cfg.projectID)
	scan, err := s.client.Upload(ctx, s.cfg.projectID, s.state)
	if err != nil {
		return api.Scan{}, err
	}
	s.scanID, s.running, s.lastStatus = scan.ID, !api.Terminal(scan.Status), scan.Status
	s.errs.say("scan %d: %s", scan.ID, scan.Status)
	// Said here, not with the result: a run without --wait, one that stops
	// early and a CI log of --format json show them too.
	for _, line := range report.WarningLines(scan.Warnings) {
		s.errs.say("warning: scan %d: %s", scan.ID, line)
	}
	return scan, nil
}

// wait follows the scan to its end, uploading the state again when its
// instance stopped before it ended.
func (s *scanRun) wait(ctx context.Context, scan api.Scan) (api.Scan, error) {
	for retries := 0; ; retries++ {
		final, err := s.client.WaitScan(ctx, s.cfg.projectID, scan.ID, s.observe)
		if err != nil {
			return api.Scan{}, err
		}
		s.running = false
		if final.Status != api.StatusFailed || final.StatusReason != api.ReasonInterrupted || retries == maxInterruptedRetries {
			return final, nil
		}
		s.errs.say("scan %d was interrupted: the StateRadar instance holding the state stopped; uploading it again (%d of %d)",
			final.ID, retries+1, maxInterruptedRetries)
		scan, err = s.upload(ctx)
		if err != nil {
			return api.Scan{}, err
		}
	}
}

// observe reports each change of the scan's status.
func (s *scanRun) observe(scan api.Scan) {
	if scan.Status != s.lastStatus {
		s.lastStatus = scan.Status
		s.errs.say("scan %d: %s", scan.ID, scan.Status)
	}
}

// addFindings reads the project's detected drift records into rep. A failure to
// read them is reported and makes a clean run exit 1, but keeps a verdict of
// drift or of an incomplete scan, which stands without them. Only a run that
// was interrupted or ran out of time fails as a whole.
func (s *scanRun) addFindings(ctx context.Context, rep *report.Report) error {
	page, err := s.client.OpenDrift(ctx, s.cfg.projectID)
	if err == nil {
		rep.Findings = report.FromDrift(page.Records, page.Total)
		return nil
	}
	if ctx.Err() != nil {
		return err
	}
	rep.FindingsError = err.Error()
	s.errs.say("stateradar scan: reading the detected drift records: %v", err)
	if rep.ExitCode == ExitOK {
		rep.ExitCode, rep.Outcome = ExitError, outcomeError
	}
	return nil
}

// explain says on standard error why a scan did not give a clean answer.
func (s *scanRun) explain(scan api.Scan, outcome string) {
	switch {
	case outcome == outcomePartial:
		s.errs.say("warning: scan %d ended partial: some resource types were not fully checked, so it is not a complete check", scan.ID)
	case outcome == outcomeIncomplete:
		s.errs.say("stateradar scan: scan %d ended partial: some resource types were not fully checked, so --fail-on-drift cannot certify that there is no drift", scan.ID)
	case scan.Status == api.StatusFailed || scan.Status == api.StatusCancelled:
		message := fmt.Sprintf("stateradar scan: scan %d ended %s", scan.ID, scan.Status)
		if scan.StatusReason != "" {
			message += ": " + report.ReasonText(scan.StatusReason)
		}
		s.errs.say("%s", message)
	}
}

// failure is the message of a run that stopped with err.
func (s *scanRun) failure(signalCtx, runCtx context.Context, err error) string {
	where := ""
	if s.running {
		where = fmt.Sprintf("; scan %d goes on on the server", s.scanID)
	}
	switch {
	case signalCtx.Err() != nil:
		return "interrupted" + where
	case errors.Is(err, client.ErrTimeout):
		return err.Error() + where
	case runCtx.Err() != nil:
		return fmt.Sprintf("timed out after %s (--timeout)%s", s.cfg.timeout, where)
	default:
		return err.Error() + where
	}
}

// writeReport writes the report to standard output, the API token taken
// out of it, and returns the exit code, ExitError when the report could not
// be written. The command guard runs again after the redaction, whose
// placeholder starts with '[' and so can complete a "##[".
func writeReport(w io.Writer, format string, rep report.Report, errs *printer) int {
	write, neutralize := report.WriteText, report.NeutralizeCommands
	if format == formatJSON {
		write, neutralize = report.WriteJSON, report.NeutralizeJSONCommands
	}
	var out strings.Builder
	if err := write(&out, rep); err != nil {
		errs.say("stateradar scan: rendering the result: %v", err)
		return ExitError
	}
	if _, err := io.WriteString(w, neutralize(redact.String(out.String(), errs.secrets...))); err != nil {
		errs.say("stateradar scan: writing the result: %v", err)
		return ExitError
	}
	return rep.ExitCode
}
