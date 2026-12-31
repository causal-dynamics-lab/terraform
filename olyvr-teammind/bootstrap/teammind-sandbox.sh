#!/usr/bin/env bash
# What Olyvr's sandbox needs on a server without /dev/kvm: Node (a desktop Olyvr brings its own), libatomic, bubblewrap,
# socat, ripgrep, and leave for bubblewrap to make user namespaces, which Ubuntu 24.04's AppArmor refuses. Run as root:
#
#   teammind-sandbox install   sets it up and restarts Olyvr if its settings changed (bootstrap.sh runs this)
#   teammind-sandbox check     runs one command in the sandbox as the olyvr user; exit 1 with the reason if it can't
set -euo pipefail
NODE_VERSION=26.15.1
NODE_SHA256=382e7f8a496c242fcfa2063d23d7904cb5b0629a6cb059e26548f047511e41ae
NODE_HOME=/usr/local/lib/olyvr-node   # root runs it, and on older servers /opt/olyvr is the olyvr user's
SRT=/opt/olyvr/app/workspace/rebuild/resources/srt/node_modules/@anthropic-ai/sandbox-runtime/dist/cli.js
PROFILE=/etc/apparmor.d/olyvr-bwrap
DROPIN=/etc/systemd/system/olyvr.service.d/sandbox.conf
USES_VM="this server has /dev/kvm, so Olyvr runs its sandbox in a VM there, which this tool doesn't set up"
API=http://127.0.0.1:9420/api/sandbox
RESTARTED=

main() {
  [ "$(id -u)" = 0 ] || { echo "teammind-sandbox runs as root" >&2; exit 1; }
  case ${1:-} in
    install) setup ;;
    check) check ;;
    *) echo "usage: teammind-sandbox install|check" >&2; exit 2 ;;
  esac
}

setup() {
  [ -f "$SRT" ] || { echo "this Olyvr has no sandbox for servers: nothing to set up"; return; }
  [ ! -e /dev/kvm ] || { echo "$USES_VM"; return; }
  install_packages
  install_node
  probe >/dev/null 2>&1 || allow_bwrap
  use_node   # even when the check fails: Olyvr then says why
  check
  wake
}

check() {
  local said
  [ -f "$SRT" ] || { echo "this Olyvr has no sandbox for servers" >&2; return 1; }
  [ ! -e /dev/kvm ] || { echo "$USES_VM" >&2; return 1; }
  [ -x "$NODE_HOME/bin/node" ] || { echo "Node isn't installed: sudo teammind-sandbox install" >&2; return 1; }
  said=$(probe 2>&1) || { echo "the sandbox can't run a command: $(printf '%s' "$said" | tail -n 3 | tr '\n' ' ')" >&2; return 1; }
  echo "the sandbox can run commands"
}

install_packages() {
  local missing=() pair
  for pair in bwrap:bubblewrap socat:socat rg:ripgrep python3:python3 xz:xz-utils; do
    command -v "${pair%:*}" >/dev/null || missing+=("${pair#*:}")
  done
  dpkg -s libatomic1 >/dev/null 2>&1 || missing+=(libatomic1)   # Node links to it, and Ubuntu's cloud image lacks it
  [ ${#missing[@]} -gt 0 ] || return 0
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -q
  apt-get install -y -q -o DPkg::Lock::Timeout=300 "${missing[@]}"
}

install_node() {
  local tmp asset=node-v$NODE_VERSION-linux-x64
  [ "$("$NODE_HOME/bin/node" --version 2>/dev/null)" != "v$NODE_VERSION" ] || return 0
  tmp=$(mktemp -d)
  curl -fsSL --connect-timeout 10 --retry 5 --retry-all-errors -o "$tmp/$asset.tar.xz" "https://nodejs.org/dist/v$NODE_VERSION/$asset.tar.xz"
  echo "$NODE_SHA256  $tmp/$asset.tar.xz" | sha256sum -c --quiet
  tar -xJf "$tmp/$asset.tar.xz" -C "$tmp" --no-same-owner
  install -D -m 755 "$tmp/$asset/bin/node" "$NODE_HOME/bin/node"
  install -m 644 "$tmp/$asset/LICENSE" "$NODE_HOME/LICENSE"
  rm -rf "$tmp"
}

# Only when the probe fails, and never over a profile the server already has for bwrap.
allow_bwrap() {
  local theirs
  theirs=$(grep -rlsE '^[[:space:]]*(profile[[:space:]][^#{]*)?/usr/bin/bwrap[^{]*\{' /etc/apparmor.d | grep -vxF "$PROFILE" | head -n1 || true)
  [ -z "$theirs" ] || { echo "$theirs is this server's own AppArmor profile for bwrap: it must allow userns" >&2; return 0; }
  [ -d /sys/kernel/security/apparmor ] || return 0
  cat > "$PROFILE" <<'PROFILE_TEXT'
abi <abi/4.0>,
include <tunables/global>

profile olyvr-bwrap /usr/bin/bwrap flags=(unconfined) {
  userns,
}
PROFILE_TEXT
  apparmor_parser -r "$PROFILE"
}

# The sandbox itself, as Olyvr runs it, so a missing right shows here and not in a chat.
probe() {
  local tmp rc=0
  tmp=$(mktemp -d)
  printf '%s' '{"network":{"allowedDomains":[],"deniedDomains":[]},"filesystem":{"denyRead":[],"allowWrite":[],"denyWrite":[]}}' > "$tmp/srt.json"
  chown -R olyvr:olyvr "$tmp"
  (cd "$tmp" && timeout 30 runuser -u olyvr -- env -i HOME="$tmp" TMPDIR="$tmp" PATH=/usr/local/bin:/usr/bin:/bin \
    "$NODE_HOME/bin/node" "$SRT" --settings "$tmp/srt.json" -- /bin/true) || rc=$?
  rm -rf "$tmp"
  return $rc
}

use_node() {
  local want
  want=$(printf '[Service]\nEnvironment=OLYVR_NODE=%s/bin/node' "$NODE_HOME")
  [ "$(cat "$DROPIN" 2>/dev/null)" != "$want" ] || return 0
  install -d "$(dirname "$DROPIN")"
  printf '%s\n' "$want" > "$DROPIN"
  systemctl daemon-reload
  systemctl is-active -q olyvr || return 0
  systemctl restart olyvr
  RESTARTED=1
}

# Olyvr stops trying a sandbox that failed three times, so one repaired since stays off until it is told to start.
wake() {
  local auth said
  systemctl is-active -q olyvr && [ -r /etc/olyvr/session-token ] || return 0
  auth="Authorization: Bearer $(cat /etc/olyvr/session-token)"
  [ -z "$RESTARTED" ] || settled "$auth" || {
    echo "Olyvr restarted and hasn't said yet if its sandbox runs: once it is up, run sudo teammind-sandbox install again" >&2
    return 1
  }
  case $(state "$auth") in
    failed|crashed)
      said=$(curl -fsS -m 60 -X POST -H "$auth" "$API/start")
      [ "$(jq -r .state <<<"$said")" = running ] \
        || { echo "Olyvr couldn't start its sandbox: $(jq -r '.reason // .state' <<<"$said")" >&2; return 1; } ;;
  esac
}

# A restarted Olyvr answers only after a while, and starts its sandbox after that.
settled() {
  local end=$((SECONDS + 120))
  while [ $SECONDS -lt $end ]; do
    case $(state "$1") in
      ""|off|starting) sleep 2 ;;
      *) return 0 ;;
    esac
  done
  return 1
}

# Empty while Olyvr doesn't answer; "disabled" when its sandbox is switched off.
state() {
  curl -fsS -m 10 -H "$1" "$API" 2>/dev/null | jq -r 'if . == null then "disabled" else .state end' 2>/dev/null || true
}

main "$@"
