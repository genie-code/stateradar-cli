// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"context"
	"errors"
	"net"
	"net/http"
	"sync/atomic"
	"testing"
)

// The tests of this package run whole scans, and one that selected the wrong
// address would otherwise send its request to the default deployment. The
// client clones http.DefaultTransport, so for the length of the test binary
// that transport connects to loopback addresses only.

var (
	errNotLoopback = errors.New("tests connect to loopback addresses only")
	loopbackDials  atomic.Int64
)

func TestMain(m *testing.M) {
	transport := http.DefaultTransport.(*http.Transport)
	transport.Proxy = nil
	transport.DialContext = dialLoopback
	m.Run()
}

// dialLoopback refuses every host that is not a loopback IP address, names
// included, before anything is resolved.
func dialLoopback(ctx context.Context, network, address string) (net.Conn, error) {
	host, _, err := net.SplitHostPort(address)
	if err != nil {
		return nil, err
	}
	if !net.ParseIP(host).IsLoopback() {
		return nil, errNotLoopback
	}
	loopbackDials.Add(1)
	var dialer net.Dialer
	return dialer.DialContext(ctx, network, address)
}

func TestRequestsStayOnLoopback(t *testing.T) {
	t.Run("other hosts are refused", func(t *testing.T) {
		// Already cancelled, so that nothing is sent even where the transport
		// does not refuse the host.
		ctx, cancel := context.WithCancel(t.Context())
		cancel()
		transport := http.DefaultTransport.(*http.Transport)
		for _, address := range []string{"192.0.2.1:443", "localhost:443"} {
			if conn, err := transport.DialContext(ctx, "tcp", address); !errors.Is(err, errNotLoopback) {
				t.Errorf("%s: connection %v, error %v, want %v", address, conn, err, errNotLoopback)
			}
		}
		if transport.Proxy != nil {
			t.Error("a proxy could forward a request to another host")
		}
	})
	t.Run("a scan connects through it", func(t *testing.T) {
		api := newFakeAPI(t)
		api.upload = []reply{accepted(1)}
		before := loopbackDials.Load()
		if r := api.run(t, runOpts{args: []string{"scan"}}); r.code != ExitOK || loopbackDials.Load() == before {
			t.Errorf("exit %d, %d guarded connections; stderr:\n%s", r.code, loopbackDials.Load()-before, r.stderr)
		}
	})
}
