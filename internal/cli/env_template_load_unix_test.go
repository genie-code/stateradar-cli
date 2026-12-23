// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

//go:build unix

package cli

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// loadTemplate returns the environment a program started from a shell gets,
// once the shell, which held only PATH and exported, loaded the env.example in
// dir the way that file describes.
func loadTemplate(t *testing.T, dir string, exported map[string]string) map[string]string {
	t.Helper()
	cmd := exec.Command("sh", "-c", "set -a; . ./env.example; set +a; exec env")
	cmd.Dir = dir
	cmd.Env = []string{"PATH=" + os.Getenv("PATH")}
	for name, value := range exported {
		cmd.Env = append(cmd.Env, name+"="+value)
	}
	output, err := cmd.Output()
	if err != nil {
		t.Fatalf("loading the template in a shell: %v", err)
	}
	loaded := map[string]string{}
	for line := range strings.Lines(string(output)) {
		if name, value, ok := strings.Cut(strings.TrimSuffix(line, "\n"), "="); ok {
			loaded[name] = value
		}
	}
	return loaded
}

// A dedicated deployment's address must survive loading the template: without
// it the CLI sends the token and the state to the default deployment. Only the
// selection is checked, so no request is made whatever it selects.
func TestEnvTemplateLoad_KeepsTheSelectedEndpoint(t *testing.T) {
	const (
		root      = "../.."
		dedicated = "https://drift.example.com"
		other     = "https://other.example.com"
	)
	withLine := func(line string) string {
		dir := t.TempDir()
		if err := os.WriteFile(filepath.Join(dir, "env.example"), []byte(line+"\n"), 0o600); err != nil {
			t.Fatal(err)
		}
		return dir
	}
	tests := []struct {
		name, dir, exported, flag, want string
	}{
		{name: "the template keeps an exported address", dir: root, exported: dedicated, want: dedicated},
		{name: "the template sets none", dir: root, want: defaultAPIURL},
		{name: "the flag wins", dir: root, exported: other, flag: dedicated, want: dedicated},
		{name: "an address set in the copy wins", dir: withLine(envAPIURL + "=" + dedicated), exported: other, want: dedicated},
		// The defect the commented line avoids, which the first case must be
		// able to see.
		{name: "an active empty line loses it", dir: withLine(envAPIURL + "="), exported: dedicated, want: defaultAPIURL},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			exported := map[string]string{}
			if tt.exported != "" {
				exported[envAPIURL] = tt.exported
			}
			loaded := loadTemplate(t, tt.dir, exported)
			flags := scanFlags{project: itoa(testProject), apiURL: tt.flag}
			cfg, err := resolveScanConfig(flags, func(name string) string { return loaded[name] })
			if err != nil {
				t.Fatal(err)
			}
			if got := cfg.baseURL.String(); got != tt.want {
				t.Errorf("selected %s, want %s", got, tt.want)
			}
		})
	}
}
