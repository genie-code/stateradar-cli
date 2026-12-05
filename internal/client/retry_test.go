// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package client

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/genie-code/stateradar-cli/internal/api"
)

// testClock advances only when slept on, and records every sleep.
type testClock struct {
	mu     sync.Mutex
	now    time.Time
	sleeps []time.Duration
	// onSleep runs in each sleep, after it was recorded.
	onSleep func()
}

func (c *testClock) Now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.now
}

func (c *testClock) Sleep(ctx context.Context, d time.Duration) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	c.mu.Lock()
	c.sleeps = append(c.sleeps, d)
	c.now = c.now.Add(d)
	hook := c.onSleep
	c.mu.Unlock()
	if hook != nil {
		hook()
	}
	return ctx.Err()
}

func (c *testClock) slept() []time.Duration {
	c.mu.Lock()
	defer c.mu.Unlock()
	return slices.Clone(c.sleeps)
}

type step func(http.ResponseWriter, *http.Request)

// script answers its n-th request with its n-th step, the last one for every
// request after that, and counts the requests.
type script struct {
	hits  atomic.Int32
	steps []step
}

func (s *script) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	n := int(s.hits.Add(1)) - 1
	s.steps[min(n, len(s.steps)-1)](w, r)
}

func answer502(w http.ResponseWriter, _ *http.Request) { reply(w, http.StatusBadGateway, "") }
func answer504(w http.ResponseWriter, _ *http.Request) { reply(w, http.StatusGatewayTimeout, "") }

// Connections are never kept, so that every request of a test is a new
// connection and net/http has no reason to send one again on its own.
func reply(w http.ResponseWriter, status int, body string, headers ...string) {
	w.Header().Set("Connection", "close")
	for i := 0; i+1 < len(headers); i += 2 {
		w.Header().Set(headers[i], headers[i+1])
	}
	w.WriteHeader(status)
	if _, err := io.WriteString(w, body); err != nil {
		panic(http.ErrAbortHandler)
	}
}

func answering(status int, body string, headers ...string) step {
	return func(w http.ResponseWriter, _ *http.Request) { reply(w, status, body, headers...) }
}

const (
	scanBody  = `{"success":true,"data":{"scan":{"id":1,"project_id":7,"status":"queued","total_resources":0,"drifted_count":0}}}`
	endedBody = `{"success":true,"data":{"scan":{"id":1,"project_id":7,"status":"failed","status_reason":"detection_failed","total_resources":0,"drifted_count":0}}}`
	emptyPage = `{"success":true,"data":{"total":0,"drift_records":[]}}`
)

var okScan = answering(http.StatusOK, scanBody)

// hijacked closes the connection without an answer; with reset it sends a
// reset instead of an orderly close.
func hijacked(t *testing.T, reset bool) step {
	return func(w http.ResponseWriter, _ *http.Request) {
		conn, _, err := w.(http.Hijacker).Hijack()
		if err != nil {
			t.Errorf("hijacking: %v", err)
			return
		}
		if tcp, ok := conn.(*net.TCPConn); ok && reset {
			if err := tcp.SetLinger(0); err != nil {
				t.Errorf("setting linger: %v", err)
			}
		}
		if err := conn.Close(); err != nil {
			t.Logf("closing the connection: %v", err)
		}
	}
}

// stalled does not answer until the client gives up the request. The server
// notices a client that left only once the request body was read.
func stalled(_ http.ResponseWriter, r *http.Request) {
	if _, err := io.Copy(io.Discard, r.Body); err != nil {
		return
	}
	<-r.Context().Done()
}

func clientAt(t *testing.T, rawURL string, opts Options) *Client {
	t.Helper()
	base, err := url.Parse(rawURL)
	if err != nil {
		t.Fatal(err)
	}
	opts.BaseURL, opts.Token, opts.UserAgent = base, testToken, "stateradar-cli/test"
	c := New(opts)
	c.jitter = noJitter
	return c
}

func noJitter(time.Duration) time.Duration { return 0 }

// scripted is a client of a server running steps, on a clock of its own and
// with no jitter, so that every wait is half its base.
func scripted(t *testing.T, opts Options, steps ...step) (*Client, *script, *testClock) {
	t.Helper()
	s := &script{steps: steps}
	clock := &testClock{now: time.Now()}
	opts.Clock = clock
	c := testClient(t, s.ServeHTTP, opts)
	c.jitter = noJitter
	return c, s, clock
}

func requestsOf(s *script) int { return int(s.hits.Load()) }

func TestSend_TriesAGETAgainAfter502And504(t *testing.T) {
	tests := []struct {
		name         string
		steps        []step
		wantRequests int
		wantOK       bool
	}{
		{"502 then 200", []step{answer502, okScan}, 2, true},
		{"504 then 200", []step{answer504, okScan}, 2, true},
		{"502, 504, then 200", []step{answer502, answer504, okScan}, 3, true},
		{"502 three times", []step{answer502}, 3, false},
		{"504 three times", []step{answer504}, 3, false},
		{"502, 504, 502", []step{answer502, answer504, answer502}, 3, false},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			c, s, clock := scripted(t, Options{}, tt.steps...)
			scan, err := c.GetScan(context.Background(), 7, 1)
			var apiErr *APIError
			switch {
			case tt.wantOK && err != nil:
				t.Errorf("error %v, want the scan", err)
			case tt.wantOK && scan.ID != 1:
				t.Errorf("scan %+v", scan)
			case !tt.wantOK && (!errors.As(err, &apiErr) || (apiErr.Status != 502 && apiErr.Status != 504)):
				t.Errorf("error %v, want the last 502 or 504 as an APIError", err)
			}
			if got := requestsOf(s); got != tt.wantRequests {
				t.Errorf("%d requests, want %d", got, tt.wantRequests)
			}
			if got, want := len(clock.slept()), tt.wantRequests-1; got != want {
				t.Errorf("%d waits, want %d", got, want)
			}
		})
	}
}

func TestSend_ExhaustedAnswerKeepsItsMessage(t *testing.T) {
	c, _, _ := scripted(t, Options{}, answering(http.StatusBadGateway, `{"success":false,"error":"upstream down"}`))
	_, err := c.GetScan(context.Background(), 7, 1)
	if err == nil || err.Error() != "the API answered 502 Bad Gateway: upstream down" {
		t.Errorf("error %v", err)
	}
}

func TestSend_BackoffDoublesAndHalves(t *testing.T) {
	tests := []struct {
		name       string
		jitter     func(time.Duration) time.Duration
		wantWaits  []time.Duration
		wantLimits []time.Duration
	}{
		{"no jitter", noJitter,
			[]time.Duration{500 * time.Millisecond, time.Second}, []time.Duration{500 * time.Millisecond, time.Second}},
		{"full jitter", func(limit time.Duration) time.Duration { return limit },
			[]time.Duration{time.Second, 2 * time.Second}, []time.Duration{500 * time.Millisecond, time.Second}},
		{"half jitter", func(limit time.Duration) time.Duration { return limit / 2 },
			[]time.Duration{750 * time.Millisecond, 1500 * time.Millisecond}, []time.Duration{500 * time.Millisecond, time.Second}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			c, s, clock := scripted(t, Options{}, answer502, answer504, okScan)
			var limits []time.Duration
			c.jitter = func(limit time.Duration) time.Duration {
				limits = append(limits, limit)
				return tt.jitter(limit)
			}
			if _, err := c.GetScan(context.Background(), 7, 1); err != nil {
				t.Fatal(err)
			}
			if got := clock.slept(); !slices.Equal(got, tt.wantWaits) {
				t.Errorf("waits %v, want %v", got, tt.wantWaits)
			}
			if !slices.Equal(limits, tt.wantLimits) {
				t.Errorf("jitter limits %v, want %v", limits, tt.wantLimits)
			}
			if requestsOf(s) != 3 {
				t.Errorf("%d requests", requestsOf(s))
			}
		})
	}
}

func TestSend_RealJitterStaysInRange(t *testing.T) {
	c, _, clock := scripted(t, Options{}, answer502, answer502, okScan)
	c.jitter = randomJitter
	if _, err := c.GetScan(context.Background(), 7, 1); err != nil {
		t.Fatal(err)
	}
	waits := clock.slept()
	if len(waits) != 2 || waits[0] < 500*time.Millisecond || waits[0] > time.Second || waits[1] < time.Second || waits[1] > 2*time.Second {
		t.Errorf("waits %v, want one in [500ms, 1s] and one in [1s, 2s]", waits)
	}

	seen := map[time.Duration]bool{}
	for range 2000 {
		d := randomJitter(time.Second)
		if d < 0 || d > time.Second || d%time.Millisecond != 0 {
			t.Fatalf("jitter %v is outside [0, 1s] or not whole milliseconds", d)
		}
		seen[d] = true
	}
	if len(seen) < 100 {
		t.Errorf("only %d distinct jitters in 2000 draws", len(seen))
	}
	if randomJitter(0) != 0 || randomJitter(time.Microsecond) != 0 {
		t.Error("a limit below a millisecond must give no jitter")
	}
}

func TestJitterBetween(t *testing.T) {
	var asked []int64
	record := func(pick func(n int64) int64) func(int64) int64 {
		return func(n int64) int64 {
			asked = append(asked, n)
			return pick(n)
		}
	}
	largest := func(n int64) int64 { return n - 1 }
	smallest := func(int64) int64 { return 0 }

	tests := []struct {
		name  string
		limit time.Duration
		pick  func(n int64) int64
		want  time.Duration
		asked []int64
	}{
		{"the largest draw gives the limit", 500 * time.Millisecond, largest, 500 * time.Millisecond, []int64{501}},
		{"the largest draw of a second", time.Second, largest, time.Second, []int64{1001}},
		{"the smallest draw gives nothing", 500 * time.Millisecond, smallest, 0, []int64{501}},
		{"a limit between milliseconds is cut", 1500 * time.Microsecond, largest, time.Millisecond, []int64{2}},
		{"one millisecond", time.Millisecond, largest, time.Millisecond, []int64{2}},
		{"under a millisecond gives nothing and draws nothing", 999 * time.Microsecond, largest, 0, nil},
		{"no limit gives nothing and draws nothing", 0, largest, 0, nil},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			asked = nil
			if got := jitterBetween(record(tt.pick), tt.limit); got != tt.want {
				t.Errorf("jitter %v, want %v", got, tt.want)
			}
			if !slices.Equal(asked, tt.asked) {
				t.Errorf("drew from %v, want %v", asked, tt.asked)
			}
		})
	}
}

func TestSend_TheNoteNamesTheTryAndTheCause(t *testing.T) {
	var notes []string
	c, _, _ := scripted(t, Options{Progress: func(line string) { notes = append(notes, line) }},
		answering(http.StatusBadGateway, `{"success":false,"error":"upstream down"}`), answer504, okScan)
	if _, err := c.GetScan(context.Background(), 7, 1); err != nil {
		t.Fatal(err)
	}
	want := []string{
		"the API answered 502 (upstream down) on try 1 of 3; retrying in 500ms",
		"the API answered 504 on try 2 of 3; retrying in 1s",
	}
	if !slices.Equal(notes, want) {
		t.Errorf("notes %q, want %q", notes, want)
	}
}

func TestSend_AnswersThatAreNotTransientAreNotTriedAgain(t *testing.T) {
	for _, status := range []int{400, 401, 403, 404, 409, 410, 422, 500, 501, 505, 302, 307, 308} {
		t.Run(strconv.Itoa(status), func(t *testing.T) {
			c, s, clock := scripted(t, Options{}, answering(status, `{"success":false,"error":"no"}`, "Location", "/elsewhere"))
			if _, err := c.GetScan(context.Background(), 7, 1); err == nil {
				t.Error("no error")
			}
			if requestsOf(s) != 1 || len(clock.slept()) != 0 {
				t.Errorf("%d requests and waits %v, want 1 and none", requestsOf(s), clock.slept())
			}
			if _, err := c.OpenDrift(context.Background(), 7); err == nil {
				t.Error("no error for the drift list")
			}
			if requestsOf(s) != 2 || len(clock.slept()) != 0 {
				t.Errorf("%d requests and waits %v after the drift list, want 2 and none", requestsOf(s), clock.slept())
			}
		})
	}
}

// Without a Location, net/http hands a 3xx to the caller as an answer instead
// of calling CheckRedirect.
func TestSend_RedirectAnswerWithoutLocationIsNotTriedAgain(t *testing.T) {
	for _, status := range []int{http.StatusMultipleChoices, http.StatusNotModified, http.StatusTemporaryRedirect, http.StatusPermanentRedirect} {
		t.Run(strconv.Itoa(status), func(t *testing.T) {
			c, s, clock := scripted(t, Options{}, answering(status, ""), okScan)
			if _, err := c.GetScan(context.Background(), 7, 1); !errors.Is(err, ErrRedirect) {
				t.Errorf("error %v, want ErrRedirect", err)
			}
			if requestsOf(s) != 1 || len(clock.slept()) != 0 {
				t.Errorf("%d requests and waits %v, want 1 and none", requestsOf(s), clock.slept())
			}
		})
	}
}

func TestSend_RefusedRedirectIsTheRedirectError(t *testing.T) {
	for _, status := range []int{http.StatusFound, http.StatusTemporaryRedirect, http.StatusPermanentRedirect} {
		t.Run(strconv.Itoa(status), func(t *testing.T) {
			c, s, _ := scripted(t, Options{}, answering(status, "", "Location", "/elsewhere"))
			if _, err := c.GetScan(context.Background(), 7, 1); !errors.Is(err, ErrRedirect) {
				t.Errorf("error %v, want ErrRedirect", err)
			}
			if requestsOf(s) != 1 {
				t.Errorf("%d requests, want 1", requestsOf(s))
			}
		})
	}
}

func TestSend_AnswersTooLargeAreNotTriedAgain(t *testing.T) {
	c, s, _ := scripted(t, Options{}, answering(http.StatusOK, strings.Repeat("x", maxBodyBytes+1)))
	if _, err := c.GetScan(context.Background(), 7, 1); !errors.Is(err, ErrTooLarge) {
		t.Errorf("error %v, want ErrTooLarge", err)
	}
	if requestsOf(s) != 1 {
		t.Errorf("%d requests, want 1", requestsOf(s))
	}
}

func TestSend_NotFoundIsStillOnlyTheGrace(t *testing.T) {
	c, s, clock := scripted(t, Options{}, answering(http.StatusNotFound, `{"success":false,"error":"Scan not found"}`))
	_, err := c.WaitScan(context.Background(), 7, 1, func(api.Scan) {})
	if !errors.Is(err, ErrScanNotFound) {
		t.Errorf("error %v, want ErrScanNotFound", err)
	}
	// 2 + 4 + 8 + 10 + 10 s: the first look at 34 s is past the 30 s grace.
	want := []time.Duration{2 * time.Second, 4 * time.Second, 8 * time.Second, 10 * time.Second, 10 * time.Second}
	if requestsOf(s) != 5 || !slices.Equal(clock.slept(), want) {
		t.Errorf("%d requests and waits %v, want 5 and %v", requestsOf(s), clock.slept(), want)
	}
}

func TestSend_ProjectNotFoundOnTheDriftListIsNotTriedAgain(t *testing.T) {
	c, s, clock := scripted(t, Options{}, answering(http.StatusNotFound, `{"success":false,"error":"Project not found"}`))
	if _, err := c.OpenDrift(context.Background(), 7); !errors.Is(err, ErrProjectNotFound) {
		t.Errorf("error %v, want ErrProjectNotFound", err)
	}
	if requestsOf(s) != 1 || len(clock.slept()) != 0 {
		t.Errorf("%d requests and waits %v, want 1 and none", requestsOf(s), clock.slept())
	}
}

func TestSend_WaitScanTriesAPollAgain(t *testing.T) {
	c, s, clock := scripted(t, Options{}, okScan, answer502, answer504, answering(http.StatusOK, endedBody))
	var seen []string
	scan, err := c.WaitScan(context.Background(), 7, 1, func(scan api.Scan) { seen = append(seen, scan.Status) })
	if err != nil || scan.Status != "failed" {
		t.Fatalf("scan %+v, error %v", scan, err)
	}
	// Two poll waits, then the waits after the 502 and the 504.
	want := []time.Duration{2 * time.Second, 4 * time.Second, 500 * time.Millisecond, time.Second}
	if requestsOf(s) != 4 || !slices.Equal(clock.slept(), want) || !slices.Equal(seen, []string{"queued", "failed"}) {
		t.Errorf("%d requests, waits %v, records %v; want 4, %v", requestsOf(s), clock.slept(), seen, want)
	}
}

func TestSend_UploadIsNeverTriedAgain(t *testing.T) {
	tests := []struct {
		name string
		step func(*testing.T) step
	}{
		{"502", func(*testing.T) step { return answer502 }},
		{"504", func(*testing.T) step { return answer504 }},
		{"closed connection", func(t *testing.T) step { return hijacked(t, false) }},
		{"reset connection", func(t *testing.T) step { return hijacked(t, true) }},
		{"no answer in time", func(*testing.T) step { return stalled }},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			c, s, clock := scripted(t, Options{UploadTimeout: 200 * time.Millisecond}, tt.step(t))
			if _, err := c.Upload(context.Background(), 7, []byte(`{"version":4}`)); err == nil {
				t.Error("no error")
			}
			if requestsOf(s) != 1 || len(clock.slept()) != 0 {
				t.Errorf("%d requests and waits %v, want 1 and none", requestsOf(s), clock.slept())
			}
		})
	}
}

func TestSend_TriesATransportErrorAgain(t *testing.T) {
	failures := []struct {
		name   string
		step   func(*testing.T) step
		isThis func(error) bool
		phrase string
	}{
		{"closed connection", func(t *testing.T) step { return hijacked(t, false) },
			func(err error) bool { return errors.Is(err, io.EOF) }, "the API closed the connection before answering"},
		{"reset connection", func(t *testing.T) step { return hijacked(t, true) },
			func(err error) bool { return errors.Is(err, syscall.ECONNRESET) }, "the connection was reset"},
		{"no answer in time", func(*testing.T) step { return stalled },
			func(err error) bool { return strings.Contains(err.Error(), "did not answer within 100ms") }, "the API did not answer within 100ms"},
	}
	for _, failure := range failures {
		for _, failed := range []int{1, 2} {
			t.Run(fmt.Sprintf("%s, %d times then an answer", failure.name, failed), func(t *testing.T) {
				var notes []string
				steps := slices.Repeat([]step{failure.step(t)}, failed)
				c, s, clock := scripted(t, Options{RequestTimeout: 100 * time.Millisecond,
					Progress: func(line string) { notes = append(notes, line) }}, append(steps, okScan)...)
				if _, err := c.GetScan(context.Background(), 7, 1); err != nil {
					t.Fatalf("error %v", err)
				}
				if requestsOf(s) != failed+1 || len(clock.slept()) != failed {
					t.Errorf("%d requests and waits %v, want %d and %d waits", requestsOf(s), clock.slept(), failed+1, failed)
				}
				if len(notes) != failed || !strings.HasPrefix(notes[0], failure.phrase+" on try 1 of 3; retrying in 500ms") {
					t.Errorf("notes %q", notes)
				}
			})
		}
		t.Run(failure.name+", three times", func(t *testing.T) {
			c, s, clock := scripted(t, Options{RequestTimeout: 100 * time.Millisecond}, failure.step(t))
			_, err := c.GetScan(context.Background(), 7, 1)
			if err == nil || !failure.isThis(err) {
				t.Errorf("error %v, want the transport error itself", err)
			}
			if requestsOf(s) != 3 || len(clock.slept()) != 2 {
				t.Errorf("%d requests and waits %v, want 3 and 2 waits", requestsOf(s), clock.slept())
			}
		})
	}
}

func TestSend_TransportErrorsAndAnswersShareThreeTries(t *testing.T) {
	c, s, clock := scripted(t, Options{}, hijacked(t, false), answer502, hijacked(t, true), okScan)
	_, err := c.GetScan(context.Background(), 7, 1)
	if !errors.Is(err, syscall.ECONNRESET) {
		t.Errorf("error %v, want the reset of the third try", err)
	}
	if requestsOf(s) != 3 || len(clock.slept()) != 2 {
		t.Errorf("%d requests and waits %v, want 3 and 2 waits", requestsOf(s), clock.slept())
	}
}

func TestSend_ThrottlingDoesNotUseTheTries(t *testing.T) {
	busy := answering(http.StatusServiceUnavailable, `{"success":false,"error":"busy"}`, "Retry-After", "3")

	t.Run("503s between failures", func(t *testing.T) {
		c, s, clock := scripted(t, Options{}, answer502, busy, answer502, busy, answer502, okScan)
		_, err := c.GetScan(context.Background(), 7, 1)
		var apiErr *APIError
		if !errors.As(err, &apiErr) || apiErr.Status != 502 {
			t.Errorf("error %v, want the third 502", err)
		}
		want := []time.Duration{500 * time.Millisecond, 3 * time.Second, time.Second, 3 * time.Second}
		if requestsOf(s) != 5 || !slices.Equal(clock.slept(), want) {
			t.Errorf("%d requests and waits %v, want 5 and %v", requestsOf(s), clock.slept(), want)
		}
	})
	t.Run("many 503s then a success", func(t *testing.T) {
		c, s, _ := scripted(t, Options{}, busy, busy, busy, busy, busy, answer502, okScan)
		if _, err := c.GetScan(context.Background(), 7, 1); err != nil {
			t.Errorf("error %v", err)
		}
		if requestsOf(s) != 7 {
			t.Errorf("%d requests, want 7", requestsOf(s))
		}
	})
}

// countDials counts the connections c makes.
func countDials(c *Client) *atomic.Int32 {
	var n atomic.Int32
	transport := c.http.Transport.(*http.Transport)
	dial := transport.DialContext
	transport.DialContext = func(ctx context.Context, network, addr string) (net.Conn, error) {
		n.Add(1)
		return dial(ctx, network, addr)
	}
	return &n
}

func TestSend_ConnectionRefusedAndTLSAreNotTriedAgain(t *testing.T) {
	t.Run("connection refused", func(t *testing.T) {
		server := httptest.NewServer(http.NotFoundHandler())
		address := server.URL
		server.Close()
		clock := &testClock{now: time.Now()}
		c := clientAt(t, address, Options{Clock: clock})
		n := countDials(c)
		_, err := c.GetScan(context.Background(), 7, 1)
		if !errors.Is(err, syscall.ECONNREFUSED) {
			t.Errorf("error %v, want a refused connection", err)
		}
		if n.Load() != 1 || len(clock.slept()) != 0 {
			t.Errorf("%d connections and waits %v, want 1 and none", n.Load(), clock.slept())
		}
	})
	t.Run("an untrusted certificate", func(t *testing.T) {
		var hits atomic.Int32
		server := httptest.NewTLSServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { hits.Add(1) }))
		t.Cleanup(server.Close)
		clock := &testClock{now: time.Now()}
		c := clientAt(t, server.URL, Options{Clock: clock})
		n := countDials(c)
		_, err := c.GetScan(context.Background(), 7, 1)
		var verification *tls.CertificateVerificationError
		if !errors.As(err, &verification) {
			t.Errorf("error %v, want a certificate verification error", err)
		}
		if n.Load() != 1 || hits.Load() != 0 || len(clock.slept()) != 0 {
			t.Errorf("%d connections, %d requests and waits %v, want 1, 0 and none", n.Load(), hits.Load(), clock.slept())
		}
	})
}

// An https address whose server accepts a connection and closes it before the
// handshake: the handshake ends in a closed or reset connection, which is tried
// again, not a certificate failure.
func TestSend_HandshakeTheServerClosesIsTriedAgain(t *testing.T) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if err := listener.Close(); err != nil {
			t.Logf("closing the listener: %v", err)
		}
	})
	var accepted atomic.Int32
	go func() {
		for {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			accepted.Add(1)
			if err := conn.Close(); err != nil {
				t.Logf("closing a connection: %v", err)
			}
		}
	}()
	clock := &testClock{now: time.Now()}
	c := clientAt(t, "https://"+listener.Addr().String(), Options{Clock: clock})

	_, err = c.GetScan(context.Background(), 7, 1)

	var verification *tls.CertificateVerificationError
	if err == nil || errors.As(err, &verification) || (!errors.Is(err, io.EOF) && !errors.Is(err, syscall.ECONNRESET)) {
		t.Errorf("error %v, want the closed or reset handshake", err)
	}
	if accepted.Load() != 3 || !slices.Equal(clock.slept(), []time.Duration{500 * time.Millisecond, time.Second}) {
		t.Errorf("%d connections and waits %v, want 3 and [500ms 1s]", accepted.Load(), clock.slept())
	}
}

// truncated answers with a 200 and a Content-Length that is more than the
// bytes sent, so the client sees the body end early. After the partial body it
// closes the connection, resets it, or says nothing until the client leaves.
type cutOff int

const (
	cutClosed cutOff = iota
	cutReset
	cutStalled
)

func truncated(t *testing.T, how cutOff) step {
	return func(w http.ResponseWriter, _ *http.Request) {
		conn, _, err := w.(http.Hijacker).Hijack()
		if err != nil {
			t.Errorf("hijacking: %v", err)
			return
		}
		defer func() {
			if err := conn.Close(); err != nil {
				t.Logf("closing the connection: %v", err)
			}
		}()
		const head = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 1000\r\nConnection: close\r\n\r\n"
		if _, err := io.WriteString(conn, head+`{"success":true,"data":{"sc`); err != nil {
			t.Logf("writing the partial answer: %v", err)
			return
		}
		switch how {
		case cutReset:
			if tcp, ok := conn.(*net.TCPConn); ok {
				if err := tcp.SetLinger(0); err != nil {
					t.Errorf("setting linger: %v", err)
				}
			}
		case cutStalled:
			// Read returns once the client closes the connection.
			if _, err := conn.Read(make([]byte, 1)); err != nil {
				return
			}
		}
	}
}

func TestSend_BodyCutOffIsTriedAgain(t *testing.T) {
	const closed = "the API closed the connection before answering"

	for _, failed := range []int{1, 2} {
		t.Run(fmt.Sprintf("closed after a partial body, %d times then an answer", failed), func(t *testing.T) {
			var notes []string
			steps := append(slices.Repeat([]step{truncated(t, cutClosed)}, failed), okScan)
			c, s, clock := scripted(t, Options{Progress: func(line string) { notes = append(notes, line) }}, steps...)
			if _, err := c.GetScan(context.Background(), 7, 1); err != nil {
				t.Fatalf("error %v", err)
			}
			wants := []time.Duration{500 * time.Millisecond, time.Second}[:failed]
			if requestsOf(s) != failed+1 || !slices.Equal(clock.slept(), wants) {
				t.Errorf("%d requests and waits %v, want %d and %v", requestsOf(s), clock.slept(), failed+1, wants)
			}
			wantNotes := []string{
				closed + " on try 1 of 3; retrying in 500ms",
				closed + " on try 2 of 3; retrying in 1s",
			}[:failed]
			if !slices.Equal(notes, wantNotes) {
				t.Errorf("notes %q, want %q", notes, wantNotes)
			}
		})
	}
}

func TestSend_BodyClosedThreeTimesReturnsTheError(t *testing.T) {
	c, s, clock := scripted(t, Options{}, truncated(t, cutClosed))
	_, err := c.GetScan(context.Background(), 7, 1)
	if !errors.Is(err, io.ErrUnexpectedEOF) || !strings.HasPrefix(err.Error(), "reading the API's answer: ") {
		t.Errorf("error %v, want the unexpected EOF of reading the answer", err)
	}
	if requestsOf(s) != 3 || len(clock.slept()) != 2 {
		t.Errorf("%d requests and waits %v, want 3 and 2 waits", requestsOf(s), clock.slept())
	}
}

func TestSend_BodyResetIsTriedAgain(t *testing.T) {
	const closed = "the API closed the connection before answering"
	var notes []string
	c, s, clock := scripted(t, Options{Progress: func(line string) { notes = append(notes, line) }}, truncated(t, cutReset), okScan)
	if _, err := c.GetScan(context.Background(), 7, 1); err != nil {
		t.Fatalf("error %v", err)
	}
	// Whether the client sees the reset or only the end of the body
	// depends on what the kernel kept; both are tried again.
	if requestsOf(s) != 2 || len(notes) != 1 ||
		(!strings.HasPrefix(notes[0], "the connection was reset on try 1 of 3; retrying in 500ms") &&
			!strings.HasPrefix(notes[0], closed+" on try 1 of 3; retrying in 500ms")) {
		t.Errorf("%d requests, notes %q, waits %v", requestsOf(s), notes, clock.slept())
	}
}

func TestSend_BodyStalledIsTriedAgain(t *testing.T) {
	var notes []string
	c, s, clock := scripted(t, Options{RequestTimeout: 100 * time.Millisecond,
		Progress: func(line string) { notes = append(notes, line) }}, truncated(t, cutStalled))
	_, err := c.GetScan(context.Background(), 7, 1)
	if err == nil || err.Error() != "reading the API's answer: context deadline exceeded" {
		t.Errorf("error %v, want the deadline of reading the answer", err)
	}
	wantNotes := []string{
		"the API did not answer in time on try 1 of 3; retrying in 500ms",
		"the API did not answer in time on try 2 of 3; retrying in 1s",
	}
	if requestsOf(s) != 3 || !slices.Equal(clock.slept(), []time.Duration{500 * time.Millisecond, time.Second}) || !slices.Equal(notes, wantNotes) {
		t.Errorf("%d requests, waits %v, notes %q; want 3, [500ms 1s], %q", requestsOf(s), clock.slept(), notes, wantNotes)
	}
}

// A plain http server addressed as https: net/http reports it as a scheme
// mismatch, a failure of the address that another try cannot fix.
func TestSend_PlainHTTPServerOnAnHTTPSURLIsNotTriedAgain(t *testing.T) {
	server := httptest.NewServer(http.NotFoundHandler())
	t.Cleanup(server.Close)
	clock := &testClock{now: time.Now()}
	c := clientAt(t, "https://"+strings.TrimPrefix(server.URL, "http://"), Options{Clock: clock})
	n := countDials(c)

	_, err := c.GetScan(context.Background(), 7, 1)

	if err == nil || !strings.Contains(err.Error(), "server gave HTTP response to HTTPS client") {
		t.Errorf("error %v, want the scheme mismatch", err)
	}
	if n.Load() != 1 || len(clock.slept()) != 0 {
		t.Errorf("%d connections and waits %v, want 1 and none", n.Load(), clock.slept())
	}
}

func TestSend_NoTryAfterTheRunEnded(t *testing.T) {
	t.Run("cancelled while waiting", func(t *testing.T) {
		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()
		c, s, clock := scripted(t, Options{}, answer502, okScan)
		clock.onSleep = cancel
		_, err := c.GetScan(ctx, 7, 1)
		if !errors.Is(err, context.Canceled) {
			t.Errorf("error %v, want context.Canceled", err)
		}
		if requestsOf(s) != 1 {
			t.Errorf("%d requests, want 1", requestsOf(s))
		}
	})
	t.Run("deadline passes during a request", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 100*time.Millisecond)
		defer cancel()
		c, s, clock := scripted(t, Options{}, stalled, okScan)
		_, err := c.GetScan(ctx, 7, 1)
		if !errors.Is(err, context.DeadlineExceeded) || errors.Is(err, ErrTimeout) {
			t.Errorf("error %v, want the deadline itself", err)
		}
		if requestsOf(s) != 1 || len(clock.slept()) != 0 {
			t.Errorf("%d requests and waits %v, want 1 and none", requestsOf(s), clock.slept())
		}
	})
}

func TestSend_WaitsStayWithinTheDeadline(t *testing.T) {
	t.Run("the second wait does not fit", func(t *testing.T) {
		c, s, clock := scripted(t, Options{}, answer502)
		ctx, cancel := context.WithDeadline(context.Background(), clock.Now().Add(1200*time.Millisecond))
		defer cancel()
		_, err := c.GetScan(ctx, 7, 1)
		if !errors.Is(err, ErrTimeout) || !strings.Contains(err.Error(), "the API answered 502 on try 2 of 3, and waiting 1s more would pass it") {
			t.Errorf("error %v, want ErrTimeout naming the answer and the wait", err)
		}
		if requestsOf(s) != 2 || !slices.Equal(clock.slept(), []time.Duration{500 * time.Millisecond}) {
			t.Errorf("%d requests and waits %v, want 2 and [500ms]", requestsOf(s), clock.slept())
		}
	})
	t.Run("the first wait does not fit", func(t *testing.T) {
		c, s, clock := scripted(t, Options{}, hijacked(t, false), okScan)
		ctx, cancel := context.WithDeadline(context.Background(), clock.Now().Add(300*time.Millisecond))
		defer cancel()
		_, err := c.GetScan(ctx, 7, 1)
		if !errors.Is(err, ErrTimeout) {
			t.Errorf("error %v, want ErrTimeout", err)
		}
		if requestsOf(s) != 1 || len(clock.slept()) != 0 {
			t.Errorf("%d requests and waits %v, want 1 and none", requestsOf(s), clock.slept())
		}
	})
}

func TestOpenDrift_TriesAPageAgain(t *testing.T) {
	record := func(id int) string {
		return fmt.Sprintf(`{"id":%d,"status":"detected","resource_type":"t","resource_name":"n"}`, id)
	}
	page := func(from, count int) string {
		records := make([]string, 0, count)
		for id := from; id < from+count; id++ {
			records = append(records, record(id))
		}
		return `{"success":true,"data":{"total":250,"drift_records":[` + strings.Join(records, ",") + `]}}`
	}

	t.Run("502 then the list", func(t *testing.T) {
		c, s, _ := scripted(t, Options{}, answer502, answering(http.StatusOK, emptyPage))
		if _, err := c.OpenDrift(context.Background(), 7); err != nil || requestsOf(s) != 2 {
			t.Errorf("error %v after %d requests, want none after 2", err, requestsOf(s))
		}
	})
	t.Run("a failure between two pages", func(t *testing.T) {
		c, s, clock := scripted(t, Options{}, answering(http.StatusOK, page(1, 200)), answer504, hijacked(t, false), answering(http.StatusOK, page(201, 50)))
		found, err := c.OpenDrift(context.Background(), 7)
		if err != nil || len(found.Records) != 250 || requestsOf(s) != 4 || len(clock.slept()) != 2 {
			t.Errorf("%d records, error %v, %d requests, waits %v; want 250, none, 4, 2 waits", len(found.Records), err, requestsOf(s), clock.slept())
		}
	})
	t.Run("three failures in a row", func(t *testing.T) {
		c, s, _ := scripted(t, Options{}, answering(http.StatusOK, page(1, 200)), answer504)
		_, err := c.OpenDrift(context.Background(), 7)
		var apiErr *APIError
		if !errors.As(err, &apiErr) || apiErr.Status != 504 || requestsOf(s) != 4 {
			t.Errorf("error %v after %d requests, want the 504 after 4", err, requestsOf(s))
		}
	})
}

type timeoutError struct{ timeout bool }

func (e timeoutError) Error() string   { return "some timeout" }
func (e timeoutError) Timeout() bool   { return e.timeout }
func (e timeoutError) Temporary() bool { return false }

func TestTransportNote(t *testing.T) {
	const (
		reset  = "the connection was reset"
		closed = "the API closed the connection before answering"
		slow   = "the API did not answer in time"
	)
	wrap := func(err error) error {
		return &url.Error{Op: "Get", URL: "https://secret.example.com/api/v1/scans/9", Err: err}
	}
	opError := func(err error) error {
		return &net.OpError{Op: "read", Net: "tcp", Err: &net.OpError{Op: "x", Err: err}}
	}
	refused := &tls.CertificateVerificationError{Err: x509.UnknownAuthorityError{}}

	tests := []struct {
		name string
		err  error
		want string
	}{
		{"unexpected EOF", wrap(io.ErrUnexpectedEOF), closed},
		{"EOF", wrap(io.EOF), closed},
		{"unexpected EOF from reading the answer", fmt.Errorf("reading the API's answer: %w", io.ErrUnexpectedEOF), closed},
		{"connection reset", wrap(opError(syscall.ECONNRESET)), reset},
		{"connection aborted", wrap(opError(syscall.ECONNABORTED)), reset},
		{"broken pipe", wrap(opError(syscall.EPIPE)), reset},
		{"the request's own timeout", &requestTimeoutError{after: 30 * time.Second}, "the API did not answer within 30s"},
		{"a timeout of net/http", wrap(timeoutError{timeout: true}), slow},
		{"a deadline error", wrap(context.DeadlineExceeded), slow},
		{"a name lookup that times out", wrap(&net.OpError{Op: "dial", Net: "tcp", Err: &net.DNSError{Err: "i/o timeout", Name: "x.example.com", IsTimeout: true}}), slow},
		{"a TLS handshake the server closes", wrap(io.EOF), closed},
		{"a TLS handshake the server resets", wrap(opError(syscall.ECONNRESET)), reset},
		{"a TLS handshake timeout", wrap(timeoutError{timeout: true}), slow},

		{"not a timeout", wrap(timeoutError{}), ""},
		{"connection refused", wrap(opError(syscall.ECONNREFUSED)), ""},
		{"no route", wrap(opError(syscall.EHOSTUNREACH)), ""},
		{"a name that does not exist", wrap(&net.OpError{Op: "dial", Net: "tcp", Err: &net.DNSError{Err: "no such host", Name: "x.example.com", IsNotFound: true}}), ""},
		{"a name lookup that fails without timing out", wrap(&net.DNSError{Err: "server misbehaving", Name: "x.example.com"}), ""},
		{"a remote TLS alert", wrap(&net.OpError{Op: "remote error", Err: errors.New("tls: bad certificate")}), ""},
		{"http answered to an https request", wrap(http.ErrSchemeMismatch), ""},
		{"an unknown error", wrap(errors.New("some other failure")), ""},
		{"a malformed answer", wrap(errors.New("malformed HTTP response")), ""},
		{"a cancelled request", wrap(context.Canceled), ""},
		{"a refused redirect", wrap(ErrRedirect), ""},
		{"an answer too large", ErrTooLarge, ""},
		{"nothing", nil, ""},

		{"a certificate that cannot be verified", wrap(refused), ""},
		{"an unknown authority", wrap(x509.UnknownAuthorityError{}), ""},
		{"a wrong host name", wrap(x509.HostnameError{Host: "x"}), ""},
		{"an invalid certificate", wrap(x509.CertificateInvalidError{Reason: x509.Expired}), ""},
		{"not TLS at all", wrap(tls.RecordHeaderError{Msg: "first record does not look like a TLS handshake"}), ""},

		// Whatever else a chain holds, a refusal on the connection's security
		// or on the redirect rule is final.
		{"verification and a reset", errors.Join(refused, syscall.ECONNRESET), ""},
		{"verification and an EOF", errors.Join(refused, io.EOF), ""},
		{"verification of any cause and an EOF", errors.Join(&tls.CertificateVerificationError{Err: x509.SystemRootsError{}}, io.EOF), ""},
		{"an unknown authority and an EOF", errors.Join(x509.UnknownAuthorityError{}, io.EOF), ""},
		{"a wrong host name and an EOF", errors.Join(x509.HostnameError{}, io.ErrUnexpectedEOF), ""},
		{"an invalid certificate and a reset", errors.Join(x509.CertificateInvalidError{}, syscall.ECONNRESET), ""},
		{"not TLS and a timeout", errors.Join(tls.RecordHeaderError{}, timeoutError{timeout: true}), ""},
		{"a redirect and an EOF", errors.Join(ErrRedirect, io.EOF), ""},
		{"too large and an EOF", errors.Join(ErrTooLarge, io.ErrUnexpectedEOF), ""},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got := transportNote(tt.err)
			if got != tt.want {
				t.Errorf("note %q, want %q", got, tt.want)
			}
			if strings.Contains(got, "secret.example.com") || strings.Contains(got, "/api/v1") {
				t.Errorf("note %q repeats the request", got)
			}
		})
	}
}

func TestTransient(t *testing.T) {
	get := request{method: http.MethodGet}
	post := request{method: http.MethodPost}
	cancelled, cancel := context.WithCancel(context.Background())
	cancel()
	live := context.Background()
	answered := func(status int) *answer { return &answer{status: status} }

	tests := []struct {
		name    string
		ctx     context.Context
		req     request
		a       *answer
		err     error
		wantSet bool
	}{
		{"GET 502", live, get, answered(502), nil, true},
		{"GET 504", live, get, answered(504), nil, true},
		{"GET EOF", live, get, nil, io.ErrUnexpectedEOF, true},
		{"GET 500", live, get, answered(500), nil, false},
		{"GET 501", live, get, answered(501), nil, false},
		{"GET 503", live, get, answered(503), nil, false},
		{"GET 429", live, get, answered(429), nil, false},
		{"GET 404", live, get, answered(404), nil, false},
		{"GET 401", live, get, answered(401), nil, false},
		{"GET 400", live, get, answered(400), nil, false},
		{"GET 200", live, get, answered(200), nil, false},
		{"GET 302", live, get, answered(302), nil, false},
		{"GET an unknown error", live, get, nil, errors.New("x"), false},
		{"POST 502", live, post, answered(502), nil, false},
		{"POST 504", live, post, answered(504), nil, false},
		{"POST EOF", live, post, nil, io.ErrUnexpectedEOF, false},
		{"POST reset", live, post, nil, syscall.ECONNRESET, false},
		{"POST request timeout", live, post, nil, &requestTimeoutError{after: time.Second}, false},
		{"cancelled GET 502", cancelled, get, answered(502), nil, false},
		{"cancelled GET EOF", cancelled, get, nil, io.ErrUnexpectedEOF, false},
		{"cancelled GET timeout", cancelled, get, nil, &requestTimeoutError{after: time.Second}, false},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if got := transient(tt.ctx, tt.req, tt.a, tt.err); (got != "") != tt.wantSet {
				t.Errorf("note %q, want one: %v", got, tt.wantSet)
			}
		})
	}
}

func TestRequestTimeoutError_KeepsItsText(t *testing.T) {
	var err error = &requestTimeoutError{after: 50 * time.Millisecond}
	if err.Error() != "the API did not answer within 50ms" {
		t.Errorf("text %q", err.Error())
	}
}
