PREFIX ?= /usr/local

build:
	swift build -c release

test:
	swift test

install: build
	install -d $(PREFIX)/bin
	install -m 755 .build/release/macsmart $(PREFIX)/bin/macsmart

.PHONY: build test install
