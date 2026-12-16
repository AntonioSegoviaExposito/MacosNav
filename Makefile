SWIFTC = swiftc -O -target arm64-apple-macos14.0
NAV_SOURCES = native/main.swift native/macos_nav.swift native/Workflow.swift native/Review.swift native/Browser.swift

.PHONY: build test run
build: native/build/macos-nav native/build/macos-nav-hud

native/build/macos-nav: $(NAV_SOURCES)
	@mkdir -p native/build
	$(SWIFTC) $^ -o $@

native/build/macos-nav-hud: native/macos_nav_hud.swift
	@mkdir -p native/build
	$(SWIFTC) $^ -o $@

run: build
	@MACOS_NAV_BIN_DIR="$(CURDIR)/native/build" node src/server.js

test: build native/build/native-tests
	native/build/native-tests
	node --test

native/build/native-tests: tests/native/main.swift native/macos_nav.swift native/Workflow.swift native/Review.swift native/Browser.swift
	@mkdir -p native/build
	$(SWIFTC) $^ -o $@

.PHONY: benchmark
benchmark: native/build/native-tests
	native/build/native-tests --benchmark
