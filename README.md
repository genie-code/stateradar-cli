# stateradar-cli

`stateradar` is the command line client of StateRadar. It uploads a Terraform
or OpenTofu state file for a drift scan, from a laptop or a CI job, and can
wait for the scan to end and fail the job when drift was found.

It talks to the StateRadar API with a machine API token of one project, and
calls three of the five routes such a token may use:

- `POST /api/v1/drift/scan` uploads the state and starts a scan.
- `GET /api/v1/scans/{id}` reads the scan's status.
- `GET /api/v1/drift` lists the project's detected drift records once the
  scan ended.

Tokens may also use `GET /api/v1/drift/{id}`, and
`POST /api/v1/scans/{id}/cancel` for a scan the same token started. This CLI
calls neither.

## Install

The CLI is published in two ways:

- A release archive, built and attested by this repository's release
  workflow, from the
  [releases page](https://github.com/genie-code/stateradar-cli/releases).
- `go install`, which builds it from source on your machine.

No container image is published. In GitHub Actions, the Action in this
repository installs and checks a release archive for you
([docs/github-action.md](docs/github-action.md)).

### Release archive

A release `vX.Y.Z` has six archives and one checksums file. The archives
are `stateradar_X.Y.Z_linux_ARCH.tar.gz`, `stateradar_X.Y.Z_darwin_ARCH.tar.gz`
and `stateradar_X.Y.Z_windows_ARCH.zip`, each for `amd64` and `arm64`, and
hold the `stateradar` binary (`stateradar.exe` on Windows), `LICENSE` and
`README.md`. `stateradar_X.Y.Z_checksums.txt` holds the sha256 of each
archive. The version in the file names has no `v`.

Download an archive and the checksums file, check both, then unpack the
binary. For linux on amd64, with the GitHub CLI:

```bash
VERSION=0.3.0
ARCHIVE="stateradar_${VERSION}_linux_amd64.tar.gz"
WORKFLOW=https://github.com/genie-code/stateradar-cli/.github/workflows/release.yml
gh release download "v${VERSION}" --repo genie-code/stateradar-cli \
  --pattern "${ARCHIVE}" --pattern "stateradar_${VERSION}_checksums.txt" &&
  sha256sum --check --ignore-missing "stateradar_${VERSION}_checksums.txt" &&
  gh attestation verify "${ARCHIVE}" --repo genie-code/stateradar-cli \
    --cert-identity "${WORKFLOW}@refs/tags/v${VERSION}" \
    --deny-self-hosted-runners &&
  tar -xzf "${ARCHIVE}" stateradar &&
  ./stateradar version
```

The commands after the variables are joined with `&&`, so a command that
fails, a check included, stops the rest: the binary is unpacked and run
only after both checks passed, and the shell stays open. The block works
in bash and zsh. `gh attestation verify` reads the attestation from the GitHub API, so
`gh` has to be signed in (`gh auth login`) or have `GH_TOKEN` set; it refuses
to run otherwise. Use `gh` 2.93.0 or later: older releases can send your
token to a host that is not the GitHub API during this command
([GHSA-8xvp-7hj6-mcj9](https://github.com/cli/cli/security/advisories/GHSA-8xvp-7hj6-mcj9)).
Where GNU `sha256sum` is missing, compare the output of
`shasum -a 256 FILE` (macOS) or `Get-FileHash FILE` (PowerShell) with the
archive's line in the checksums file.

What the checks prove:

- `sha256sum --check` shows that the archive is the file the checksums file
  names. Both come from the same release, so on its own it catches a broken
  download, not a replaced one.
- `gh attestation verify` checks a signed statement, made by a GitHub Actions
  run, that names the archive's sha256. `--repo` requires that run to belong
  to this repository. `--cert-identity` requires the signing certificate to
  name exactly the release workflow at the tag of that version (gh compares
  the whole value, so another workflow file or another tag does not match),
  and `--deny-self-hosted-runners` requires the run to have been on a
  GitHub-hosted runner, as the release workflow's jobs are. The statement
  also records the commit it was built from. The checksums file is attested
  the same way.
- Neither shows that the code is safe or free of defects. They tie the file
  to a workflow run of this repository at a tag, and that run trusts whoever
  can push to the repository.

### go install

With Go 1.26 or later:

```bash
go install github.com/genie-code/stateradar-cli/cmd/stateradar@v0.3.0
```

This builds the CLI from source with your Go toolchain. The binary reports
the module version Go recorded (`stateradar v0.3.0`). It is not attested:
the attestations cover the release files only.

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
| `--api-url URL` | `STATERADAR_API_URL` | The StateRadar address, default `https://app.stateradar.io` when neither is given; an empty one is an error. The CLI adds `/api/v1`. |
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

The token and the state are sent to the API URL, so an empty one does not
select the default. With `--api-url ""`, or without the flag and with
`STATERADAR_API_URL` set but empty, the scan stops with exit code 1 before it
reads the state or sends anything. To use the default, leave the flag out and
the variable unset. An empty variable does not matter when `--api-url` gives an
address. This changed after `v0.2.0`: releases up to and including `v0.2.0`
take an empty API URL for one that is not given and can send the token and the
state to the default address, so with those make sure that the value is not
empty.

[`env.example`](env.example) lists the environment variables with their
formats and defaults. The CLI reads them from its environment only and loads
no file.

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

### Warnings

The API can attach warnings to a scan whose upload looks wrong for the
project:

- `state_lineage_changed`: the state's lineage differs from that of the
  project's last completed or partial scan that recorded one, usually because
  it is the wrong state file for the project.
- `state_serial_regressed`: the lineage is the same as that scan's but the
  serial is lower, so the state may be an older copy.

The CLI says each on standard error right after the upload
(`warning: scan N: ...`), in either format and with or without `--wait`, and
again if it uploads the state again after an interrupted scan. The text report
repeats them as `warning: ...` lines. Both show at most 10 and then how many
more there are; a code this version does not know is shown as the server sent
it, cleaned and cut to 200 characters. The JSON report lists every code in
`scan.warnings`, an empty array when there is none. A warning changes neither
the outcome nor the exit code, `--fail-on-drift` included.

### Exit codes

| Code | When |
|------|------|
| 0 | Without `--wait`: the upload was accepted. With `--wait`: the scan ended `completed`, or `partial` without `--fail-on-drift`, and no gate tripped. A `partial` scan prints a warning. |
| 1 | A usage, configuration, network or API error, a rejected token, a malformed answer, the `--timeout` running out, or an interrupt (SIGINT or SIGTERM). |
| 2 | `--fail-on-drift` and the scan counted drift, whatever its status. |
| 3 | The scan ended `failed` or `canceled`, or ended `partial` under `--fail-on-drift` with no drift found, since part of the state was not compared; standard error says which. |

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
and `NO_PROXY` are honored for the https connection. `HTTP_PROXY` never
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
not. It was tested against a model of the runner's parsing. On
GitHub-hosted runners (2.338.2), server text with `::` commands and `##[`
markers in the report and on standard error created no annotation; the
skipping of invisible characters was not tried on a runner, and the log
commands of other CI systems are not covered.

Two more ways for server text to affect a GitHub Actions job are outside
that guard, and neither was tried on a runner:

- **Problem matchers.** The runner applies every problem matcher a job
  registered to each line a step prints that it does not run as a workflow
  command, and reports a match as an annotation. `actions/setup-go`
  registers one on every run (owner `go`); other setup actions register
  their own, and a matcher can accept far more than the `go` one does. In a
  job where one is registered, assume that any string from the server or
  from the state, in the report or in the progress and error lines on
  standard error, can be printed in a line that matches.
  - The runner then creates an annotation with a message the server chose,
    whether or not the file the line names exists, and attaches it to that
    file, and to the line and column the line carries, when it decides the
    file is in a checkout of the repository. To decide that, it takes the
    file name from the line and performs filesystem operations on a path the
    server chose, one line at a time and waiting for each answer. Treat
    those as actions the server can take on the runner, not only as an
    annotation. For example, on a Windows runner the path can be a network
    path, so the runner can contact a host the server named, may send it the
    runner account's authentication, may read files from it, and can be held
    until the job's `timeout-minutes` cancels the job, which GitHub reports as
    `cancelled` (the CLI's `--timeout` does not bound this, because it runs
    after the CLI has exited). That list comes from the runner's source, is not complete, and
    none of it was tried on a runner.
  - An annotation itself does not change the step's result and is not code
    execution. The runner counts only a limited number of annotations, but
    can write every matched line to the log, as an error unless the matcher
    sets another severity.
  - The guard cannot cover matcher patterns, and the CLI does not remove
    matchers: a matcher stays registered for the rest of the job, so
    removing `go` would also drop the job's own Go annotations in later
    steps.
  - The reliable mitigation is to run the scan in a job with no problem
    matcher registered while the scan runs: a matcher registered by an
    earlier step of the job, including an action's `pre` step, by the same
    step, or by a step running at the same time, can apply to it. Where that
    is not possible, the workflow can run `::remove-matcher owner=go::` (and
    the same for every other owner it registers) after the last step that
    registers the matcher and before the scan, at the cost described above.
  - Read annotations as hints, not as findings.
- **What a script or action copies.** The guard covers what the binary
  writes. A step that copies the CLI's output or a server value into
  `GITHUB_OUTPUT`, `GITHUB_ENV`, `GITHUB_PATH`, `GITHUB_STEP_SUMMARY` or its
  own log lines must treat every such string as untrusted, since the guard
  does not cover it once it is decoded or copied: never as a variable name,
  a `PATH` entry or part of a file path. It must also follow GitHub's
  guidance, which is not complete on this, on script injection
  ([secure use reference](https://docs.github.com/en/actions/reference/security/secure-use))
  and on environment files and multiline values
  ([workflow commands reference](https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-commands)).
  Text output is for people and its values are not faithful copies (for
  example, a line-leading `::` is printed `\x3a:`); `--format json` is the
  machine interface.

The state may hold secrets. StateRadar redacts drift values that are not on
its disclosure list, and the CLI prints only what the API returns. Note that
a 400 for a state the API cannot parse can quote part of the state, for
example a resource address.

## CI usage

The CLI is a single binary that needs only network access to StateRadar.
In any CI system: install a release archive and check it as in
[Install](#install), set
`STATERADAR_API_TOKEN` from the system's secret store and
`STATERADAR_PROJECT_ID` as a plain variable, then pipe the state into
`stateradar scan --wait --fail-on-drift`. In a shell without
`set -o pipefail` (not every shell a CI job runs has it) a failing
`terraform state pull` does not fail the pipe by itself; the CLI then reads
an empty state, refuses it and exits 1, so the job still fails.

**GitHub Actions.** Use the Action in this repository,
`genie-code/stateradar-cli@vX.Y.Z`: it installs the release archive with the
checks above and either runs the scan or puts the CLI on `PATH` for a step
that pipes `terraform state pull` into it. Its inputs, outputs, permissions
and limits are in [docs/github-action.md](docs/github-action.md), and
templates for a scan after an apply and a nightly scan are in
[examples/github-actions](examples/github-actions). Store the token as a
repository or environment secret. When the Action runs the scan, pass the
secret as its `api-token` input; when your own step runs `stateradar`, map
the secret to `STATERADAR_API_TOKEN` in that step's `env`. Never put it on
the command line. Exit code 2 fails the step on
drift; use `fail-on-drift: 'false'`, `continue-on-error` or a later step
reading `--format json` output if drift should only be reported.
A step that passes CLI output or server values on, to `GITHUB_OUTPUT` or
`GITHUB_ENV` for example, has to treat them as untrusted, and in a job with
a problem matcher registered while the scan runs the output can act on the
runner; both limits are described under
[What the CLI sends and keeps](#what-the-cli-sends-and-keeps).

**GitLab CI.** Store the token as a masked, protected CI/CD variable named
`STATERADAR_API_TOKEN`, so it is present only on protected branches and
masked in job logs. The job pipes `terraform state pull` into
`stateradar scan --wait --fail-on-drift`; `allow_failure` with
`exit_codes: [2]` reports drift without failing the pipeline.
[docs/gitlab-ci.md](docs/gitlab-ci.md) describes a pipeline that installs
the CLI with `go install`, and
[examples/gitlab-ci](examples/gitlab-ci) holds it as a template.

A state encrypted by OpenTofu is refused by the API; pipe
`tofu state pull`, which decrypts it, into the CLI.

## Versions

- The CLI follows [semantic versioning](https://semver.org). Release tags
  are `vX.Y.Z`; a pre-release is `vX.Y.Z-alpha.N`, `-beta.N` or `-rc.N` and
  is published as a GitHub pre-release.
- It stays at `0.x` until the StateRadar API contract it uses settles. While
  the major version is 0, a release may change behavior incompatibly, as
  semantic versioning allows.
- The CLI and the StateRadar API are versioned independently. The API
  evolves under `/api/v1`, and the CLI sends
  `User-Agent: stateradar-cli/<version>`.
- The scan status `cancelled` was renamed to `canceled` after `v0.2.0`, and the
  CLI refuses a status it does not know. Releases up to and including `v0.2.0`
  therefore cannot read a canceled scan from an API with the new name, and a
  later CLI cannot read one from an older API. The Action's `outcome` and
  `scan-status` outputs report the new name too.
- The API does not check the CLI's version. No such check is built. The first
  incompatible change to these routes made once the service has users decides
  between a new `/api/v2` and a version signal in an API answer.

## Development

Building from source, the checks CI runs, the API contract the CLI reads,
and how a release is cut: [DEVELOPMENT.md](DEVELOPMENT.md).

## License

Copyright 2026 Genie Code. Apache License 2.0, see [LICENSE](LICENSE). The
license covers this code. Its section 6 says that it "does not grant
permission to use the trade names, trademarks, service marks, or product
names of the Licensor, except as required for reasonable and customary use in
describing the origin of the Work and reproducing the content of the NOTICE
file".
