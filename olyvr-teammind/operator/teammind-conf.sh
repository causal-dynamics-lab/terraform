# Sourced by teammind-prepare.sh, teammind-host.sh and teammind-finish.sh: reads a server's .conf
# (teammind.conf.example, or teammind.conf.host.example for an existing server) and fills in the defaults. Sets ROOT
# (the server root), BACKUPS_ROOT and the TF_DATA_DIR of each; for CLOUD=host, HOST, SSH_USER, PUBLIC_IP and KNOWN.
# shellcheck shell=bash disable=SC2034  # the variables are for the scripts that source this

die() { echo "error: $*" >&2; exit 1; }
say() { printf '\n==> %s\n' "$*"; }
need() { for c in "$@"; do command -v "$c" >/dev/null || die "$c is not installed"; done; }

[[ $# -eq 1 && -f ${1:-} ]] || die "usage: $0 <cloud>/<name>.conf (see operator/teammind.conf.example)"
CONF=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)   # olyvr-teammind/
# shellcheck disable=SC1090
. "$CONF"

case ${CLOUD:-} in gcp|aws|azure|host) ;; *) die "CLOUD is gcp, aws, azure, or host (an existing server)" ;; esac
[ -n "${NAME:-}" ] || die "NAME is required"
[[ $NAME =~ ^[a-z][a-z0-9-]{0,40}$ ]] || die "NAME: lowercase letters, digits and -, starting with a letter"
[ "$CLOUD" != gcp ] || [ -n "${PROJECT:-}" ] || die "PROJECT is required on gcp"

case $CLOUD in gcp) REGION=${REGION:-us-east1} ;; aws) REGION=${REGION:-us-east-1} ;; azure) REGION=${REGION:-eastus2} ;;
  host) REGION="" ;; esac
ZONE=${ZONE:-$REGION-b}
if [ "$CLOUD" = azure ]; then
  # Storage accounts and Key Vaults have global names: storage 3-24 lowercase letters and digits, a vault 3-24 letters,
  # digits and -. The defaults derive them from NAME; set your own if one is taken.
  n=${NAME//-/}
  # RESOURCE_GROUP holds the server (VM, network, IP). Empty: the server root makes and owns one named NAME, as a
  # hand-applied server with resource_group = "" does. What must outlive the server (state, vault, backups, bundle)
  # goes in DATA_RESOURCE_GROUP, so deleting the server's group never takes the backups with it.
  RESOURCE_GROUP=${RESOURCE_GROUP:-}
  DATA_RESOURCE_GROUP=${DATA_RESOURCE_GROUP:-$NAME-data}
  [ "$DATA_RESOURCE_GROUP" != "${RESOURCE_GROUP:-$NAME}" ] \
    || die "DATA_RESOURCE_GROUP must differ from the server's resource group: deleting that one would take the backups"
  STATE_RESOURCE_GROUP=${STATE_RESOURCE_GROUP:-$DATA_RESOURCE_GROUP}
  STATE_STORAGE_ACCOUNT=${STATE_STORAGE_ACCOUNT:-${n:0:19}state}
  STATE_CONTAINER=${STATE_CONTAINER:-tfstate}
  kv=${NAME:0:21}; while [[ $kv == *- ]]; do kv=${kv%-}; done
  KEY_VAULT=${KEY_VAULT:-$kv-kv}
  KEY_VAULT_RESOURCE_GROUP=${KEY_VAULT_RESOURCE_GROUP:-$DATA_RESOURCE_GROUP}
  BACKUP_RESOURCE_GROUP=${BACKUP_RESOURCE_GROUP:-$DATA_RESOURCE_GROUP}
  BACKUP_STORAGE_ACCOUNT=${BACKUP_STORAGE_ACCOUNT:-${n:0:18}backup}
  BACKUP_BUCKET=${BACKUP_BUCKET:-teammind-backups}          # the container
  BUNDLE_RESOURCE_GROUP=${BUNDLE_RESOURCE_GROUP:-$BACKUP_RESOURCE_GROUP}   # as the root's artifacts_resource_group
  BUNDLE_STORAGE_ACCOUNT=${BUNDLE_STORAGE_ACCOUNT:-${n:0:18}bundle}
  BUNDLE_BUCKET=${BUNDLE_BUCKET:-teammind}                   # the container
  for a in "$STATE_STORAGE_ACCOUNT" "$BACKUP_STORAGE_ACCOUNT" "$BUNDLE_STORAGE_ACCOUNT"; do
    [[ $a =~ ^[a-z0-9]{3,24}$ ]] || die "storage account $a: 3-24 lowercase letters and digits"
  done
  [ "$BACKUP_STORAGE_ACCOUNT" != "$BUNDLE_STORAGE_ACCOUNT" ] \
    || die "BUNDLE_STORAGE_ACCOUNT must differ from BACKUP_STORAGE_ACCOUNT: the backup one expires blobs after 90 days"
  [[ $KEY_VAULT =~ ^[A-Za-z][A-Za-z0-9-]{1,22}[A-Za-z0-9]$ && $KEY_VAULT != *--* ]] \
    || die "KEY_VAULT $KEY_VAULT: 3-24 letters, digits and -, starting with a letter, ending with a letter or digit"
  [[ -z ${DNS_ZONE:-} || -n ${DNS_ZONE_RESOURCE_GROUP:-} ]] || die "DNS_ZONE needs DNS_ZONE_RESOURCE_GROUP"
elif [ "$CLOUD" != host ]; then
  STATE_BUCKET=${STATE_BUCKET:-$NAME-tfstate}
  BACKUP_BUCKET=${BACKUP_BUCKET:-$NAME-teammind-backups}
  BUNDLE_BUCKET=${BUNDLE_BUCKET:-$NAME-teammind-bundles}
fi
BACKUP_ENV=${BACKUP_ENV:-$NAME}
OLYVR_TRACK=${OLYVR_TRACK-beta}
# The model. LLM_BASE_URL and LLM_MODEL have no default. The LLM_BASE_URL line is required: empty means no model at
# deploy (someone signs in to a subscription, or saves an API key, in Olyvr's Settings afterwards). A left-out
# LLM_KEY_SECRET line takes its default; an empty one means an endpoint without a key.
[ -n "${LLM_BASE_URL+x}" ] || die "LLM_BASE_URL has no default: set it, or LLM_BASE_URL= (empty) for no model at deploy"
LLM_MODEL=${LLM_MODEL-}
LLM_KEY_SECRET=${LLM_KEY_SECRET-teammind-llm-key}
if [ -z "$LLM_BASE_URL" ]; then LLM_MODEL=""; LLM_KEY_SECRET=""
else [ -n "$LLM_MODEL" ] || die "LLM_BASE_URL needs LLM_MODEL: the model id the endpoint lists"; fi
TLS_MODE=${TLS_MODE:-letsencrypt}
case $TLS_MODE in
  letsencrypt) [[ -n ${DOMAIN:-} && -n ${ACME_EMAIL:-} ]] \
    || die "TLS_MODE letsencrypt (the default) needs DOMAIN and ACME_EMAIL; without a domain, set TLS_MODE=self_signed" ;;
  provided) [ -n "${TLS_SECRET:-}" ] || die "TLS_MODE provided needs TLS_SECRET" ;;
  self_signed) ;;
  *) die "TLS_MODE is letsencrypt, self_signed or provided" ;;
esac
TEAMMIND_INSTALLER=${TEAMMIND_INSTALLER:-}
TEAMMIND_INSTALLER=${TEAMMIND_INSTALLER/#\~/$HOME}   # the file itself is teammind-prepare.sh's business, not finish's
[[ -z ${MEMORY_ARCHIVE:-}${MEMORY_RUN:-}${OLYVR_RUN:-} ]] \
  || die "MEMORY_ARCHIVE, MEMORY_RUN and OLYVR_RUN are no longer read: remove them, and set TEAMMIND_INSTALLER or ARTIFACTS"
[[ -z $TEAMMIND_INSTALLER || -z ${ARTIFACTS:-} ]] || die "set ARTIFACTS or TEAMMIND_INSTALLER, not both"
READER_CIDRS=${READER_CIDRS:-}
ALLOW_PUBLIC_READERS=${ALLOW_PUBLIC_READERS:-false}
AGE_KEY=${AGE_KEY:-~/.config/teammind/age.key}
AGE_KEY=${AGE_KEY/#\~/$HOME}
case $CLOUD in gcp) MACHINE_TYPE=${MACHINE_TYPE:-e2-standard-2} ;; aws) MACHINE_TYPE=${MACHINE_TYPE:-t3.large} ;;
  azure) MACHINE_TYPE=${MACHINE_TYPE:-Standard_B2ms} ;; host) MACHINE_TYPE="" ;; esac
GATE_PORT=${GATE_PORT:-8013}
[[ $GATE_PORT =~ ^[1-9][0-9]{0,4}$ && $GATE_PORT -le 65535 ]] || die "GATE_PORT is a port number, 1-65535"
[ "$CLOUD" = host ] || SSH_USER=${SSH_USER:-ubuntu}
DISK_GB=${DISK_GB:-50}
VPC_CIDR=${VPC_CIDR:-10.80.0.0/16}
[[ $DISK_GB =~ ^[1-9][0-9]*$ ]] || die "DISK_GB is a number of GB"
# A settings file copied from another cloud's example: catch its region and machine type.
case $CLOUD in
  aws)
    [[ $REGION =~ -[0-9]+$ ]] || die "REGION $REGION isn't an AWS region; for example us-east-1"
    [[ $MACHINE_TYPE == *.* ]] || die "MACHINE_TYPE $MACHINE_TYPE isn't an AWS type; for example t3.large" ;;
  gcp)
    [[ $REGION =~ ^[a-z]+-[a-z]+[0-9]+$ ]] || die "REGION $REGION isn't a Google Cloud region; for example us-east1"
    [[ $MACHINE_TYPE != *.* && $MACHINE_TYPE != Standard_* ]] \
      || die "MACHINE_TYPE $MACHINE_TYPE isn't a Google Cloud type; for example e2-standard-2"
    [[ $ZONE == "$REGION"-* ]] || die "ZONE $ZONE is not in REGION $REGION" ;;
  azure)
    [[ $REGION =~ ^[a-z0-9]+$ ]] || die "REGION $REGION isn't an Azure location; for example eastus2 (az account list-locations -o table)"
    [[ $MACHINE_TYPE == Standard_* ]] || die "MACHINE_TYPE $MACHINE_TYPE isn't an Azure size; for example Standard_B2ms" ;;
esac
BROWSER_SESSION=${BROWSER_SESSION:-0}
ON_SERVER=0
if [ "$CLOUD" = host ]; then
  # An existing server, reached as you reach it with ssh: HOST is its address or an alias in ~/.ssh/config.
  [ -n "${HOST:-}" ] || die "HOST is required with CLOUD=host: the server's address, or its alias in ~/.ssh/config"
  [[ $HOST != *@* ]] || die "HOST: the address alone; put the user in SSH_USER (HOST=${HOST#*@} SSH_USER=${HOST%%@*})"
  [[ $HOST =~ ^[A-Za-z0-9._:-]+$ && $HOST != -* ]] || die "HOST: an address or ssh alias (letters, digits, . _ - :)"
  # HOST=local: the scripts run on the server itself, put there by operator/teammind-host.ps1 from Windows. No ssh;
  # PUBLIC_IP and the age public keys come in the settings (no private key is ever made on the server).
  [ "$HOST" != local ] || ON_SERVER=1
  if [ "$ON_SERVER" = 1 ]; then
    ssh_g=""; SSH_USER=$(id -un)
    [ -n "${PUBLIC_IP:-}" ] || die "HOST=local needs PUBLIC_IP: the server's public address"
  else
    ssh_g=$(ssh -G "$HOST" 2>/dev/null) || die "ssh -G $HOST failed"
    SSH_USER=${SSH_USER:-$(printf '%s\n' "$ssh_g" | awk '$1 == "user" {print $2; exit}')}
  fi
  [[ $SSH_USER =~ ^[a-z_][a-z0-9_-]*$ ]] || die "SSH_USER $SSH_USER isn't a user name"
  # Readers and the A record need the public address; an alias may point at a VPN or private one.
  if [ -z "${PUBLIC_IP:-}" ]; then
    h=$(printf '%s\n' "$ssh_g" | awk '$1 == "hostname" {print $2; exit}')
    if [[ $h =~ ^[0-9]+(\.[0-9]+){3}$ ]]; then PUBLIC_IP=$h
    else PUBLIC_IP=$({ dig +short A "$h" 2>/dev/null | grep -E '^[0-9]+(\.[0-9]+){3}$' || true; } | tail -n1); fi
    [ -n "$PUBLIC_IP" ] || die "can't find an IPv4 address for $HOST ($h): set PUBLIC_IP"
  fi
  [[ $PUBLIC_IP =~ ^[0-9]+(\.[0-9]+){3}$ ]] || die "PUBLIC_IP $PUBLIC_IP isn't an IPv4 address"
  IFS=. read -r o1 o2 _ _ <<< "$PUBLIC_IP"
  if [ "$o1" = 10 ] || [ "$o1" = 127 ] || [ "$o1" = 0 ] || [ "$o1.$o2" = 192.168 ] || [ "$o1.$o2" = 169.254 ] \
     || { [ "$o1" = 172 ] && [ "$o2" -ge 16 ] && [ "$o2" -le 31 ]; } || { [ "$o1" = 100 ] && [ "$o2" -ge 64 ] && [ "$o2" -le 127 ]; }; then
    die "$HOST is at $PUBLIC_IP, a private address (a VPN or an internal network?): set PUBLIC_IP to the server's public one"
  fi
  # The server's ssh host key, written from its console before the first run (teammind-host.sh refuses to pin it from
  # the network unless TRUST_FIRST_CONTACT=1). KNOWN_NAME is how ssh looks the server up in that file.
  KNOWN=$HERE/host/.known-hosts/$NAME
  KNOWN_NAME=$(printf '%s\n' "$ssh_g" | awk '$1 == "hostkeyalias" {print $2; exit}')
  if [ -z "$KNOWN_NAME" ] && [ "$ON_SERVER" = 0 ]; then
    KNOWN_NAME=$(printf '%s\n' "$ssh_g" | awk '$1 == "hostname" {print $2; exit}')
    kh_port=$(printf '%s\n' "$ssh_g" | awk '$1 == "port" {print $2; exit}')
    [ "${kh_port:-22}" = 22 ] || KNOWN_NAME="[$KNOWN_NAME]:$kh_port"
  fi
  TRUST_FIRST_CONTACT=${TRUST_FIRST_CONTACT:-0}
  [[ $TRUST_FIRST_CONTACT =~ ^[01]$ ]] || die "TRUST_FIRST_CONTACT is 0 or 1"
  HOST_FORCE=${HOST_FORCE:-0}
  [[ $HOST_FORCE =~ ^[01]$ ]] || die "HOST_FORCE is 0 or 1"
fi
if [ -z "${SSH_PUBLIC_KEY_FILE:-}" ] && [ "$CLOUD" != host ]; then
  for k in ~/.ssh/id_ed25519.pub ~/.ssh/id_rsa.pub; do [ -f "$k" ] && { SSH_PUBLIC_KEY_FILE=$k; break; }; done
fi
SSH_PUBLIC_KEY_FILE=${SSH_PUBLIC_KEY_FILE:-}
SSH_PUBLIC_KEY_FILE=${SSH_PUBLIC_KEY_FILE/#\~/$HOME}
# A host takes the key your ssh config gives it, unless SSH_PUBLIC_KEY_FILE names one.
[ -f "$SSH_PUBLIC_KEY_FILE" ] || [[ $CLOUD = host && -z $SSH_PUBLIC_KEY_FILE ]] || die "no ssh public key: set SSH_PUBLIC_KEY_FILE"
SSH_PRIVATE_KEY_FILE=${SSH_PUBLIC_KEY_FILE%.pub}

ROOT=$HERE/$CLOUD
BACKUPS_ROOT=$ROOT/backups
SERVER_DATA_DIR=.terraform-$NAME          # TF_DATA_DIR of the server root, one per server
BACKUPS_DATA_DIR=.terraform-$BACKUP_ENV   # and of the backups root
CONFIG_DIR=${TEAMMIND_CONFIG_DIR:-~/.config/teammind}   # teammind-host.ps1 points it at its own folder on the server

# The key a staged bundle is recorded under in the record file $1: TEAMMIND_INSTALLER's name and SHA-256, and whether
# Olyvr was taken from it too (OLYVR_TRACK empty). Once staged the file may go: a rerun without it keeps the record
# staged from that name.
stage_key() {
  local rec=$1 name olyvr=0
  [ -n "$OLYVR_TRACK" ] || olyvr=1
  name=$(basename "$TEAMMIND_INSTALLER")
  [[ $name =~ ^olyvr-teammind-[A-Za-z0-9.-]+-linux-x86_64\.tar\.gz$ ]] \
    || die "TEAMMIND_INSTALLER is olyvr-teammind-<version>-linux-x86_64.tar.gz, named as it was downloaded"
  if [ -f "$TEAMMIND_INSTALLER" ]; then
    echo "installer=$name sha256=$(sha256sum "$TEAMMIND_INSTALLER" | cut -c1-16) olyvr=$olyvr"
  else
    sed -n 's/^# //p' "$rec" 2>/dev/null | grep -E "^installer=${name//./\\.} sha256=[0-9a-f]+ olyvr=$olyvr$" | head -n1 \
      | grep . || echo "installer=$name olyvr=$olyvr"
  fi
}

# A rerun without TEAMMIND_INSTALLER keeps the bundle recorded in $1. With OLYVR_TRACK empty that bundle must hold Olyvr:
# one staged without it (a memory-<tag> folder) would stop the server's Olyvr with nothing to put back.
check_kept_bundle() {
  [[ -z $OLYVR_TRACK && -z $TEAMMIND_INSTALLER && -z ${ARTIFACTS:-} && -f $1 ]] || return 0
  ! grep -qE '^artifacts *= *"(.*/)?memory-[^/"]*"$' "$1" \
    || die "OLYVR_TRACK is empty, but the bundle staged before holds no Olyvr: set TEAMMIND_INSTALLER to the TeamMind download"
}

# Your age key (made if missing) and the break-glass recipient (a key made at ~/teammind-backup-breakglass.key when
# BREAKGLASS_RECIPIENT is empty): sets AGE_RECIPIENT and BREAKGLASS_RECIPIENT, every backup set's two recipients.
# age 1.4+ makes post-quantum keys by default, which the server's age (Ubuntu 24.04: 1.1.1) can't encrypt to.
age_keygen_new() {
  if age-keygen --help 2>&1 | grep -q -- -pq; then age-keygen -pq=false -o "$1"; else age-keygen -o "$1"; fi 2>/dev/null
}

age_keys() {
  # HOST=local takes public recipients from the settings so private keys can stay on the operator's machine.
  if [ "${ON_SERVER:-0}" != 1 ]; then
    if [ ! -f "$AGE_KEY" ]; then
      mkdir -p "$(dirname "$AGE_KEY")" && chmod 700 "$(dirname "$AGE_KEY")"
      age_keygen_new "$AGE_KEY"
      echo "made your age key: $AGE_KEY"
    fi
    AGE_RECIPIENT=$(age-keygen -y "$AGE_KEY")
    if [ -z "${BREAKGLASS_RECIPIENT:-}" ]; then
      local bg=~/teammind-backup-breakglass.key
      if [ ! -f "$bg" ]; then
        age_keygen_new "$bg"
        echo "made the break-glass key: $bg"
        echo "  MOVE IT OFFLINE (a 1Password item), then delete it here and set BREAKGLASS_RECIPIENT in $CONF"
      fi
      BREAKGLASS_RECIPIENT=$(age-keygen -y "$bg")
    fi
  fi
  local name recipient
  for name in AGE_RECIPIENT BREAKGLASS_RECIPIENT; do
    recipient=${!name:-}
    [[ $recipient != age1pq1* ]] || die "$name uses a post-quantum age key. Generate a classic key off the server with age-keygen -pq=false."
    [[ $recipient =~ ^age1[02-9ac-hj-np-z]{58}$ ]] || die "$name must be a classic age public key generated off the server."
  done
  [ "$BREAKGLASS_RECIPIENT" != "$AGE_RECIPIENT" ] || die "the break-glass key must differ from yours"
}

# The model endpoint answers with the key $1 (none when empty) and lists LLM_MODEL.
check_model() {
  local models
  models=$(curl -sf -H @<([ -z "$1" ] || printf "Authorization: Bearer %s\n" "$1") "${LLM_BASE_URL%/}/models") \
    || die "the endpoint didn't answer: ${LLM_BASE_URL%/}/models"
  printf '%s' "$models" | jq -e --arg m "$LLM_MODEL" '.data[] | select(.id == $m)' >/dev/null \
    || die "the endpoint doesn't list $LLM_MODEL. It lists: $(printf '%s' "$models" | jq -r '[.data[].id] | join(", ")')"
  echo "the endpoint lists $LLM_MODEL"
}
