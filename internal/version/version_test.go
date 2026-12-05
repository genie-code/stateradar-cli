// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package version

import "testing"

func TestString(t *testing.T) {
	defer func(saved string) { Version = saved }(Version)

	Version = "v1.2.3"
	if got := String(); got != "v1.2.3" {
		t.Errorf("stamped: %q", got)
	}
	Version = ""
	if got := String(); got == "" {
		t.Error("unstamped: empty")
	}
}
