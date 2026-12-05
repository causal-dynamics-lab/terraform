# Sourced by teammind-prepare.sh and teammind-finish.sh: reads a server's .conf (teammind.conf.example) and fills
# in the defaults. Sets ROOT (the server root), BACKUPS_ROOT and the TF_DATA_DIR of each.
# shellcheck shell=bash disable=SC2034  # the variables are for the scripts that source this

die() { echo "error: $*" >&2; exit 1; }
say() { printf '\n==> %s\n' "$*"; }
need() { for c in "$@"; do command -v "$c" >/dev/null || die "$c is not installed"; done; }

[[ $# -eq 1 && -f ${1:-} ]] || die "usage: $0 <cloud>/<name>.conf (see operator/teammind.conf.example)"
CONF=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)   # olyvr-teammind/
# shellcheck disable=SC1090
. "$CONF"

case ${CLOUD:-} in gcp|aws|azure) ;; *) die "CLOUD is gcp, aws or azure" ;; esac
[ -n "${NAME:-}" ] || die "NAME is required"
[[ $NAME =~ ^[a-z][a-z0-9-]{0,40}$ ]] || die "NAME: lowercase letters, digits and -, starting with a letter"
[ "$CLOUD" != gcp ] || [ -n "${PROJECT:-}" ] || die "PROJECT is required on gcp"

case $CLOUD in gcp) REGION=${REGION:-us-east1} ;; aws) REGION=${REGION:-us-east-1} ;; azure) REGION=${REGION:-eastus2} ;; esac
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
else
  STATE_BUCKET=${STATE_BUCKET:-$NAME-tfstate}
  BACKUP_BUCKET=${BACKUP_BUCKET:-$NAME-teammind-backups}
  BUNDLE_BUCKET=${BUNDLE_BUCKET:-$NAME-teammind-bundles}
fi
BACKUP_ENV=${BACKUP_ENV:-$NAME}
OLYVR_TRACK=${OLYVR_TRACK-beta}
LLM_BASE_URL=${LLM_BASE_URL:-https://llm-proxy.cielara-dev.net/t/shared/v1}
LLM_MODEL=${LLM_MODEL:-gpt-6-luna}
LLM_KEY_SECRET=${LLM_KEY_SECRET:-teammind-llm-key}
TLS_MODE=${TLS_MODE:-letsencrypt}
case $TLS_MODE in
  letsencrypt) [[ -n ${DOMAIN:-} && -n ${ACME_EMAIL:-} ]] \
    || die "TLS_MODE letsencrypt (the default) needs DOMAIN and ACME_EMAIL; without a domain, set TLS_MODE=self_signed" ;;
  provided) [ -n "${TLS_SECRET:-}" ] || die "TLS_MODE provided needs TLS_SECRET" ;;
  self_signed) ;;
  *) die "TLS_MODE is letsencrypt, self_signed or provided" ;;
esac
MEMORY_ARCHIVE=${MEMORY_ARCHIVE:-}
MEMORY_ARCHIVE=${MEMORY_ARCHIVE/#\~/$HOME}   # the file itself is teammind-prepare.sh's business, not finish's
[[ -z $MEMORY_ARCHIVE || -z ${MEMORY_RUN:-} ]] || die "set MEMORY_RUN or MEMORY_ARCHIVE, not both"
[[ -z $MEMORY_ARCHIVE || -z ${ARTIFACTS:-} ]] || die "set ARTIFACTS or MEMORY_ARCHIVE, not both"
READER_CIDRS=${READER_CIDRS:-}
ALLOW_PUBLIC_READERS=${ALLOW_PUBLIC_READERS:-false}
AGE_KEY=${AGE_KEY:-~/.config/teammind/age.key}
AGE_KEY=${AGE_KEY/#\~/$HOME}
case $CLOUD in gcp) MACHINE_TYPE=${MACHINE_TYPE:-e2-standard-2} ;; aws) MACHINE_TYPE=${MACHINE_TYPE:-t3.large} ;;
  azure) MACHINE_TYPE=${MACHINE_TYPE:-Standard_B2ms} ;; esac
GATE_PORT=${GATE_PORT:-8013}
[[ $GATE_PORT =~ ^[1-9][0-9]{0,4}$ ]] && [ "$GATE_PORT" -le 65535 ] || die "GATE_PORT is a port number, 1-65535"
SSH_USER=${SSH_USER:-ubuntu}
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
if [ -z "${SSH_PUBLIC_KEY_FILE:-}" ]; then
  for k in ~/.ssh/id_ed25519.pub ~/.ssh/id_rsa.pub; do [ -f "$k" ] && { SSH_PUBLIC_KEY_FILE=$k; break; }; done
fi
SSH_PUBLIC_KEY_FILE=${SSH_PUBLIC_KEY_FILE/#\~/$HOME}
[ -f "${SSH_PUBLIC_KEY_FILE:-}" ] || die "no ssh public key: set SSH_PUBLIC_KEY_FILE"
SSH_PRIVATE_KEY_FILE=${SSH_PUBLIC_KEY_FILE%.pub}

ROOT=$HERE/$CLOUD
BACKUPS_ROOT=$ROOT/backups
SERVER_DATA_DIR=.terraform-$NAME          # TF_DATA_DIR of the server root, one per server
BACKUPS_DATA_DIR=.terraform-$BACKUP_ENV   # and of the backups root
CONFIG_DIR=~/.config/teammind
