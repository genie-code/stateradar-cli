// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"go/ast"
	"go/parser"
	"go/token"
	"os"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"testing"
)

// The GitHub Action (action/report.sh) writes the outcome and scan-status
// outputs only from its own lists of known words, so a word the CLI starts
// to print is reported as "unknown" until the lists follow. These tests
// compare the lists with the constants the CLI prints them from, read from
// the source so that a constant added later is not missed.
func TestActionAllowListsMatchTheCLI(t *testing.T) {
	script, err := os.ReadFile("../../action/report.sh")
	if err != nil {
		t.Fatal(err)
	}
	tests := []struct {
		list   string
		file   string
		prefix string
	}{
		{"OUTCOMES", "exitcode.go", "outcome"},
		{"STATUSES", "../api/status.go", "Status"},
	}
	for _, tt := range tests {
		t.Run(tt.list, func(t *testing.T) {
			got := shellList(t, string(script), tt.list)
			want := stringConstants(t, tt.file, tt.prefix)
			if len(want) == 0 {
				t.Fatalf("no %s constants in %s", tt.prefix, tt.file)
			}
			if !slices.Equal(got, want) {
				t.Errorf("action/report.sh %s is %q, the CLI's %s constants are %q (in declaration order)", tt.list, got, tt.prefix, want)
			}
		})
	}
}

// shellList returns the words of the one line NAME=(...) of script.
func shellList(t *testing.T, script, name string) []string {
	t.Helper()
	re := regexp.MustCompile(`(?m)^` + regexp.QuoteMeta(name) + `=\(([a-z_ ]*)\)$`)
	matches := re.FindAllStringSubmatch(script, -1)
	if len(matches) != 1 {
		t.Fatalf("action/report.sh has %d lines %s=(...) of plain words, want 1", len(matches), name)
	}
	return strings.Fields(matches[0][1])
}

// stringConstants returns, in declaration order, the values of the string
// constants of file whose names start with prefix and an upper-case letter.
func stringConstants(t *testing.T, file, prefix string) []string {
	t.Helper()
	parsed, err := parser.ParseFile(token.NewFileSet(), file, nil, 0)
	if err != nil {
		t.Fatal(err)
	}
	var values []string
	for _, decl := range parsed.Decls {
		gen, ok := decl.(*ast.GenDecl)
		if !ok || gen.Tok != token.CONST {
			continue
		}
		for _, spec := range gen.Specs {
			if vs, ok := spec.(*ast.ValueSpec); ok {
				values = append(values, specConstants(t, file, prefix, vs)...)
			}
		}
	}
	return values
}

// specConstants returns the values of the names of one constant spec that
// start with prefix and an upper-case letter.
func specConstants(t *testing.T, file, prefix string, vs *ast.ValueSpec) []string {
	t.Helper()
	var values []string
	for i, name := range vs.Names {
		rest, found := strings.CutPrefix(name.Name, prefix)
		if !found || rest == "" || rest[0] < 'A' || rest[0] > 'Z' {
			continue
		}
		if i >= len(vs.Values) {
			t.Fatalf("%s in %s has no value of its own", name.Name, file)
		}
		lit, ok := vs.Values[i].(*ast.BasicLit)
		if !ok || lit.Kind != token.STRING {
			t.Fatalf("%s in %s is not a string literal", name.Name, file)
		}
		value, err := strconv.Unquote(lit.Value)
		if err != nil {
			t.Fatal(err)
		}
		values = append(values, value)
	}
	return values
}
