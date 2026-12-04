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
	code := cli.Run(ctx, cli.System(os.Args[1:]))
	stop()
	os.Exit(code)
}
