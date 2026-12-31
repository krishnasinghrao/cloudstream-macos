# CloudStream macOS — Build Automation
#
# Primary Commands:
#   make build    - Builds the full stack (library + engine + client) into dist/CloudStream.app
#   make run      - Launches dist/CloudStream.app (builds it first if missing)
#   make test     - Runs tooling, library, engine and Swift client tests
#   make package  - Packages the DMG installer into dist/CloudStream.dmg
#   make clean    - Purges build outputs, DerivedData and dist/
#   make doctor   - Says what this machine can build and what is missing
#   make media    - Builds the mpv and FFmpeg the app ships (once)
#   make setup    - Sets the project's commit identity and hooks in this clone
#   make info     - Displays the current build manifest in dist/

.PHONY: all help doctor setup media build run test test-library test-engine test-client test-client-full test-live-player test-player-bench test-player-set test-scripts project package clean info

SHELL := /bin/bash
.SHELLFLAGS := -e -o pipefail -c

# Local builds run Gradle and jlink on the project's own JDK 17 (fetched once
# into client/build/vendor-jdk), whatever JAVA_HOME the shell has. CI sets
# its own; CS_KEEP_JAVA_HOME=1 keeps the shell's. That JDK is a Mac's: on
# Linux the engine and library build with the shell's JDK 17.
ifeq ($(CI)$(CS_KEEP_JAVA_HOME)$(filter-out Darwin,$(shell uname -s)),)
ifneq ($(filter-out help doctor setup media test-scripts clean info,$(or $(MAKECMDGOALS),all)),)
export JAVA_HOME := $(or $(shell ./scripts/fetch_vendor_jdk.sh >&2 && head -1 client/build/vendor-jdk/java-home.txt),$(error the project's JDK could not be fetched, see above))
endif
endif

all: build

help:
	@echo "======================================================================"
	@echo "  CloudStream macOS — Standard Commands"
	@echo "======================================================================"
	@echo "  make doctor        Say what this machine can build and what is missing"
	@echo "  make setup         Set the project's commit identity and hooks in this clone"
	@echo "  make media         Build the mpv and FFmpeg the app ships (once; about 20 minutes)"
	@echo "  make build         Build full release stack -> dist/CloudStream.app"
	@echo "  make run           Launch current release in dist/CloudStream.app"
	@echo "  make test          Run tooling, library, engine and the full client suite"
	@echo "  make test-scripts  Run build/package tooling tests"
	@echo "  make test-library  Run Kotlin extension-library tests + ABI check"
	@echo "  make test-engine   Run Kotlin scraper engine tests"
	@echo "  make test-client   Run Swift client unit & UI tests"
	@echo "                     (ONLY=CloudStreamMacTests: unit tests; ONLY=CloudStreamMacTests/<Class>: one class)"
	@echo "  make test-client-full  Every client and UI test, all gated tiers provisioned (no skips)"
	@echo "  make test-live-player  Run the live libmpv player tests (fixtures in /tmp)"
	@echo "  make test-player-bench Run player startup benchmarks against local CDNs"
	@echo "  make test-player-set   Play the player test set and print its results"
	@echo "  make package       Package DMG installer -> dist/CloudStream.dmg"
	@echo "  make clean         Purge build outputs, DerivedData and dist/"
	@echo "  make info          Show current build info in dist/"
	@echo "======================================================================"

doctor:
	@python3 scripts/doctor.py $(addprefix --need ,$(NEED))

# This clone only: commits carry no one's name, and a commit or push that
# breaks a rule of AGENTS.md stops here instead of in CI.
setup:
	@git config --local user.name "Anonymous Contributor"
	@git config --local user.email "anonymous@cloudstream-macos.invalid"
	@git config --local core.hooksPath .githooks
	@python3 scripts/doctor.py --need commits

# The mpv and FFmpeg that the app ships, from pinned sources with the fixes in
# scripts/media-patches. `make clean` keeps them.
media:
	@command -v cmake >/dev/null || { echo "error: cmake not found (brew install cmake)" >&2; exit 1; }
	@python3 -m venv client/build/media-venv
	@client/build/media-venv/bin/pip install --quiet -r scripts/media-build-requirements.txt
	@PATH="$(CURDIR)/client/build/media-venv/bin:$$PATH" ./scripts/build_media_stack.sh

build:
	@./scripts/build_dev.sh

run:
	@./run.sh

test: test-scripts test-library test-engine test-client-full

test-scripts:
	@python3 -m unittest discover -s scripts/tests -p 'test_*.py'

test-library:
	@echo "==> Running Kotlin library test suite and ABI check..."
	@./gradlew :library:test :library:checkKotlinAbi --console=plain

test-engine:
	@echo "==> Running Kotlin engine test suite..."
	@./gradlew :engine:test --console=plain

# The Xcode project is made from client/project.yml, never kept in Git.
project:
	@cd client && xcodegen generate --quiet

test-client: project
	@# The client's end-to-end tests launch the real engine jar; a missing jar fails them.
	@if [ -x ./gradlew ]; then echo "==> Building the engine jar the client's end-to-end tests launch..."; ./gradlew :engine:jar --console=plain -q; fi
	@echo "==> Running Swift client test suite..."
	@mkdir -p client/build/test-results
	@result_dir=$$(mktemp -d client/build/test-results/run.XXXXXX); \
	$(if $(JAVA_HOME),TEST_RUNNER_CS_DAEMON_JAVA="$(JAVA_HOME)/bin/java") \
	./scripts/run_logged.sh "$$result_dir/xcodebuild.log" \
	xcodebuild -project client/CloudStreamMac.xcodeproj \
		-scheme CloudStreamMac \
		-destination 'platform=macOS' \
		test \
		-resultBundlePath "$$result_dir/tests.xcresult" \
		-derivedDataPath client/build/DerivedData \
		$(addprefix -only-testing:,$(ONLY))

# The whole client suite with every gated tier provisioned; a skip fails it.
test-client-full: project
	@./scripts/run_full_client_tests.sh

# Live libmpv pipeline tests: real decoding and rendering
# on this Mac's GPU, with media fixtures generated into /tmp.
test-live-player: project
	@./scripts/make_player_fixtures.sh
	@mkdir -p client/build/test-results
	@result_dir=$$(mktemp -d client/build/test-results/live.XXXXXX); \
	TEST_RUNNER_CS_MPV_ENGINE_TESTS=1 TEST_RUNNER_CS_IN_MEMORY_DB=1 \
	./scripts/run_logged.sh "$$result_dir/xcodebuild.log" \
	xcodebuild -project client/CloudStreamMac.xcodeproj \
		-scheme CloudStreamMac \
		-destination 'platform=macOS' \
		test \
		-only-testing:CloudStreamMacTests/PlayerEngineLiveTests \
		-only-testing:CloudStreamMacTests/PlayerAudioPipelineTests \
		-only-testing:CloudStreamMacTests/PlayerViewModelLiveTests \
		-resultBundlePath "$$result_dir/tests.xcresult" \
		-derivedDataPath client/build/DerivedData

# Player startup benchmarks against local CDN simulators (media in /tmp/cs-bench).
test-player-bench: project
	@./scripts/run_player_benchmarks.sh

# The player test set (docs/Maintenance.md). CI compares it with the player before a change.
test-player-set: project
	@./scripts/run_player_set.sh

package:
	@./scripts/package_app.sh

clean:
	@./scripts/clean.sh --all

info:
	@if [ -f "dist/BUILD_INFO.json" ]; then \
		echo "Current Build Manifest (dist/BUILD_INFO.json):"; \
		cat dist/BUILD_INFO.json; \
	elif [ -d "dist/CloudStream.app" ]; then \
		echo "App exists at dist/CloudStream.app ($$(du -sh dist/CloudStream.app | cut -f1))"; \
	else \
		echo "No active build found in dist/. Run 'make build' to create one."; \
	fi
