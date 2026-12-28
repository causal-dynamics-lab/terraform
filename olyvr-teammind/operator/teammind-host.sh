#!/usr/bin/env bash
# Sets up TeamMind on an Ubuntu 24.04 server that already exists (CLOUD=host): a DigitalOcean droplet, a Hostinger
# VPS, a Hetzner server, a machine in your office. Nothing is created around it: the server, its address, its DNS
# record and its firewall are yours. From one settings file (operator/teammind.conf.host.example), on your laptop:
#
#   operator/teammind-host.sh host/<name>.conf
#
# 1. pins the server's ssh host key (host/.known-hosts/<name>) and checks sudo;
# 2. checks the server can take TeamMind (bootstrap/teammind-preflight.sh over ssh), before anything of ours is on it;
# 3. makes the age keys if missing and checks the model with its key;
# 4. stages the bundle into host/bundles/ (the same reuse rule as teammind-prepare.sh; with HOST=local, on the server
#    from teammind-host.ps1, straight into /opt/olyvr/staged/);
# 5. copies the bundle to /opt/olyvr/staged/ and bootstrap/ to /opt/olyvr/bootstrap/, as root's files;
# 6. writes the secrets to /etc/olyvr/secrets/ (root, 600) from the files the settings name, and bootstrap.env;
# 7. with letsencrypt, checks DOMAIN points at the server;
# 8. runs bootstrap.sh as the transient unit teammind-bootstrap, so a dropped ssh doesn't stop it, follows its log
#    and waits for the ready marker (bootstrap/wait-ready.sh);
# 9. runs teammind-finish.sh: signing key, reader token, checks.
#
# Safe to rerun: change the settings and run it again; the bootstrap redoes only the steps whose inputs changed. A run
# still going on the server (from a dropped connection) is followed, not started again.
set -euo pipefail
# shellcheck source=teammind-conf.sh source-path=SCRIPTDIR
. "$(dirname "$0")/teammind-conf.sh"
[ "$CLOUD" = host ] || die "$CONF is for $CLOUD: use teammind-prepare.sh; this script is for CLOUD=host"

if [ "$ON_SERVER" = 1 ]; then need curl jq dig tar sha256sum   # HOST=local: on the server, from teammind-host.ps1
else need ssh ssh-keygen age-keygen curl jq dig tar sha256sum; fi
need_gh=0; gh_for=""
[[ -n $MEMORY_ARCHIVE || -n ${ARTIFACTS:-} ]] \
  || { need_gh=1; gh_for="to download the Memory API release; without access to xfabric-sec/olyvr, set MEMORY_ARCHIVE"; }
[[ -n $OLYVR_TRACK || -n ${ARTIFACTS:-} ]] \
  || { need_gh=1; gh_for=${gh_for:-"to download Olyvr's OLYVR_RUN; without access to xfabric-sec/olyvr, set OLYVR_TRACK"}; }
[ "$need_gh" = 0 ] || { need gh; gh auth status >/dev/null 2>&1 || die "run: gh auth login ($gh_for)"; }

# ---------- the settings a host has beyond the clouds' ----------
expand() { printf '%s' "${1/#\~/$HOME}"; }
LLM_KEY_FILE=$(expand "${LLM_KEY_FILE:-}"); TLS_PEM_FILE=$(expand "${TLS_PEM_FILE:-}")
BACKUP_REMOTES_FILE=$(expand "${BACKUP_REMOTES_FILE:-}"); GRAFANA_ENV_FILE=$(expand "${GRAFANA_ENV_FILE:-}")
TLS_SECRET=${TLS_SECRET:-teammind-tls}
BACKUP_REMOTE_SECRET=${BACKUP_REMOTE_SECRET:-teammind-backup-remotes}
GRAFANA_SECRET=${GRAFANA_SECRET:-teammind-grafana}
BACKUP_TARGETS=${BACKUP_TARGETS:-}; PULL_SSH_PUBLIC_KEY=${PULL_SSH_PUBLIC_KEY:-}
BACKUP_SCHEDULE=${BACKUP_SCHEDULE:-15 3 * * *}; BACKUP_MAX_AGE_HOURS=${BACKUP_MAX_AGE_HOURS:-26}
BACKUP_PING_URL=${BACKUP_PING_URL:-}
for f in "$LLM_KEY_FILE" "$TLS_PEM_FILE" "$BACKUP_REMOTES_FILE" "$GRAFANA_ENV_FILE"; do
  [ -z "$f" ] || [ -f "$f" ] || die "no file at $f"
done
[ -n "$BACKUP_TARGETS$PULL_SSH_PUBLIC_KEY" ] \
  || die "a host has no bucket of its own: set BACKUP_TARGETS (with BACKUP_REMOTES_FILE) or PULL_SSH_PUBLIC_KEY"

# The same rules as the Terraform variables (variables.tf): bootstrap.env is sourced by a root shell.
safe='^[A-Za-z0-9._:/@+=-]*$'
for v in NAME LLM_BASE_URL LLM_MODEL DOMAIN ACME_EMAIL; do
  [[ ${!v:-} =~ $safe ]] || die "$v: letters, digits and . _ : / @ + = - only"
done
for v in LLM_KEY_SECRET TLS_SECRET BACKUP_REMOTE_SECRET GRAFANA_SECRET; do
  [ "$v" != LLM_KEY_SECRET ] || [ -n "$LLM_KEY_SECRET" ] || continue   # empty: no model, or an endpoint without a key
  [[ ${!v} =~ ^[A-Za-z0-9_-][A-Za-z0-9._-]*$ ]] || die "$v: a file name in /etc/olyvr/secrets (letters, digits, . _ -)"
done
for t in $BACKUP_TARGETS; do
  [[ $t =~ ^[A-Za-z0-9_-]+:[A-Za-z0-9._/@+=-]*$ ]] || die "BACKUP_TARGETS: $t isn't <remote>:<path>"
  [ "${t%%:*}" != cloud ] || die "BACKUP_TARGETS: the remote name cloud is reserved for a cloud's own bucket"
  if [ -z "$BACKUP_REMOTES_FILE" ] || ! grep -qxF "[${t%%:*}]" "$BACKUP_REMOTES_FILE"; then
    die "BACKUP_TARGETS: $t names remote ${t%%:*}, which BACKUP_REMOTES_FILE doesn't define"
  fi
done
[[ $BACKUP_SCHEDULE =~ ^[0-9*/,-]+(\ [0-9*/,-]+){4}$ ]] || die "BACKUP_SCHEDULE is a cron schedule: 5 fields"
[[ $BACKUP_MAX_AGE_HOURS =~ ^[1-9][0-9]*$ ]] || die "BACKUP_MAX_AGE_HOURS is a number of hours"
[[ $BACKUP_PING_URL =~ ^(https://[A-Za-z0-9._:/@+=-]+)?$ ]] || die "BACKUP_PING_URL is an https:// URL"
[ -z "$PULL_SSH_PUBLIC_KEY" ] \
  || [[ $PULL_SSH_PUBLIC_KEY =~ ^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp[0-9]+|sk-ssh-ed25519@openssh.com)\ [A-Za-z0-9+/=]+(\ [^\'\"]*)?$ ]] \
  || die "PULL_SSH_PUBLIC_KEY isn't an ssh public key line"

# ---------- 1. the server ----------
ssh_opts=(-o BatchMode=yes -o ConnectTimeout=15 -o UserKnownHostsFile="$KNOWN" -o LogLevel=ERROR)
[ -z "$SSH_PUBLIC_KEY_FILE" ] || ssh_opts+=(-i "$SSH_PRIVATE_KEY_FILE")
# shellcheck disable=SC2029  # the commands are meant to run on the server
on_host() { ssh "${ssh_opts[@]}" -o StrictHostKeyChecking=yes "$SSH_USER@$HOST" "$@"; }
# HOST=local: this is the server; the same commands run here, as ssh would run them there.
[ "$ON_SERVER" = 0 ] || on_host() { bash -c "$*"; }

say "The server: $SSH_USER@$HOST ($PUBLIC_IP)"
if [ "$ON_SERVER" = 0 ]; then
mkdir -p "$(dirname "$KNOWN")"
# Everything after this, the secrets included, goes to the key pinned here, so it comes from the server's console, not
# from whoever answers on the network first. TRUST_FIRST_CONTACT=1 is for a server you just made on a network you trust.
if [ ! -s "$KNOWN" ]; then
  if [ "$TRUST_FIRST_CONTACT" != 1 ]; then
    cat >&2 <<MSG
no host key for $HOST in $KNOWN. Write it there from the server's console (the provider's web console, not ssh):

  on the server:  cat /etc/ssh/ssh_host_ed25519_key.pub
  here:           echo '$KNOWN_NAME <the line it printed, without the comment>' > $KNOWN

then rerun. For a server you just made yourself, on a network you trust, TRUST_FIRST_CONTACT=1 in $(basename "$CONF")
pins the key that answers first instead.
MSG
    exit 1
  fi
  ssh "${ssh_opts[@]}" -o StrictHostKeyChecking=accept-new "$SSH_USER@$HOST" true || die "can't ssh to $SSH_USER@$HOST"
  echo "TRUST_FIRST_CONTACT=1: pinned the key that answered in $KNOWN:"
  ssh-keygen -lf "$KNOWN" | sed 's/^/  /'
  echo "  compare with the server's own (its console: ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub); stop here if they differ"
fi
on_host true || die "ssh to $SSH_USER@$HOST failed, or refused the host key in $KNOWN: if the server was rebuilt, put its new key there from its console and rerun"
fi
on_host sudo -n true 2>/dev/null || die "$SSH_USER can't sudo without a password on $HOST (give it NOPASSWD, or use a user that has it)"

# A run still going (a dropped connection, or another operator): follow it rather than change what it reads.
state=$(on_host systemctl is-active teammind-bootstrap 2>/dev/null || true)
running=0
case $state in active|activating|deactivating|reloading) running=1 ;; esac

if [ "$running" = 1 ]; then
  say "A bootstrap run is in progress on $HOST: following it (rerun when it ends to apply changed settings)"
else
  # ---------- 2. preflight, before anything of ours is on the server ----------
  say "Can this server take TeamMind? (nothing is copied before this passes)"
  on_host "sudo env TLS_MODE=$TLS_MODE GATE_PORT=$GATE_PORT HOST_FORCE=$HOST_FORCE bash -s" \
    < "$HERE/bootstrap/teammind-preflight.sh" || die "the server can't take TeamMind as it is (above); nothing was changed on it"

  # ---------- 3. keys and the model ----------
  say "Backup encryption keys"
  age_keys
  host_has() { on_host "sudo test -s /etc/olyvr/secrets/$1"; }
  write_key=0; key=""
  if [ -n "$LLM_KEY_FILE" ] && [ -z "$LLM_BASE_URL" ]; then echo "warning: LLM_KEY_FILE ignored: no LLM_BASE_URL" >&2
  elif [ -n "$LLM_KEY_FILE" ] && [ -z "$LLM_KEY_SECRET" ]; then echo "warning: LLM_KEY_FILE ignored: no LLM_KEY_SECRET" >&2; fi
  if [ -z "$LLM_BASE_URL" ]; then
    say "No model at deploy (LLM_BASE_URL is empty): set one up in Olyvr's Settings afterwards"
  elif [ -z "$LLM_KEY_SECRET" ]; then
    say "The model ($LLM_MODEL), at an endpoint without a key"
    check_model ""
  else
    say "The model ($LLM_MODEL) and its key ($LLM_KEY_SECRET)"
    write_key=1
    if [ -n "$LLM_KEY_FILE" ]; then key=$(cat "$LLM_KEY_FILE")
    elif host_has "$LLM_KEY_SECRET"; then key=$(on_host sudo cat "/etc/olyvr/secrets/$LLM_KEY_SECRET"); write_key=0
    else read -rsp "The model endpoint's API key (not echoed; stored on the server as $LLM_KEY_SECRET): " key; echo; fi
    [ -n "$key" ] || die "no model key"
    check_model "$key"
  fi

  # ---------- 4. the bundle ----------
  say "The bundle"
  record=$HERE/host/$NAME.bundle   # what the last staging printed, and from which runs
  if [ -n "${TEAMMIND_LOCAL_BUNDLE:-}" ]; then
    [ "$ON_SERVER" = 1 ] || die "a local installer bundle must be installed on the server itself"
    [[ -d $TEAMMIND_LOCAL_BUNDLE && -z $OLYVR_TRACK && -n ${ARTIFACTS:-} ]] \
      || die "the installer needs a local bundle and a pinned Olyvr build"
    [[ $ARTIFACTS =~ ^/opt/olyvr/staged/installer-[a-f0-9]{64}$ ]] \
      || die "the installer bundle has an invalid staging path"
    local_bundle=$TEAMMIND_LOCAL_BUNDLE
  elif [ -n "${ARTIFACTS:-}" ]; then
    [[ $ARTIFACTS == https://* && -n ${ARTIFACTS_SHA256:-} && -n ${MEMORY_RELEASE:-} ]] \
      || die "ARTIFACTS on a host is an https:// folder, with ARTIFACTS_SHA256 and MEMORY_RELEASE"
    local_bundle=""
    echo "using ARTIFACTS from $CONF"
  else
    # MEMORY_RUN empty: the run staged last time, else the newest; set MEMORY_RUN (or delete the record) to move on.
    if [[ -z ${MEMORY_RUN:-} && -z $MEMORY_ARCHIVE && -f $record ]]; then
      MEMORY_RUN=$(sed -n 's/^# memory_run=\([0-9]*\) .*/\1/p' "$record")
    fi
    if [[ -z ${MEMORY_RUN:-} && -z $MEMORY_ARCHIVE ]]; then
      MEMORY_RUN=$(gh api "repos/xfabric-sec/olyvr/actions/workflows/memory-release.yml/runs?status=success&per_page=20" \
        -q '.workflow_runs[].id' | while read -r id; do
          gh api "repos/xfabric-sec/olyvr/actions/runs/$id/artifacts" -q '.artifacts[]
            | select((.name == "memory-archive-linux-x86_64" or .name == "memory-archives") and (.expired | not)) | .name' \
            | grep -q . && { echo "$id"; break; }
        done || true)
      [ -n "$MEMORY_RUN" ] || die "no Memory API release run with a Linux archive left (they expire after 14 days): set MEMORY_RUN"
      echo "MEMORY_RUN: $MEMORY_RUN, the newest Memory API release run; set MEMORY_RUN to pin another"
    fi
    key_now=$(stage_key "$record")
    val() { sed -n "s/^$1 *= *\"\(.*\)\"$/\1/p" "$record"; }
    # On the server the bundle is in /opt/olyvr/staged, which only root can read. sums is set only once the record is
    # there: val reads it, and set -e would end the script on a first run.
    if [ -f "$record" ] && grep -qxF "# $key_now" "$record" && sums="$(val artifacts)/SHA256SUMS" \
      && if [ "$ON_SERVER" = 1 ]; then sudo -n test -f "$sums"; else [ -f "$sums" ]; fi; then
      echo "already staged ($key_now)"
    else
      [ -n "$OLYVR_TRACK" ] || [ -n "${OLYVR_RUN:-}" ] || die "OLYVR_TRACK=\"\" needs OLYVR_RUN (a Release run id)"
      if [ -n "$MEMORY_ARCHIVE" ]; then
        [ -f "$MEMORY_ARCHIVE" ] || die "MEMORY_ARCHIVE: no file at $MEMORY_ARCHIVE"
        tar -tzf "$MEMORY_ARCHIVE" reasonara-memory/COMPILED >/dev/null 2>&1 \
          || die "MEMORY_ARCHIVE $MEMORY_ARCHIVE isn't a compiled Memory API release (no reasonara-memory/COMPILED)"
        args=(--memory "$MEMORY_ARCHIVE")
      else
        args=(--memory-run "$MEMORY_RUN")
      fi
      [ -n "$OLYVR_TRACK" ] || args+=(--olyvr-run "$OLYVR_RUN")
      if [ "$ON_SERVER" = 1 ]; then
        # On the server (HOST=local): straight into /opt/olyvr/staged, as root's files (umask 022), not into
        # host/bundles and then copied: two more copies on / would count against the bootstrap's preflight, which
        # counts only /opt/olyvr/staged as free.
        # shellcheck disable=SC2016  # $0 and $@ are the inner shell's: the stage script and its arguments
        out=$(sudo sh -c 'umask 022; install -d -m 755 /opt/olyvr /opt/olyvr/staged; exec "$0" "$@"' \
          "$HERE/operator/teammind-stage.sh" "${args[@]}" /opt/olyvr/staged | tee /dev/stderr)
      else
        mkdir -p "$HERE/host/bundles"
        out=$("$HERE/operator/teammind-stage.sh" "${args[@]}" "$HERE/host/bundles" | tee /dev/stderr)
      fi
      { echo "# $key_now"; printf '%s\n' "$out" | grep -E '^(artifacts|artifacts_sha256|memory_release) +='; } > "$record"
    fi
    if [ "$ON_SERVER" = 1 ]; then
      # The archive teammind-host.ps1 copied (into ~/.teammind/<name>/in/) is in the bundle now: not needed until the
      # next release, so it leaves before the bootstrap's preflight counts the space.
      [[ -z $MEMORY_ARCHIVE || $MEMORY_ARCHIVE != "$(dirname "$HERE")"/in/* ]] || rm -f "$MEMORY_ARCHIVE"
    fi
    local_bundle=$(val artifacts); ARTIFACTS_SHA256=$(val artifacts_sha256); MEMORY_RELEASE=$(val memory_release)
    [[ -n $local_bundle && -n $ARTIFACTS_SHA256 && -n $MEMORY_RELEASE ]] || die "can't read $record"
    ARTIFACTS=/opt/olyvr/staged/$(basename "$local_bundle")
    [ "$local_bundle" != "$ARTIFACTS" ] || local_bundle=""   # staged in place on the server: nothing to copy
  fi
  [[ $ARTIFACTS =~ $safe && $MEMORY_RELEASE =~ $safe && $ARTIFACTS_SHA256 =~ ^[0-9a-f]{64}$ ]] || die "the bundle's values look wrong"

  # ---------- 5. copy: root's files on the server, whatever uid they have here ----------
  # Unpacked by root with --no-same-owner under umask 022: owned by root, writable by root only. The bootstrap
  # refuses to run from scripts anyone else could change.
  # copy_dir LOCAL REMOTE: replaces REMOTE with LOCAL's files.
  copy_dir() {
    COPYFILE_DISABLE=1 tar -C "$1" -cf - . | on_host "sudo sh -ec 'umask 022; [ -d /opt/olyvr ] || install -d -m 755 /opt/olyvr
      [ \"\$(dirname $2)\" = /opt/olyvr ] || install -d -m 755 \"\$(dirname $2)\"
      rm -rf $2.new; mkdir $2.new; tar -C $2.new --no-same-owner --no-same-permissions -xf -; rm -rf $2; mv $2.new $2'"
  }
  say "Copying the bootstrap scripts and the bundle (root's files on the server)"
  copy_dir "$HERE/bootstrap" /opt/olyvr/bootstrap
  on_host sudo ln -sfn /opt/olyvr/bootstrap/bootstrap.sh /opt/olyvr/bootstrap.sh
  if [ -n "$local_bundle" ]; then
    if [ "$(on_host "sudo sha256sum $ARTIFACTS/SHA256SUMS 2>/dev/null" | cut -d' ' -f1)" = "$ARTIFACTS_SHA256" ]; then
      echo "the bundle is already on the server ($ARTIFACTS)"
    else
      echo "copying $(du -sh "$local_bundle" | cut -f1) to $ARTIFACTS"
      copy_dir "$local_bundle" "$ARTIFACTS"
    fi
  fi
  # On the server, bundles an earlier version of these scripts staged into host/bundles: the bundle is in
  # /opt/olyvr/staged now, the only place the server keeps one.
  [ "$ON_SERVER" = 0 ] || rm -rf "$HERE/host/bundles"

  # ---------- 6. secrets and bootstrap.env ----------
  say "Secrets (/etc/olyvr/secrets, root only) and bootstrap.env"
  # put_secret NAME: stdin into /etc/olyvr/secrets/NAME, root 600, never on a command line.
  put_secret() {
    on_host "sudo sh -ec 'umask 077; mkdir -p /etc/olyvr/secrets; chmod 700 /etc/olyvr/secrets
      cat > /etc/olyvr/secrets/$1.new; mv /etc/olyvr/secrets/$1.new /etc/olyvr/secrets/$1'"
    echo "wrote $1"
  }
  if [ "$write_key" = 1 ]; then printf '%s' "$key" | put_secret "$LLM_KEY_SECRET"
  elif [ -n "$LLM_KEY_SECRET" ]; then echo "$LLM_KEY_SECRET: kept"; fi
  unset key
  tls_secret=""; remote_secret=""; grafana_secret=""
  if [ "$TLS_MODE" = provided ]; then
    if [ -n "$TLS_PEM_FILE" ]; then put_secret "$TLS_SECRET" < "$TLS_PEM_FILE"
    else host_has "$TLS_SECRET" || die "TLS_MODE provided needs TLS_PEM_FILE: the key and certificate chain in one file"; fi
    tls_secret=$TLS_SECRET
  fi
  if [ -n "$BACKUP_REMOTES_FILE" ]; then put_secret "$BACKUP_REMOTE_SECRET" < "$BACKUP_REMOTES_FILE"; remote_secret=$BACKUP_REMOTE_SECRET
  elif [ -n "$BACKUP_TARGETS" ]; then die "BACKUP_TARGETS needs BACKUP_REMOTES_FILE: the rclone remotes they name"; fi
  if [ -n "$GRAFANA_ENV_FILE" ]; then put_secret "$GRAFANA_SECRET" < "$GRAFANA_ENV_FILE"; grafana_secret=$GRAFANA_SECRET; fi

  # Single-quoted, as cloud-init.yaml.tftpl writes it. The checks above let no quote into a value.
  q() { printf "'%s'" "$1"; }
  {
    echo "# Written by operator/teammind-host.sh from $(basename "$CONF"); edit that file and rerun it instead."
    for kv in "CLOUD=host" "GCP_PROJECT=" "AZURE_VAULT=" "ARTIFACTS=$ARTIFACTS" "ARTIFACTS_SHA256=$ARTIFACTS_SHA256" \
      "OLYVR_TRACK=$OLYVR_TRACK" "MEMORY_RELEASE=$MEMORY_RELEASE" "LLM_BASE_URL=$LLM_BASE_URL" "LLM_MODEL=$LLM_MODEL" \
      "LLM_KEY_SECRET=$LLM_KEY_SECRET" "TLS_MODE=$TLS_MODE" "DOMAIN=${DOMAIN:-}" "ACME_EMAIL=${ACME_EMAIL:-}" \
      "TLS_SECRET=$tls_secret" "GATE_PORT=$GATE_PORT" "BACKUP_BUCKET=" "PUBLIC_IP=$PUBLIC_IP" \
      "BACKUP_TARGETS=$BACKUP_TARGETS" "BACKUP_REMOTE_SECRET=$remote_secret" \
      "BACKUP_AGE_RECIPIENTS=$AGE_RECIPIENT $BREAKGLASS_RECIPIENT" "BACKUP_SCHEDULE=$BACKUP_SCHEDULE" \
      "BACKUP_MAX_AGE_HOURS=$BACKUP_MAX_AGE_HOURS" "BACKUP_PING_URL=$BACKUP_PING_URL" \
      "PULL_SSH_PUBLIC_KEY=$PULL_SSH_PUBLIC_KEY" "NAME=$NAME" "GRAFANA_SECRET=$grafana_secret" "HOST_FORCE=$HOST_FORCE"; do
      echo "${kv%%=*}=$(q "${kv#*=}")"
    done
  } | on_host "sudo sh -ec 'umask 077; mkdir -p /etc/olyvr; cat > /etc/olyvr/bootstrap.env.new; mv /etc/olyvr/bootstrap.env.new /etc/olyvr/bootstrap.env'"
  echo "wrote /etc/olyvr/bootstrap.env"

  # ---------- 7. DNS ----------
  if [ "$TLS_MODE" = letsencrypt ]; then
    say "DNS: $DOMAIN"
    # Every A record, not one: Let's Encrypt may ask any of them, and a leftover one fails the certificate.
    # (|| true: grep finds nothing when there is no record, and pipefail would end the script without a word.)
    got=$({ dig +short @1.1.1.1 A "$DOMAIN" | grep -E '^[0-9.]+$' || true; } | sort -u | paste -sd' ' -)
    [ "$got" = "$PUBLIC_IP" ] \
      || die "$DOMAIN points at ${got:-nothing}: it needs exactly one A record,  $DOMAIN  A  $PUBLIC_IP  (Let's Encrypt checks it); rerun once it does"
    # Let's Encrypt tries IPv6 first: an AAAA record must be this server's own, or the challenge goes elsewhere.
    v6=$({ dig +short @1.1.1.1 AAAA "$DOMAIN" | grep : || true; } | sort -u | paste -sd' ' -)
    if [ -n "$v6" ]; then
      mine=$(on_host "ip -6 -o addr show scope global" | awk '{print $4}' | cut -d/ -f1)
      for a in $v6; do
        printf '%s\n' "$mine" | grep -qxF "$a" \
          || die "$DOMAIN has an AAAA record ($a) that isn't this server's: Let's Encrypt would try it first. Remove it, or point it here and open 80 on IPv6"
      done
      echo "$DOMAIN also has AAAA $v6, this server's: port 80 must be open on IPv6 too"
    fi
    echo "$DOMAIN points at $PUBLIC_IP"
  fi
fi

# ---------- 8. the bootstrap, as its own unit ----------
say "The bootstrap (the first run takes a while: the memory API's install)"
# Follow the log from now on; started first so no line is missed.
if [ "$ON_SERVER" = 1 ]; then sudo tail -n0 -F /var/log/teammind-bootstrap.log 2>/dev/null </dev/null &
else ssh "${ssh_opts[@]}" -n -o StrictHostKeyChecking=yes "$SSH_USER@$HOST" sudo tail -n0 -F /var/log/teammind-bootstrap.log 2>/dev/null & fi
tail_pid=$!
trap 'kill "$tail_pid" 2>/dev/null || true' EXIT
if [ "$running" = 0 ]; then
  # A run that failed leaves its unit loaded under the name; --collect unloads this one when it ends, failed or not.
  on_host "sudo systemctl reset-failed teammind-bootstrap 2>/dev/null || true
    sudo rm -f /var/lib/olyvr/teammind-ready /var/lib/olyvr/teammind-failed
    sudo systemd-run --quiet --collect --unit=teammind-bootstrap --description='TeamMind bootstrap' /opt/olyvr/bootstrap/bootstrap.sh"
fi
READY_PRIVATE_KEY_FILE=${SSH_PUBLIC_KEY_FILE:+$SSH_PRIVATE_KEY_FILE} KEEP_KNOWN_HOSTS=1 BOOTSTRAP_UNIT=teammind-bootstrap \
  "$HERE/bootstrap/wait-ready.sh" "$HOST" "$SSH_USER" "${READY_TIMEOUT:-3600}" "$KNOWN"
kill "$tail_pid" 2>/dev/null || true

# Older bundles, once the server is ready on the one bootstrap.env names: each holds an AppImage and a memory archive,
# and a small server would fill up. A rollback restages from host/bundles/ on this machine (from Windows, from the
# older archive: teammind-host.ps1 keeps no bundle on the server but the current one).
current=$(on_host "sudo sh -c '. /etc/olyvr/bootstrap.env; echo \$ARTIFACTS'")
case $current in
  /opt/olyvr/staged/?*)
    old=$(on_host "sudo find /opt/olyvr/staged -mindepth 1 -maxdepth 1 ! -name '$(basename "$current")' -printf '%f '")
    [ -z "$old" ] || { on_host "sudo find /opt/olyvr/staged -mindepth 1 -maxdepth 1 ! -name '$(basename "$current")' -exec rm -rf {} +"
                       echo "removed older bundles from the server: $old"; } ;;
esac

# ---------- 9. finish ----------
exec "$HERE/operator/teammind-finish.sh" "$CONF"
