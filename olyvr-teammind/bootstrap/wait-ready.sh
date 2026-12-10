#!/usr/bin/env bash
# The readiness check Terraform runs after the VM is created: polls over ssh for /var/lib/olyvr/teammind-ready,
# fails with the bootstrap log's tail on /var/lib/olyvr/teammind-failed or when the time is up.
#
#   READY_PRIVATE_KEY_FILE=<key or empty> wait-ready.sh <ip> <user> <timeout seconds> <known_hosts file>
#
# A new VM's host key is pinned into the known_hosts file on first contact (it starts empty). With KEEP_KNOWN_HOSTS=1
# the file already holds the pinned key (teammind-host.sh pins an existing server's first) and only that key is
# accepted. <ip> may be an ssh alias.
#
# With BOOTSTRAP_UNIT=<unit> (teammind-host.sh runs the bootstrap as a transient unit), a unit that has ended with
# neither marker counts as failed at once, rather than after the whole timeout.
set -euo pipefail
ip=$1; user=$2; timeout=$3; known=$4; key=${READY_PRIVATE_KEY_FILE:-}; unit=${BOOTSTRAP_UNIT:-}
[[ -z $unit || $unit =~ ^[A-Za-z0-9_.@-]+$ ]] || { echo "BOOTSTRAP_UNIT $unit isn't a unit name" >&2; exit 1; }
# <ip> local: this is the server (teammind-host.sh with HOST=local); the same commands run here, without ssh.
if [ "$ip" = local ]; then
  run() { bash -c "$1"; }
else
  if [ "${KEEP_KNOWN_HOSTS:-0}" = 1 ]; then
    [ -s "$known" ] || { echo "$known holds no host key: pin it first" >&2; exit 1; }
    strict=yes
  else
    rm -f "$known"; mkdir -p "$(dirname "$known")"; touch "$known"
    strict=accept-new
  fi
  opts=(-o "StrictHostKeyChecking=$strict" -o "UserKnownHostsFile=$known" -o ConnectTimeout=10 -o BatchMode=yes -o LogLevel=ERROR)
  [ -n "$key" ] && opts+=(-i "$key")
  # shellcheck disable=SC2029  # the commands are meant to run on the VM
  run() { ssh "${opts[@]}" "$user@$ip" "$1"; }
fi
end=$((SECONDS + timeout)); ended=0
while :; do
  # The unit's state is read before the markers: the unit writes its marker and then ends, so a unit already gone when
  # it was checked has left its marker by the time the markers are read. (--collect unloads a finished unit: "not
  # active" is all that is left of it.)
  pre="a=0;"; gone=""
  [ -z "$unit" ] || { pre="a=0; systemctl is-active --quiet $unit || a=1;"; gone="elif [ \$a = 1 ]; then echo ENDED;"; }
  out=$(run "$pre if [ -f /var/lib/olyvr/teammind-ready ]; then echo READY; cat /var/lib/olyvr/teammind-ready; elif [ -f /var/lib/olyvr/teammind-failed ]; then echo FAILED; $gone fi" 2>/dev/null || true)
  [[ $out == ENDED* ]] || ended=0
  case $out in
    READY*) echo "${out#READY}"; exit 0 ;;
    FAILED*) echo "bootstrap failed on $ip; the end of /var/log/teammind-bootstrap.log:" >&2
             run 'sudo tail -40 /var/log/teammind-bootstrap.log' >&2 || true; exit 1 ;;
    # Only when two checks in a row say so: while systemd re-executes (needrestart does that after the bootstrap's apt
    # upgrade) systemctl is-active fails for a running unit.
    ENDED*) [ $((ended += 1)) -ge 2 ] || { sleep 15; continue; }
            echo "the bootstrap ($unit) ended on $ip without a ready or failed marker; the end of /var/log/teammind-bootstrap.log:" >&2
            run 'sudo tail -40 /var/log/teammind-bootstrap.log' >&2 || true; exit 1 ;;
  esac
  if [ $SECONDS -ge $end ]; then
    echo "no ready marker on $ip after ${timeout}s; the end of /var/log/teammind-bootstrap.log:" >&2
    run 'sudo tail -40 /var/log/teammind-bootstrap.log' >&2 || true; exit 1
  fi
  sleep 15
done
