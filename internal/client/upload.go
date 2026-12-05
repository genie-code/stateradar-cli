// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package client

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"mime/multipart"
	"net/http"
	"net/url"
	"strconv"
	"time"

	"github.com/genie-code/stateradar-cli/internal/api"
)

const (
	// stateField and stateFileName name the multipart part the API reads the
	// state from: the first "tfstate" part that has a filename. The filename
	// is fixed, so no local path is sent.
	stateField    = "tfstate"
	stateFileName = "terraform.tfstate"
	// maxConflictRetries is how often an upload is sent again after a 409:
	// a scan of the project observed later than this upload was queued while
	// it was read, and a fresh upload replaces it.
	maxConflictRetries = 2
)

// Upload sends state for a scan of projectID and returns the queued scan.
// The state is sent from memory, the same bytes on every attempt.
func (c *Client) Upload(ctx context.Context, projectID uint64, state []byte) (api.Scan, error) {
	req, err := uploadRequest(projectID, state, c.uploadTimeout)
	if err != nil {
		return api.Scan{}, err
	}
	for conflicts := 0; ; conflicts++ {
		a, err := c.send(ctx, req)
		if err != nil {
			return api.Scan{}, err
		}
		switch {
		case a.status == http.StatusAccepted:
			return api.DecodeScan(a.body, projectID, 0)
		case a.status == http.StatusConflict && conflicts < maxConflictRetries:
			c.progress(fmt.Sprintf("the API answered 409 (a scan of the project observed later was queued meanwhile); uploading again (%d of %d)",
				conflicts+1, maxConflictRetries))
		default:
			return api.Scan{}, statusError(a, ErrProjectNotFound)
		}
	}
}

// uploadRequest builds the multipart/form-data upload. The state is never
// copied into a form buffer: the body is the part header, the state's bytes
// and the closing boundary, read in sequence.
func uploadRequest(projectID uint64, state []byte, timeout time.Duration) (request, error) {
	var framing bytes.Buffer
	form := multipart.NewWriter(&framing)
	if _, err := form.CreateFormFile(stateField, stateFileName); err != nil {
		return request{}, fmt.Errorf("building the upload: %w", err)
	}
	head := bytes.Clone(framing.Bytes())
	framing.Reset()
	if err := form.Close(); err != nil {
		return request{}, fmt.Errorf("building the upload: %w", err)
	}
	tail := bytes.Clone(framing.Bytes())
	return request{
		method: http.MethodPost,
		path:   "/drift/scan",
		query:  url.Values{"project_id": {strconv.FormatUint(projectID, 10)}},
		body: func() io.Reader {
			return io.MultiReader(bytes.NewReader(head), bytes.NewReader(state), bytes.NewReader(tail))
		},
		contentLength: int64(len(head) + len(state) + len(tail)),
		contentType:   form.FormDataContentType(),
		limit:         maxBodyBytes,
		timeout:       timeout,
	}, nil
}
