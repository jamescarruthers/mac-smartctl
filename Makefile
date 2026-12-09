PREFIX ?= /usr/local

build:
	swift build -c release

test:
	swift test

install: build
	install -d $(PREFIX)/bin
	install -m 755 .build/release/mac-smartctl $(PREFIX)/bin/mac-smartctl

.PHONY: build test install
