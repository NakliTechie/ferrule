# bash, not /bin/sh: the test target uses `set -o pipefail`, which Ubuntu's dash rejects —
# CI failed on every push from 2026-09-21 while the macOS release job (sh is bash there) passed.
SHELL := /bin/bash

BINARY  := ferrule
VERSION ?= dev
LDFLAGS := -s -w -X main.Version=$(VERSION)
TARGETS := darwin/arm64 darwin/amd64 linux/arm64 linux/amd64 windows/amd64

# Code signing. Empty means ad-hoc, which is what a development build wants. `make release`
# sets it to the Developer ID; nothing else needs it, so a contributor's build is unchanged.
SIGN_IDENTITY ?=
NOTARY_PROFILE ?= apple-personal-notary

.PHONY: build check test vet fmt dist clean run demo demo-smoke sync-llms app bundle app-dist brew release release-finish

build: sync-llms
	go build -trimpath -ldflags "$(LDFLAGS)" -o $(BINARY) ./cmd/ferrule

# llms.txt lives at the repo root for anyone reading the repository, and is embedded so a
# running daemon can serve it at /llms.txt. go:embed cannot reach above its own directory,
# so the copy is made here and a test fails if the two ever drift.
sync-llms:
	@cp llms.txt internal/ui/llms.txt

# The gate. `done` is this command's word, not a self-report.
# NOT `sync-llms` first. Synchronising the embedded copy before running the test that
# checks for drift makes that test incapable of failing here — a gate that repairs the
# thing it is about to inspect is not a gate. `make sync-llms` is the explicit fix.
check: fmt vet test demo-smoke

fmt:
	@test -z "$$(gofmt -l . | tee /dev/stderr)" || (echo "gofmt found unformatted files"; exit 1)

vet:
	go vet ./...

# A skipped checkpoint is not a passed checkpoint. `go test` exits 0 on a skip and says
# so only in verbose output, so the gate reads the verbose output and refuses any skip.
# A machine that cannot run a gate must say so loudly, not quietly accept the package.
test:
	@set -o pipefail; go test ./... -v 2>&1 | tee /tmp/ferrule-test.out | grep -E "^(ok|FAIL|---)" || true; 	  if grep -q "^--- SKIP" /tmp/ferrule-test.out; then 	    echo; echo "a checkpoint was skipped, which the gate does not accept:"; 	    grep -A2 "^--- SKIP" /tmp/ferrule-test.out; exit 1; 	  fi; 	  if grep -q "^--- FAIL\|^FAIL" /tmp/ferrule-test.out; then exit 1; fi

run: build
	./$(BINARY) serve

# A whole Ferrule with fake providers, so it can be evaluated end to end without owning
# a single API key. Not built by `dist`; it is a development tool, not the product.
demo:
	go run ./cmd/ferrule-demo

# One statically-linked binary per target, no cgo, no runtime dependencies.
#
# The two macOS binaries are signed when SIGN_IDENTITY is set. A raw Mach-O cannot carry a
# stapled notarization ticket, so these rely on Gatekeeper's online check; they are signed
# and submitted anyway, because a signature is what that check reads. Homebrew fetches them
# with curl, which never applies the quarantine flag, so its users see nothing either way.
dist: sync-llms
	@rm -rf dist && mkdir -p dist
	@for t in $(TARGETS); do \
	  os=$${t%/*}; arch=$${t#*/}; ext=""; [ "$$os" = windows ] && ext=".exe"; \
	  echo "  $$os/$$arch"; \
	  CGO_ENABLED=0 GOOS=$$os GOARCH=$$arch go build -trimpath -ldflags "$(LDFLAGS)" \
	    -o dist/$(BINARY)-$$os-$$arch$$ext ./cmd/ferrule || exit 1; \
	  if [ -n "$(SIGN_IDENTITY)" ] && [ "$$os" = darwin ]; then \
	    codesign --force --sign "$(SIGN_IDENTITY)" --timestamp --options runtime \
	      --entitlements packaging/macos/entitlements.plist \
	      dist/$(BINARY)-$$os-$$arch || exit 1; \
	    codesign --verify --strict dist/$(BINARY)-$$os-$$arch || exit 1; \
	    echo "    signed"; \
	  fi; \
	done
	@cd dist && shasum -a 256 * > SHA256SUMS && cat SHA256SUMS

# Ferrule.app — a double-clickable wrapper around `ferrule open`, for the household this
# is actually for. No new dependency: the icon is committed as .icns, the launcher is
# three lines of shell, and the binary inside is the same one `make build` produces. The
# bundle is self-contained, so it can be dragged to Applications or anywhere else.
# Ferrule.app, Apple Silicon only.
#
# Not universal: macOS 26 tells the person an app containing Intel code "includes a
# component that will not work with a future release of macOS", which is a frightening
# thing to read while installing a key vault. Intel Macs are served by the raw
# ferrule-darwin-amd64 binary, which is a smaller audience and a more technical one.
#
# The app's main executable IS the binary. A launcher script there left macOS unable to
# see any architecture at all.
#
# The bundling moved into packaging/macos/bundle.sh. It used to be a `bundle` recipe that
# app-dist called with $(MAKE), and `make -n app-dist` executes such a line instead of
# printing it. A dry run that builds is bad; a dry run inside a release recipe could have
# uploaded. A script has no such rule.
app-dist:
	@mkdir -p dist
	@CGO_ENABLED=0 GOOS=darwin GOARCH=arm64 go build -trimpath -ldflags "$(LDFLAGS)" \
	  -o dist/.ferrule-arm64 ./cmd/ferrule
	@bash packaging/macos/bundle.sh dist/.ferrule-arm64 "$(VERSION)" "$(SIGN_IDENTITY)"
	@rm -f dist/.ferrule-arm64
	@# ditto, not zip: it preserves the symlinks and metadata a signed bundle needs, and a
	@# zip(1) archive of a signed .app can fail validation after a round trip.
	@cd dist && rm -f Ferrule-macos.zip && ditto -c -k --keepParent Ferrule.app Ferrule-macos.zip
	@rm -rf dist/Ferrule.app
	@echo "  dist/Ferrule-macos.zip"

# bundle assembles Ferrule.app around BINARY_FOR_APP (default: the host build).
bundle:
	@mkdir -p dist
	@bash packaging/macos/bundle.sh $(or $(BINARY_FOR_APP),$(BINARY)) "$(VERSION)" "$(SIGN_IDENTITY)"

app: build bundle
	@echo "dist/Ferrule.app — drag it to Applications, or double-click it where it is."

# A signed, notarized release, built on this Mac because the Developer ID private key is in
# its keychain. CI still runs `make check` against the tag, so the gate did not move.
#
#   make release VERSION=v1.3.0          build, sign, submit to Apple, wait
#   make release-finish VERSION=v1.3.0   staple, re-zip, checksum, once Apple accepts
#
# Then publish with `gh release create` and let the tap workflow render the formula.
release:
	@test "$(VERSION)" != dev || (echo "make release VERSION=vX.Y.Z"; exit 1)
	@test -n "$(SIGN_IDENTITY)" || (echo "make release needs SIGN_IDENTITY=\"Developer ID Application: ...\""; exit 1)
	@FERRULE_VERSION="$(VERSION)" FERRULE_SIGN_IDENTITY="$(SIGN_IDENTITY)" \
	  FERRULE_NOTARY_PROFILE="$(NOTARY_PROFILE)" bash packaging/macos/release.sh submit

release-finish:
	@test "$(VERSION)" != dev || (echo "make release-finish VERSION=vX.Y.Z"; exit 1)
	@test -n "$(SIGN_IDENTITY)" || (echo "make release-finish needs SIGN_IDENTITY=\"Developer ID Application: ...\""; exit 1)
	@FERRULE_VERSION="$(VERSION)" FERRULE_SIGN_IDENTITY="$(SIGN_IDENTITY)" \
	  FERRULE_NOTARY_PROFILE="$(NOTARY_PROFILE)" bash packaging/macos/release.sh finish

# `make demo` is the on-ramp the README offers to anyone who does not want to paste a key
# on first contact, and nothing was compiling it into a run. A vault change that refused
# short secrets broke every one of its fake keys, and it shipped in a release that way.
demo-smoke: build
	@set -e; port=8879; \
	  go run ./cmd/ferrule-demo -port $$port -clean > /tmp/ferrule-demo-smoke.log 2>&1 & \
	  pid=$$!; \
	  for i in $$(seq 1 60); do \
	    curl -sf -o /dev/null http://127.0.0.1:$$port/ && break || sleep 1; \
	  done; \
	  code=$$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:$$port/ || true); \
	  kill $$pid 2>/dev/null || true; wait $$pid 2>/dev/null || true; \
	  pkill -f 'ferrule-demo -port '$$port 2>/dev/null || true; \
	  if [ "$$code" != "200" ]; then \
	    echo "make demo does not come up (HTTP $$code):"; \
	    tail -5 /tmp/ferrule-demo-smoke.log; exit 1; \
	  fi; \
	  echo "demo: ok"

# The Homebrew formula and cask, rendered from a release's SHA256SUMS into the tap
# checkout. The release workflow runs this and hands the result to the tap's publish
# workflow; by hand it is a repair tool — render, then commit and push in the tap.
# SUMS= points at a local checksum file instead of fetching the published one.
TAP ?= $(shell brew --repository naklitechie/tap 2>/dev/null)
brew:
	@test "$(VERSION)" != dev || (echo "make brew VERSION=vX.Y.Z"; exit 1)
	@test -n "$(TAP)" || (echo "no tap checkout: brew tap naklitechie/tap, or pass TAP="; exit 1)
	@packaging/brew/generate.sh $(VERSION) $(TAP) $(SUMS)

clean:
	rm -rf dist $(BINARY)
