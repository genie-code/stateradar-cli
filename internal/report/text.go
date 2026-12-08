// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package report

import (
	"fmt"
	"io"
	"strconv"
	"strings"
)

// Bounds on what one line shows. Server strings can be long, and a CI log is
// read by people.
const (
	maxValueRunes          = 80
	maxNameRunes           = 200
	maxShownUnsupported    = 10
	maxShownChanges        = 20
	maxShownFailedTypes    = 50
	maxShownReasonsPerType = 10
	maxShownWarnings       = 10
)

// severityOrder is the order findings are grouped in; any other severity the
// server sends follows, in the order first seen.
var severityOrder = []string{"critical", "high", "medium", "low"}

// WriteText writes the report for people. Every server string is truncated
// and sanitized on its way out, and the whole text then passes
// NeutralizeCommands, so a server string is guarded alike whether or not it
// starts a line.
func WriteText(w io.Writer, r Report) error {
	var b strings.Builder
	writeScan(&b, r)
	if r.Findings != nil {
		writeFindings(&b, r.Scan.ProjectID, r.Findings)
	}
	fmt.Fprintf(&b, "result: %s (exit %d)\n", r.Outcome, r.ExitCode)
	_, err := io.WriteString(w, NeutralizeCommands(b.String()))
	return err
}

func writeScan(b *strings.Builder, r Report) {
	s := r.Scan
	fmt.Fprintf(b, "scan %d of project %d: %s\n", s.ID, s.ProjectID, Clean(s.Status, maxNameRunes))
	for _, line := range WarningLines(s.Warnings) {
		fmt.Fprintf(b, "warning: %s\n", line)
	}
	if !r.Waited {
		b.WriteString("the scan runs in the background; pass --wait to wait for its result\n")
		return
	}
	if s.StatusReason != nil {
		fmt.Fprintf(b, "reason: %s\n", ReasonText(*s.StatusReason))
	}
	writeCoverage(b, s.Coverage)
	fmt.Fprintf(b, "resources compared: %d, drifted: %d\n", s.TotalResources, s.DriftedCount)
	if s.RecordsNew != nil && s.RecordsResolved != nil {
		fmt.Fprintf(b, "drift records: %d new, %d resolved\n", *s.RecordsNew, *s.RecordsResolved)
	}
	writeFailedTypes(b, s.FailedTypes)
	writeUnsupported(b, s.Coverage, s.UnsupportedTypes)
	if s.Coverage != nil && s.Coverage.DataSourcesSkipped != nil {
		fmt.Fprintf(b, "data sources skipped: %d\n", *s.Coverage.DataSourcesSkipped)
	}
	if s.DurationMS != nil {
		fmt.Fprintf(b, "duration: %.1fs\n", float64(*s.DurationMS)/1000)
	}
}

func writeCoverage(b *strings.Builder, c *Coverage) {
	if c == nil {
		b.WriteString("coverage not recorded\n")
		return
	}
	fmt.Fprintf(b, "checked %d of %d resource types", c.TypesChecked, c.TypesTotal)
	var parts []string
	if c.TypesFailed != nil {
		parts = append(parts, strconv.Itoa(*c.TypesFailed)+" failed")
	}
	if c.TypesUnsupported != nil {
		parts = append(parts, strconv.Itoa(*c.TypesUnsupported)+" unsupported")
	}
	if len(parts) > 0 {
		fmt.Fprintf(b, " (%s)", strings.Join(parts, ", "))
	}
	b.WriteString("\n")
}

func writeFailedTypes(b *strings.Builder, failed []FailedType) {
	if len(failed) == 0 {
		return
	}
	b.WriteString("failed types:\n")
	for i, f := range failed {
		if i == maxShownFailedTypes {
			fmt.Fprintf(b, "  and %d more\n", len(failed)-i)
			break
		}
		fmt.Fprintf(b, "  %s", Clean(f.Type, maxNameRunes))
		if len(f.Reasons) > 0 {
			fmt.Fprintf(b, " (%s)", cleanList(f.Reasons, maxShownReasonsPerType))
		}
		b.WriteString("\n")
	}
}

func writeUnsupported(b *strings.Builder, c *Coverage, u *UnsupportedTypes) {
	count := 0
	if c != nil && c.TypesUnsupported != nil {
		count = *c.TypesUnsupported
	}
	if u != nil {
		count = max(count, len(u.Types))
	}
	if count == 0 {
		return
	}
	fmt.Fprintf(b, "unsupported types: %d", count)
	if u != nil && len(u.Types) > 0 {
		fmt.Fprintf(b, " (%s)", cleanList(u.Types, maxShownUnsupported))
	}
	if u != nil && u.Truncated {
		b.WriteString("; the server listed only some of their names")
	}
	b.WriteString("\n")
}

// cleanList joins at most limit entries of list, cleaned, saying how many
// more there are.
func cleanList(list []string, limit int) string {
	shown := make([]string, 0, min(len(list), limit))
	for _, entry := range list[:min(len(list), limit)] {
		shown = append(shown, Clean(entry, maxNameRunes))
	}
	joined := strings.Join(shown, ", ")
	if len(list) > limit {
		joined += fmt.Sprintf(", and %d more", len(list)-limit)
	}
	return joined
}

func writeFindings(b *strings.Builder, projectID uint64, f *Findings) {
	fmt.Fprintf(b, "\ndetected drift records of project %d (from this scan and earlier ones; acknowledged ones are not listed): %d\n", projectID, f.Total)
	for _, group := range groupBySeverity(f.Records) {
		fmt.Fprintf(b, "%s (%d)\n", Clean(group.severity, maxNameRunes), len(group.findings))
		for _, finding := range group.findings {
			writeFinding(b, finding)
		}
	}
	switch hidden := f.Total - len(f.Records); {
	case hidden == 1:
		b.WriteString("1 more detected drift record not shown\n")
	case hidden > 1:
		fmt.Fprintf(b, "%d more detected drift records not shown\n", hidden)
	}
}

func writeFinding(b *strings.Builder, f Finding) {
	fmt.Fprintf(b, "  %s %s", Clean(f.ResourceType, maxNameRunes), Clean(f.ResourceName, maxNameRunes))
	var where []string
	if f.Region != nil && *f.Region != "" {
		where = append(where, "region "+Clean(*f.Region, maxNameRunes))
	}
	if f.ResourceID != nil && *f.ResourceID != "" {
		where = append(where, "id "+Clean(*f.ResourceID, maxNameRunes))
	}
	if len(where) > 0 {
		fmt.Fprintf(b, " [%s]", strings.Join(where, ", "))
	}
	fmt.Fprintf(b, ": %s\n", Clean(f.DriftType, maxNameRunes))
	for i, change := range f.Changes {
		if i == maxShownChanges {
			fmt.Fprintf(b, "    and %d more fields\n", len(f.Changes)-i)
			break
		}
		fmt.Fprintf(b, "    %s: %s -> %s\n", Clean(change.Field, maxNameRunes), shownValue(change.Expected), shownValue(change.Actual))
	}
}

func shownValue(value *string) string {
	switch {
	case value == nil:
		return "(none)"
	case *value == "":
		return `""`
	default:
		return Clean(*value, maxValueRunes)
	}
}

type severityGroup struct {
	severity string
	findings []Finding
}

func groupBySeverity(findings []Finding) []severityGroup {
	groups := make([]severityGroup, 0, len(severityOrder))
	index := map[string]int{}
	for _, severity := range severityOrder {
		index[severity] = len(groups)
		groups = append(groups, severityGroup{severity: severity})
	}
	for _, finding := range findings {
		i, ok := index[finding.Severity]
		if !ok {
			i = len(groups)
			index[finding.Severity] = i
			groups = append(groups, severityGroup{severity: finding.Severity})
		}
		groups[i].findings = append(groups[i].findings, finding)
	}
	nonEmpty := groups[:0]
	for _, group := range groups {
		if len(group.findings) > 0 {
			nonEmpty = append(nonEmpty, group)
		}
	}
	return nonEmpty
}
