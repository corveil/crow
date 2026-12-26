.PHONY: build daemon app run setup install uninstall clean check test coverage parity help daemon-run docs

# Install destination and build config (override on the command line, e.g.
# `make install BINDIR=/usr/local/bin` or `make build CONFIG=release`).
PREFIX    ?= $(HOME)/.local
BINDIR    ?= $(PREFIX)/bin
CONFIG    ?= debug
BUILD_OUT := .build/$(CONFIG)

# `daemon-run.sh` reads CROW_HTTP_PORT (default 8787) and CROW_SOCKET. The bind
# address stays loopback-only — HOST is hardcoded in the script by design.
CROW_HTTP_PORT ?= 8787
CROW_SOCKET ?= $(HOME)/.local/share/crow/crow.sock

# Platform switch. The native "Crow" desktop window (Tauri) builds on macOS
# only; on Linux the app IS the `crowd` daemon + its web UI (served on :8787),
# so `build`/`run` skip the desktop shell there rather than pulling in the whole
# GTK/WebKit dev stack a Tauri build needs.
UNAME_S := $(shell uname -s)

# On Linux, Swift is commonly installed via swiftly, whose bin dir is added to
# PATH from ~/.profile — i.e. login shells only. A non-login `make` invocation
# (a plain terminal sources ~/.bashrc, not ~/.profile) then can't find `swift`.
# If it isn't already on PATH but the swiftly proxy is present, prepend it so
# `make build`/`daemon`/`test`/`daemon-run` work from any shell. No-op on macOS,
# where `swift` comes from the Xcode toolchain already on PATH.
ifeq (,$(shell command -v swift 2>/dev/null))
ifneq (,$(wildcard $(HOME)/.local/share/swiftly/bin/swift))
export PATH := $(HOME)/.local/share/swiftly/bin:$(PATH)
endif
endif

# Crow desktop app (the native "Crow" window over crowd, built with Tauri).
DESKTOP_DIR := crow-desktop/src-tauri
DESKTOP_BIN := $(DESKTOP_DIR)/target/$(CONFIG)/Crow
# cargo/rustc must be the arm64 toolchain. A plain dev shell can run under
# Rosetta (x86_64) and shadow it with an old x86_64 rust, so pin the Homebrew +
# rustup arm64 paths ahead of $PATH (matches crow-desktop/README.md).
CARGO_ENV := PATH="/opt/homebrew/bin:$(HOME)/.cargo/bin:$$PATH"

# Default target. macOS: build everything — the Swift binaries (crow CLI + crowd
# daemon) plus the native Crow desktop app. Linux: just the Swift binaries — the
# desktop shell is macOS-only, so serve the UI with `make run` + a browser.
ifeq ($(UNAME_S),Darwin)
build: daemon app
else
build: daemon
endif

# Swift only: crow (CLI) + crowd (daemon) → $(BUILD_OUT)/. The fast inner loop
# when you're not touching the desktop shell. Also bundles the Agent SDK
# runtime sidecar into crowd's resources; without npm that step warns once and
# crowd reports "bundle missing" (crow#1615).
daemon: setup
	bash scripts/generate-build-info.sh
	bash scripts/build-agent-runtime.sh
	swift build $(if $(filter release,$(CONFIG)),-c release,)

# Tauri only: the Crow desktop window. Debug (`make app`): a naked `Crow`
# binary that spawns `.build/debug/crowd` at runtime. Release
# (`make app CONFIG=release`): `tauri build` → Crow.app with crowd bundled as a
# sidecar (needs a prior `make daemon CONFIG=release`, which `make build` does).
ifeq ($(UNAME_S),Darwin)
ifeq ($(CONFIG),release)
DESKTOP_APP := $(CURDIR)/release-app/Crow.app
app: daemon
	@$(CARGO_ENV) cargo --version >/dev/null 2>&1 || { \
		echo "ERROR: cargo (Rust, arm64) not found. Install from https://rustup.rs — the Crow desktop app needs it."; \
		echo "       To build only the daemon, run: make daemon"; exit 1; }
	bash scripts/package-app.sh
else
app:
	@$(CARGO_ENV) cargo --version >/dev/null 2>&1 || { \
		echo "ERROR: cargo (Rust, arm64) not found. Install from https://rustup.rs — the Crow desktop app needs it."; \
		echo "       To build only the daemon, run: make daemon"; exit 1; }
	$(CARGO_ENV) cargo build --manifest-path $(DESKTOP_DIR)/Cargo.toml
endif
else
app:
	@echo "Desktop Crow.app is macOS-only. Use 'make daemon' and browse http://127.0.0.1:8787"
endif

# macOS: build everything, then open the Crow desktop window without installing
# a bundle. The window reuses a crowd already listening on :8787 (e.g. one from
# `make daemon-run`) and leaves it running on quit; if none is up it spawns its
# own $(BUILD_OUT)/crowd and stops that on quit. This is the modern equivalent
# of the old `make && ./.build/debug/CrowApp`.
# Linux: no native window — build the daemon, then serve the web UI live from
# source (http://127.0.0.1:8787; Ctrl-C to stop). Same as `make daemon-run`.
ifeq ($(UNAME_S),Darwin)
ifeq ($(CONFIG),release)
run: build
	open "$(DESKTOP_APP)"
else
run: build
	$(DESKTOP_BIN)
endif
else
run: daemon
	CROW_HTTP_PORT=$(CROW_HTTP_PORT) CROW_SOCKET=$(CROW_SOCKET) bash scripts/daemon-run.sh
endif

help:
	@echo "Usage: make [target]"
	@echo ""
	@echo "Targets:"
	@echo "  build      Default. macOS: crow CLI + crowd daemon + Crow desktop app. Linux: Swift binaries only"
	@echo "  daemon     Build just the Swift binaries (crow CLI + crowd daemon)"
	@echo "  app        Build the Crow desktop app. Debug: Tauri binary → $(DESKTOP_BIN). Release (macOS): Crow.app with bundled crowd"
	@echo "  run        macOS: open the desktop window over crowd. Linux: serve the web UI on :8787"
	@echo "  daemon-run Run crowd serving the frozen bundle-baked web UI (add --watch to rebuild on Swift/web change)"
	@echo "  setup      Check build prerequisites"
	@echo "  check      Verify all build and runtime prerequisites"
	@echo "  test       Run all package tests, then the parity gates"
	@echo "  coverage   Run all package tests with coverage → coverage/coverage-summary.{json,md}"
	@echo "  parity     Run just the source-level drift gates (catalogs + CLI/RPC parity + signing helpers)"
	@echo "  docs       Regenerate docs/cli.md from the CLI's ArgumentParser metadata"
	@echo "  install    Symlink crow + crowd into ~/.local/bin (override BINDIR=, CONFIG=release)"
	@echo "  uninstall  Remove installed crow + crowd symlinks"
	@echo "  clean      Remove .build/ and the desktop app's target/"
	@echo ""
	@echo "Prerequisites: Swift (macOS: Xcode CLT; Linux: swiftly). Desktop app (macOS): Rust arm64 toolchain"

setup:
	@if [ "$$(uname)" = "Darwin" ]; then \
		xcode-select -p >/dev/null 2>&1 || { echo "ERROR: Xcode Command Line Tools not installed. Run: xcode-select --install"; exit 1; }; \
	else \
		command -v swift >/dev/null 2>&1 || { echo "ERROR: Swift toolchain not found. Install from https://www.swift.org/install/"; exit 1; }; \
	fi
	@echo "Prerequisites OK"

# Run crowd for local dev: build once and serve the frozen web UI baked into
# crowd's resource bundle (edit + rebuild to pick up UI changes — same as `make
# run`). Add --watch to also rebuild + restart on Swift or web-asset changes:
# `bash scripts/daemon-run.sh --watch`. See scripts/daemon-run.sh.
daemon-run:
	CROW_HTTP_PORT=$(CROW_HTTP_PORT) CROW_SOCKET=$(CROW_SOCKET) bash scripts/daemon-run.sh

install:
	@test -x "$(CURDIR)/$(BUILD_OUT)/crow" && test -x "$(CURDIR)/$(BUILD_OUT)/crowd" || \
		{ echo "ERROR: binaries not found in $(BUILD_OUT)/. Run 'make daemon' (debug) or 'make daemon CONFIG=release' first."; exit 1; }
	@mkdir -p "$(BINDIR)"
	@ln -sf "$(CURDIR)/$(BUILD_OUT)/crow" "$(BINDIR)/crow"
	@ln -sf "$(CURDIR)/$(BUILD_OUT)/crowd" "$(BINDIR)/crowd"
	@echo "Symlinked crow + crowd into $(BINDIR) (from $(BUILD_OUT)/)"
	@case ":$$PATH:" in *":$(BINDIR):"*) ;; \
		*) echo "NOTE: $(BINDIR) is not on PATH. Add to your shell rc: export PATH=\"$(BINDIR):\$$PATH\"";; esac

uninstall:
	@rm -f "$(BINDIR)/crow" "$(BINDIR)/crowd"
	@echo "Removed crow + crowd symlinks from $(BINDIR)"

test:
	@for pkg in Packages/*/; do \
		if [ -d "$$pkg/Tests" ]; then \
			echo "==> Testing $$(basename $$pkg)..."; \
			swift test --package-path "$$pkg"; \
		fi; \
	done
	@if command -v npm >/dev/null 2>&1; then \
		echo "==> Testing the Agent SDK runtime sidecar (crow#1615)..."; \
		cd Packages/CrowDaemon/agent-runtime && npm ci --no-audit --no-fund --omit=optional && npm test; \
	else \
		echo "==> Skipping the Agent SDK runtime sidecar tests (npm not found)"; \
	fi
	@$(MAKE) --no-print-directory parity

# Local twin of the CI coverage artifact (CROW-928). Runs the same suites as
# `test` with instrumentation, then merges the per-package llvm-cov exports
# through the same script CI uses, so a local run and a downloaded artifact are
# byte-comparable over the same package set. This is a full sweep — budget ~30
# minutes. All 17 packages build here; the Linux PR lane sees only 12, so its
# artifact reports a different (smaller) tree. See docs/adr/0007-linux-ci-swift.md.
#
# `|| exit 1` matters: a shell for-loop does not abort on a failing iteration and
# a recipe's status is the last iteration's, so without it a suite failing at
# package 4 of 17 would still print an authoritative-looking table — built partly
# from the *previous* run's export for the package that just failed — and exit 0.
coverage:
	@bash scripts/generate-build-info.sh
	@for pkg in Packages/*/; do \
		if [ -d "$$pkg/Tests" ]; then \
			echo "==> Testing $$(basename $$pkg) with coverage..."; \
			swift test --enable-code-coverage --package-path "$$pkg" || exit 1; \
		fi; \
	done
	@bash scripts/coverage-summary.sh

# Source-level drift gates. Cheap, no build required, and both also run in CI —
# see the `parity` job in .github/workflows/ci.yml.
parity:
	@echo "==> Checking notification-event catalogs (CROW-768)..."
	@./scripts/check-notification-events.sh
	@echo "==> Checking CLI/RPC control-plane parity (CROW-807)..."
	@./scripts/check-cli-parity.sh
	@echo "==> Checking for banned NSLog (CROW-874)..."
	@./scripts/check-no-nslog.sh
	@echo "==> Checking bundled skill text and template twins (#683 / CROW-1429)..."
	@bash scripts/check-workspace-custom-instructions.sh
	@echo "==> setup.sh set-ticket / worktree launch gate (CROW-1166 / CROW-1218)..."
	@bash skills/crow-workspace/setup_session_test.sh
	@echo "==> setup.sh recovers a new-session whose reply was lost (crow#1935)..."
	@bash skills/crow-workspace/setup_lost_reply_test.sh
	@SETUP_SH="$(CURDIR)/Resources/crow-workspace-setup.sh.template" bash skills/crow-workspace/setup_lost_reply_test.sh
	@echo "==> setup.sh runtime choice / SDK launch via start-agent (#1622)..."
	@bash skills/crow-workspace/setup_runtime_test.sh
	@echo "==> setup.sh worktree-path placement (CROW-1396)..."
	@bash skills/crow-workspace/setup_worktree_path_test.sh
	@echo "==> setup.sh one fetch per clone, one retry (crow#1934)..."
	@bash skills/crow-workspace/setup_fetch_test.sh
	@SETUP_SH="$(CURDIR)/Resources/crow-workspace-setup.sh.template" bash skills/crow-workspace/setup_fetch_test.sh
	@echo "==> setup.sh assigns the ticket beside the agent's launch, and --fetch-only / --origin-fetched..."
	@bash skills/crow-workspace/setup_housekeeping_test.sh
	@SETUP_SH="$(CURDIR)/Resources/crow-workspace-setup.sh.template" bash skills/crow-workspace/setup_housekeeping_test.sh
	@echo "==> setup.sh Grok Build 2.x ask-mode pin (CROW-1572)..."
	@bash skills/crow-workspace/setup_grok_launch_test.sh
	@echo "==> crow-cascade-epic wave planner / merge-gate watcher (CROW-1312)..."
	@bash skills/crow-cascade-epic/cascade_test.sh
	@echo "==> crow-triage page build / decisions readback (CROW-1325)..."
	@bash skills/crow-triage/triage_test.sh
	@echo "==> crow-ci-queue holder / update-before-label / watcher (CROW-1365)..."
	@bash skills/crow-ci-queue/queue_test.sh
	@echo "==> crow-backlog-brief scope / compose / card format / publish guards (CROW-1367)..."
	@bash skills/crow-backlog-brief/brief_test.sh
	@echo "==> crow-release-review scope / ids / build / readback / extract (CROW-1371)..."
	@bash skills/crow-release-review/release_test.sh
	@echo "==> crow-control-room page build from the page registry (CROW-1712)..."
	@bash skills/crow-control-room/control_room_test.sh
	@echo "==> crow-diagnose source / dupes / ticket-standard check / filing (CROW-1415)..."
	@bash skills/crow-diagnose/diagnose_test.sh
	@echo "==> crow-release-test scope / check-cases / build / tally (CROW-1724)..."
	@bash skills/crow-release-test/release_test_test.sh
	@echo "==> my-follow-ups page: collect / build / readback / state (#1711)..."
	@bash skills/my-follow-ups/intake_test.sh
	@echo "==> crow-record-decisions plan: what reaches Corveil, idempotency, skips (#1713)..."
	@bash skills/crow-record-decisions/record_test.sh
	@echo "==> skill-eval fakes drive setup.sh and diagnose.sh offline (#1822)..."
	@bash evals/_fakes/fakes_test.sh
	@echo "==> macos-sign-notarize helpers (CROW-1150)..."
	@./scripts/macos-sign-notarize_test.sh
	@echo "==> desktop sidecar helpers (CROW-1189)..."
	@./scripts/prepare-desktop-sidecar_test.sh
	@echo "==> package-release helpers (CROW-1192)..."
	@./scripts/package-release_test.sh
	@if command -v node >/dev/null 2>&1; then \
		echo "==> build-agent-runtime licence / Mach-O checks (crow#1615)..."; \
		./scripts/build-agent-runtime_test.sh; \
	else \
		echo "==> Skipping build-agent-runtime checks (node not found)"; \
	fi

# Regenerate the CLI reference from the commands themselves (CROW-808). Run
# after adding or changing a subcommand — a stale docs/cli.md fails CrowCLI's
# test suite, which is what keeps the docs honest.
docs:
	@bash scripts/generate-build-info.sh
	@swift build $(if $(filter release,$(CONFIG)),-c release,) --product crow
	@$(BUILD_OUT)/crow generate-docs

clean:
	rm -rf .build
	rm -rf $(DESKTOP_DIR)/target
	rm -rf release-app
	rm -rf $(DESKTOP_DIR)/sidecar-resources
	find $(DESKTOP_DIR)/binaries -type f ! -name '.gitkeep' -delete

check: setup
	@command -v gh >/dev/null 2>&1 || echo "WARNING: gh (GitHub CLI) not found. Install with: brew install gh"
	@command -v claude >/dev/null 2>&1 || echo "WARNING: claude (Claude Code) not found. Install from: https://claude.ai/download"
	@command -v tmux >/dev/null 2>&1 || echo "WARNING: tmux not found. Install with: brew install tmux"
	@$(CARGO_ENV) cargo --version >/dev/null 2>&1 || echo "WARNING: cargo (Rust) not found — needed for the Crow desktop app (make app). Install from: https://rustup.rs"
	@echo "All checks complete."
