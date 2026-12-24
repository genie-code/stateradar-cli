// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"errors"
	"fmt"
	"net/url"
	"strconv"
	"time"

	"github.com/genie-code/stateradar-cli/internal/client"
)

// Environment variables. The prefix keeps them apart from whatever else a CI
// job sets.
const (
	envAuth    = "STATERADAR_API_TOKEN"
	envAPIURL  = "STATERADAR_API_URL"
	envProject = "STATERADAR_PROJECT_ID"
)

const (
	defaultAPIURL  = "https://app.stateradar.io"
	defaultTimeout = 15 * time.Minute
	formatText     = "text"
	formatJSON     = "json"
)

// scanConfig is a checked scan command: flags first, then the environment.
// The token is not part of it: reading a token file is input, which runs
// under the run's deadline.
type scanConfig struct {
	projectID   uint64
	baseURL     *url.URL
	tokenFile   string
	wait        bool
	failOnDrift bool
	timeout     time.Duration
	format      string
	stateFile   string
}

// resolveScanConfig checks the flags and fills in the environment, reading
// nothing else. Like the flags, its errors never repeat a value.
func resolveScanConfig(f scanFlags, lookup func(string) (string, bool)) (scanConfig, error) {
	cfg := scanConfig{wait: f.wait, failOnDrift: f.failOnDrift, stateFile: f.stateFile, tokenFile: f.tokenFile, timeout: defaultTimeout, format: formatText}
	if cfg.failOnDrift && !cfg.wait {
		return scanConfig{}, errors.New("--fail-on-drift needs --wait: without waiting there is no result to fail on")
	}
	switch f.format {
	case "", formatText:
	case formatJSON:
		cfg.format = formatJSON
	default:
		return scanConfig{}, errors.New("--format must be text or json")
	}
	if f.timeout != "" {
		timeout, err := time.ParseDuration(f.timeout)
		if err != nil || timeout <= 0 {
			return scanConfig{}, errors.New("--timeout must be a positive duration such as 90s or 15m")
		}
		cfg.timeout = timeout
	}
	project, _ := lookup(envProject)
	projectID, err := parseProjectID(firstSet(f.project, project))
	if err != nil {
		return scanConfig{}, err
	}
	cfg.projectID = projectID
	address, err := deploymentAddress(f.apiURL, lookup)
	if err != nil {
		return scanConfig{}, err
	}
	cfg.baseURL, err = client.ParseBaseURL(address)
	if err != nil {
		return scanConfig{}, err
	}
	return cfg, nil
}

// deploymentAddress returns the address of the flag, else of the variable,
// else the default. The token and the state go there, so an address that was
// given but is empty is an error: taking it for one not given would send those
// of a dedicated deployment to the default one.
func deploymentAddress(flag *string, lookup func(string) (string, bool)) (string, error) {
	if flag != nil {
		if *flag == "" {
			return "", fmt.Errorf("--api-url is empty: give the address of your StateRadar deployment, or leave the flag out to use %s or the default %s", envAPIURL, defaultAPIURL)
		}
		return *flag, nil
	}
	address, set := lookup(envAPIURL)
	if !set {
		return defaultAPIURL, nil
	}
	if address == "" {
		return "", fmt.Errorf("%s is set but empty: set it to the address of your StateRadar deployment, or unset it to use the default %s", envAPIURL, defaultAPIURL)
	}
	return address, nil
}

func parseProjectID(value string) (uint64, error) {
	if value == "" {
		return 0, fmt.Errorf("no project: pass --project or set %s", envProject)
	}
	id, err := strconv.ParseUint(value, 10, 63)
	if err != nil || id == 0 {
		return 0, errors.New("the project id must be a positive whole number")
	}
	return id, nil
}

// firstSet returns the first value that is not empty.
func firstSet(values ...string) string {
	for _, v := range values {
		if v != "" {
			return v
		}
	}
	return ""
}
