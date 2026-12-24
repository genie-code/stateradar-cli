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
	// An optional variable is declared by #NAME=value, with no space after the
	// "#" and none in the value. Any other comment is prose.
	optionalDeclaration = regexp.MustCompile(`^#[A-Z][A-Z0-9_]*=\S*$`)
	secretName          = regexp.MustCompile(`TOKEN|SECRET|PASSWORD|KEY`)
)

// requiredNames are the variables that resolving a scan's configuration and
// reading its token need when no flag replaces them, so the template must set
// each on an active line. TestRequiredNamesAreWhatAScanNeeds holds the list to
// those two steps; a requirement enforced later in a scan is not seen.
var requiredNames = []string{envAuth, envProject}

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
// problem never repeats a value or a refused line, which may hold a secret. It
// does repeat what stands where a name belongs, so upper case letters, digits
// and underscores before a "=" are shown whatever they are.
func templateProblems(template string, read map[string]bool) []string {
	problems := []string{}
	declared := map[string]bool{} // to whether a line for it is active
	for i, line := range strings.Split(template, "\n") {
		line = strings.TrimSpace(line)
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
		// The value in a comment is as public as an active one.
		if problem := valueProblem(name, value); problem != "" {
			report("%s %s", name, problem)
		}
		if commented && !optionalDeclaration.MatchString(line) {
			continue
		}
		if _, twice := declared[name]; twice {
			report("%s is listed twice", name)
		} else if !read[name] {
			report("%s is named by no Go source: remove the line", name)
		}
		declared[name] = declared[name] || !commented
	}
	return append(problems, missingProblems(declared, read)...)
}

// valueProblem says why the template must not show value for name, or nothing.
func valueProblem(name, value string) string {
	switch {
	case value != "" && secretName.MatchString(name):
		return "is a secret: leave its value empty"
	case strings.Contains(value, "://") && strings.Contains(value, "@"):
		return "must not hold credentials in a URL"
	default:
		return ""
	}
}

// missingProblems reports the names in read that the template does not
// declare, and the required ones it declares only as optional.
func missingProblems(declared, read map[string]bool) []string {
	problems := []string{}
	for _, name := range slices.Sorted(maps.Keys(read)) {
		active, listed := declared[name]
		switch {
		case slices.Contains(requiredNames, name) && !active:
			problems = append(problems, fmt.Sprintf("%s is required and env.example has no active %s= line", name, name))
		case !listed:
			problems = append(problems, fmt.Sprintf("env.example does not declare %s: add #%s=, or %s= if it is required", name, name, name))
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
	read := map[string]bool{envAuth: true, envProject: true, envAPIURL: true}
	const (
		secret   = "hunter2hunter2"
		auth     = "STATERADAR_API_TOKEN=\n"
		project  = "STATERADAR_PROJECT_ID=\n"
		address  = "#STATERADAR_API_URL=\n"
		required = auth + project
		all      = required + address
	)
	tests := []struct {
		name, template, want string
	}{
		{"required active, optional commented", all, ""},
		{"comments and white space", "# Set STATERADAR_API_TOKEN=... in CI.\n\n  " + auth + "\t# " + auth + project + "\t" + address, ""},
		{"optional on an active line", required + "STATERADAR_API_URL=\n", ""},
		{"optional with a value", required + "#STATERADAR_API_URL=https://drift.example.com:8443\n", ""},
		{"optional missing", required, "does not declare STATERADAR_API_URL"},
		{"optional commented as prose", required + "# STATERADAR_API_URL=\n", "does not declare STATERADAR_API_URL"},
		{"text after an optional value", required + "#STATERADAR_API_URL=x is an example\n", "does not declare STATERADAR_API_URL"},
		{"required missing", project + address, "STATERADAR_API_TOKEN is required"},
		{"required token as optional", "#" + auth + project + address, "STATERADAR_API_TOKEN is required"},
		{"required project as optional", auth + "#" + project + address, "STATERADAR_PROJECT_ID is required"},
		{"required commented as prose", auth + "# " + project + address, "STATERADAR_PROJECT_ID is required"},
		{"unknown", all + "STATERADAR_OLD=\n", "STATERADAR_OLD is named by no Go source"},
		{"unknown optional", all + "#STATERADAR_OLD=\n", "STATERADAR_OLD is named by no Go source"},
		{"active twice", all + project, "env.example:4: STATERADAR_PROJECT_ID is listed twice"},
		{"optional twice", all + address, "env.example:4: STATERADAR_API_URL is listed twice"},
		{"active, then optional", all + "#" + project, "env.example:4: STATERADAR_PROJECT_ID is listed twice"},
		{"optional, then active", all + "STATERADAR_API_URL=\n", "env.example:4: STATERADAR_API_URL is listed twice"},
		{"twice, with a value", all + "STATERADAR_API_URL=https://" + secret + ".example.com\n", "env.example:4: STATERADAR_API_URL is listed twice"},
		{"unknown, with a value", all + "STATERADAR_OLD=" + secret + "\n", "STATERADAR_OLD is named by no Go source"},
		{"secret value", "STATERADAR_API_TOKEN=" + secret + "\n" + project + address, "STATERADAR_API_TOKEN is a secret"},
		{"TOKEN in a comment", all + "# STATERADAR_API_TOKEN=" + secret, "STATERADAR_API_TOKEN is a secret"},
		{"SECRET in a comment", all + "# STATERADAR_CLIENT_SECRET=" + secret, "STATERADAR_CLIENT_SECRET is a secret"},
		{"PASSWORD in a comment", all + "# STATERADAR_PROXY_PASSWORD=" + secret, "STATERADAR_PROXY_PASSWORD is a secret"},
		{"KEY in a comment", all + "# STATERADAR_SIGNING_KEY=" + secret, "STATERADAR_SIGNING_KEY is a secret"},
		{"credentials in a URL", required + "STATERADAR_API_URL=https://user:" + secret + "@example.com\n", "credentials in a URL"},
		{"credentials in an optional URL", required + "#STATERADAR_API_URL=https://user:" + secret + "@example.com\n", "credentials in a URL"},
		{"credentials in a URL in prose", all + "# STATERADAR_API_URL=https://" + secret + "@example.com\n", "credentials in a URL"},
		{"unsupported syntax", all + "export STATERADAR_API_TOKEN=" + secret, "env.example:4: not a blank line"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got := strings.Join(templateProblems(tt.template, read), "\n")
			if (tt.want == "") != (got == "") || !strings.Contains(got, tt.want) || strings.Contains(got, "\n") {
				t.Errorf("got %q, want one problem containing %q", got, tt.want)
			}
			if strings.Contains(got, secret) {
				t.Error("a problem repeats a value")
			}
		})
	}
}

// The list is checked against the two steps that read the environment: with
// these variables and no flag, resolveScanConfig and readToken succeed, and
// without any one of them they do not. No scan is run and no request made.
func TestRequiredNamesAreWhatAScanNeeds(t *testing.T) {
	values := map[string]string{envAuth: testToken, envProject: itoa(testProject), envAPIURL: "https://drift.example.com"}
	resolve := func(without string) error {
		lookup := func(name string) (string, bool) {
			if name == without || !slices.Contains(requiredNames, name) {
				return "", false
			}
			return values[name], true
		}
		if _, err := resolveScanConfig(scanFlags{}, lookup); err != nil {
			return err
		}
		_, err := readToken(t.Context(), "", Environment{LookupEnv: lookup}.getenv, func(string) {})
		return err
	}

	if err := resolve(""); err != nil {
		t.Errorf("with only requiredNames set: %v", err)
	}
	for _, name := range requiredNames {
		if err := resolve(name); err == nil || !strings.Contains(err.Error(), name) {
			t.Errorf("without %s: %v, want an error naming it", name, err)
		}
	}
}

func TestEnvTemplateSources(t *testing.T) {
	root := t.TempDir()
	left := "package p\n\nconst v = \"STATERADAR_LEFT_OUT\"\n"
	for name, content := range map[string]string{
		"internal/a/a.go":  "package a\n\n// \"STATERADAR_IN_COMMENT\"\nconst v, w, x = \"STATERADAR_ONE\", \"set STATERADAR_IN_PROSE\", \"STATERADAR_FIRST in prose\"\n",
		"newtop/deep/b.go": "package b\n\nconst v = `STATERADAR_TWO`\n",
		"a_test.go":        left,
		"_old.go":          left,
		".hidden.go":       left,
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
