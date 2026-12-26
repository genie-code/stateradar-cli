.PHONY: build test refuse-unisolated run-isolated test-isolated isolation-check lint spelling vuln fmt-check actionlint shellcheck release-check action-check release-dist ci-local clean

# Every tool image is named once, by version tag, in tools/Dockerfile, which
# Dependabot reads (it does not read a Makefile). tool_image takes the stage
# name: exactly one line must start with FROM and a space or a tab and have AS
# and that name as its last two words, and it must read FROM repository:tag AS
# name, with a tag that starts with a digit or a v and a digit, because the
# value ends up in docker run command lines. Any other such line, valid or
# not, and a missing stage stop make, and so does a missing or unreadable
# file, for every target. A line in another case or an indented one is not
# read.
# scripts/test-tool-images.sh runs these rules, as part of make release-check.
tool_image = $(or $(shell awk '/^FROM[ \t]/ && $$(NF-1) == "AS" && $$NF == "$(1)" { n++; if (NF == 4 && $$2 ~ "^[a-z0-9][a-z0-9._/-]*:v?[0-9][A-Za-z0-9._-]*$$") v = $$2 } END { if (n == 1) print v }' tools/Dockerfile),$(error tools/Dockerfile has no valid FROM line for the stage $(1)))

VERSION ?= $(shell git describe --tags --always --dirty 2>/dev/null || echo dev)
# The recipe reads VERSION from its environment instead of having make paste
# it into the command line, where the shell would run a command substitution
# held in a tag name.
export VERSION

build:
	go build -trimpath -ldflags="-s -w -X github.com/genie-code/stateradar-cli/internal/version.Version=$${VERSION}" -o bin/stateradar ./cmd/stateradar

# -count=1 so every run tests again instead of replaying a cached result.
test:
	go test -race -count=1 ./...

# make test runs the code as you, with your network, home directory and
# environment. While STATERADAR_REQUIRE_ISOLATION is set to anything but 0,
# make stops here before it starts it (DEVELOPMENT.md, "Isolation mode").
# $(error) stops make -i too, and $(value) reads the variable without
# expanding what it holds.
test: refuse-unisolated

refuse-unisolated:
	$(if $(filter-out 0,$(value STATERADAR_REQUIRE_ISOLATION)),$(error STATERADAR_REQUIRE_ISOLATION is set, so make test does not run on this machine; use make test-isolated (DEVELOPMENT.md, "Isolation mode")))

# The CLI in the container test-isolated uses, scanning against a fake API.
# To run a command of your own there: scripts/run-isolated.sh
# scripts/with-fake-api.sh COMMAND
run-isolated:
	./scripts/run-isolated.sh ./scripts/with-fake-api.sh

# The same tests on a copy of the working tree in a container with no network,
# no home directory and no variable of the caller. For part of them:
# scripts/run-isolated.sh go test -race -run TestScan ./internal/cli/
test-isolated:
	./scripts/run-isolated.sh go test -race -count=1 ./...

# Proves that run-isolated.sh and run-sandboxed.sh isolate, against a
# listener this machine and a container on its network reach, that the
# isolation mode refuses make test, and that the CLI runs isolated. ci-local
# runs it first.
isolation-check:
	./scripts/check-isolation.sh $(YQ_IMAGE)

# American English in the tracked files (DEVELOPMENT.md, "Spelling"). make
# lint runs it first, and so does CI's Lint job.
MISSPELL_VERSION := v0.8.0
MISSPELL_IMAGE := $(call tool_image,golang)
export MISSPELL_VERSION MISSPELL_IMAGE

spelling:
	./scripts/check-spelling.sh

# The pinned release image, which CI runs too, so a local run lints with the
# same golangci-lint and the same Go. It gets no network, no capabilities and
# the caller's uid, and sees only the Go sources and its config, read-only,
# never the rest of the checkout (.env files, state files, .git). The module
# has no dependencies, so nothing has to be downloaded; a dependency would
# need go.sum mounted and a module cache. Caches live in a tmpfs, so every run
# starts cold. GOTOOLCHAIN=local makes an image whose Go is older than go.mod
# asks for fail instead of downloading one. None of the mounted paths may be
# a symlink: Docker would mount its target, wherever that is.
GOLANGCI_LINT_IMAGE := $(call tool_image,golangci-lint)
LINT_SOURCES := go.mod .golangci.yml cmd internal

lint: spelling
	@for path in $(LINT_SOURCES); do \
		if [ -L "$${path}" ] || [ ! -e "$${path}" ]; then \
			echo "make lint: $${path} must exist and not be a symlink" >&2; \
			exit 1; \
		fi; \
	done
	docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
		--user "$$(id -u):$$(id -g)" --workdir /src \
		--mount type=bind,source=./go.mod,target=/src/go.mod,readonly \
		--mount type=bind,source=./.golangci.yml,target=/src/.golangci.yml,readonly \
		--mount type=bind,source=./cmd,target=/src/cmd,readonly \
		--mount type=bind,source=./internal,target=/src/internal,readonly \
		--mount type=tmpfs,target=/tmp \
		--env HOME=/tmp --env GOPATH=/tmp/go --env GOCACHE=/tmp/go-build \
		--env GOLANGCI_LINT_CACHE=/tmp/golangci-lint --env GOTOOLCHAIN=local --env GOFLAGS=-buildvcs=false \
		$(GOLANGCI_LINT_IMAGE) sh -c 'golangci-lint config verify && golangci-lint run'

# Pinned rather than @latest, so the scanner does not change under CI
# without review.
GOVULNCHECK_VERSION := v1.6.0

vuln:
	go run golang.org/x/vuln/cmd/govulncheck@$(GOVULNCHECK_VERSION) ./...

# What gofmt alone would change; make lint checks gofmt and goimports too.
fmt-check:
	@unformatted="$$(gofmt -l cmd internal)"; \
	if [ -n "$${unformatted}" ]; then \
		echo "make fmt-check: not gofmt-formatted:" >&2; \
		echo "$${unformatted}" >&2; \
		exit 1; \
	fi

# Only .github is mounted, read-only: the linter has no reason to see the rest
# of the tree, and a symlink inside .github pointing outside it dangles in the
# container instead of exposing the host file. actionlint accepts a directory
# as a repository only when a .git entry sits beside .github, so an empty
# tmpfs stands in for the real one. A second run lints the example workflows
# of examples/github-actions, mounted the same way.
# check-workflow-expressions.sh then refuses any ${{ }} expression in a run
# script of a workflow (.yml or .yaml), of the action's action.yml and of the
# examples, which actionlint flags only for values it knows to be untrusted
# (and it does not lint action.yml), check-release-workflow.sh pins the shape
# of the release workflow (trigger, permissions, steps) and
# check-action-metadata.sh the shape of action.yml and how the examples use
# it, both with the pinned yq, and check-version-references.sh that the
# README, the docs and the GitLab template name the version action.yml
# installs. They read only workflow, action, example and documentation
# files, so they run here with the other workflow checks. The shell, not
# make, expands the globs of the examples and the docs.
ACTIONLINT_IMAGE := $(call tool_image,actionlint)
YQ_IMAGE := $(call tool_image,yq)

actionlint:
	@if [ -L .github ] || [ ! -d .github ]; then \
		echo "make actionlint: .github must be a directory, not missing or a symlink" >&2; \
		exit 1; \
	fi
	docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
		--user "$$(id -u):$$(id -g)" --workdir /repo \
		--mount type=bind,source=./.github,target=/repo/.github,readonly \
		--mount type=tmpfs,target=/repo/.git \
		$(ACTIONLINT_IMAGE) -color
	@if [ -L examples ] || [ -L examples/github-actions ] || [ ! -d examples/github-actions ]; then \
		echo "make actionlint: examples/github-actions must be a directory, not missing or a symlink" >&2; \
		exit 1; \
	fi
	docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
		--user "$$(id -u):$$(id -g)" --workdir /repo \
		--mount type=bind,source=./.github,target=/repo/.github,readonly \
		--mount type=bind,source=./examples/github-actions,target=/repo/examples/github-actions,readonly \
		--mount type=tmpfs,target=/repo/.git \
		$(ACTIONLINT_IMAGE) -color examples/github-actions/*.yml
	./scripts/check-workflow-expressions.sh $(wildcard .github/workflows/*.yml .github/workflows/*.yaml) action.yml examples/github-actions/*.yml
	./scripts/check-release-workflow.sh .github/workflows/release.yml $(YQ_IMAGE)
	./scripts/check-action-metadata.sh action.yml $(YQ_IMAGE) examples/github-actions/*.yml
	./scripts/check-version-references.sh action.yml README.md docs/*.md examples/gitlab-ci/stateradar.gitlab-ci.yml

# The pinned release image. It sees only scripts/, action/ (the Action's
# scripts) and .shellcheckrc, each read-only, and --rcfile keeps a
# .shellcheckrc deeper in the tree from replacing the reviewed one. shellcheck only prints a message when it cannot
# read --rcfile and then passes with every optional check off, so the recipe
# refuses first. The shell, not make, expands the glob.
SHELLCHECK_IMAGE := $(call tool_image,shellcheck)

shellcheck:
	@if [ -L .shellcheckrc ] || [ ! -f .shellcheckrc ] || [ ! -r .shellcheckrc ]; then \
		echo "make shellcheck: .shellcheckrc must be a readable regular file, not missing or a symlink" >&2; \
		exit 1; \
	fi
	@for dir in scripts action; do \
		if [ -L "$${dir}" ] || [ ! -d "$${dir}" ]; then \
			echo "make shellcheck: $${dir} must be a directory, not missing or a symlink" >&2; \
			exit 1; \
		fi; \
	done
	docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
		--user "$$(id -u):$$(id -g)" --workdir /mnt \
		--mount type=bind,source=./scripts,target=/mnt/scripts,readonly \
		--mount type=bind,source=./action,target=/mnt/action,readonly \
		--mount type=bind,source=./.shellcheckrc,target=/mnt/.shellcheckrc,readonly \
		$(SHELLCHECK_IMAGE) --rcfile=.shellcheckrc scripts/*.sh action/*.sh

# GoReleaser builds the release archives from .goreleaser.yaml, in its pinned
# release image, with no network, no capabilities and the caller's uid; on
# the host it writes only to dist/. release-check validates the configuration
# and builds a snapshot from the Go sources, LICENSE and README.md alone,
# read-only and without .git, then checks the archive and checksums names,
# what the archives hold, and that the binary prints the snapshot version,
# tests the guards of the release scripts against cases they must pass and
# cases they must refuse, and last runs the Action's tests (action-check).
# RELEASE_SNAPSHOT_VERSION must equal snapshot.version_template.
GORELEASER_IMAGE := $(call tool_image,goreleaser)
RELEASE_SNAPSHOT_VERSION := 0.0.0-snapshot
RELEASE_CHECK_SOURCES := .goreleaser.yaml go.mod LICENSE README.md cmd internal
GORELEASER_RUN := docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
	--user "$$(id -u):$$(id -g)" --workdir /src \
	--mount type=tmpfs,target=/tmp \
	--env HOME=/tmp --env GOPATH=/tmp/go --env GOCACHE=/tmp/go-build --env GOTOOLCHAIN=local --env GOPROXY=off \
	--entrypoint goreleaser
RELEASE_CHECK_MOUNTS := \
	--mount type=bind,source=./.goreleaser.yaml,target=/src/.goreleaser.yaml,readonly \
	--mount type=bind,source=./go.mod,target=/src/go.mod,readonly \
	--mount type=bind,source=./LICENSE,target=/src/LICENSE,readonly \
	--mount type=bind,source=./README.md,target=/src/README.md,readonly \
	--mount type=bind,source=./cmd,target=/src/cmd,readonly \
	--mount type=bind,source=./internal,target=/src/internal,readonly \
	--mount type=bind,source=./dist,target=/src/dist

release-check:
	@for path in $(RELEASE_CHECK_SOURCES); do \
		if [ -L "$${path}" ] || [ ! -e "$${path}" ]; then \
			echo "make release-check: $${path} must exist and not be a symlink" >&2; \
			exit 1; \
		fi; \
	done
	@if [ -L dist ]; then \
		echo "make release-check: dist must not be a symlink" >&2; \
		exit 1; \
	fi
	rm -rf dist
	mkdir dist
	$(GORELEASER_RUN) $(RELEASE_CHECK_MOUNTS) $(GORELEASER_IMAGE) check
	$(GORELEASER_RUN) $(RELEASE_CHECK_MOUNTS) $(GORELEASER_IMAGE) release --snapshot --skip=publish
	./scripts/check-release-dist.sh dist $(RELEASE_SNAPSHOT_VERSION)
	./scripts/check-release-binary.sh dist $(RELEASE_SNAPSHOT_VERSION) $(GORELEASER_IMAGE)
	./scripts/test-release-scripts.sh dist $(RELEASE_SNAPSHOT_VERSION) $(GORELEASER_IMAGE) $(YQ_IMAGE)
	./scripts/test-tool-images.sh
	./scripts/test-action.sh dist $(RELEASE_SNAPSHOT_VERSION) $(YQ_IMAGE)

# The Action's tests (scripts/test-action.sh): its scripts in action/ against
# a stand-in for gh, made-up release files, a stand-in binary and the report
# fixtures of internal/report/testdata/action, an install and a run of the
# snapshot's real linux binary from dist/, and the action.yml check. make
# release-check builds dist/ and then runs them; on its own this target needs
# that build.
action-check:
	@if [ -L dist ] || [ ! -d dist ]; then \
		echo "make action-check: dist/ is missing; make release-check builds it and runs these tests too" >&2; \
		exit 1; \
	fi
	./scripts/test-action.sh dist $(RELEASE_SNAPSHOT_VERSION) $(YQ_IMAGE)

# The release build, meant for .github/workflows/release.yml, which runs it
# after scripts/release-tag.sh accepted RELEASE_TAG. GoReleaser refuses a
# dirty tree and reads the tag from git, so the whole checkout is mounted,
# read-only, .git included; GORELEASER_CURRENT_TAG names the tag because a
# moving tag such as v1 can sit on the same commit. The recipe reads
# RELEASE_TAG from its environment, as build reads VERSION.
release-dist:
	@if [ -z "$${RELEASE_TAG:-}" ]; then \
		echo "make release-dist: RELEASE_TAG must name the tag to release" >&2; \
		exit 1; \
	fi
	@if [ -L dist ]; then \
		echo "make release-dist: dist must not be a symlink" >&2; \
		exit 1; \
	fi
	rm -rf dist
	mkdir dist
	$(GORELEASER_RUN) \
		--mount type=bind,source=.,target=/src,readonly \
		--mount type=bind,source=./dist,target=/src/dist \
		--env "GORELEASER_CURRENT_TAG=$${RELEASE_TAG}" \
		$(GORELEASER_IMAGE) release --skip=publish
	./scripts/check-release-dist.sh dist "$${RELEASE_TAG#v}"
	./scripts/check-release-binary.sh dist "$${RELEASE_TAG#v}" $(GORELEASER_IMAGE)

# Every check the CI workflow runs, against a clean checkout of HEAD.
ci-local:
	./scripts/ci-local.sh

clean:
	rm -rf bin/
