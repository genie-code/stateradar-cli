# stateradar-cli

`stateradar` is the command line client of StateRadar. It uploads a Terraform
or OpenTofu state file for a drift scan, from a laptop or a CI job, and can
wait for the scan to end and fail the job when drift was found.

It talks to the StateRadar API with a machine API token of one project, and
calls three of the four routes such a token may use:

- `POST /api/v1/drift/scan` uploads the state and starts a scan.
- `GET /api/v1/scans/{id}` reads the scan's status.
- `GET /api/v1/drift` lists the project's detected drift records once the
  scan ended.
- `GET /api/v1/drift/{id}` is open to tokens too, but this CLI does not call it.

## Build

Go 1.26 or later, no other dependency:

```bash
make build          # bin/stateradar
bin/stateradar version
```

`make build` stamps the version from `git describe`. A binary built another
way reports the module version Go recorded, or `dev`.

## Usage

```text
stateradar scan [flags] [STATEFILE]
stateradar version
stateradar help
```

STATEFILE is the state to scan: a regular file or a pipe, so process
substitution (`stateradar scan <(terraform state pull)`) works too. `-`, or
no STATEFILE while standard input is not a terminal, reads it from standard
input, so `terraform state pull | stateradar scan --wait` works. A directory
or a device is refused. Flags go before the STATEFILE.

| Flag | Environment | Meaning |
|------|-------------|---------|
| `--project ID` | `STATERADAR_PROJECT_ID` | The project to scan (required). |
| `--api-url URL` | `STATERADAR_API_URL` | The StateRadar address, default `https://app.stateradar.io`; the CLI adds `/api/v1`. |
| `--token-file PATH` | | Read the API token from the first line of this regular file instead of `STATERADAR_API_TOKEN`. |
| `--wait` | | Wait for the scan to end and report its result. |
| `--fail-on-drift` | | With `--wait`: exit 2 when the scan found drift. |
| `--timeout D` | | Bound for the whole run, reading the state included, default `15m` (Go duration syntax). |
| `--format text\|json` | | Output format, default `text`. |

A flag wins over its environment variable. The API URL must be the host
only, with `https`; plain `http` is accepted only for loopback addresses,
such as `localhost`, `127.0.0.1` and `::1`; the name `localhost` is resolved
by the system, so use `127.0.0.1` where that matters. A URL with user
information, a query or a fragment is refused.

Without `--wait`, the CLI exits once the API accepted the upload; the scan
runs on. With `--wait`, it polls the scan, waiting 2 seconds at first and
backing off to at most 10 seconds between polls, until it ends, then reads the project's detected drift
records and prints a summary: how many resource types were checked of how
many, the drift counts, and the detected records grouped by severity.
Progress goes to standard error, the report to standard output.

`--format json` prints the report as one JSON document. Its shape is this
CLI's own (`internal/report/model.go`), not the API's. When the run fails
before there is a scan result to report (exit 1), standard output stays
empty and the error is on standard error; when only the drift records could
not be read, the report carries `findings_error`, with `findings` null.

The findings section lists the project's detected records (status
`detected`), from this scan and earlier ones, up to 1000 of them; it says how
many more there are. Records someone acknowledged are not listed, but the
scan still counts them as drift, so they can trip `--fail-on-drift`. Values
are cut to 80 characters in text output.

### Exit codes

| Code | When |
|------|------|
| 0 | Without `--wait`: the upload was accepted. With `--wait`: the scan ended `completed`, or `partial` without `--fail-on-drift`, and no gate tripped. A `partial` scan prints a warning. |
| 1 | A usage, configuration, network or API error, a rejected token, a malformed answer, the `--timeout` running out, or an interrupt (SIGINT or SIGTERM). |
| 2 | `--fail-on-drift` and the scan counted drift, whatever its status. |
| 3 | The scan ended `failed` or `cancelled`, or ended `partial` under `--fail-on-drift` with no drift found, since part of the state was not compared; standard error says which. |

`--timeout` and SIGINT or SIGTERM end the run at any point, reading the
state or the token file included. When that happens after the upload, the
message names the scan, which goes on on the server; read it later with the
API. A second signal kills the process at once.

### Retries

- 429 and 503 are retried after the `Retry-After` the API sends, at most 120
  seconds a wait (30 seconds when the header is missing or unreadable), for as
  long as `--timeout` allows.
- 409 (the server holds a later upload of the project) uploads the state
  again, twice at most.
- A 404 for the scan right after the upload is retried for 30 seconds.
- A scan that ends `failed` with the reason `interrupted` (the instance
  running it stopped) is uploaded again, twice at most. No other scan
  failure is retried.
- A poll or a read of the drift records (the `GET` requests) that got a 502
  or 504, or a transport error from the list below, is sent again: 3 tries
  in all, whatever mix of failures they were. The wait is about half a second
  to 1 second before the second try and 1 to 2 seconds before the third
  (half of 1 s or 2 s, plus a random part of the other half), and no wait
  runs past `--timeout`: one that would ends the run. After the third failure
  the run ends with that failure's own message. The 429 and 503 waits above
  do not use these tries. Standard error says why each wait happens; a
  transport error is described by a fixed phrase, never by the error's text.
- The transport errors sent again are: a connection closed before an answer
  (end of file, unexpected end of file), a reset, aborted or broken
  connection, no answer within the 30 seconds one request is given, and any
  other network timeout. That includes a name lookup or a TLS handshake that
  times out, and a handshake the server closes or resets. These end the run
  at once: a refused connection, a name that does not exist, a certificate
  or other TLS or protocol failure (an untrusted or invalid certificate, a
  wrong host name, an error alert from the server, a plain http answer to an
  https request), a refused redirect, and any error not in the list above.
- The upload (`POST`) is not sent again after any of these, and a 400, 401,
  500 or 501 is not retried on any request.
- Every other error not listed above ends the run.

## The API token

Create a token for the project in StateRadar; it is shown once. It is
`sr_` followed by 43 characters. The CLI reads it from:

- `STATERADAR_API_TOKEN`, or
- the first line of the file named by `--token-file`, which wins over the
  variable. It must be a regular file: a pipe, a FIFO or a device is
  refused, and a first line longer than 4096 bytes too.

There is no flag that takes the token itself, so it never shows in a process
list or a shell history. The CLI checks its shape before sending it and
never prints it: not in errors, progress or reports, and not in the
User-Agent or a URL. Errors never repeat a file path (of `--token-file` or
STATEFILE) or the token; a network error names the address it requested,
which is the API address the run was given with the project id or a scan id,
except that a refused redirect names the address the server sent (printed
sanitized, never followed).

Text the server sends back is printed with the token replaced by
`[api token]`. Every answer body is examined as it arrives, before anything
is cut or escaped: each key and string it holds, a key that occurs twice
included, as written or spelled with JSON escapes. Everything the CLI writes
is redacted once more, which also covers server text that reaches an error
outside any body, such as a malformed status line. Anything that looks like
a token on the command line or in `STATERADAR_API_TOKEN` is redacted the same
way from the first line written. A token the server splits or encodes in
some other way is not recognized.

A token file other users can read (any group or other permission bit) gets a
warning on standard error, and the run goes on. Restrict it with
`chmod 600`.

A 401 means the token was revoked, has expired, or never existed; the CLI
says "token rejected or expired, create a new one" and does not retry. A 404
for the project means the project does not exist or the token is not a token
of that project.

## What the CLI sends and keeps

- The state, read into memory (at most 256 MiB) and sent as the multipart
  part `tfstate` with the fixed file name `terraform.tfstate`, so no local
  path leaves the machine. It is never written to disk, cached or logged.
- The project id, in the query string.
- The token, in the `Authorization` header, only to the configured
  address. Redirects are refused, so the token never follows one, and the
  `Location` of an answer is never followed: the poll address is built from
  the scan id.
- `User-Agent: stateradar-cli/<version>`.

It keeps nothing: no configuration file, no cache, no log. `HTTPS_PROXY`
and `NO_PROXY` are honoured for the https connection. `HTTP_PROXY` never
applies: plain http goes only to loopback addresses, which Go never sends
through a proxy. TLS certificates are always verified.

Answers are read up to 1 MiB (16 MiB for a drift record page). Text from the
server, such as resource names and error messages, has control characters,
escape sequences, bidirectional controls, line and paragraph separators
(U+2028, U+2029) and invalid UTF-8 replaced by visible escapes before it
reaches a terminal. In `--format json` the same
characters are written as `\u` escapes, which decode to the same strings.

So that server text does not turn a printed line into a GitHub Actions
workflow command, the CLI's reports, help, progress, warnings and errors
pass a guard written against the command parsing of the runner
(`actions/runner` v2.338.2), which looks for a command in a line that, after
leading white space, starts with `::`, or that holds `##[` anywhere.
In text, the first colon of a `::` that starts a line is printed as `\x3a`
and the first `#` of a `##[` as `\x23`. In the `--format json` document,
where no line can start with `::`, the `#` is written as `\u0023`, which
decodes to the same string. The runner matches these prefixes with
culture-sensitive string comparisons, which can pass over characters a
collation ignores, so the guard also skips invisible format characters, such
as a soft hyphen or a zero-width space, before and inside a prefix. `::`
after other text, as in `2001:db8::1`, is printed as it is. The guard
behaves the same in every environment, whether `GITHUB_ACTIONS` is set or
not. It was tested against a model of the runner's parsing, not on a
runner, and the log commands of other CI systems are not covered.

The state may hold secrets. StateRadar redacts drift values that are not on
its disclosure list, and the CLI prints only what the API returns. Note that
a 400 for a state the API cannot parse can quote part of the state, for
example a resource address.

## CI usage

The CLI is a single binary that needs only network access to StateRadar.
In any CI system: build it with `make build`, set
`STATERADAR_API_TOKEN` from the system's secret store and
`STATERADAR_PROJECT_ID` as a plain variable, then pipe the state into
`stateradar scan --wait --fail-on-drift`. In a shell without
`set -o pipefail` (not every shell a CI job runs has it) a failing
`terraform state pull` does not fail the pipe by itself; the CLI then reads
an empty state, refuses it and exits 1, so the job still fails.

**GitHub Actions.** Store the token as a repository or environment secret
and map it to `STATERADAR_API_TOKEN` in the step's `env`, never into the
command line. Run the scan after the job has credentials for the state
backend, piping `terraform state pull` (or `tofu state pull`) into the
CLI. Exit code 2 fails the step on drift; use `continue-on-error` or a
later step reading `--format json` output if drift should only be reported.

**GitLab CI.** Store the token as a masked, protected CI/CD variable named
`STATERADAR_API_TOKEN`, so it is present only on protected branches and
masked in job logs. The job pipes `terraform state pull` into
`stateradar scan --wait --fail-on-drift`; `allow_failure` with
`exit_codes: [2]` reports drift without failing the pipeline.

A state encrypted by OpenTofu is refused by the API; pipe
`tofu state pull`, which decrypts it, into the CLI.

## Development

```bash
make test         # go test -race -count=1 ./...
make lint         # golangci-lint, pinned image
make vuln         # govulncheck, pinned version
make fmt-check    # gofmt
make actionlint   # workflow lint, pinned image
make shellcheck   # shell scripts, pinned image
make ci-local     # every CI check, on a clean checkout of HEAD
```

Docker is a prerequisite: `lint`, `actionlint` and `shellcheck` run pinned
images, with no network and the sources mounted read-only, so a local run
checks with the same releases as CI. `make ci-local` checks out `HEAD` into a
temporary worktree, so uncommitted changes play no part, and refuses a
workflow whose jobs or run steps it does not mirror. When CI gains a job,
add it to `scripts/ci-local.sh` in the same change.

CI runs on pull requests to `main` and `develop` only.

### Shell scripts

Scripts in `scripts/` start with `#!/usr/bin/env bash` and
`set -euo pipefail`, do their work in a `main` function called as
`main "$@"`, use `${}` on every variable, send diagnostics to standard error
through a `log` helper, and name the tools they need beyond coreutils in a
`Requires:` line. `.shellcheckrc` enables every optional check of the pinned
shellcheck; a line that does not follow one carries a directive with a
`reason:` comment.

### The API contract

The shapes this CLI reads are defined in stateradar-api:

- `internal/handlers/drift_scan.go` and `internal/handlers/state_upload.go`:
  the upload, its multipart part and its error answers.
- `internal/handlers/scans.go` and `internal/models/scan.go`: the scan record,
  its statuses and reason codes.
- `internal/handlers/drift.go` and `internal/models/drift.go`: the drift
  record list.
- `internal/server/internal/wiring/router.go`: the routes a token may call.

`internal/api` decodes them. It ignores unknown fields, so a newer server
stays readable, but refuses a body that is not JSON, a field of the wrong
type, an unknown scan status, or a missing count a verdict depends on: such
an answer is an error (exit 1), never "no drift". An unknown reason code is
printed as a code this version does not know.
