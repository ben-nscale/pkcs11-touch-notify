# pkcs11-touch-notify

Shows a "Touch your security key" panel on macOS while a PKCS#11 signature is waiting for you to
touch the key, and hides it the moment you do.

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
  makes. Everything else
  goes straight through. A wrapper starts the notifier, calls the real function (which blocks until
  the key is touched), then kills the notifier.
- **`notifier/`** (Swift): a small AppKit program that shows a floating, non-activating panel with
  a pulsing border in the bottom-right corner of every display. It waits 250 ms before showing
  anything, so signatures that need no touch don't flash a panel, and it exits by itself if its
  parent dies or after 60 seconds.

Signing never depends on the notifier: if it can't start, the shim logs to stderr (the agent's log)
and signs anyway.

## What the panel shows

Under the headline, the panel says what is being signed and who asked, for example:

```
Touch your security key
Sign commit “fix: typo” in homedir
Claude Code (homedir) in Ghostty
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

A last line counts down to the key's timeout ("Times out in 12 s").

## Not touching, and cancelling

- **Don't touch:** the YubiKey gives up after 15 seconds (its firmware decides; measured 14.6 s).
  The signature fails, the requester gets "agent refused operation" (git: "failed to sign the
  data"), and the panel closes. Nothing else changes; the next request works as normal.
- **Ctrl-C the requester:** the notifier notices the client exit, turns the panel grey with
  "Request cancelled" and "Key stops blinking in N s", and fades it out after 2 seconds. The key
  itself keeps waiting until its timeout, and until then ssh-agent holds other requests.
- **Unplug the key:** cancels at once, but the agent then needs `ssh-add -e` and `ssh-add -s`
  (and the PIN) again.

There is no clean way to abort the wait itself: PKCS#11's `C_CancelFunction` is a legacy no-op,
and killing ssh-pkcs11-helper drops the key from the agent.

Each request is also logged as one line to the agent's stderr (for the LaunchAgent setup,
`/tmp/ssh-agent-piv.log`), including the Claude Code session id when there is one. If the requester
can't be worked out, the panel shows only the headline.

## Install

Needs Rust (rustup recommended) and Xcode's command line tools.

```bash
make install
```

This installs `~/.local/lib/libpkcs11_touch_notify.dylib` and
`~/.local/libexec/pkcs11-touch-notifier`. Override with `PREFIX=…`; wrap a different module with
`MODULE=…`. Both paths are compiled into the shim, so changing them needs `make install` again.

Then point the agent at the shim instead of `libykcs11`:

1. Add the shim to the agent's `-P` allowlist, naming the exact file, e.g.
   `-P '/Users/you/.local/lib/libpkcs11_touch_notify.dylib'`, and restart the agent.
2. Load the key through the shim: `ssh-add -s ~/.local/lib/libpkcs11_touch_notify.dylib`.

Try the panel on its own with `make demo`.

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

## Development

```bash
make lint   # rustfmt, clippy -D warnings, swift-format
make test   # Rust tests against a fake PKCS#11 module; Swift tests for TouchContext
make e2e    # real OpenSSH + SoftHSM2 through the shim (brew install openssh softhsm)
```

`cargo deny check` (run in CI) checks dependencies for advisories, licences and duplicates.

## Limitations

- Only signatures through this module get a panel. FIDO2/WebAuthn touches don't go through PKCS#11.
- If several clients are connected to the agent at once, the panel can't tell which one is waiting:
  it describes the first and adds "(+N other)".
- The notifier inherits any other file descriptors ssh-pkcs11-helper left open without
  close-on-exec, for as long as it runs.
