// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package client

import (
	"context"
	"net/http"
	"net/url"
	"strconv"

	"github.com/genie-code/stateradar-cli/internal/api"
)

// The detected drift records read for a report: pages of the API's largest size,
// at most maxDriftPages of them.
const (
	driftPageSize = 200
	maxDriftPages = 5
)

// OpenDrift reads the detected drift records of projectID (status detected:
// open and not acknowledged), at most maxDriftPages pages, and returns them
// with the total the API counts. They are the project's records, from every
// scan, not only the last one.
func (c *Client) OpenDrift(ctx context.Context, projectID uint64) (api.DriftPage, error) {
	found := api.DriftPage{Records: []api.DriftRecord{}}
	seen := map[uint64]bool{}
	for page := 1; page <= maxDriftPages; page++ {
		next, err := c.driftPage(ctx, projectID, page)
		if err != nil {
			return api.DriftPage{}, err
		}
		found.Total = next.Total
		for _, record := range next.Records {
			// Records move between pages when a scan or a triage changes them
			// meanwhile, and a server that ignored the filter would send
			// closed ones.
			if seen[record.ID] || record.Status != api.DriftStatusDetected {
				continue
			}
			seen[record.ID] = true
			found.Records = append(found.Records, record)
		}
		if len(next.Records) < driftPageSize || len(found.Records) >= found.Total {
			break
		}
	}
	found.Total = max(found.Total, len(found.Records))
	return found, nil
}

func (c *Client) driftPage(ctx context.Context, projectID uint64, page int) (api.DriftPage, error) {
	a, err := c.send(ctx, request{
		method: http.MethodGet,
		path:   "/drift",
		query: url.Values{
			"project_id": {strconv.FormatUint(projectID, 10)},
			"status":     {api.DriftStatusDetected},
			"per_page":   {strconv.Itoa(driftPageSize)},
			"page":       {strconv.Itoa(page)},
		},
		limit:   maxListBodyBytes,
		timeout: c.requestTimeout,
	})
	if err != nil {
		return api.DriftPage{}, err
	}
	if a.status != http.StatusOK {
		return api.DriftPage{}, statusError(a, ErrProjectNotFound)
	}
	return api.DecodeDriftPage(a.body)
}
