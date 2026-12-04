# Paths are compiled into the shim (see shim/src/lib.rs), so changing them needs a rebuild.
PREFIX     ?= $(HOME)/.local
MODULE     ?= /opt/homebrew/lib/libykcs11.dylib
LIBDIR     := $(PREFIX)/lib
LIBEXECDIR := $(PREFIX)/libexec

SHIM     := libpkcs11_touch_notify.dylib
NOTIFIER := pkcs11-touch-notifier

export PKCS11_TOUCH_NOTIFY_MODULE   := $(MODULE)
export PKCS11_TOUCH_NOTIFY_NOTIFIER := $(LIBEXECDIR)/$(NOTIFIER)

CARGO := cargo --quiet
SHIM_MANIFEST := --manifest-path shim/Cargo.toml

# With only the Command Line Tools (no Xcode), SwiftPM doesn't find the Testing framework itself.
CLT_FRAMEWORKS := /Library/Developer/CommandLineTools/Library/Developer/Frameworks
CLT_LIBS       := /Library/Developer/CommandLineTools/Library/Developer/usr/lib
ifneq (,$(findstring CommandLineTools,$(shell xcode-select -p 2>/dev/null)))
SWIFT_TEST_FLAGS := -Xswiftc -F -Xswiftc $(CLT_FRAMEWORKS) -Xlinker -F -Xlinker $(CLT_FRAMEWORKS) \
	-Xlinker -rpath -Xlinker $(CLT_FRAMEWORKS) -Xlinker -rpath -Xlinker $(CLT_LIBS)
endif

.PHONY: build check lint test e2e demo install uninstall clean

build:
	$(CARGO) build --release $(SHIM_MANIFEST)
	swift build --quiet -c release --package-path notifier

check: lint test e2e

lint:
	$(CARGO) fmt $(SHIM_MANIFEST) --check
	$(CARGO) clippy $(SHIM_MANIFEST) --all-targets -- -D warnings
	swift format lint --strict --recursive notifier/Sources notifier/Tests notifier/Package.swift

test:
	$(CARGO) test $(SHIM_MANIFEST)
	swift test --quiet --package-path notifier $(SWIFT_TEST_FLAGS)

e2e:
	tests/e2e.sh

# Shows the panel with a made-up request for five seconds.
demo: build
	notifier/.build/release/$(NOTIFIER) --preview & pid=$$!; sleep 5; kill $$pid

install: build
	install -d $(LIBDIR) $(LIBEXECDIR)
	install -m 0755 shim/target/release/$(SHIM) $(LIBDIR)/$(SHIM)
	install -m 0755 notifier/.build/release/$(NOTIFIER) $(LIBEXECDIR)/$(NOTIFIER)
	@echo "Installed $(LIBDIR)/$(SHIM) wrapping $(MODULE)."

uninstall:
	rm -f $(LIBDIR)/$(SHIM) $(LIBEXECDIR)/$(NOTIFIER)

clean:
	$(CARGO) clean $(SHIM_MANIFEST)
	swift package --package-path notifier clean
