#!/usr/bin/env bash
# Checks that an existing Ubuntu server can take TeamMind (CLOUD=host). Changes nothing. Run as root, with the few
# settings it needs in the environment, before anything of ours is on the server and again at the start of every
# bootstrap run:
#
#   ssh <host> "sudo TLS_MODE=letsencrypt GATE_PORT=8013 HOST_FORCE=0 bash -s" < teammind-preflight.sh   (teammind-host.sh)
#   TLS_MODE=… GATE_PORT=… HOST_FORCE=… /opt/olyvr/bootstrap/teammind-preflight.sh                      (bootstrap.sh)
#
# Exit 0 when the server can take it (with warnings, if any), 1 with every reason when it can't. On a server TeamMind
# already runs on (/var/lib/olyvr/bootstrap exists), its own listeners, user and databases pass, so a rerun works.
# bootstrap.sh makes that folder before it calls this, so it says which it was in TEAMMIND_OURS (0 or 1).
# HOST_FORCE=1 lets a PostgreSQL 16 cluster that holds other databases through; the bootstrap then leaves the
# cluster's settings alone. The other checks have no override.
set -uo pipefail
: "${TLS_MODE:?}" "${GATE_PORT:?}"
HOST_FORCE=${HOST_FORCE:-0}
MARKS=/var/lib/olyvr/bootstrap
BACKEND_PORT=9420
refused=(); warned=()
no() { refused+=("$*"); }
warn() { warned+=("$*"); }
[ "$(id -u)" = 0 ] || { echo "teammind-preflight runs as root" >&2; exit 1; }
ours=0; [ -d "$MARKS" ] && ours=1
ours=${TEAMMIND_OURS:-$ours}

# ---------- the system ----------
# shellcheck disable=SC1091
. /etc/os-release
if [ "${ID:-}" != ubuntu ] || [ "${VERSION_ID:-}" != 24.04 ]; then
  no "Ubuntu 24.04 only; this is ${PRETTY_NAME:-unknown} (postgresql-16 and its pgvector are 24.04's packages)"
fi
[ "$(uname -m)" = x86_64 ] || no "x86_64 only; this is $(uname -m) (Olyvr, uv and rclone are amd64 builds)"
[ "$(cat /proc/1/comm 2>/dev/null)" = systemd ] || no "systemd must be PID 1: it runs olyvr.service and PostgreSQL"
if virt=$(systemd-detect-virt --container 2>/dev/null); then
  no "this is a $virt container, not a VM: TeamMind needs a full VM (KVM, or a dedicated server)"
fi

mem=$(awk '/^MemTotal:/ {print int($2 / 1024)}' /proc/meminfo)
swap=$(awk '/^SwapTotal:/ {print int($2 / 1024)}' /proc/meminfo)
if [ "$mem" -lt 3600 ]; then
  no "$mem MiB of memory: TeamMind needs 4 GB (8 GB recommended)"
elif [ "$mem" -lt 7000 ] && [ "$swap" -lt 1024 ]; then
  warn "$mem MiB of memory and no swap: add 2 GB of swap, or use 8 GB (the memory API's install is the peak)"
fi

# 20 GB the first time (the memory API's environment alone is 2.6 GB, then the database and a week of backup sets);
# on a rerun the data is already there, so only room to work in. The first time, a bundle already copied to
# /opt/olyvr/staged (the bootstrap's own call) counts as free: it is part of what the 20 GB is for.
need=20; [ "$ours" = 0 ] || need=5
staged_on=""; staged_mb=0
if [ "$ours" = 0 ] && [ -d /opt/olyvr/staged ]; then
  staged_on=$(df --output=target /opt/olyvr/staged | tail -n1)
  staged_mb=$(du -s -BM /opt/olyvr/staged | cut -f1 | tr -dc 0-9)
fi
for d in / /var/lib; do
  free=$(df -BM --output=avail "$d" | tail -n1 | tr -dc 0-9)
  [ "$(df --output=target "$d" | tail -n1)" != "$staged_on" ] || free=$((free + staged_mb))
  [ "$free" -ge $((need * 1024)) ] || no "$((free / 1024)) GB free on $d: TeamMind needs $need"
done

# ---------- ports ----------
# Who listens on TCP port $1: "<unit> <command>", the unit from the process's cgroup; empty when nothing does.
listener() {
  local line pid unit
  line=$(ss -Hltnp "sport = :$1" 2>/dev/null | head -n1)
  [ -n "$line" ] || return 0
  pid=$(printf '%s' "$line" | grep -o 'pid=[0-9]*' | head -n1 | cut -d= -f2)
  [ -n "$pid" ] || { echo "? ?"; return 0; }
  unit=$(sed -n 's|^0::.*/\([^/]*\.service\)$|\1|p' "/proc/$pid/cgroup" 2>/dev/null)
  echo "${unit:-?} $(cat "/proc/$pid/comm" 2>/dev/null || echo "pid $pid")"
}
# "python3 (nginx.service)", or the command alone when its unit is unknown.
by() { if [ "${1%% *}" = "?" ]; then echo "${1#* }"; else echo "${1#* } (${1%% *})"; fi; }
# Port $1 is free, or TeamMind's own ($3: the unit that may hold it); $2 says what it is for.
port_free() {
  local who; who=$(listener "$1")
  [ -n "$who" ] || return 0
  [ -n "${3:-}" ] && [ "${who%% *}" = "$3" ] && return 0
  no "port $1 ($2) is in use by $(by "$who"): stop it, or use another server"
}
port_free "$GATE_PORT" "the gate, for readers" olyvr.service
port_free "$BACKEND_PORT" "Olyvr's local API" olyvr.service
if [ "$TLS_MODE" = letsencrypt ]; then
  # certbot holds 80 only while it runs (the first certificate, renewals from cron): wait one out.
  for _ in $(seq 12); do
    case $(listener 80) in *" certbot") sleep 5 ;; *) break ;; esac
  done
  port_free 80 "Let's Encrypt's HTTP challenge"
  # certbot binds 80 again at every renewal (twice a day, from cron), not only now. A web server that is stopped but
  # still enabled takes 80 back at the next reboot, and every renewal fails until the gate's certificate expires.
  for u in apache2 nginx lighttpd caddy httpd openresty; do
    [ "$(systemctl is-enabled "$u.service" 2>/dev/null)" = enabled ] || continue
    no "$u is enabled: it takes port 80 at boot, and letsencrypt renews on 80 twice a day. If nothing needs it: systemctl disable --now $u. If it serves a site: TLS_MODE=provided (a certificate you have) or self_signed"
  done
fi

# ---------- PostgreSQL ----------
# The bootstrap uses the 16/main cluster on 5432, sets listen_addresses = 'localhost' and shared_buffers in it, and
# restarts it: any other cluster, or someone's databases in that one, means a person decides.
clusters=$(pg_lsclusters -h 2>/dev/null || true)
main16=""
while read -r ver name port status _; do
  [ -n "$ver" ] || continue
  if [ "$ver" = 16 ] && [ "$name" = main ]; then main16="$port $status"; continue; fi
  no "PostgreSQL $ver/$name is installed (port $port): TeamMind needs 16/main on 5432 to itself"
done <<< "$clusters"
if [ -n "$main16" ]; then
  if [ "${main16% *}" != 5432 ]; then
    no "PostgreSQL 16/main listens on ${main16% *}, not 5432"
  elif [ "${main16#* }" != online ]; then
    no "PostgreSQL 16/main is ${main16#* }: start it (pg_ctlcluster 16 main start) so its databases can be checked"
  else
    psql_q() { runuser -u postgres -- psql -XAtq -p 5432 -c "$1"; }
    # On a server we set up, our own: a restore's scratch and kept databases, a backup's verify database.
    mine=""
    [ "$ours" = 0 ] || mine=" and datname !~ '^teammind_(before|failed|restore|verify)_[0-9]+\$'"
    others=$(psql_q "select datname from pg_database where datname not in ('postgres', 'template0', 'template1', 'teammind')$mine order by 1" | paste -sd, -)
    if [ "$ours" = 1 ]; then
      kept=$(psql_q "select datname from pg_database where datname ~ '^teammind_(before|failed)_[0-9]+\$' order by 1" | paste -sd, -)
      [ -z "$kept" ] || warn "a restore kept $kept: drop each once you no longer need it (sudo -u postgres psql -c 'DROP DATABASE <name>')"
    fi
    if [ -n "$others" ]; then
      if [ "$HOST_FORCE" = 1 ]; then
        warn "PostgreSQL 16 holds other databases ($others); HOST_FORCE=1: the bootstrap adds teammind and leaves the cluster's settings alone"
      else
        no "PostgreSQL 16 holds other databases ($others): the bootstrap would set listen_addresses = 'localhost' and restart it, cutting off their clients. Use another server, or set HOST_FORCE=1 to share the cluster and leave its settings alone"
      fi
    fi
    # On a server we set up, a first run may have made it and failed before its marker: ours either way.
    if [ "$ours" = 0 ] && [ -n "$(psql_q "select 1 from pg_database where datname = 'teammind'")" ]; then
      if [ "$HOST_FORCE" = 1 ]; then warn "a database named teammind exists that this bootstrap didn't make; HOST_FORCE=1: it will be used"
      else no "a database named teammind exists that this bootstrap didn't make"; fi
    fi
  fi
else
  who=$(listener 5432)
  [ -z "$who" ] || no "port 5432 is in use by $(by "$who"), not by PostgreSQL 16: TeamMind's database needs it"
fi

# ---------- the olyvr user ----------
if id -u olyvr >/dev/null 2>&1 && [ "$ours" = 0 ]; then
  no "a user named olyvr exists that TeamMind didn't make (no $MARKS)"
fi

# ---------- the firewall: reported, never changed ----------
ports="22 $GATE_PORT"; [ "$TLS_MODE" != letsencrypt ] || ports="$ports 80"
echo "the provider's firewall must let in: 22/tcp from you, $GATE_PORT/tcp from readers$([ "$TLS_MODE" != letsencrypt ] || echo ", 80/tcp from anywhere (Let's Encrypt)")"
if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q '^Status: active'; then
  rules=$(ufw status 2>/dev/null)
  for p in $ports; do
    re="^$p(/tcp)?[[:space:]].*ALLOW"; [ "$p" != 22 ] || re="^(22(/tcp)?|OpenSSH)[[:space:]].*ALLOW"
    printf '%s\n' "$rules" | grep -qE "$re" || warn "ufw is active and allows nothing on $p/tcp: sudo ufw allow $p/tcp (narrow it with: from <address>)"
  done
fi

for w in "${warned[@]}"; do echo "warning: $w"; done
if [ ${#refused[@]} -gt 0 ]; then
  echo "This server can't take TeamMind as it is:"
  printf '  - %s\n' "${refused[@]}"
  exit 1
fi
echo "preflight: this server can take TeamMind"
