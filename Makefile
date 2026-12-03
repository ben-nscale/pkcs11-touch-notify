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

.PHONY: build check lint test e2e demo install uninstall clean

build:
	$(CARGO) build --release $(SHIM_MANIFEST)
	swift build --quiet -c release --package-path notifier

check: lint test e2e

lint:
	$(CARGO) fmt $(SHIM_MANIFEST) --check
	$(CARGO) clippy $(SHIM_MANIFEST) --all-targets -- -D warnings
	swift format lint --strict --recursive notifier/Sources notifier/Package.swift

test:
	$(CARGO) test $(SHIM_MANIFEST)

e2e:
	tests/e2e.sh

# Shows the prompt for three seconds.
demo: build
	notifier/.build/release/$(NOTIFIER) & pid=$$!; sleep 3; kill $$pid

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
