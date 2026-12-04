package client

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strconv"
	"strings"
	"testing"
	"time"
)

const testToken = "sr_SENTINELtoken0123456789abcdefghijklmnopqrst"

func TestParseBaseURL(t *testing.T) {
	// An empty want is a refusal.
	accepted := map[string]string{
		"https://app.stateradar.io":          "https://app.stateradar.io",
		"https://app.stateradar.io/":         "https://app.stateradar.io",
		"HTTPS://app.stateradar.io":          "https://app.stateradar.io",
		"https://app.stg.stateradar.io:8443": "https://app.stg.stateradar.io:8443",
		"https://[2001:db8::1]":              "https://[2001:db8::1]",
		"https://10.0.0.5":                   "https://10.0.0.5",
		"http://localhost:8080":              "http://localhost:8080",
		"http://127.0.0.1:8080":              "http://127.0.0.1:8080",
		"http://127.10.0.1":                  "http://127.10.0.1",
		"http://[::1]:8080":                  "http://[::1]:8080",
		"http://app.stateradar.io":           "",
		"http://10.0.0.5":                    "",
		"http://localhost.example.com":       "",
		"http://LOCALHOST":                   "",
		"http://[::ffff:10.0.0.1]":           "",
		"https://user@app.stateradar.io":     "",
		"https://user:pw@app.stateradar.io":  "",
		"http://user:pw@127.0.0.1":           "",
		"https://app.stateradar.io?x=1":      "",
		"https://app.stateradar.io/?":        "",
		"https://app.stateradar.io#frag":     "",
		"https://app.stateradar.io/api/v1":   "",
		"https://app.stateradar.io/%2e%2e/x": "",
		"https://app.stateradar.io/ ":        "",
		"ftp://app.stateradar.io":            "",
		"app.stateradar.io":                  "",
		"//app.stateradar.io":                "",
		"https:app.stateradar.io":            "",
		"https://":                           "",
		"https://:443":                       "",
		"":                                   "",
		"https://app.stateradar.io\x00":      "",
	}
	for raw, want := range accepted {
		got, err := ParseBaseURL(raw)
		switch {
		case want == "" && err == nil:
			t.Errorf("ParseBaseURL(%q) = %s, want an error", raw, got)
		case want != "" && (err != nil || got.String() != want):
			t.Errorf("ParseBaseURL(%q) = %v, %v; want %s", raw, got, err, want)
		case err != nil && strings.Contains(err.Error(), "pw@"):
			t.Errorf("the error repeats the URL: %v", err)
		}
	}
}

func TestRetryAfter(t *testing.T) {
	now := time.Date(2026, 12, 4, 10, 0, 0, 0, time.UTC)
	tests := map[string]time.Duration{
		"":                              defaultRetryWait,
		"10":                            10 * time.Second,
		" 60 ":                          60 * time.Second,
		"0":                             minRetryWait,
		"121":                           maxRetryWait,
		"99999999999":                   defaultRetryWait,
		"-5":                            defaultRetryWait,
		"1.5":                           defaultRetryWait,
		"Fri, 04 Dec 2026 10:00:45 GMT": 45 * time.Second,
		"Fri, 04 Dec 2026 09:00:00 GMT": minRetryWait,
		"Sat, 05 Dec 2026 10:00:00 GMT": maxRetryWait,
	}
	for value, want := range tests {
		header := http.Header{}
		if value != "" {
			header.Set("Retry-After", value)
		}
		if got := retryAfter(header, now); got != want {
			t.Errorf("Retry-After %q: %v, want %v", value, got, want)
		}
	}
}

func testClient(t *testing.T, handler http.HandlerFunc, opts Options) *Client {
	t.Helper()
	server := httptest.NewServer(handler)
	t.Cleanup(server.Close)
	base, err := url.Parse(server.URL)
	if err != nil {
		t.Fatal(err)
	}
	opts.BaseURL, opts.Token, opts.UserAgent = base, testToken, "stateradar-cli/test"
	return New(opts)
}

func TestRequest_TimeoutPerRequest(t *testing.T) {
	release := make(chan struct{})
	defer close(release)
	c := testClient(t, func(w http.ResponseWriter, r *http.Request) {
		select {
		case <-release:
		case <-r.Context().Done():
		}
	}, Options{RequestTimeout: 50 * time.Millisecond, Clock: &testClock{now: time.Now()}})

	_, err := c.GetScan(context.Background(), 7, 1)
	if err == nil || !strings.Contains(err.Error(), "did not answer within 50ms") {
		t.Errorf("error %v, want the request timeout", err)
	}
}

func TestRequest_AnswersAreBounded(t *testing.T) {
	big := `{"success":true,"data":{"scan":{"id":1,"project_id":7,"status":"queued","total_resources":0,"drifted_count":0,"pad":"` +
		strings.Repeat("x", maxBodyBytes) + `"}}}`
	c := testClient(t, func(w http.ResponseWriter, r *http.Request) {
		if _, err := w.Write([]byte(big)); err != nil {
			t.Logf("write: %v", err)
		}
	}, Options{})

	if _, err := c.GetScan(context.Background(), 7, 1); !errors.Is(err, ErrTooLarge) {
		t.Errorf("error %v, want ErrTooLarge", err)
	}
	c = testClient(t, func(w http.ResponseWriter, r *http.Request) {
		if _, err := w.Write([]byte(big[:len(big)-maxBodyBytes+100])); err != nil {
			t.Logf("write: %v", err)
		}
	}, Options{})
	if _, err := c.GetScan(context.Background(), 7, 1); errors.Is(err, ErrTooLarge) {
		t.Errorf("a small answer was refused as too large")
	}
}

func TestRequest_DriftListMayBeLargerThanOtherAnswers(t *testing.T) {
	record := `{"id":%d,"status":"detected","resource_type":"t","resource_name":"` + strings.Repeat("n", 10000) + `"}`
	var b strings.Builder
	b.WriteString(`{"success":true,"data":{"total":200,"drift_records":[`)
	for i := range 200 {
		if i > 0 {
			b.WriteString(",")
		}
		b.WriteString(strings.Replace(record, "%d", strconv.Itoa(i+1), 1))
	}
	b.WriteString(`]}}`)
	body := b.String()
	if len(body) <= maxBodyBytes || len(body) >= maxListBodyBytes {
		t.Fatalf("fixture of %d bytes does not sit between the two bounds", len(body))
	}
	c := testClient(t, func(w http.ResponseWriter, r *http.Request) {
		if _, err := w.Write([]byte(body)); err != nil {
			t.Logf("write: %v", err)
		}
	}, Options{})

	page, err := c.OpenDrift(context.Background(), 7)
	if err != nil || len(page.Records) != 200 {
		t.Errorf("%d records, %v", len(page.Records), err)
	}
}

// The documented defaults: 30 seconds for a GET, 3 minutes for an upload.
func TestNew_DefaultTimeouts(t *testing.T) {
	base, err := ParseBaseURL("https://example.com")
	if err != nil {
		t.Fatal(err)
	}
	c := New(Options{BaseURL: base, Token: "t", UserAgent: "ua"})
	if c.requestTimeout != 30*time.Second || c.uploadTimeout != 3*time.Minute || c.http.Timeout != 3*time.Minute {
		t.Errorf("GET %s, upload %s, client %s", c.requestTimeout, c.uploadTimeout, c.http.Timeout)
	}
}
