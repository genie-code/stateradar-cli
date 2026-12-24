// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

// Command fakeapi answers the three requests of "stateradar scan" with fixed
// data, for running the CLI by hand without a deployment
// (scripts/with-fake-api.sh). It stores nothing and checks no token. The tests
// have a scripted fake of their own.
package main

import (
	"io"
	"log"
	"net/http"
	"time"
)

// Loopback only: nothing else has a use for made-up answers.
const address = "127.0.0.1:8080"

// The records a scan of project 1 gives: one drifted resource out of two.
const (
	queued = `{"success":true,"data":{"scan":{"id":1,"project_id":1,"status":"queued","total_resources":0,"drifted_count":0}}}`
	ended  = `{"success":true,"data":{"scan":{"id":1,"project_id":1,"status":"completed","total_resources":2,"drifted_count":1,` +
		`"records_new":1,"records_resolved":0,"types_total":1,"types_checked":1,"types_failed":0,"types_unsupported":0,` +
		`"data_sources_skipped":0,"duration_ms":10}}}`
	drift = `{"success":true,"data":{"drift_records":[{"id":1,"resource_type":"aws_s3_bucket","resource_name":"fake",` +
		`"resource_id":"fake-bucket","region":"eu-west-1","drift_type":"modified","severity":"high","status":"detected",` +
		`"expected_state":[{"field":"tag.env","value":"a","change_type":"modified"}],` +
		`"actual_state":[{"field":"tag.env","value":"b","change_type":"modified"}]}],"total":1}}`
)

func main() {
	mux := http.NewServeMux()
	mux.HandleFunc("POST /api/v1/drift/scan", answer(http.StatusAccepted, queued))
	mux.HandleFunc("GET /api/v1/scans/1", answer(http.StatusOK, ended))
	mux.HandleFunc("GET /api/v1/drift", answer(http.StatusOK, drift))
	server := &http.Server{Addr: address, Handler: mux, ReadHeaderTimeout: 10 * time.Second}
	log.Fatal(server.ListenAndServe())
}

func answer(status int, body string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if _, err := io.Copy(io.Discard, r.Body); err != nil {
			log.Printf("reading a request body: %v", err)
		}
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(status)
		if _, err := io.WriteString(w, body); err != nil {
			log.Printf("writing an answer: %v", err)
		}
	}
}
