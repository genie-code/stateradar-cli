// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"testing"

	"github.com/genie-code/stateradar-cli/internal/report"
	"github.com/genie-code/stateradar-cli/internal/version"
)

// The program's own texts pass the command guard too, which must leave them
// as they are.
func TestUsage_TextsPassTheCommandGuardUnchanged(t *testing.T) {
	for name, text := range map[string]string{
		"main": mainUsage, "scan": scanUsage, "version": "stateradar " + version.String() + "\n",
	} {
		if got := report.NeutralizeCommands(text); got != text {
			t.Errorf("%s: the guard changes the text:\n%s", name, got)
		}
	}
	for _, args := range [][]string{{"help"}, {"scan", "--help"}} {
		r := runWith(t, map[string]string{}, runOpts{args: args})
		if want := map[string]string{"help": mainUsage, "scan": scanUsage}[args[0]]; r.code != ExitOK || r.stdout != want {
			t.Errorf("%v: exit %d, stdout:\n%s", args, r.code, r.stdout)
		}
	}
}
