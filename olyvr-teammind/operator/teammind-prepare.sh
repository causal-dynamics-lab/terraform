#!/usr/bin/env bash
# Everything before a TeamMind server's `terraform apply`, from one settings file (teammind.conf.example):
#
#   operator/teammind-prepare.sh <cloud>/<name>.conf      # gcp, aws or azure
#
# Checks your tools and cloud login, turns on the Google Cloud APIs (on Azure: registers the resource providers and
# makes the resource groups), makes the state bucket (Azure: storage account and container), writes the backend
# settings, applies the backups root (the backup bucket), makes the age keys, makes the bundle bucket and stages the
# bundle, puts the model key in the secret store (Azure: a Key Vault in RBAC mode, made if missing) and checks the
# model, writes <cloud>/<name>.tfvars, and runs `terraform init` for the server. On Azure it gives your login the data
# roles it needs on what it made: Storage Blob Data Contributor on the state and bundle accounts, Key Vault Secrets
# Officer on the vault. With letsencrypt and DNS kept elsewhere, it also creates the server's address
# first, so the A record can be added before the apply. It prints the apply to run next, then teammind-finish.sh.
#
# Safe to rerun: it skips what exists, and restages the bundle only when MEMORY_RUN, MEMORY_ARCHIVE's tag or OLYVR_RUN
# changed. An empty MEMORY_RUN means the newest Memory API release run the first time, and the run staged then on every
# rerun. MEMORY_ARCHIVE (an archive file Cielara sent) stages that file instead, with no GitHub access.
set -euo pipefail
# shellcheck source=teammind-conf.sh source-path=SCRIPTDIR
. "$(dirname "$0")/teammind-conf.sh"

need terraform age-keygen curl jq dig
# GitHub only to download a release run's artifacts: the memory release's, unless MEMORY_ARCHIVE or ARTIFACTS is set,
# and Olyvr's (OLYVR_RUN) when OLYVR_TRACK is empty, unless ARTIFACTS is set.
need_gh=0; gh_for=""
[[ -n $MEMORY_ARCHIVE || -n ${ARTIFACTS:-} ]] \
  || { need_gh=1; gh_for="to download the Memory API release; without access to xfabric-sec/olyvr, set MEMORY_ARCHIVE"; }
[[ -n $OLYVR_TRACK || -n ${ARTIFACTS:-} ]] \
  || { need_gh=1; gh_for=${gh_for:-"to download Olyvr's OLYVR_RUN; without access to xfabric-sec/olyvr, set OLYVR_TRACK"}; }
[ "$need_gh" = 0 ] || need gh
case $CLOUD in gcp) need gcloud ;; aws) need aws ;; azure) need az ;; esac

# ---------- cloud login ----------
say "Checking the $CLOUD login"
if [ "$CLOUD" = gcp ]; then
  gcloud auth print-access-token >/dev/null 2>&1 || die "run: gcloud auth login && gcloud auth application-default login"
  gcloud auth application-default print-access-token >/dev/null 2>&1 \
    || die "Terraform needs application-default credentials: gcloud auth application-default login"
  gcloud projects describe "$PROJECT" --format='value(projectId)' >/dev/null || die "can't read project $PROJECT"
elif [ "$CLOUD" = aws ]; then
  aws sts get-caller-identity --query Arn --output text || die "run: aws sso login --profile <profile>, and export AWS_PROFILE"
else
  az account show --query id -o tsv >/dev/null 2>&1 || die "run: az login"
  if [ -n "${SUBSCRIPTION_ID:-}" ]; then
    az account set --subscription "$SUBSCRIPTION_ID" || die "can't use subscription $SUBSCRIPTION_ID"
  else
    SUBSCRIPTION_ID=$(az account show --query id -o tsv)
  fi
  echo "subscription: $(az account show --query name -o tsv) ($SUBSCRIPTION_ID)"
  # Your Entra ID user, to give it the data roles below when it lacks them. A service principal or managed identity
  # has none here: give it those roles yourself; the script then only checks them.
  ME=$(az ad signed-in-user show --query id -o tsv 2>/dev/null) || ME=""
fi
[ "$need_gh" = 0 ] || gh auth status >/dev/null 2>&1 \
  || die "run: gh auth login ($gh_for)"

if [ "$CLOUD" = gcp ]; then
  say "Turning on the Google Cloud APIs"
  apis="compute.googleapis.com secretmanager.googleapis.com storage.googleapis.com"
  [ -z "${DNS_ZONE:-}" ] || apis="$apis dns.googleapis.com"
  # shellcheck disable=SC2086
  gcloud services enable $apis --project "$PROJECT"
fi

if [ "$CLOUD" = azure ]; then
  say "Azure resource providers and resource groups"
  for p in Microsoft.Compute Microsoft.Network Microsoft.Storage Microsoft.KeyVault; do
    [ "$(az provider show -n "$p" --query registrationState -o tsv)" = Registered ] \
      || { echo "registering $p"; az provider register -n "$p" --wait; }
  done
  for g in $(printf '%s\n' "$RESOURCE_GROUP" "$STATE_RESOURCE_GROUP" "$KEY_VAULT_RESOURCE_GROUP" "$BACKUP_RESOURCE_GROUP" \
               "$BUNDLE_RESOURCE_GROUP" | sort -u); do
    if az group show -n "$g" >/dev/null 2>&1; then echo "resource group $g exists"
    else echo "making resource group $g"; az group create -n "$g" -l "$REGION" -o none; fi
  done
  # Run a data-plane command ($3...) that needs role $1 on resource $2. Tried first as you are, so a role you already
  # have (directly, through a group, or inherited) is used as is; only when it fails is the role given to your user
  # (that takes Owner or User Access Administrator), then the command retried while the role applies (up to 5 minutes).
  with_role() {
    local role=$1 scope=$2 i; shift 2
    "$@" -o none 2>/dev/null && return 0
    if [ -n "$ME" ]; then
      echo "giving you $role on ${scope##*/}"
      az role assignment create --assignee-object-id "$ME" --assignee-principal-type User --role "$role" \
        --scope "$scope" -o none || echo "couldn't give you $role on ${scope##*/}: ask an Owner for it"
    fi
    for i in $(seq 30); do
      [ "$i" != 1 ] || echo "waiting for $role on ${scope##*/} (up to 5 minutes)"
      sleep 10
      "$@" -o none 2>/dev/null && return 0
    done
    die "your login still can't use ${scope##*/}: it needs $role there; rerun once it has"
  }
  # A private storage account and a container in it, read and written with your login. $4=versioned
  storage_account() {
    if az storage account show -n "$1" -g "$2" >/dev/null 2>&1; then echo "storage account $1 exists"
    else
      [ "$(az storage account check-name -n "$1" --query nameAvailable -o tsv)" = true ] \
        || die "the storage account name $1 is taken (names are global): set another in $CONF"
      echo "making storage account $1"
      az storage account create -n "$1" -g "$2" -l "$REGION" --sku Standard_LRS --kind StorageV2 \
        --min-tls-version TLS1_2 --allow-blob-public-access false -o none
      # Only on an account made here: an existing one (a shared state account, say) keeps its settings.
      [ "${4:-}" != versioned ] || az storage account blob-service-properties update -n "$1" -g "$2" \
        --enable-versioning true -o none
    fi
    with_role "Storage Blob Data Contributor" "$(az storage account show -n "$1" -g "$2" --query id -o tsv)" \
      az storage container create -n "$3" --account-name "$1" --auth-mode login
  }
fi

# ---------- buckets ----------
bucket_exists() {
  case $CLOUD in
    gcp) gcloud storage buckets describe "gs://$1" --format='value(name)' >/dev/null 2>&1 ;;
    aws) aws s3api head-bucket --bucket "$1" >/dev/null 2>&1 ;;
  esac
}
make_bucket() {  # a private bucket; $2=versioned
  if bucket_exists "$1"; then echo "bucket $1 exists"; return; fi
  echo "making bucket $1"
  case $CLOUD in
    gcp)
      gcloud storage buckets create "gs://$1" --project "$PROJECT" --location "$REGION" \
        --uniform-bucket-level-access --public-access-prevention
      [ "${2:-}" != versioned ] || gcloud storage buckets update "gs://$1" --versioning ;;
    aws)
      if [ "$REGION" = us-east-1 ]; then aws s3api create-bucket --bucket "$1" --region "$REGION" >/dev/null
      else aws s3api create-bucket --bucket "$1" --region "$REGION" \
        --create-bucket-configuration "LocationConstraint=$REGION" >/dev/null; fi
      aws s3api put-public-access-block --bucket "$1" --public-access-block-configuration \
        BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
      [ "${2:-}" != versioned ] || aws s3api put-bucket-versioning --bucket "$1" \
        --versioning-configuration Status=Enabled ;;
  esac
}

say "Terraform state"
if [ "$CLOUD" = gcp ]; then
  make_bucket "$STATE_BUCKET" versioned
  printf 'bucket = "%s"\nprefix = "olyvr-teammind/gcp/%s"\n' "$STATE_BUCKET" "$NAME" > "$ROOT/$NAME.backend.tfvars"
  printf 'bucket = "%s"\nprefix = "olyvr-teammind/gcp-backups/%s"\n' "$STATE_BUCKET" "$BACKUP_ENV" \
    > "$BACKUPS_ROOT/$BACKUP_ENV.backend.tfvars"
  printf 'project  = "%s"\nname     = "%s"\nlocation = "%s"\n' "$PROJECT" "$BACKUP_BUCKET" "${REGION^^}" \
    > "$BACKUPS_ROOT/$BACKUP_ENV.tfvars"
elif [ "$CLOUD" = aws ]; then
  make_bucket "$STATE_BUCKET" versioned
  aws_backend() { printf 'bucket       = "%s"\nkey          = "%s"\nregion       = "%s"\nencrypt      = true\nuse_lockfile = true\n' \
    "$STATE_BUCKET" "$1" "$REGION"; }
  aws_backend "olyvr-teammind/aws/$NAME/terraform.tfstate" > "$ROOT/$NAME.backend.tfvars"
  aws_backend "olyvr-teammind/aws-backups/$BACKUP_ENV/terraform.tfstate" > "$BACKUPS_ROOT/$BACKUP_ENV.backend.tfvars"
  printf 'region = "%s"\nname   = "%s"\n' "$REGION" "$BACKUP_BUCKET" > "$BACKUPS_ROOT/$BACKUP_ENV.tfvars"
else
  storage_account "$STATE_STORAGE_ACCOUNT" "$STATE_RESOURCE_GROUP" "$STATE_CONTAINER" versioned
  az_backend() {
    printf 'subscription_id      = "%s"\nresource_group_name  = "%s"\nstorage_account_name = "%s"\n' \
      "$SUBSCRIPTION_ID" "$STATE_RESOURCE_GROUP" "$STATE_STORAGE_ACCOUNT"
    printf 'container_name       = "%s"\nkey                  = "%s"\nuse_azuread_auth     = true\n' "$STATE_CONTAINER" "$1"
  }
  az_backend "olyvr-teammind/azure/$NAME.tfstate" > "$ROOT/$NAME.backend.tfvars"
  az_backend "olyvr-teammind/azure-backups/$BACKUP_ENV.tfstate" > "$BACKUPS_ROOT/$BACKUP_ENV.backend.tfvars"
  printf 'subscription_id = "%s"\nresource_group  = "%s"\nlocation        = "%s"\nstorage_account = "%s"\nname            = "%s"\n' \
    "$SUBSCRIPTION_ID" "$BACKUP_RESOURCE_GROUP" "$REGION" "$BACKUP_STORAGE_ACCOUNT" "$BACKUP_BUCKET" \
    > "$BACKUPS_ROOT/$BACKUP_ENV.tfvars"
fi

say "The backup bucket (the backups root; Terraform asks before it changes anything)"
TF_DATA_DIR=$BACKUPS_DATA_DIR terraform -chdir="$BACKUPS_ROOT" init -input=false -reconfigure \
  -backend-config="$BACKUP_ENV.backend.tfvars" >/dev/null
TF_DATA_DIR=$BACKUPS_DATA_DIR terraform -chdir="$BACKUPS_ROOT" apply -var-file="$BACKUP_ENV.tfvars"

# ---------- age keys ----------
say "Backup encryption keys"
if [ ! -f "$AGE_KEY" ]; then
  mkdir -p "$(dirname "$AGE_KEY")" && chmod 700 "$(dirname "$AGE_KEY")"
  age-keygen -o "$AGE_KEY" 2>/dev/null
  echo "made your age key: $AGE_KEY"
fi
AGE_RECIPIENT=$(age-keygen -y "$AGE_KEY")
if [ -z "${BREAKGLASS_RECIPIENT:-}" ]; then
  bg=~/teammind-backup-breakglass.key
  if [ ! -f "$bg" ]; then
    age-keygen -o "$bg" 2>/dev/null
    echo "made the break-glass key: $bg"
    echo "  MOVE IT OFFLINE (a 1Password item), then delete it here and set BREAKGLASS_RECIPIENT in $CONF"
  fi
  BREAKGLASS_RECIPIENT=$(age-keygen -y "$bg")
fi
[[ $BREAKGLASS_RECIPIENT =~ ^age1[0-9a-z]+$ ]] || die "BREAKGLASS_RECIPIENT isn't an age public key"
[ "$BREAKGLASS_RECIPIENT" != "$AGE_RECIPIENT" ] || die "the break-glass key must differ from yours"

# ---------- bundle ----------
say "The bundle"
bundle_vars=$ROOT/$NAME.bundle.tfvars    # what the last staging printed, and from which runs
# MEMORY_RUN empty: the run staged last time, else the newest successful Memory API release run whose Linux archive
# can still be downloaded (a run's artifacts expire after 14 days). A rerun keeps the staged run: to move to a newer
# release, set MEMORY_RUN, or delete $NAME.bundle.tfvars.
latest_memory_run() {
  local id
  for id in $(gh api "repos/xfabric-sec/olyvr/actions/workflows/memory-release.yml/runs?status=success&per_page=20" \
                -q '.workflow_runs[].id'); do
    if gh api "repos/xfabric-sec/olyvr/actions/runs/$id/artifacts" -q '.artifacts[]
         | select((.name == "memory-archive-linux-x86_64" or .name == "memory-archives") and (.expired | not)) | .name' \
       | grep -q .; then
      echo "$id"; return
    fi
  done
}
if [[ -z ${MEMORY_RUN:-} && -z ${ARTIFACTS:-} && -z $MEMORY_ARCHIVE ]]; then
  if [ -f "$bundle_vars" ]; then
    MEMORY_RUN=$(sed -n 's/^# memory_run=\([0-9]*\) .*/\1/p' "$bundle_vars")
  fi
  if [ -z "$MEMORY_RUN" ]; then
    MEMORY_RUN=$(latest_memory_run)
    [ -n "$MEMORY_RUN" ] || die "no Memory API release run with a Linux archive left (they expire after 14 days):" \
      "run Actions → Memory API release in xfabric-sec/olyvr, then rerun, or set MEMORY_RUN"
    echo "MEMORY_RUN: $MEMORY_RUN, the newest Memory API release run ($(gh api "repos/xfabric-sec/olyvr/actions/runs/$MEMORY_RUN" \
      -q '"\(.head_branch), \(.created_at[:10])"')); set MEMORY_RUN to pin another"
  fi
fi
if [ -n "$MEMORY_ARCHIVE" ]; then
  # Keyed on the release tag in the name (teammind-stage.sh reads it with the same pattern), not the file: once it is
  # staged, the file may go, and a rerun that changes something else doesn't need it.
  [[ $(basename "$MEMORY_ARCHIVE") =~ ^reasonara-memory-(v[0-9]+\.[0-9]+\.[0-9]+(-[a-z]+\.[0-9]+)?)-linux-x86_64\.tar\.gz$ ]] \
    || die "MEMORY_ARCHIVE is reasonara-memory-<tag>-linux-x86_64.tar.gz, named as it was sent"
  stage_key="memory_archive=${BASH_REMATCH[1]} olyvr_run=${OLYVR_RUN:-}"
else
  stage_key="memory_run=${MEMORY_RUN:-} olyvr_run=${OLYVR_RUN:-}"
fi
if [ -n "${ARTIFACTS:-}" ]; then
  [[ -n ${ARTIFACTS_SHA256:-} && -n ${MEMORY_RELEASE:-} ]] || die "with ARTIFACTS, set ARTIFACTS_SHA256 and MEMORY_RELEASE"
  echo "using ARTIFACTS from $CONF"
elif [ -f "$bundle_vars" ] && grep -qxF "# $stage_key" "$bundle_vars"; then
  echo "already staged ($stage_key)"
else
  [ -n "$OLYVR_TRACK" ] || [ -n "${OLYVR_RUN:-}" ] || die "OLYVR_TRACK=\"\" needs OLYVR_RUN (a Release run id)"
  case $CLOUD in
    azure) storage_account "$BUNDLE_STORAGE_ACCOUNT" "$BUNDLE_RESOURCE_GROUP" "$BUNDLE_BUCKET"
           bundle_dest="https://$BUNDLE_STORAGE_ACCOUNT.blob.core.windows.net/$BUNDLE_BUCKET/teammind" ;;
    gcp) make_bucket "$BUNDLE_BUCKET"; bundle_dest="gs://$BUNDLE_BUCKET/teammind" ;;
    aws) make_bucket "$BUNDLE_BUCKET"; bundle_dest="s3://$BUNDLE_BUCKET/teammind" ;;
  esac
  if [ -n "$MEMORY_ARCHIVE" ]; then
    [ -f "$MEMORY_ARCHIVE" ] || die "MEMORY_ARCHIVE: no file at $MEMORY_ARCHIVE"
    # A compiled archive carries no Python source; a source archive never goes to a client.
    tar -tzf "$MEMORY_ARCHIVE" reasonara-memory/COMPILED >/dev/null 2>&1 \
      || die "MEMORY_ARCHIVE $MEMORY_ARCHIVE isn't a compiled Memory API release (no reasonara-memory/COMPILED)"
    args=(--memory "$MEMORY_ARCHIVE")
  else
    args=(--memory-run "$MEMORY_RUN")
  fi
  [ -n "$OLYVR_TRACK" ] || args+=(--olyvr-run "$OLYVR_RUN")
  out=$("$HERE/operator/teammind-stage.sh" "${args[@]}" "$bundle_dest" | tee /dev/stderr)
  { echo "# $stage_key"; printf '%s\n' "$out" | grep -E '^(artifacts|artifacts_sha256|memory_release) +='; } > "$bundle_vars"
fi
if [ -z "${ARTIFACTS:-}" ]; then
  val() { sed -n "s/^$1 *= *\"\(.*\)\"$/\1/p" "$bundle_vars"; }
  ARTIFACTS=$(val artifacts); ARTIFACTS_SHA256=$(val artifacts_sha256); MEMORY_RELEASE=$(val memory_release)
  [[ -n $ARTIFACTS && -n $ARTIFACTS_SHA256 && -n $MEMORY_RELEASE ]] || die "can't read $bundle_vars"
fi

# ---------- the model key ----------
say "The model key ($LLM_KEY_SECRET) and the model ($LLM_MODEL)"
if [ "$CLOUD" = azure ]; then
  if az keyvault show -n "$KEY_VAULT" -g "$KEY_VAULT_RESOURCE_GROUP" >/dev/null 2>&1; then echo "Key Vault $KEY_VAULT exists"
  else
    echo "making Key Vault $KEY_VAULT"
    az keyvault create -n "$KEY_VAULT" -g "$KEY_VAULT_RESOURCE_GROUP" -l "$REGION" --enable-rbac-authorization true -o none \
      || die "can't make Key Vault $KEY_VAULT (names are global, and a deleted vault keeps its name until purged): set KEY_VAULT"
  fi
  [ "$(az keyvault show -n "$KEY_VAULT" -g "$KEY_VAULT_RESOURCE_GROUP" --query properties.enableRbacAuthorization -o tsv)" = true ] \
    || die "Key Vault $KEY_VAULT uses access policies; the server's identity is granted by RBAC: use a vault in RBAC mode"
  with_role "Key Vault Secrets Officer" "$(az keyvault show -n "$KEY_VAULT" -g "$KEY_VAULT_RESOURCE_GROUP" --query id -o tsv)" \
    az keyvault secret list --vault-name "$KEY_VAULT" --maxresults 1
fi
read_key() {
  case $CLOUD in
    gcp) gcloud secrets versions access latest --secret "$LLM_KEY_SECRET" --project "$PROJECT" 2>/dev/null ;;
    aws) aws secretsmanager get-secret-value --secret-id "$LLM_KEY_SECRET" --region "$REGION" \
           --query SecretString --output text 2>/dev/null ;;
    azure) az keyvault secret show --vault-name "$KEY_VAULT" -n "$LLM_KEY_SECRET" --query value -o tsv 2>/dev/null ;;
  esac
}
if ! key=$(read_key) || [ -z "$key" ]; then
  read -rsp "The model endpoint's API key (not echoed; stored as $LLM_KEY_SECRET): " key; echo
  [ -n "$key" ] || die "no key given"
  case $CLOUD in
    gcp) printf '%s' "$key" | gcloud secrets create "$LLM_KEY_SECRET" --data-file=- --project "$PROJECT" ;;
    aws) aws secretsmanager create-secret --name "$LLM_KEY_SECRET" --region "$REGION" \
           --secret-string "file:///dev/stdin" <<<"$key" >/dev/null ;;
    azure) printf '%s' "$key" | az keyvault secret set --vault-name "$KEY_VAULT" -n "$LLM_KEY_SECRET" --file /dev/stdin -o none ;;
  esac
  echo "stored $LLM_KEY_SECRET"
fi
models=$(curl -sf -H @<(printf "Authorization: Bearer %s\n" "$key") "${LLM_BASE_URL%/}/models") \
  || die "the endpoint didn't answer: ${LLM_BASE_URL%/}/models"
unset key
printf '%s' "$models" | jq -e --arg m "$LLM_MODEL" '.data[] | select(.id == $m)' >/dev/null \
  || die "the endpoint doesn't list $LLM_MODEL. It lists: $(printf '%s' "$models" | jq -r '[.data[].id] | join(", ")')"
echo "the endpoint lists $LLM_MODEL"

# ---------- the variables ----------
say "Writing $CLOUD/$NAME.tfvars"
if [ -z "${ADMIN_CIDRS:-}" ]; then
  me=$(curl -sf https://checkip.amazonaws.com | tr -d '[:space:]') || die "can't find this machine's address: set ADMIN_CIDRS"
  ADMIN_CIDRS="$me/32"
  [ "$CLOUD" != gcp ] || ADMIN_CIDRS="$ADMIN_CIDRS 35.235.240.0/20"   # IAP tunnels (gcloud compute ssh --tunnel-through-iap)
  echo "admin_cidrs: $ADMIN_CIDRS (behind WARP the address rotates: list every egress address in ADMIN_CIDRS)"
fi
[ -n "$READER_CIDRS" ] || die "READER_CIDRS is required"
hcl_list() { local out="" x; for x in $1; do out="$out\"$x\", "; done; printf '[%s]' "${out%, }"; }
tfvars=$ROOT/$NAME.tfvars
[ ! -f "$tfvars" ] || cp "$tfvars" "$tfvars.bak"
{
  echo "# Written by operator/teammind-prepare.sh from $(basename "$CONF"); edit that file and rerun instead."
  echo "name = \"$NAME\""
  case $CLOUD in
    gcp) printf 'project = "%s"\nregion  = "%s"\nzone    = "%s"\n' "$PROJECT" "$REGION" "$ZONE" ;;
    aws)
      echo "region = \"$REGION\""
      [ -z "${VPC_ID:-}" ] || echo "vpc_id = \"$VPC_ID\""
      [ -z "${SUBNET_ID:-}" ] || echo "subnet_id = \"$SUBNET_ID\"" ;;
    azure)
      printf 'subscription_id = "%s"\nlocation        = "%s"\nresource_group  = "%s"\n' \
        "$SUBSCRIPTION_ID" "$REGION" "$RESOURCE_GROUP"
      printf 'key_vault                = "%s"\nkey_vault_resource_group = "%s"\nartifacts_resource_group = "%s"\n' \
        "$KEY_VAULT" "$KEY_VAULT_RESOURCE_GROUP" "$BUNDLE_RESOURCE_GROUP"
      [ -z "${DNS_ZONE:-}" ] || echo "dns_zone_resource_group  = \"$DNS_ZONE_RESOURCE_GROUP\"" ;;
  esac
  printf '\nartifacts        = "%s"\nartifacts_sha256 = "%s"\nmemory_release   = "%s"\nolyvr_track      = "%s"\n' \
    "$ARTIFACTS" "$ARTIFACTS_SHA256" "$MEMORY_RELEASE" "$OLYVR_TRACK"
  printf '\nllm_base_url   = "%s"\nllm_model      = "%s"\nllm_key_secret = "%s"\n' "$LLM_BASE_URL" "$LLM_MODEL" "$LLM_KEY_SECRET"
  printf '\ntls_mode   = "%s"\ngate_port  = %s\n' "$TLS_MODE" "$GATE_PORT"
  [ -z "${DOMAIN:-}" ] || echo "domain     = \"$DOMAIN\""
  [ -z "${ACME_EMAIL:-}" ] || echo "acme_email = \"$ACME_EMAIL\""
  [ -z "${DNS_ZONE:-}" ] || echo "dns_zone   = \"$DNS_ZONE\""
  [ -z "${TLS_SECRET:-}" ] || echo "tls_secret = \"$TLS_SECRET\""
  printf '\nadmin_cidrs            = %s\nreader_cidrs           = %s\nallow_public_readers   = %s\n' \
    "$(hcl_list "$ADMIN_CIDRS")" "$(hcl_list "$READER_CIDRS")" "$ALLOW_PUBLIC_READERS"
  printf 'ssh_user               = "%s"\nssh_public_key         = "%s"\nready_private_key_file = "%s"\n' \
    "$SSH_USER" "$(tr -d '\n' < "$SSH_PUBLIC_KEY_FILE")" "$SSH_PRIVATE_KEY_FILE"
  printf '\nbackup_bucket         = "%s"\nbackup_age_recipients = ["%s", "%s"]\n' \
    "$BACKUP_BUCKET" "$AGE_RECIPIENT" "$BREAKGLASS_RECIPIENT"
  [ "$CLOUD" != azure ] || printf 'backup_storage_account = "%s"\nbackup_resource_group  = "%s"\n' \
    "$BACKUP_STORAGE_ACCOUNT" "$BACKUP_RESOURCE_GROUP"
  [ -z "${GRAFANA_SECRET:-}" ] || echo "grafana_secret        = \"$GRAFANA_SECRET\""
  printf '\nmachine_type = "%s"\ndisk_gb      = %s\n' "$MACHINE_TYPE" "$DISK_GB"
  [[ $CLOUD = aws && -n ${VPC_ID:-} ]] || echo "vpc_cidr     = \"$VPC_CIDR\""
} > "$tfvars"

# ---------- the server root ----------
say "terraform init for $NAME"
cd "$ROOT"
export TF_DATA_DIR=$SERVER_DATA_DIR
terraform init -input=false -reconfigure -backend-config="$NAME.backend.tfvars" >/dev/null
terraform validate >/dev/null

# letsencrypt with the zone elsewhere: the A record must exist before the VM asks for the certificate.
if [ "$TLS_MODE" = letsencrypt ] && [ -z "${DNS_ZONE:-}" ]; then
  say "The server's address, for the DNS record of $DOMAIN"
  case $CLOUD in gcp) addr=google_compute_address.this ;; aws) addr=aws_eip.this ;; azure) addr=azurerm_public_ip.this ;; esac
  terraform apply -var-file="$NAME.tfvars" -target="$addr"
  ip=$(terraform state show -no-color "$addr" | sed -n 's/^ *\(address\|public_ip\|ip_address\) *= *"\([0-9.]*\)"$/\2/p' | head -n1)
  [ -n "$ip" ] || die "can't read the address from $addr"
  if [ "$(dig +short @1.1.1.1 A "$DOMAIN" | tail -n1)" = "$ip" ]; then
    echo "$DOMAIN already points at $ip"
  else
    echo
    echo "ADD THE DNS RECORD FIRST:  $DOMAIN  A  $ip"
    echo "  (for olyvr.ai or cielara-dev.net: a PR to xfabric-sec/dns; it applies on merge)"
    echo "  Check with: dig +short $DOMAIN    then run the apply below."
  fi
fi

cat <<EOF

Ready. Next:

  cd $ROOT
  export TF_DATA_DIR=$SERVER_DATA_DIR
  terraform apply -var-file=$NAME.tfvars          # 15 to 25 minutes; it waits until the server is ready
  $HERE/operator/teammind-finish.sh $CONF
EOF
