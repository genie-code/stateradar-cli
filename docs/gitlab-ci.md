# GitLab CI

GitLab cannot run the GitHub Action, so a GitLab pipeline installs the CLI
itself and runs it in a job of its own. A template is in
[`examples/gitlab-ci/stateradar.gitlab-ci.yml`](../examples/gitlab-ci/stateradar.gitlab-ci.yml):
a scan after Terraform applied on the default branch, and a nightly scan from
a pipeline schedule. What ran on GitLab, and what did not, is in
[What was tried](#what-was-tried).

## Installing the CLI

The template builds the CLI from source with `go install`, in a job that
uses a pinned Go image, and hands the binary to the scanning jobs as an
artifact:

```yaml
stateradar-cli:
  image: golang:1.27
  variables:
    CGO_ENABLED: "0"
  script:
    - GOBIN="${CI_PROJECT_DIR}/bin" go install "github.com/genie-code/stateradar-cli/cmd/stateradar@${STATERADAR_CLI_VERSION}"
  artifacts:
    paths:
      - bin/stateradar
    expire_in: 1 day
```

`CGO_ENABLED=0` gives a static binary, so it runs in the Terraform image of
the scanning jobs, which has another C library than the Go image. The CLI
needs Go 1.26 or later to build.

What this install path gives and does not give:

- The binary is not attested: the attestations cover the release files
  only.
- Go checks the module's files against the Go checksum database. The
  "Checksum database" section of the
  [Go modules reference](https://go.dev/ref/mod#checksum-database) says, in
  substance, that a proxy cannot serve the wrong code for a version without
  it being noticed, and that the content of a version stays the same even if
  the module's author later moves its tags. So, with the check on, a
  pipeline that installs a version gets the source the checksum database
  recorded for that version, as other users do. It does not show who wrote
  that source, or that it is safe.
- The check is skipped when the job sets `GOSUMDB=off`, or names the
  module in `GOPRIVATE` or `GONOSUMDB`; leave those unset for this module.
  `GOINSECURE` does not turn it off.

The release archive with `gh attestation verify` (README, "Release
archive") is the path with attestations. It needs `gh` and a GitHub token in
the job, which the template does not set up; it was not tried on GitLab.

## Variables

Set these as CI/CD variables of the project:

- `STATERADAR_API_TOKEN`: the project's machine API token, **masked** and
  **protected**. Masked hides it in job logs; GitLab's documentation says
  masking is not a guaranteed way to keep a value out of logs, and the CLI
  does not print it. Protected passes it only to pipelines of protected
  branches and tags, which is why the template scans only on the default
  branch (protected by default) and from schedules, which run with their
  owner's permissions on the branch they name; schedule the default branch.
  A masked variable has to be a single line
  of at least 8 characters; a token (`sr_` and 43 letters, digits, `-` and
  `_`) qualifies.
- `STATERADAR_PROJECT_ID`: the project id, a plain variable.

The CLI reads both from the environment, so neither appears on a command
line. [`env.example`](../env.example) describes them, and
`STATERADAR_API_URL` for a deployment other than the default. Define that one
only with an address: when it is set but empty and the job passes no
`--api-url`, CLI releases after `v0.2.0` stop the scan with an error, and
releases up to and including `v0.2.0` send the token and the state to the
default address. Make it available to every job that gets the token: a job that
has no such variable and passes no `--api-url` uses the default address.

A project CI/CD variable reaches every job of a pipeline that may receive
it, so the `stateradar-cli` build job and the apply job get
`STATERADAR_API_TOKEN` too, unless the variable is limited to an
environment. The template does not limit it; to keep the token to the
scanning jobs, give the variable an environment scope and set that
`environment:` on the two scanning jobs only, with `action: verify`:

```yaml
environment:
  name: stateradar
  action: verify
```

With the variable scoped to `stateradar`, a job without that environment did
not get the token, a job with it did, and GitLab recorded no deployment.
This decides which jobs receive the variable. It does not protect the token
from someone who can change `.gitlab-ci.yml` on a protected branch, since
any job there can name the environment.

## The jobs

- `drift-check-after-apply` runs after the apply job on the default branch
  and pipes `terraform state pull` into
  `stateradar scan --wait --fail-on-drift`, so the state is not written to
  disk. Drift (exit code 2) fails the job.
- `drift-check-nightly` runs from a pipeline schedule with
  `allow_failure: exit_codes: [2]`: drift marks the job as failed but
  allowed to fail, so the pipeline passes and shows the warning. A failed or
  cancelled scan (exit code 3) or an error (exit code 1) still fails the
  pipeline.

Both use `rules:`, need the CLI job's artifact, and are `interruptible`.
Replace the placeholder `terraform-apply` job with your own, and give the
scanning jobs read access to the state backend.

The job script runs in a shell without `set -o pipefail` in some images. A
failing `terraform state pull` then does not fail the pipe by itself; the
CLI reads an empty state, refuses it and exits 1, so the job still fails.

The CLI's guard is written against the workflow commands of GitHub's
runner. How GitLab treats text in a job log (for example its markers for
collapsible sections) was not examined, so treat the CLI's output there as
untrusted text.

## What was tried

In December 2026 the template ran in a private project on gitlab.com with
GitLab-hosted runners, with changes for the trial: a fake API on
`127.0.0.1` inside each scanning job (which installed `python3` for it)
instead of a StateRadar deployment, and a local Terraform state instead of a
state backend. The pipelines were started through the API and by running a
pipeline schedule by hand.

- The CLI built in `golang:1.27` kept its executable bit through the
  artifact and ran in `hashicorp/terraform:1.14.6`.
- `drift-check-after-apply` passed with no drift and failed with exit code 2
  on drift.
- `drift-check-nightly` with drift (exit code 2) left the pipeline "passed
  with warnings"; with a failed scan (exit code 3) the pipeline failed.
- GitLab accepted a token of the real shape as a masked, protected variable.
- The environment scope described under [Variables](#variables).

Not tried: pipelines started by a push, a schedule started by its timer, a
self-managed GitLab, a real StateRadar deployment or state backend, and the
release archive instead of `go install`.
