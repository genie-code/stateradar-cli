// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"io"
	"os"

	"github.com/genie-code/stateradar-cli/internal/client"
)

// Environment is everything a run reads from and writes to, so tests can
// run it without the process's own environment, streams or clock.
type Environment struct {
	// Args are the command line without the program name.
	Args []string
	// LookupEnv reads an environment variable.
	LookupEnv       func(string) (string, bool)
	Stdin           io.Reader
	StdinIsTerminal bool
	Stdout          io.Writer
	Stderr          io.Writer
	// Clock is client.RealClock when nil.
	Clock client.Clock
}

// System is the process's own environment.
func System(args []string) Environment {
	return Environment{
		Args:            args,
		LookupEnv:       os.LookupEnv,
		Stdin:           os.Stdin,
		StdinIsTerminal: isTerminal(os.Stdin),
		Stdout:          os.Stdout,
		Stderr:          os.Stderr,
	}
}

// isTerminal reports whether f is a character device, as a terminal is.
func isTerminal(f *os.File) bool {
	info, err := f.Stat()
	return err == nil && info.Mode()&os.ModeCharDevice != 0
}

// getenv reads a variable, "" when unset.
func (e Environment) getenv(name string) string {
	value, _ := e.LookupEnv(name)
	return value
}
