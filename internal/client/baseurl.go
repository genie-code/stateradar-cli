// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package client

import (
	"errors"
	"net"
	"net/url"
)

// ParseBaseURL checks the address of a StateRadar deployment, the host the
// browser app is served from; the API is under /api/v1 of it. The errors never
// repeat the value, which could carry a password in its user information.
func ParseBaseURL(raw string) (*url.URL, error) {
	u, err := url.Parse(raw)
	switch {
	case err != nil, u.Opaque != "", u.Host == "", u.Hostname() == "":
		return nil, errors.New("the API URL is not an absolute URL such as https://app.stateradar.io")
	case u.User != nil:
		return nil, errors.New("the API URL must not hold user information (user:password@)")
	case u.RawQuery != "" || u.ForceQuery || u.Fragment != "" || u.RawFragment != "":
		return nil, errors.New("the API URL must not hold a query or a fragment")
	case u.Path != "" && u.Path != "/":
		return nil, errors.New("the API URL must be the host only, such as https://app.stateradar.io; the CLI adds /api/v1 itself")
	}
	switch u.Scheme {
	case "https":
	case "http":
		if !isLoopback(u.Hostname()) {
			return nil, errors.New("the API URL must use https; plain http is accepted only for loopback addresses, such as localhost, 127.0.0.1 and ::1")
		}
	default:
		return nil, errors.New("the API URL must use https")
	}
	return &url.URL{Scheme: u.Scheme, Host: u.Host}, nil
}

// isLoopback reports whether host never leaves this machine: localhost, or a
// loopback address (127.0.0.0/8, ::1, and IPv4-mapped forms of 127.0.0.0/8).
func isLoopback(host string) bool {
	if host == "localhost" {
		return true
	}
	ip := net.ParseIP(host)
	return ip != nil && ip.IsLoopback()
}
