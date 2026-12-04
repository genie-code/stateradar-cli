.PHONY: build test lint vuln fmt-check actionlint shellcheck ci-local clean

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

# The pinned release image, which CI runs too, so a local run lints with the
# same golangci-lint and the same Go. It gets no network, no capabilities and
# the caller's uid, and sees only the Go sources and its config, read-only,
# never the rest of the checkout (.env files, state files, .git). The module
# has no dependencies, so nothing has to be downloaded; a dependency would
# need go.sum mounted and a module cache. Caches live in a tmpfs, so every run
# starts cold. GOTOOLCHAIN=local makes an image whose Go is older than go.mod
# asks for fail instead of downloading one. None of the mounted paths may be
# a symlink: Docker would mount its target, wherever that is.
GOLANGCI_LINT_IMAGE := golangci/golangci-lint:v2.15.0
LINT_SOURCES := go.mod .golangci.yml cmd internal

lint:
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
# tmpfs stands in for the real one.
ACTIONLINT_IMAGE := rhysd/actionlint:1.7.12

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

# The pinned release image. It sees only scripts/ and .shellcheckrc, each
# read-only, and --rcfile keeps a .shellcheckrc deeper in the tree from
# replacing the reviewed one. shellcheck only prints a message when it cannot
# read --rcfile and then passes with every optional check off, so the recipe
# refuses first. The shell, not make, expands the glob.
SHELLCHECK_IMAGE := koalaman/shellcheck:v0.11.0

shellcheck:
	@if [ -L .shellcheckrc ] || [ ! -f .shellcheckrc ] || [ ! -r .shellcheckrc ]; then \
		echo "make shellcheck: .shellcheckrc must be a readable regular file, not missing or a symlink" >&2; \
		exit 1; \
	fi
	@if [ -L scripts ] || [ ! -d scripts ]; then \
		echo "make shellcheck: scripts must be a directory, not missing or a symlink" >&2; \
		exit 1; \
	fi
	docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
		--user "$$(id -u):$$(id -g)" --workdir /mnt \
		--mount type=bind,source=./scripts,target=/mnt/scripts,readonly \
		--mount type=bind,source=./.shellcheckrc,target=/mnt/.shellcheckrc,readonly \
		$(SHELLCHECK_IMAGE) --rcfile=.shellcheckrc scripts/*.sh

# Every check the CI workflow runs, against a clean checkout of HEAD.
ci-local:
	./scripts/ci-local.sh

clean:
	rm -rf bin/
