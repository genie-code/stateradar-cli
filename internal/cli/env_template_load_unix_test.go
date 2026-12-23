// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

//go:build unix

package cli

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// loadTemplate returns the environment a program started from a shell gets,
// once the shell, which held only PATH and exported, loaded the env.example in
// dir the way that file describes. A file the shell cannot read as commands is
// an error, where some shells would go on.
func loadTemplate(dir string, exported map[string]string) (map[string]string, error) {
	cmd := exec.Command("sh", "-c", "set -a; . ./env.example || exit; set +a; exec env")
	cmd.Dir = dir
	cmd.Env = []string{"PATH=" + os.Getenv("PATH")}
	for name, value := range exported {
		cmd.Env = append(cmd.Env, name+"="+value)
	}
	output, err := cmd.Output()
	if err != nil {
		return nil, err
	}
	loaded := map[string]string{}
	for line := range strings.Lines(string(output)) {
		if name, value, ok := strings.Cut(strings.TrimSuffix(line, "\n"), "="); ok {
			loaded[name] = value
		}
	}
	return loaded, nil
}

// endpointLoad is one way to load the env.example in dir, with an address
// exported before or passed as --api-url, and the address to be selected.
type endpointLoad struct {
	dir, exported, flag, want string
}

// problem says what is wrong with the address selected, or nothing. It never
// repeats that address or anything else from the template: the shell's error is
// its exit status, and the errors of resolveScanConfig hold no value.
func (l endpointLoad) problem() string {
	exported := map[string]string{}
	if l.exported != "" {
		exported[envAPIURL] = l.exported
	}
	loaded, err := loadTemplate(l.dir, exported)
	if err != nil {
		return fmt.Sprintf("the shell cannot load env.example: %v", err)
	}
	flags := scanFlags{project: itoa(testProject)}
	if l.flag != "" {
		flags.apiURL = &l.flag
	}
	cfg, err := resolveScanConfig(flags, func(name string) (string, bool) {
		value, set := loaded[name]
		return value, set
	})
	if err != nil {
		return fmt.Sprintf("with env.example loaded: %v", err)
	}
	switch cfg.baseURL.String() {
	case l.want:
		return ""
	case defaultAPIURL:
		return "the default address is selected, want " + l.want
	default:
		return "another address is selected, want " + l.want
	}
}

func writeTemplate(t *testing.T, content string) string {
	t.Helper()
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "env.example"), []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
	return dir
}

// A dedicated deployment's address must survive loading the template: an active
// line would replace it, an empty one stopping the scan and one with the
// default sending the token and the state there. Only the selection is checked,
// so no request is made whatever it selects.
func TestEnvTemplateLoad_KeepsTheSelectedEndpoint(t *testing.T) {
	const (
		root      = "../.."
		dedicated = "https://drift.example.com"
		other     = "https://other.example.com"
	)
	tests := []struct {
		name string
		load endpointLoad
	}{
		{"the template keeps an exported address", endpointLoad{dir: root, exported: dedicated, want: dedicated}},
		{"the template sets none", endpointLoad{dir: root, want: defaultAPIURL}},
		{"the flag wins", endpointLoad{dir: root, exported: other, flag: dedicated, want: dedicated}},
		{"an address set in the copy wins", endpointLoad{dir: writeTemplate(t, envAPIURL+"="+dedicated+"\n"), exported: other, want: dedicated}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if problem := tt.load.problem(); problem != "" {
				t.Error(problem)
			}
		})
	}
}

// Each way a template can lose the address, which the test above must be able to
// see. That test prints what problem returns, so problem must not repeat a value
// whatever is wrong with the template.
func TestEnvTemplateLoad_ProblemsRepeatNoValue(t *testing.T) {
	const (
		value     = "hunter2hunter2"
		dedicated = "https://drift.example.com"
	)
	tests := []struct {
		name, content, want string
	}{
		{"another address", envAPIURL + "=https://" + value + ".example.com\n", "another address is selected, want " + dedicated},
		{"the default address", envAPIURL + "=" + defaultAPIURL + "\n", "the default address is selected, want " + dedicated},
		// What the template's commented line avoids.
		{"an active empty line", envAPIURL + "=\n", "with env.example loaded: " + envAPIURL + " is set but empty"},
		{"user information", envAPIURL + "=https://user:" + value + "@example.com\n", "must not hold user information"},
		{"not a URL", envAPIURL + "=" + value + "\n", "not an absolute URL"},
		{"a query", envAPIURL + "=https://example.com?x=" + value + "\n", "must not hold a query"},
		{"a path", envAPIURL + "=https://example.com/" + value + "\n", "must be the host only"},
		// The shell takes it for a command and names it on standard error.
		{"a line that is only a value", value + "\n", "the shell cannot load env.example: exit status"},
		{"a quote that is not closed", envAPIURL + "=\"" + value + "\n", "the shell cannot load env.example: exit status"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got := endpointLoad{dir: writeTemplate(t, tt.content), exported: dedicated, want: dedicated}.problem()
			if !strings.Contains(got, tt.want) {
				t.Errorf("got %q, want it to contain %q", got, tt.want)
			}
			if strings.Contains(got, value) {
				t.Error("the problem repeats a value")
			}
		})
	}
}
