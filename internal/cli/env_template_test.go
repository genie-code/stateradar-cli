// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"fmt"
	"go/ast"
	"go/parser"
	"go/token"
	"io/fs"
	"maps"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"testing"
)

// env.example is the template of the variables the CLI reads. TestEnvTemplate
// compares its names with the STATERADAR_ string literals of the Go sources;
// DEVELOPMENT.md ("Environment variables") states what that does not see.

var (
	envNameLiteral = regexp.MustCompile(`^STATERADAR_[A-Z0-9_]+$`)
	assignmentLine = regexp.MustCompile(`^([A-Z][A-Z0-9_]*)=(.*)$`)
	secretName     = regexp.MustCompile(`TOKEN|SECRET|PASSWORD|KEY`)
)

func TestEnvTemplate(t *testing.T) {
	const root = "../.."
	read, err := sourceEnvNames(root)
	if err != nil {
		t.Fatal(err)
	}
	template, err := os.ReadFile(filepath.Join(root, "env.example"))
	if err != nil {
		t.Fatal(err)
	}
	for _, problem := range templateProblems(string(template), read) {
		t.Error(problem)
	}
}

// templateProblems compares the template with the names the sources read. A
// problem never repeats a value or a refused line, which may hold a secret.
func templateProblems(template string, read map[string]bool) []string {
	problems := []string{}
	active := map[string]bool{}
	for i, line := range strings.Split(template, "\n") {
		line = strings.TrimSpace(line)
		// A commented assignment defines nothing, but its value is as public
		// as an active one.
		commented := strings.HasPrefix(line, "#")
		match := assignmentLine.FindStringSubmatch(strings.TrimLeft(line, "# \t"))
		report := func(format string, args ...any) {
			problems = append(problems, fmt.Sprintf("env.example:%d: ", i+1)+fmt.Sprintf(format, args...))
		}
		if match == nil {
			if line != "" && !commented {
				report("not a blank line, a comment or NAME=value")
			}
			continue
		}
		name, value := match[1], match[2]
		if value != "" && secretName.MatchString(name) {
			report("%s is a secret: leave its value empty", name)
		}
		if strings.Contains(value, "://") && strings.Contains(value, "@") {
			report("%s must not hold credentials in a URL", name)
		}
		if commented {
			continue
		}
		switch {
		case active[name]:
			report("%s is listed twice", name)
		case !read[name]:
			report("%s is named by no Go source: remove the line", name)
		}
		active[name] = true
	}
	for _, name := range slices.Sorted(maps.Keys(read)) {
		if !active[name] {
			problems = append(problems, "env.example has no active line for "+name)
		}
	}
	return problems
}

// sourceEnvNames returns the variables named by the module's Go sources under
// root: every string literal that is a STATERADAR_ name as a whole. Tests,
// testdata, vendor, nested modules and what go ignores are left out.
func sourceEnvNames(root string) (map[string]bool, error) {
	names := map[string]bool{}
	err := filepath.WalkDir(root, func(path string, entry fs.DirEntry, err error) error {
		if err != nil || path == root {
			return err
		}
		name := entry.Name()
		ignored := strings.HasPrefix(name, ".") || strings.HasPrefix(name, "_")
		if entry.IsDir() {
			_, nested := os.Stat(filepath.Join(path, "go.mod"))
			if ignored || name == "testdata" || name == "vendor" || nested == nil {
				return fs.SkipDir
			}
			return nil
		}
		if ignored || !strings.HasSuffix(name, ".go") || strings.HasSuffix(name, "_test.go") {
			return nil
		}
		return addEnvNames(names, path)
	})
	return names, err
}

// addEnvNames adds to names the string literals of the file at path that are
// each a variable's name as a whole.
func addEnvNames(names map[string]bool, path string) error {
	file, err := parser.ParseFile(token.NewFileSet(), path, nil, parser.SkipObjectResolution)
	if err != nil {
		return err
	}
	ast.Inspect(file, func(node ast.Node) bool {
		if literal, ok := node.(*ast.BasicLit); ok && literal.Kind == token.STRING {
			if value, err := strconv.Unquote(literal.Value); err == nil && envNameLiteral.MatchString(value) {
				names[value] = true
			}
		}
		return true
	})
	return nil
}

func TestEnvTemplateProblems(t *testing.T) {
	read := map[string]bool{"STATERADAR_API_TOKEN": true, "STATERADAR_API_URL": true}
	const auth, address = "STATERADAR_API_TOKEN=\n", "STATERADAR_API_URL=\n"
	tests := []struct {
		name, template, want string
	}{
		{"comments and white space", "# Set STATERADAR_API_TOKEN=... in CI.\n\n  " + auth + "\t# " + auth + address, ""},
		{"missing", auth, "no active line for STATERADAR_API_URL"},
		{"only commented out", auth + "# " + address, "no active line for STATERADAR_API_URL"},
		{"unknown", auth + address + "STATERADAR_OLD=\n", "STATERADAR_OLD is named by no Go source"},
		{"duplicate", auth + address + address, "STATERADAR_API_URL is listed twice"},
		{"secret value", "STATERADAR_API_TOKEN=changeme\n" + address, "is a secret"},
		{"commented secret value", auth + address + "#STATERADAR_API_TOKEN=changeme\n", "is a secret"},
		{"credentials in a URL", auth + "STATERADAR_API_URL=https://user:changeme@example.com\n", "credentials in a URL"},
		{"unsupported syntax", auth + address + "export " + address, "env.example:3: not a blank line"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got := strings.Join(templateProblems(tt.template, read), "\n")
			if (tt.want == "") != (got == "") || !strings.Contains(got, tt.want) || strings.Contains(got, "\n") {
				t.Errorf("got %q, want one problem containing %q", got, tt.want)
			}
		})
	}
}

func TestEnvTemplateSources(t *testing.T) {
	root := t.TempDir()
	left := "package p\n\nconst v = \"STATERADAR_LEFT_OUT\"\n"
	for name, content := range map[string]string{
		"internal/a/a.go":  "package a\n\n// \"STATERADAR_IN_COMMENT\"\nconst v, w = \"STATERADAR_ONE\", \"set STATERADAR_IN_PROSE\"\n",
		"newtop/deep/b.go": "package b\n\nconst v = `STATERADAR_TWO`\n",
		"a_test.go":        left,
		"testdata/a.go":    left,
		"vendor/v/a.go":    left,
		".hidden/a.go":     left,
		"_old/a.go":        left,
		"nested/go.mod":    "module example.com/nested\n",
		"nested/a.go":      left,
	} {
		path := filepath.Join(root, filepath.FromSlash(name))
		if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	got, err := sourceEnvNames(root)
	if want := map[string]bool{"STATERADAR_ONE": true, "STATERADAR_TWO": true}; err != nil || !maps.Equal(got, want) {
		t.Errorf("got %v (%v), want %v", got, err, want)
	}
}
