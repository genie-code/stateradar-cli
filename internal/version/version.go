// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

// Package version holds the build version, injected at build time via
// -ldflags "-X github.com/genie-code/stateradar-cli/internal/version.Version=...".
package version

import "runtime/debug"

// Version is the stamped build version; empty when the build did not set it.
var Version = ""

// String returns the stamped version, else the module version Go recorded in
// the binary (set by go install of a tagged release), else "dev".
func String() string {
	if Version != "" {
		return Version
	}
	if info, ok := debug.ReadBuildInfo(); ok && info.Main.Version != "" && info.Main.Version != "(devel)" {
		return info.Main.Version
	}
	return "dev"
}
