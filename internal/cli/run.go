// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

// Package cli is the stateradar command: argument parsing, configuration
// from flags and the environment, the scan workflow and its exit codes.
package cli

import (
	"context"
	"io"

	"github.com/genie-code/stateradar-cli/internal/report"
	"github.com/genie-code/stateradar-cli/internal/version"
)

// Run runs the command env.Args names and returns the process exit code.
// ctx is cancelled by SIGINT and SIGTERM.
func Run(ctx context.Context, env Environment) int {
	errs := &printer{w: env.Stderr}
	if len(env.Args) == 0 {
		errs.usage(mainUsage)
		return ExitError
	}
	switch env.Args[0] {
	case "scan":
		return runScan(ctx, env, env.Args[1:], errs)
	case "version":
		return writeOut(env.Stdout, "stateradar "+version.String()+"\n", errs)
	case "help", "-h", "-help", "--help":
		return writeOut(env.Stdout, mainUsage, errs)
	default:
		errs.say("stateradar: unknown command; run stateradar help")
		return ExitError
	}
}

// writeOut writes text to standard output, which is what the run reports.
// The texts are this program's own, which the command guard leaves as they
// are; it runs anyway, so nothing reaches standard output without it.
func writeOut(w io.Writer, text string, errs *printer) int {
	if _, err := io.WriteString(w, report.NeutralizeCommands(text)); err != nil {
		errs.say("stateradar: writing the output: %v", err)
		return ExitError
	}
	return ExitOK
}
