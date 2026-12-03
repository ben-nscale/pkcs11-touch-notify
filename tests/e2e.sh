#!/bin/bash
# End-to-end: real OpenSSH signing through the shim, with SoftHSM2 standing in for the YubiKey.
#
# Builds the shim against SoftHSM2, starts an ssh-agent that may load only the shim, loads a
# SoftHSM2 key through it with `ssh-add -s`, signs with `ssh-keygen -Y sign` and verifies the
# signature. That proves ssh-pkcs11-helper loads the shim, signs through it, and that starting
# and killing the notifier leaves the agent protocol intact.
#
# Needs Homebrew's openssh and softhsm.
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
openssh=$(brew --prefix openssh)/bin
module=$(brew --prefix softhsm)/lib/softhsm/libsofthsm2.so
pin=1234

# Resolved, because ssh-agent matches -P against the provider's real path and /var is a symlink.
tmp=$(cd "$(mktemp -d)" && pwd -P)
agent_pid=
cleanup() {
  [ -n "$agent_pid" ] && kill "$agent_pid" 2>/dev/null
  rm -rf "$tmp"
}
trap cleanup EXIT

fail() {
  echo "e2e: FAIL: $*" >&2
  [ -s "$tmp/agent.log" ] && { echo "--- agent log ---" >&2; cat "$tmp/agent.log" >&2; }
  exit 1
}

# Notifier: logs its pid, so we can check none outlive their signature. SoftHSM2 signs in
# milliseconds, so the shim may kill some runs before they get to log; those are dead anyway.
cat > "$tmp/notifier.sh" <<EOF
#!/bin/sh
echo \$\$ >> '$tmp/notifier.pids'
exec sleep 30
EOF
chmod +x "$tmp/notifier.sh"

echo "e2e: building shim against $module"
PKCS11_TOUCH_NOTIFY_MODULE=$module PKCS11_TOUCH_NOTIFY_NOTIFIER=$tmp/notifier.sh \
  cargo build --quiet --release --manifest-path "$repo/shim/Cargo.toml" --target-dir "$repo/shim/target/e2e"
# Copied so the agent's -P pattern names one exact file.
shim=$tmp/libpkcs11_touch_notify.dylib
cp "$repo/shim/target/e2e/release/libpkcs11_touch_notify.dylib" "$shim"

echo "e2e: creating SoftHSM2 token with a P-256 key"
export SOFTHSM2_CONF=$tmp/softhsm2.conf
mkdir "$tmp/tokens"
printf 'directories.tokendir = %s\nobjectstore.backend = file\nlog.level = ERROR\n' "$tmp/tokens" > "$SOFTHSM2_CONF"
softhsm2-util --init-token --free --label e2e --pin "$pin" --so-pin 5678 >/dev/null
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$tmp/key.pem" 2>/dev/null
softhsm2-util --import "$tmp/key.pem" --token e2e --label e2e --id 01 --pin "$pin" >/dev/null

echo "e2e: starting ssh-agent restricted to the shim"
export SSH_AUTH_SOCK=$tmp/agent.sock
"$openssh/ssh-agent" -D -a "$SSH_AUTH_SOCK" -P "$shim" >/dev/null 2>"$tmp/agent.log" &
agent_pid=$!
for _ in $(seq 50); do [ -S "$SSH_AUTH_SOCK" ] && break; sleep 0.1; done
[ -S "$SSH_AUTH_SOCK" ] || fail "ssh-agent did not start"

echo "e2e: loading the key through the shim"
printf '#!/bin/sh\necho %s\n' "$pin" > "$tmp/askpass.sh"
chmod +x "$tmp/askpass.sh"
SSH_ASKPASS=$tmp/askpass.sh SSH_ASKPASS_REQUIRE=force "$openssh/ssh-add" -s "$shim" </dev/null \
  || fail "ssh-add -s"
"$openssh/ssh-add" -L > "$tmp/key.pub" || fail "no keys in agent"
grep -q '^ecdsa-sha2-nistp256 ' "$tmp/key.pub" || fail "unexpected key: $(cat "$tmp/key.pub")"

echo "e2e: signing three times through the agent"
echo "hello" > "$tmp/msg"
for i in 1 2 3; do
  rm -f "$tmp/msg.sig"
  "$openssh/ssh-keygen" -q -Y sign -f "$tmp/key.pub" -n e2e "$tmp/msg" 2>"$tmp/sign.err" \
    || fail "sign $i: $(cat "$tmp/sign.err")"
  "$openssh/ssh-keygen" -Y check-novalidate -n e2e -f "$tmp/key.pub" -s "$tmp/msg.sig" < "$tmp/msg" >/dev/null \
    || fail "signature $i does not verify"
done

if [ -f "$tmp/notifier.pids" ]; then
  while read -r pid; do
    kill -0 "$pid" 2>/dev/null && fail "notifier $pid outlived its signature"
  done < "$tmp/notifier.pids"
fi
if grep -q 'pkcs11-touch-notify' "$tmp/agent.log"; then
  fail "shim reported errors"
fi

echo "e2e: PASS"
