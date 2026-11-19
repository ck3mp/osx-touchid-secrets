PREFIX    ?= $(HOME)/.local
IDENTITY  ?= Apple Development
# Keychain ACLs trust the binary by signing identity + identifier, so keep this
# stable or existing secrets will prompt for your password after a rebuild.
IDENTIFIER ?= com.ck3mp.touchid-secrets

.PHONY: all install uninstall clean

all: build/secret

build/secret: Sources/main.swift
	@mkdir -p build
	swiftc -O -o $@ $<
	codesign --force --options runtime --identifier $(IDENTIFIER) --sign "$(IDENTITY)" $@

# rm before cp: overwriting a signed binary in place can get it killed by
# the kernel's code-signing cache.
install: build/secret
	@mkdir -p $(PREFIX)/bin
	rm -f $(PREFIX)/bin/secret
	cp build/secret $(PREFIX)/bin/secret

uninstall:
	rm -f $(PREFIX)/bin/secret

clean:
	rm -rf build
