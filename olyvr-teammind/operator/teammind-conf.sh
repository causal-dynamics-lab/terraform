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

case ${CLOUD:-} in gcp|aws) ;; azure) die "azure isn't scripted yet: follow the runbook" ;; *) die "CLOUD is gcp or aws" ;; esac
[ -n "${NAME:-}" ] || die "NAME is required"
[[ $NAME =~ ^[a-z][a-z0-9-]{0,40}$ ]] || die "NAME: lowercase letters, digits and -, starting with a letter"
[ "$CLOUD" != gcp ] || [ -n "${PROJECT:-}" ] || die "PROJECT is required on gcp"

REGION=${REGION:-$([ "$CLOUD" = gcp ] && echo us-east1 || echo us-east-1)}
ZONE=${ZONE:-$REGION-b}
STATE_BUCKET=${STATE_BUCKET:-$NAME-tfstate}
BACKUP_BUCKET=${BACKUP_BUCKET:-$NAME-teammind-backups}
BUNDLE_BUCKET=${BUNDLE_BUCKET:-$NAME-teammind-bundles}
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
if [ -n "${MEMORY_ARCHIVE:-}" ]; then
  MEMORY_ARCHIVE=${MEMORY_ARCHIVE/#\~/$HOME}
  [ -z "${MEMORY_RUN:-}" ] || die "set MEMORY_RUN or MEMORY_ARCHIVE, not both"
  [ -f "$MEMORY_ARCHIVE" ] || die "MEMORY_ARCHIVE: no file at $MEMORY_ARCHIVE"
  # The name carries the release tag (teammind-stage.sh reads it); a compiled archive carries no Python source.
  [[ $(basename "$MEMORY_ARCHIVE") =~ ^reasonara-memory-v[^/]*-linux-x86_64\.tar\.gz$ ]] \
    || die "MEMORY_ARCHIVE is reasonara-memory-<tag>-linux-x86_64.tar.gz, named as it was sent"
  tar -tzf "$MEMORY_ARCHIVE" reasonara-memory/COMPILED >/dev/null 2>&1 \
    || die "MEMORY_ARCHIVE $MEMORY_ARCHIVE isn't a compiled Memory API release (no reasonara-memory/COMPILED)"
fi
READER_CIDRS=${READER_CIDRS:-}
ALLOW_PUBLIC_READERS=${ALLOW_PUBLIC_READERS:-false}
AGE_KEY=${AGE_KEY:-~/.config/teammind/age.key}
AGE_KEY=${AGE_KEY/#\~/$HOME}
MACHINE_TYPE=${MACHINE_TYPE:-$([ "$CLOUD" = gcp ] && echo e2-standard-2 || echo t3.large)}
DISK_GB=${DISK_GB:-50}
VPC_CIDR=${VPC_CIDR:-10.80.0.0/16}
[[ $DISK_GB =~ ^[1-9][0-9]*$ ]] || die "DISK_GB is a number of GB"
# The example file holds Google Cloud values; catch them in an AWS settings file, and the other way round.
if [ "$CLOUD" = aws ]; then
  [[ $REGION =~ -[0-9]+$ ]] || die "REGION $REGION is a Google Cloud region; on aws, for example us-east-1"
  [[ $MACHINE_TYPE == *.* ]] || die "MACHINE_TYPE $MACHINE_TYPE is a Google Cloud type; on aws, for example t3.large"
else
  [[ $MACHINE_TYPE != *.* ]] || die "MACHINE_TYPE $MACHINE_TYPE is an AWS type; on gcp, for example e2-standard-2"
  [[ $ZONE == "$REGION"-* ]] || die "ZONE $ZONE is not in REGION $REGION"
fi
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
