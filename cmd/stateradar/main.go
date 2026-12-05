// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

// Command stateradar uploads Terraform or OpenTofu state to StateRadar for a
// drift scan.
package main

import (
	"context"
	"os"
	"os/signal"
	"syscall"

	"github.com/genie-code/stateradar-cli/internal/cli"
)

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	// The first signal ends the run; after it, the default handling is back,
	// so a second one kills the process if the run does not end.
	go func() {
		<-ctx.Done()
		stop()
	}()
	code := cli.Run(ctx, cli.System(os.Args[1:]))
	stop()
	os.Exit(code)
}
