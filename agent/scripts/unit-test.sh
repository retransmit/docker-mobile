#!/usr/bin/env bash
# Tests the systemd unit in agent/deploy on this machine, with a binary of
# the agent: installs both, enables and starts the service, asks it a few
# things, looks at what the service is allowed to do, and removes everything
# again.
#
# It changes the system. It is meant for a machine that is thrown away
# afterwards, such as a CI runner, and it refuses to run where an agent is
# installed already.
#
# Usage, as root:   agent/scripts/unit-test.sh BINARY
#
# Environment:
#   UNIT_DIR  where the unit goes (default /etc/systemd/system)
#   PORT      port on 127.0.0.1 the agent listens on (default 18463)
#
# Needs systemd 250 or later with its systemd-analyze and journalctl,
# nsenter, curl and openssl. With a Docker daemon on /var/run/docker.sock it also asks the
# daemon through the agent.
set -euo pipefail

BINARY="${1:?usage: unit-test.sh BINARY}"
NAME=docker-mobile-agent
SRC="$(cd "$(dirname "$0")/../deploy" && pwd)/$NAME.service"
UNIT_DIR="${UNIT_DIR:-/etc/systemd/system}"
PORT="${PORT:-18463}"
BIN="/usr/local/bin/$NAME"
UNIT="$UNIT_DIR/$NAME.service"
DROPIN="$UNIT_DIR/$NAME.service.d"
STATE="/var/lib/$NAME"
# Where the test keeps the shared token: a place the service can see, which
# a folder under /tmp is not.
SECRET="/run/$NAME-test"
FAILED=0

[ "$(id -u)" = "0" ] || { echo "run this as root"; exit 2; }
[ -d /run/systemd/system ] || { echo "systemd does not run on this machine"; exit 2; }
# A tool that is not there would let a check pass that looks for what the
# tool did not say.
for tool in systemctl systemd-analyze journalctl nsenter curl openssl; do
  command -v "$tool" >/dev/null 2>&1 || { echo "$tool is not on this machine"; exit 2; }
done
for f in "$BIN" "$UNIT" "$DROPIN" "$STATE" "$SECRET"; do
  if [ -e "$f" ]; then
    echo "$f exists: an agent is installed here, and this test would replace and remove it"
    exit 2
  fi
done

cleanup() {
  systemctl stop "$NAME" >/dev/null 2>&1 || true
  systemctl disable --runtime "$NAME" >/dev/null 2>&1 || true
  systemctl reset-failed "$NAME" >/dev/null 2>&1 || true
  systemctl clean --what=state "$NAME" >/dev/null 2>&1 || rm -rf "$STATE"
  rm -f "$UNIT" "$DROPIN/test.conf" "$BIN"
  rmdir "$DROPIN" 2>/dev/null || true
  rm -rf "$SECRET"
  systemctl daemon-reload >/dev/null 2>&1 || true
}
trap cleanup EXIT

ok()   { echo "ok    $1"; }
fail() { echo "FAIL  $1"; FAILED=$((FAILED + 1)); }
check() {
  local what="$1"; shift
  if "$@" >/dev/null 2>&1; then ok "$what"; else fail "$what"; fi
}
has() {
  if grep -qF -- "$3" <<<"$2"; then ok "$1"; else fail "$1 (missing: $3)"; fi
}
lacks() {
  if grep -qF -- "$3" <<<"$2"; then fail "$1 (found: $3)"; else ok "$1"; fi
}
# keeps DESCRIPTION TEXT SECRET: the text must not contain the secret. What
# was found is not printed: it is the secret.
keeps() {
  if grep -qF -- "$3" <<<"$2"; then fail "$1"; else ok "$1"; fi
}
# The commands of the agent, told nothing, not even by the environment of
# whoever runs this test: they find the service through its state folder,
# and the health check asks it there where it listens.
agent() { env -i "$BIN" "$@"; }
# answers: waits until the agent answers its health check.
answers() {
  for _ in $(seq 1 30); do
    if agent healthcheck >/dev/null 2>&1; then return 0; fi
    sleep 1
  done
  return 1
}

# The shared token is handed over the way the guide says: as a file that
# belongs to root alone, named in a drop-in.
token="$(openssl rand -hex 24)"
install -d -m 0700 "$SECRET"
( umask 077; printf '%s\n' "$token" > "$SECRET/token" )
install -m 0755 "$BINARY" "$BIN"
install -m 0644 "$SRC" "$UNIT"
mkdir -p "$DROPIN"
cat > "$DROPIN/test.conf" <<EOF
[Service]
Environment=AGENT_LISTEN=127.0.0.1:$PORT
Environment=AGENT_TOKEN_FILE=$SECRET/token
EOF
systemctl daemon-reload

echo "== the unit"
# The status of the tool counts for this unit alone, not for what systemd
# finds in the other units of the machine that this one names.
if verify="$(systemd-analyze verify --recursive-errors=no "$UNIT" 2>&1)"; then
  lacks "systemd finds nothing wrong with it" "$verify" "$NAME.service"
else
  fail "systemd finds nothing wrong with it"
  echo "      ${verify//$'\n'/$'\n'      }"
fi
# What the journal holds of this run and of no earlier one is asked for by
# the time the service is started.
since="$(date +%s)"
# Enabled and started in one, as the unit says to install it, but for this
# boot only, so that nothing of the test is there after a restart of the
# machine. A unit that is enabled also stays known to systemd once it has
# stopped, with the way its process ended, which the last check reads.
if ! enabled="$(systemctl enable --runtime --now "$NAME" 2>&1)"; then
  echo "      systemctl says: ${enabled//$'\n'/$'\n'      }"
fi
check "the service starts and answers" answers
check "it is active" test "$(systemctl is-active "$NAME" 2>/dev/null || true)" = "active"
check "and enabled" test "$(systemctl is-enabled "$NAME" 2>/dev/null || true)" = "enabled-runtime"
check "its state folder is root's alone" test "$(stat -c '%a %U' "$STATE" 2>/dev/null || true)" = "700 root"
has "no phone is paired at first" "$(agent devices 2>&1 || true)" 'No phone is paired'
shown="$(agent fingerprint 2>&1 || true)"
has "the fingerprint command answers" "$shown" 'SHA256:'
check "without a token the answer is 401" \
  test "$(curl -sk --max-time 10 -o /dev/null -w '%{http_code}' "https://127.0.0.1:$PORT/version")" = "401"
if [ -S /var/run/docker.sock ] && curl -s --max-time 5 --unix-socket /var/run/docker.sock http://localhost/_ping >/dev/null 2>&1; then
  has "the daemon answers through the agent, so the socket is in reach" \
    "$(curl -sk --max-time 10 -H "Authorization: Bearer $token" "https://127.0.0.1:$PORT/version")" '"ApiVersion"'
else
  echo "skip  no Docker daemon on /var/run/docker.sock: the way to the daemon is not tested"
  check "the shared token is accepted" \
    test "$(curl -sk --max-time 10 -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $token" "https://127.0.0.1:$PORT/agent/v1/whoami")" = "200"
fi
journalctl --sync >/dev/null 2>&1 || true
journal="$(journalctl -u "$NAME" --since "@$since" --no-pager 2>&1 || true)"
has "the journal has the agent's start" "$journal" 'docker-mobile-agent started'
keeps "the token is not in the journal" "$journal" "$token"

echo "== what the service is allowed"
pid="$(systemctl show "$NAME" -p MainPID --value 2>/dev/null || true)"
status="$(cat "/proc/$pid/status" 2>/dev/null || true)"
has "it runs as root" "$status" $'Uid:\t0\t0\t0\t0'
has "with none of root's capabilities" "$status" $'CapEff:\t0000000000000000'
has "and none it could take" "$status" $'CapBnd:\t0000000000000000'
has "it cannot gain privileges" "$status" $'NoNewPrivs:\t1'
# A filter is on the process, and it is the one the unit asks for: a list
# of the calls a service may make, which has reading on it and mounting not.
# Other lines of the unit put a filter on the process too, so the first of
# the two alone would not say that.
filter=" $(systemctl show "$NAME" -p SystemCallFilter --value 2>/dev/null || true) "
if grep -qF $'Seccomp:\t2' <<<"$status" && [[ "$filter" == *" read "* ]] && [[ "$filter" != *" mount "* ]]; then
  ok "its system calls are filtered"
else
  fail "its system calls are filtered"
fi
# The other lines that close something, as systemd took them up. Nothing
# above would notice if one of them went missing from the unit.
wanted="LockPersonality=yes
MemoryDenyWriteExecute=yes
PrivateDevices=yes
PrivateTmp=yes
ProtectClock=yes
ProtectControlGroups=yes
ProtectHome=yes
ProtectHostname=yes
ProtectKernelLogs=yes
ProtectKernelModules=yes
ProtectKernelTunables=yes
RestrictNamespaces=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
UMask=0077"
missing=""
while IFS='=' read -r property value; do
  has_now="$(systemctl show "$NAME" -p "$property" --value 2>/dev/null || true)"
  if [ "$has_now" != "$value" ]; then missing="$missing $property=$has_now"; fi
done <<<"$wanted"
if [ -z "$missing" ]; then ok "and every other line that closes something holds"; else fail "and every other line that closes something holds (not as it should be:$missing)"; fi
theirs="$(readlink "/proc/$pid/ns/mnt" 2>/dev/null || true)"
if [ -n "$theirs" ] && [ "$theirs" != "$(readlink /proc/1/ns/mnt)" ]; then ok "it has a view of the file system of its own"; else fail "it has a view of the file system of its own"; fi
# In that view the system is read-only, /etc and also /var around the state
# folder: not even root, coming in from outside with every privilege, can
# make a file there. That it is the file system that says no, and not the
# way in, is in what touch says.
if [ -z "$theirs" ]; then
  fail "the system is read-only for it (no process to look at)"
else
  closed=yes
  for probe in "/etc/$NAME-test-probe" "/var/$NAME-test-probe"; do
    if tried="$(LC_ALL=C nsenter -t "$pid" -m touch "$probe" 2>&1)"; then
      closed="a file could be made: $probe"
      rm -f "$probe"
    elif ! grep -qF 'Read-only file system' <<<"$tried"; then
      closed="$tried"
    fi
  done
  if [ "$closed" = yes ]; then ok "the system is read-only for it"; else fail "the system is read-only for it ($closed)"; fi
fi

echo "== across a restart"
systemctl restart "$NAME" || true
check "it answers again after a restart" answers
# The same key, and a key at all: two failures that read alike are not it.
again="$(agent fingerprint 2>&1 || true)"
if [[ "$shown" == SHA256:* ]] && [ "$again" = "$shown" ]; then ok "with the same key"; else fail "with the same key (first: $shown, then: $again)"; fi
systemctl stop "$NAME" || true
# How the agent's process ended, as systemd has it: code 1 is "exited", so
# it ended by itself, with status 0, and was not ended by the signal.
ended="$(systemctl show "$NAME" -p ExecMainCode --value 2>/dev/null || true)/$(systemctl show "$NAME" -p ExecMainStatus --value 2>/dev/null || true)/$(systemctl show "$NAME" -p Result --value 2>/dev/null || true)"
if [ "$ended" = "1/0/success" ]; then ok "it stops cleanly"; else fail "it stops cleanly (code/status/result: $ended)"; fi

echo
echo "exposure of the service as systemd rates it, 0 to 10, lower is better: $(systemd-analyze security "$NAME" 2>/dev/null | sed -n 's/.*Overall exposure level[^:]*: *\([0-9.]*\).*/\1/p')"
if [ "$FAILED" -gt 0 ]; then
  echo "$FAILED check(s) failed. The journal of this run:"
  # Without the lines that hold the token, should that be what failed.
  journalctl -u "$NAME" --since "@$since" --no-pager -n 40 2>&1 | grep -vF -- "$token" || true
  exit 1
fi
echo "all checks passed"
