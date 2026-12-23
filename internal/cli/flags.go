// Copyright 2026 Genie Code
// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"errors"
	"flag"
	"io"
	"regexp"
	"strings"
)

// scanFlags are the scan command's flags as given. Values are strings and
// checked in config.go, so that no error repeats a value: a mistyped command
// line can hold a token or a URL with a password.
type scanFlags struct {
	project string
	// apiURL is nil when the flag was not given, which differs from an empty
	// address: see deploymentAddress.
	apiURL      *string
	tokenFile   string
	timeout     string
	format      string
	wait        bool
	failOnDrift bool
	stateFile   string
}

// errHelp is a request for the help text.
var errHelp = errors.New("help requested")

// flagName is what a flag name looks like. A name the flag package reports is
// repeated only when it matches, so a token pasted as "-sr_..." is not.
var flagName = regexp.MustCompile(`^[a-z][a-z0-9-]{0,30}$`)

// scanFlagSet defines the scan command's flags on f. The flag package's own
// output is off: its messages quote values.
func scanFlagSet(f *scanFlags) *flag.FlagSet {
	fs := flag.NewFlagSet("scan", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	fs.Usage = func() {}
	fs.StringVar(&f.project, "project", "", "")
	fs.Func("api-url", "", func(value string) error {
		f.apiURL = &value
		return nil
	})
	fs.StringVar(&f.tokenFile, "token-file", "", "")
	fs.StringVar(&f.timeout, "timeout", "", "")
	fs.StringVar(&f.format, "format", "", "")
	fs.BoolVar(&f.wait, "wait", false, "")
	fs.BoolVar(&f.failOnDrift, "fail-on-drift", false, "")
	return fs
}

func parseScanFlags(args []string) (scanFlags, error) {
	var f scanFlags
	fs := scanFlagSet(&f)
	if err := fs.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return scanFlags{}, errHelp
		}
		return scanFlags{}, describeFlagError(fs, err)
	}
	switch rest := fs.Args(); len(rest) {
	case 0:
	case 1:
		f.stateFile = rest[0]
	default:
		return scanFlags{}, errors.New("expected at most one STATEFILE; flags go before it")
	}
	return f, nil
}

// describeFlagError restates a flag package error without the value it
// quotes: it names the flag when the name is one of ours or looks like one,
// and says nothing more specific otherwise.
func describeFlagError(fs *flag.FlagSet, err error) error {
	msg := err.Error()
	if name, ok := strings.CutPrefix(msg, "flag provided but not defined: -"); ok {
		if flagName.MatchString(name) {
			return errors.New("unknown flag --" + name)
		}
		return errors.New("unknown flag")
	}
	if name, ok := strings.CutPrefix(msg, "flag needs an argument: -"); ok && fs.Lookup(name) != nil {
		return errors.New("flag --" + name + " needs a value")
	}
	var known string
	fs.VisitAll(func(fl *flag.Flag) {
		if strings.Contains(msg, " for -"+fl.Name+": ") || strings.Contains(msg, " for flag -"+fl.Name+": ") {
			known = fl.Name
		}
	})
	if known != "" {
		return errors.New("invalid value for --" + known)
	}
	return errors.New("invalid flags")
}
