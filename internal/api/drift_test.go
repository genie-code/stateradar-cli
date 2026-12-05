// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package api

import (
	"errors"
	"strings"
	"testing"
)

const goodPage = `{"success":true,"data":{"drift_records":[{"id":3,"project_id":7,"resource_type":"aws_s3_bucket",` +
	`"resource_name":"logs","resource_id":null,"region":"","drift_type":"modified","severity":"high","status":"detected",` +
	`"expected_state":[{"field":"acl","value":"private","change_type":"modified"}],` +
	`"actual_state":[{"field":"acl","value":"[redacted]","change_type":"modified"}],` +
	`"detected_at":"2026-12-04T10:00:00Z","last_seen_at":null,"scan_id":2}],"count":1,"total":9,"page":1,"per_page":200}}`

func TestDecodeDriftPage(t *testing.T) {
	page, err := DecodeDriftPage([]byte(goodPage))
	if err != nil {
		t.Fatal(err)
	}
	r := page.Records[0]
	if page.Total != 9 || len(page.Records) != 1 || r.ID != 3 || r.ResourceID != nil || r.Region == nil || *r.Region != "" ||
		r.Actual[0].Value != "[redacted]" || r.Expected[0].Field != "acl" || r.LastSeenAt != nil || r.DetectedAt == nil {
		t.Errorf("decoded %+v", page)
	}
}

func TestDecodeDriftPage_RefusesWhatCannotBeTrusted(t *testing.T) {
	replace := func(old, new string) string { return strings.Replace(goodPage, old, new, 1) }
	tests := map[string]string{
		"no records":            replace(`"drift_records":[`, `"records":[`),
		"null records":          `{"success":true,"data":{"drift_records":null,"total":0}}`,
		"no total":              replace(`"total":9,`, ``),
		"negative total":        replace(`"total":9`, `"total":-1`),
		"record without id":     replace(`"id":3,`, ``),
		"record with id zero":   replace(`"id":3,`, `"id":0,`),
		"record without status": replace(`"status":"detected",`, ``),
		"state not a list":      replace(`"expected_state":[{"field":"acl","value":"private","change_type":"modified"}]`, `"expected_state":"acl: private"`),
		"value not a string":    replace(`"value":"private"`, `"value":1`),
		"name not a string":     replace(`"resource_name":"logs"`, `"resource_name":["logs"]`),
		"success false":         replace(`"success":true`, `"success":false`),
	}
	for name, body := range tests {
		t.Run(name, func(t *testing.T) {
			if body == goodPage {
				t.Fatal("the replacement did not apply")
			}
			if _, err := DecodeDriftPage([]byte(body)); !errors.Is(err, ErrMalformed) {
				t.Errorf("error %v, want ErrMalformed", err)
			}
		})
	}
}
