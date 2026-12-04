# pkcs11-touch-notify

[![CI](https://github.com/ben-nscale/pkcs11-touch-notify/actions/workflows/ci.yml/badge.svg)](https://github.com/ben-nscale/pkcs11-touch-notify/actions/workflows/ci.yml)

A panel on macOS that tells you when your security key is waiting for a touch, what the touch is
for, and who asked. It closes the moment you touch the key.

<img src="docs/panel.png" width="477" alt="The panel: &quot;Touch your security key&quot;, the commit being signed, who asked, and a countdown">


A YubiKey with a "touch always" policy blinks quietly while `git commit`, `git push` or `ssh` waits
for it. Miss the blink and the command seems to hang, then fails 15 seconds later. This project
makes the wait visible, and shows enough about the request to notice one you didn't expect.

It is a PKCS#11 module that sits between `ssh-agent` and the real module (for a YubiKey PIV key,
`libykcs11`). It needs no admin rights and does not read the system log.

## How it works

```
ssh-agent ── ssh-pkcs11-helper ── libpkcs11_touch_notify.dylib ── libykcs11.dylib ── YubiKey
                                         │
                                         └─ starts / kills pkcs11-touch-notifier (the panel)
```

- **`shim/`** (Rust): the module `ssh-agent` loads. Its `C_GetFunctionList` loads the real module,
  copies its function list and swaps in a wrapper for `C_Sign`, the only signing call OpenSSH
  makes. Everything else goes straight through. The wrapper starts the notifier, calls the real
  `C_Sign` (which blocks until the key is touched), then kills the notifier.
- **`notifier/`** (Swift): a small AppKit program that shows a floating, non-activating panel with
  a pulsing border in the bottom-right corner of every display. It waits 250 ms before showing
  anything, so signatures that need no touch don't flash a panel, and it exits by itself if its
  parent dies or after 60 seconds.

Signing never depends on the notifier: if it can't start, the shim logs to stderr (the agent's log)
and signs anyway.

## What the panel shows

```
Touch your security key
Sign commit “fix: typo” in dotfiles
Claude Code (dotfiles) in Ghostty
Times out in 12 s
```

The notifier works this out itself (`notifier/Sources/TouchContext`), so the shim stays minimal:

- **Who:** its parent is ssh-pkcs11-helper, whose parent is ssh-agent. The agent's other unix-socket
  peers are its clients, found by matching socket addresses through libproc, as `lsof -U` does.
  The client's ancestors give the app (Ghostty, VS Code, Claude) and, if there is one, the Claude
  Code session and its project.
- **What:** the client's arguments. git signs with `ssh-keygen -Y sign -n git <buffer file>`, and
  that file holds the commit or tag, so the panel shows its subject. git push and fetch run
  `ssh … git-receive-pack '<repo>'` or `git-upload-pack`; a plain `ssh` shows the host.
- **Unexpected requesters:** a client that isn't ssh, ssh-keygen, ssh-add or git turns the panel
  red with "Unexpected touch request". Look before you touch.
- **Countdown:** how long until the key gives up.
- **Sound:** a soft "Tink" when the panel appears, or "Basso" for an unexpected requester, once
  per request whatever the number of displays.

Each request is also logged as one line to the agent's stderr, including the Claude Code session id
when there is one. If the requester can't be worked out, the panel shows only the headline.

## Not touching, and cancelling

- **Don't touch:** a YubiKey gives up after 15 seconds (its firmware decides). The signature fails,
  the requester gets "agent refused operation" (git: "failed to sign the data"), and the panel
  closes. Nothing else changes; the next request works as normal.
- **Ctrl-C the requester:** the notifier notices the client exit, turns the panel grey with
  "Request cancelled" and "Key stops blinking in N s", and fades it out after 2 seconds. The key
  itself keeps waiting until its timeout, and until then ssh-agent holds other requests.
- **Unplug the key:** cancels at once, but the agent then needs `ssh-add -e` and `ssh-add -s`
  (and the PIN) again.

There is no clean way to abort the wait itself: PKCS#11's `C_CancelFunction` is a legacy no-op,
and killing ssh-pkcs11-helper drops the key from the agent.

## Requirements

- macOS 14 or later.
- Homebrew's `openssh`. Apple's `ssh-agent` only loads PKCS#11 modules from system locations.
- A PKCS#11 module for your key, e.g. `libykcs11` from Homebrew's `yubico-piv-tool` for a YubiKey
  PIV key, ideally with a "touch always" policy.
- To build: Rust (rustup recommended) and Xcode or its Command Line Tools.

## Install

```bash
make install
```

This installs `~/.local/lib/libpkcs11_touch_notify.dylib` and
`~/.local/libexec/pkcs11-touch-notifier`. Override the prefix with `PREFIX=…`. The shim wraps
`/opt/homebrew/lib/libykcs11.dylib` by default; wrap another module (or Intel Homebrew's
`/usr/local/lib/libykcs11.dylib`) with `MODULE=…`. Both paths are compiled into the shim, so
changing them needs `make install` again.

Then run an `ssh-agent` that is allowed to load the shim, and load your key through it. ssh-agent
matches `-P` against the module's real path, so name the exact file:

```bash
ssh-agent -a ~/.ssh/agent.sock -P "$HOME/.local/lib/libpkcs11_touch_notify.dylib"
SSH_AUTH_SOCK=~/.ssh/agent.sock ssh-add -s ~/.local/lib/libpkcs11_touch_notify.dylib
```

To keep the agent running across logins, start it from a LaunchAgent with
`/opt/homebrew/bin/ssh-agent -D -a <socket> -P <shim path>` and point `SSH_AUTH_SOCK` at the
socket (with `launchctl setenv` for GUI apps). The agent's stderr is where the request log goes.

Try the panel on its own with `make demo`.

## Updating and uninstalling

- After `git pull`, run `make install`. Notifier changes apply to the next touch. Shim changes apply
  once the agent loads it again: `ssh-add -e` the shim, then `ssh-add -s` it (PIN again).
- To uninstall: `ssh-add -e` the shim and `ssh-add -s` the real module instead, remove the shim from
  the agent's `-P`, then `make uninstall`.

## Security notes

- The real module's path and the notifier's path are fixed at build time. Taking either from the
  environment or a file would let anything that can reach the agent socket run code in the agent,
  which is what `-P` exists to prevent (CVE-2023-38408).
- The notifier gets `/dev/null` for stdin and stdout, which are ssh-pkcs11-helper's channel to
  ssh-agent. The tests check this.
- The shim catches panics so none crosses into C, and never unloads the real module, since the
  function list it hands out points into it.
- The notifier reads other processes of the same user: arguments, environment and working
  directory. The only file it reads is git's signing buffer, and only one whose name starts with
  `.git_signing_buffer_tmp`.

Please report security issues privately through
[GitHub's security advisories](https://github.com/ben-nscale/pkcs11-touch-notify/security/advisories/new),
not in a public issue.

## Development

```bash
make lint   # rustfmt, clippy -D warnings, swift-format
make test   # Rust tests against a fake PKCS#11 module; Swift tests for TouchContext
make e2e    # real OpenSSH + SoftHSM2 through the shim (brew install openssh softhsm)
make demo   # show the panel with a made-up request
```

CI runs all of these on macOS, plus `cargo deny check` for dependency advisories, licences and
duplicates.

## Limitations

- Only signatures through this module get a panel. FIDO2/WebAuthn touches don't go through PKCS#11.
- If several clients are connected to the agent at once, the panel can't tell which one is waiting:
  it describes the first and adds "(+N other)".
- The notifier inherits any other file descriptors ssh-pkcs11-helper left open without
  close-on-exec, for as long as it runs.

## Licence

Licensed under either of [Apache License 2.0](LICENSE-APACHE) or [MIT](LICENSE-MIT), at your
option. Unless you say otherwise, any contribution you submit is licensed the same way.

YubiKey is a trademark of Yubico. This project is not affiliated with or endorsed by Yubico.
