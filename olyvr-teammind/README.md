# A TeamMind server from Terraform

One `terraform apply` launches a VM on Google Cloud, AWS or Azure and, inside it, installs PostgreSQL 16
with pgvector, runs Olyvr headless (the newest public beta AppImage by default, or a staged bundle's: "The bundle" below) with the memory server on PostgreSQL behind
its gate, sets up TLS, makes the reader token, and prints the TeamMind URL. The apply waits until the VM
reports ready and fails, with the bootstrap log's tail, when it doesn't.

An Ubuntu 24.04 server that already exists (DigitalOcean, Hostinger, Hetzner, an office machine) gets the same setup
without Terraform: "An existing server" below.

```
olyvr-teammind/
├─ bootstrap/            the in-VM setup, shared by the three clouds
│  ├─ bootstrap.sh       every step, idempotent; markers hold a digest of each step's inputs
│  ├─ cloud-init.yaml.tftpl  what the VM boots with: the inputs file and these scripts
│  ├─ olyvr.service, olyvr-memory.logrotate, certbot-deploy.sh
│  ├─ teammind-check.sh  health and readiness (installed from the bundle)
│  ├─ teammind-preflight.sh  whether an existing server can take TeamMind (CLOUD=host)
│  ├─ teammind-backup.sh, teammind-restore.sh, teammind-check-sftp.sh   installed from the bundle, not user data
│  ├─ teammind-sandbox.sh  what Olyvr's sandbox needs on the server (from the bundle too)
│  ├─ teammind-monitoring.sh  Grafana Alloy: metrics and logs to Grafana Cloud (from the bundle too)
│  └─ wait-ready.sh      the readiness check Terraform runs from your machine
├─ operator/             run on your machine, never on the server
│  ├─ teammind-prepare.sh  everything before the apply, from one settings file (teammind.conf.example on GCP, teammind.conf.aws.example on AWS, teammind.conf.azure.example on Azure)
│  ├─ teammind-finish.sh   everything after it: signing key, reader token, checks
│  ├─ teammind-host.sh   an existing server, over ssh, from teammind.conf.host.example
│  ├─ teammind-unpack.py checks a backup set's signature and digests and streams it, decrypted, to teammind-restore
│  ├─ teammind-stage.sh  stages the bundle a server installs
│  └─ teammind-pull.sh   pulls the encrypted sets to a PC or NAS
├─ gcp/  aws/  azure/    one root per cloud; variables.tf, common.tf and outputs.tf are identical copies
│  ├─ backend.tf         where the state lives (backend.hcl.example; see "State")
│  └─ backups/           the durable bucket, its own root, applied once per environment
│                        (azure/ and azure/backups/ also have terraform.tfvars.example, to apply without the scripts)
├─ host/                 existing servers' settings, staged bundles and pinned host keys (git-ignored)
└─ monitoring/           Grafana Cloud alerts, PagerDuty and the outside checks, for every server (state in GCS)
```

Backups are planned in [docs/teammind-backup-recovery.md](docs/teammind-backup-recovery.md), monitoring in
[docs/teammind-monitoring.md](docs/teammind-monitoring.md).

## Quick start: two scripts and the apply

On Google Cloud, AWS or Azure, the steps in "State" and "Before the first apply" are scripted. Fill in one settings file per
server, then:

```bash
cp operator/teammind.conf.example gcp/<name>.conf && $EDITOR gcp/<name>.conf   # git-ignored
operator/teammind-prepare.sh gcp/<name>.conf
cd gcp && export TF_DATA_DIR=.terraform-<name>
terraform apply -var-file=<name>.tfvars
../operator/teammind-finish.sh <name>.conf
```

On AWS, start from `operator/teammind.conf.aws.example` (its defaults are AWS's: `us-east-1`, `t3.large`, Secrets
Manager, Route 53) and use `aws/` in place of `gcp/`. On Azure, start from `operator/teammind.conf.azure.example`
(`eastus2`, `Standard_B2ms`, Key Vault) and use `azure/`; `az login` first. There the script also makes the resource
groups, the state and bundle storage accounts and the Key Vault (RBAC mode) when they are missing, and when your login
lacks Storage Blob Data Contributor on those accounts or Key Vault Secrets Officer on the vault, gives it to your user
(which takes Owner or User Access Administrator); the backup account comes from `azure/backups/` as on the other
clouds. State, vault, backups and bundle go in `<NAME>-data`, apart from the server's own group, so deleting the
server's group never takes the backups. Storage account and
vault names are global: the defaults derive them from `NAME`.

`teammind-prepare.sh` checks your tools and cloud login (`gcloud auth login` plus `gcloud auth application-default
login`, `aws sso login` with `AWS_PROFILE`, or `az login`), turns on the
Google Cloud APIs, makes the state and bundle buckets, writes `<name>.backend.tfvars` for the server and the backups
root, applies the backups root, makes your age key and the break-glass key (move that one offline), stages the bundle
from `TEAMMIND_INSTALLER` ("The bundle", below), stores the
model key (it asks for it when the secret is missing; not with an empty `LLM_BASE_URL` or `LLM_KEY_SECRET`) and checks
the endpoint lists the model, writes
`<name>.tfvars`, and runs `terraform init`. With `letsencrypt` and DNS elsewhere, it creates the server's address
first and prints the A record to add before the apply. Rerun it after changing the settings file; it skips what
exists and restages only when the installer changes.

`teammind-finish.sh` adds the server's backup signing key to `~/.config/teammind/allowed_signers`, saves the reader
token to `~/.config/teammind/<name>.token` (mode 600), runs `teammind-check` on the VM and the gate check from your
machine, and with `BROWSER_SESSION=1` turns on browser access to the server's Olyvr.

## An existing server

The simplest way needs no checkout of this repository. Download TeamMind from your account at
[olyvr.ai/account](https://olyvr.ai/account/#teammind) (your account needs TeamMind access), compare the file's
SHA-256 with the one shown there, extract it on the server and run `sudo ./install.sh`. The download holds Olyvr, the
memory API and these bootstrap scripts, so there is nothing else to fetch or set.

To drive the setup from your own machine instead, with your own settings, use the scripts here.
A server someone already has, an Ubuntu 24.04 VM at DigitalOcean, Hostinger, Hetzner or in an office, gets the
same bootstrap with `CLOUD=host`. Nothing is created: the server, its address, its DNS record and its firewall stay
its owner's. From your machine:

```bash
cp operator/teammind.conf.host.example host/<name>.conf && $EDITOR host/<name>.conf   # git-ignored
operator/teammind-host.sh host/<name>.conf
```

`HOST` is the server's address or its alias in `~/.ssh/config`, `SSH_USER` a user with sudo without a password
(default: the one ssh uses). Readers and the A record need the public address: when `HOST` reaches the server by a
private one (a VPN), set `PUBLIC_IP`. The script:

1. checks the server's host key against `host/.known-hosts/<name>` and checks sudo. Write that file before the first
   run from the server's console, not the network: `cat /etc/ssh/ssh_host_ed25519_key.pub` there, then
   `echo '<address> <key>' > host/.known-hosts/<name>` here (the script prints the exact line it expects). Without
   the file it stops, unless `TRUST_FIRST_CONTACT=1`, which pins the key that answers first: only for a server you
   just made on a network you trust. After rebuilding the server, put its new key there the same way;
2. runs `bootstrap/teammind-preflight.sh` on the server, before anything of ours is there. It refuses anything but
   Ubuntu 24.04 on x86_64 in a full VM (not an OpenVZ or LXC container), under 4 GB of memory or 20 GB free, the
   gate port, 9420 or (letsencrypt) 80 in use, with letsencrypt a web server (apache2, nginx, caddy…) enabled to take 80 back at boot, since renewals need it twice a day, PostgreSQL other than an empty 16/main on 5432, and an `olyvr` user it
   didn't make; it warns under 8 GB without swap, and when `ufw` blocks a port TeamMind needs. It never changes a
   firewall: open 22 to you, the gate port to readers and, with letsencrypt, 80 to everyone, in the provider's
   firewall and in `ufw` if it is on. `HOST_FORCE=1` lets a PostgreSQL 16 holding other databases through; the
   bootstrap then adds its database and leaves the cluster's `listen_addresses` and `shared_buffers` alone;
3. makes the age keys if missing, and checks the model with its key;
4. stages the bundle into `host/bundles/`, with `teammind-prepare.sh`'s reuse rule;
5. copies `bootstrap/` to `/opt/olyvr/bootstrap/` and the bundle to `/opt/olyvr/staged/`, unpacked by root so the
   files are root's whatever their uid here;
6. writes the secrets to `/etc/olyvr/secrets/<name>` (root, 600: `LLM_KEY_FILE`, `TLS_PEM_FILE`,
   `BACKUP_REMOTES_FILE`, `GRAFANA_ENV_FILE`; with no `LLM_KEY_FILE` the key on the server is kept, or it asks; no
   key at all with an empty `LLM_BASE_URL` or `LLM_KEY_SECRET`) and
   `/etc/olyvr/bootstrap.env`;
7. with letsencrypt, checks `DOMAIN` resolves to the server, or prints the record to add;
8. runs `bootstrap.sh` as the transient unit `teammind-bootstrap` (a dropped ssh doesn't stop it; a run still going
   is followed, not started again), follows its log and waits for the ready marker;
9. runs `teammind-finish.sh`.

A host has no bucket of its own: set `BACKUP_TARGETS` with the rclone remotes they name in `BACKUP_REMOTES_FILE` (an
SFTP host, a bucket with a key), or `PULL_SSH_PUBLIC_KEY` for a PC that pulls (the server keeps 7 days of sets), or
both; the bootstrap refuses a host with neither. To change the server, edit the settings and rerun the script: the bootstrap
redoes only the steps whose inputs changed ("Changing a running server"), a new key file included.

**From Windows**, without WSL: `operator\teammind-host.ps1` takes the same settings file and needs only what Windows 10
and 11 ship (ssh, scp, tar, curl), plus `age-keygen.exe` once to make the backup keys (`winget install FiloSottile.age`):

```powershell
git clone -c core.autocrlf=false https://github.com/causal-dynamics-lab/terraform.git; cd terraform\olyvr-teammind
copy operator\teammind.conf.host.example host\teammind.conf; notepad host\teammind.conf
powershell -ExecutionPolicy Bypass -File operator\teammind-host.ps1 host\teammind.conf
```

It checks the host key and sudo, runs the preflight, and makes the age keys on Windows (only their public halves go to
the server). It installs `jq`, `curl` and `dig` on the server if they're missing, then copies the scripts, the settings
and the files they name to `~/.teammind/<name>/` (mode 700). There it runs `teammind-host.sh` with `HOST=local`: the
same steps, without ssh, staging the bundle straight into `/opt/olyvr/staged` (only the current one is kept). Finally
it brings the reader token and the signing key back to `%USERPROFILE%\.config\teammind\` and deletes the secret files
and the archive from the server. It checks the gate from Windows too, as readers reach it, while the server checks
its own through 127.0.0.1. The memory engine comes from `TEAMMIND_INSTALLER`.
`.gitattributes` keeps the scripts' line endings Unix in a Windows checkout, and the script refuses CRLF ones.

There is no destroy. To give the server back as it was: `systemctl disable --now olyvr`, remove `olyvr.service`,
`/opt/olyvr`, `/var/lib/olyvr`, `/etc/olyvr`, `/var/backups/teammind`, the `olyvr` and `teammind-pull` users, the
cron files `/etc/cron.d/teammind-*`, `/etc/logrotate.d/olyvr-memory`, and the `teammind` database and role
(`DROP DATABASE teammind; DROP ROLE teammind;`), and PostgreSQL itself if it came with TeamMind. Set up from Windows,
also the ssh user's `~/.teammind/<name>/`.

## State

Every root keeps its state in its cloud's own storage: a GCS bucket (`gcp`), an S3 bucket with `use_lockfile`
(`aws`, Terraform 1.11 or newer), an Azure Storage container read with your Entra ID login (`azure`). Make the
bucket once, versioned and private, copy `backend.hcl.example` to `backend.hcl` (git-ignored) in each root, fill
it in, and initialise with it. Give every server its own key (the server's `name` in it, as the example does) and
every environment's backups root its own: two servers on one key share one state, so applying the second plans to
replace the first's VM.

```bash
cp backend.hcl.example backend.hcl && $EDITOR backend.hcl
terraform init -backend-config=backend.hcl
```

The state holds the VM's user data and resource IDs, never a secret value (those stay in the secret store), but
keep the bucket private all the same. Use a bucket of its own, not the backup bucket.

**Several servers from one root.** One `backend.hcl` and one `terraform.tfvars` serve one server. For more, keep a
git-ignored pair per server, `<server>.backend.tfvars` and `<server>.tfvars`, and a Terraform data directory per
server, so one server's `init` never switches another's backend:

```bash
export TF_DATA_DIR=.terraform-<server>      # the backups root gets its own too
terraform init -reconfigure -backend-config=<server>.backend.tfvars
terraform apply -var-file=<server>.tfvars
```

The readiness check keeps the VM's host key in `.terraform/teammind-known-hosts`, which doesn't follow `TF_DATA_DIR`:
run one server's apply at a time.

## Before the first apply

1. **The backup bucket**, once per environment: `cd <cloud>/backups && terraform apply`. It has versioning,
   90-day retention and `prevent_destroy`, in its own root so the server's `destroy` never touches it.
2. **Secrets, in the cloud's secret store** (Secret Manager, Secrets Manager, Key Vault in RBAC mode).
   Terraform takes only their names; the VM's identity reads them. Put the values there first:
   - `llm_key_secret`: the API key of the model endpoint (leave the variable empty for an endpoint without one, or
     when there is no `llm_base_url`).
   - `tls_secret` (only for `tls_mode = provided`): the PEM private key followed by the certificate chain.
3. **Backup keys** (see "Backups" below): `age-keygen -o age.key` on your machine, twice (yours, and a break-glass
   copy kept offline); their public halves (`age-keygen -y age.key`) go in `backup_age_recipients`. Keep the private
   keys in the password manager: without one, no backup can be read.
4. **The bundle to run.** `artifacts`, `artifacts_sha256` and `memory_release`, as `operator/teammind-stage.sh`
   prints them ("The bundle", below). The host pins that memory release and is never offered an update.
5. **A model, or none yet.** `llm_base_url` and `llm_model`: an OpenAI-compatible endpoint that lists that
   model. The bootstrap then fails if the memory API comes up without it, because a server that answers by
   keywords only would otherwise look healthy. Both are optional: with no `llm_base_url` the server comes up
   with no model and no key in `olyvr.env` (the memory API answers by keywords, and `teammind-check --health` doesn't
   count the model; readiness, plain `teammind-check`, reports "no model yet" until one is set up). Afterwards someone signs in to a subscription (or saves an API key) in the server's Olyvr
   Settings, and `sudo systemctl restart olyvr` gives the memory API that model. This is the way to run on a
   subscription: an `OLYVR_MODEL_KEY` left in the env would only be one more key to rotate.
6. **DNS.** `tls_mode = letsencrypt` needs `domain` and `acme_email`. With `dns_zone` (a zone this cloud
   account manages) the apply creates the A record before the VM, and the VM waits for it before asking for a
   certificate. For a zone managed elsewhere, leave `dns_zone` empty: apply with `self_signed`, add the record
   to the printed `public_ip` by hand, then set `letsencrypt` in `terraform.tfvars` and apply (which opens
   port 80 for the ACME challenge), and rerun the bootstrap with the same values (below).
7. **Who may read.** `reader_cidrs` has no default: name the office and VPN ranges readers come from.
   The gate speaks HTTPS only and answers nothing without a valid reader token, but a port open to
   the internet is still that; `allow_public_readers = true` is the explicit opt-in for `0.0.0.0/0`.
   (`OLYVR_REQUIRE_ACCOUNT=0` on the VM concerns the backend's loopback API only, which the firewall
   never exposes; the gate's token check is separate and always on.)
8. **ssh.** `ssh_public_key` goes into `ssh_user`'s `authorized_keys`. The readiness check connects from
   the machine running Terraform with `ready_private_key_file` (or ssh-agent), so that machine's address
   must be in `admin_cidrs`. `ready_check = false` skips it for a pipeline that can't ssh; then the apply only
   provisions, and `status_command` tells readiness.

### Olyvr: the public track or the bundle

`olyvr_track` (default `beta`) makes the VM download Olyvr itself: the newest AppImage of that public track, from
the update service's feed (`https://olyvr.ai/updates/feed/<track>/latest-linux.yml`), checked against the SHA-512 the
feed gives. `stable` follows stable releases. Every rerun of the bootstrap reads the feed again, so a rerun (or a
replaced VM) moves to the track's newest release; `teammind-check` and the end of the bootstrap log print the version
installed. Set `olyvr_track = ""` to pin Olyvr to the AppImage in the bundle instead. Dev builds aren't offered: the
update service doesn't hand them to a server.

The memory API and the backup tools come from the bundle either way: the update service hands memory API releases to
licensed Olyvrs only, and the server runs without a licence. With `olyvr_track` set, a bundle without Olyvr is
enough: `teammind-stage.sh --installer <file> <dest>` (no `--with-olyvr`) stages one under
`<dest>/memory-<tag>/`.

### The bundle

The VM installs built files: Olyvr's Linux AppImage and the memory API's `linux-x86_64` archive, for the tag
`memory_release` names. Both are in the TeamMind download from your account at
[olyvr.ai/account](https://olyvr.ai/account/#teammind) (`olyvr-teammind-<version>-linux-x86_64.tar.gz`; your account
needs TeamMind access). `teammind-prepare.sh` and `teammind-host.sh` stage from it when `TEAMMIND_INSTALLER` names it.
To stage by hand, give it to `operator/teammind-stage.sh`: it checks what it takes against the download's
`SHA256SUMS`, adds the backup tools from this folder and a `BUNDLE` file saying what went in, writes `SHA256SUMS`,
uploads `<dest>/<track>-<version>/` (or `<dest>/memory-<tag>/` without Olyvr) and prints the variables:

```bash
olyvr-teammind/operator/teammind-stage.sh --installer <file> --with-olyvr s3://<bucket>/teammind
# artifacts        = "s3://<bucket>/teammind/beta-<version>"
# artifacts_sha256 = "<SHA-256 of its SHA256SUMS>"
# memory_release   = "v0.4.0-beta.35"
```

The bootstrap checks `SHA256SUMS` against `artifacts_sha256` and every file against `SHA256SUMS` before unpacking
it, refuses a bundle whose memory release isn't `memory_release`, unpacks the AppImage's `resources/backend` and
`resources/workspace` to `/opt/olyvr/app` (`olyvr.service` runs its `olyvr-backend`), and gives the
memory API the archive as its source. `teammind-check` prints the bundle a server runs. On AWS an `s3://` folder
is read with the VM's identity, which gets `s3:GetObject` on that folder only. On Google Cloud a `gs://` folder is
too, with `roles/storage.objectViewer` conditioned on that folder; the bucket needs uniform bucket-level access, and
the plan fails without it. On Azure an `https://<account>.blob.core.windows.net/<container>/…` folder is read with
the VM's identity too, which gets *Storage Blob Data Reader* on that container (the account is looked up in
`artifacts_resource_group`, by default `backup_resource_group`; staging there needs *Storage Blob Data Contributor*
for your `az login`). Elsewhere use a public `https://` URL. Each root accepts only the schemes its cloud reads. Use a
bucket (storage account) of its own, not the backup bucket: that one expires objects after 90 days, and a rerun or a
replaced VM reads the bundle again.

**Switching builds**: stage the other build under the same `<dest>`. On the VM, set the printed `ARTIFACTS` and `ARTIFACTS_SHA256` in
`/etc/olyvr/bootstrap.env` and run `sudo /opt/olyvr/bootstrap.sh`: Olyvr and the memory API are replaced, the
database and the tokens stay. Put the same values in `terraform.tfvars` too, so a replaced VM gets that bundle
(on AWS the VM may read any bundle under `<dest>`; on AWS and Azure a changed user data is ignored rather than
restarting or replacing the VM; on Google Cloud it updates the metadata in place, which a running VM doesn't reread). Or `terraform apply -replace=<the vm resource>` for a fresh VM on it.

## Apply

```bash
cd olyvr-teammind/gcp          # or aws, azure
$EDITOR terraform.tfvars       # the variables in variables.tf and main.tf; tfvars files are git-ignored
terraform init -backend-config=backend.hcl
terraform apply
```

Outputs: `teammind_url` (what readers paste as the TeamMind address), `public_ip`, `ssh`, `token_command`,
`status_command` and `signing_key_command` (this server's backup signing key, as an `allowed_signers` line; the
readiness check prints it too). The reader token is not an output: it would sit in plain text in the state file.
Read it with the printed command (`sudo cat /etc/olyvr/teammind-token`) and hand it out with the URL.
Readers of a `self_signed` server pin its certificate on first use, as ssh does with host keys.

The apply takes 15 to 25 minutes; the memory API's environment (torch and friends) is most of it. Follow
along with `ssh … sudo tail -f /var/log/teammind-bootstrap.log`.

## Per-cloud extras

| Cloud | Extra variables | Identity |
| --- | --- | --- |
| GCP | `project`, `region`, `zone` | a service account: `secretAccessor` on each named secret, `objectCreator` on the bucket. The VM sits in a VPC network of its own, `<name>-vpc` with the subnetwork `<name>-subnet` (the first `/24` of `vpc_cidr`), since the project's `default` network allows ssh from anywhere |
| AWS | `region`; optional `availability_zone`, or `vpc_id` and `subnet_id` for an existing VPC. Without `vpc_id` the server gets a VPC of its own, `<name>-vpc`: one public `/24` subnet routed to an internet gateway, nothing else | an instance profile: `GetSecretValue` on the named secrets, `PutObject` on the bucket. The bootstrap installs the AWS CLI after checking Amazon's signature with the key in `bootstrap/aws-cli.pub.asc` |
| Azure | `subscription_id`, `location`, `key_vault`, `key_vault_resource_group`, `backup_storage_account`, `backup_resource_group`, `dns_zone_resource_group`; optional `resource_group` to put the server in an existing resource group instead of a new one named `name`, and `artifacts_resource_group` for a Blob bundle | a system-assigned identity: *Key Vault Secrets User* on each named secret (not the vault), a custom role on the container that reads and writes blobs but never deletes them, *Storage Blob Data Reader* on a Blob bundle's container. The VM sits in a virtual network of its own, `<name>-vnet` on `vpc_cidr`, with the subnet `<name>-subnet` (its first `/24`) |

Every cloud gives the server a network of its own on `vpc_cidr` (default `10.80.0.0/16`; the server's subnet is its first `/24`), where nothing else runs and its firewall rules are the only way in. On AWS, `vpc_id` uses an existing VPC instead.

Machine sizes that match the dogfood server: `e2-standard-2`, `t3.large`, `Standard_B2ms`.

**Notes from the first applies:**

- **`admin_cidrs` behind a rotating egress.** The readiness check connects over ssh from the machine running
  Terraform. Behind Cloudflare WARP that address rotates among several; list all of them, or the check times out.
- **Merge DNS first.** With `letsencrypt` and a zone managed elsewhere, merge the record before the full apply;
  otherwise the VM waits for the name, the readiness check can time out, and the bootstrap needs a rerun.
- **GCP: an expired application-default login** (`invalid_rapt`). Run with
  `GOOGLE_OAUTH_ACCESS_TOKEN=$(gcloud auth print-access-token)`. That token lasts an hour, so an apply that waits
  longer can't save its state: it writes `errored.tfstate` and leaves the GCS lock. `terraform force-unlock <id>`
  (the lock object's generation), then `terraform state push errored.tfstate`.
- **The model id must be listed today.** A model the endpoint drops fails the bootstrap's model check; check
  `<llm_base_url>/models` before an apply (or deploy with no `llm_base_url` and set the model up in Olyvr).

## Changing a running server

Cloud-init reads user data once, so a changed variable doesn't reach a running VM. Either replace the VM
(`terraform apply -replace=<the vm resource>`; the readiness check runs again), or on the VM edit
`/etc/olyvr/bootstrap.env` and run `sudo /opt/olyvr/bootstrap.sh`. Each step keeps a digest of its inputs
and redoes itself when they change:

| Changed | What the rerun does |
| --- | --- |
| `ARTIFACTS`, `ARTIFACTS_SHA256` | stops Olyvr, unpacks the bundle's AppImage and tools, replaces the memory API's source and venv, starts it |
| `OLYVR_TRACK`, or a newer release on that track | stops Olyvr, unpacks the track's newest AppImage (and the bundle's tools), starts it. A rerun with nothing else changed is how a server updates Olyvr. A release that changes the database copies it first, many minutes on a big one; the bootstrap waits while it keeps writing, two hours at most |
| `MEMORY_RELEASE` (with a bundle holding it) | stops the memory API, removes its venv and installs again |
| `LLM_*`, or the key's secret value | rewrites `olyvr.env` and restarts Olyvr (the memory process gets its model when it starts). An empty `LLM_BASE_URL` takes `OLYVR_MODEL_*` out of it |
| `TLS_MODE`, `DOMAIN`, `ACME_EMAIL`, or the provided pair's secret | gets the certificate again and re-saves it through the local API, which restarts the gate |
| `GRAFANA_SECRET`, or the secret's value | rewrites `/etc/olyvr/grafana.env` and Alloy's config, restarts Alloy |
| the PostgreSQL password, the tokens | never: made once. Rotate the reader token through the local API (next row) |

A failed bootstrap leaves the VM up with the log in `/var/log/teammind-bootstrap.log`; fix the cause and run it
again. No step is destructive on a rerun.

The bootstrap runs as root, so it refuses to run when it, a file beside it, or a folder above it is not root's or is
writable by others. `/opt/olyvr` was `olyvr`'s own (mode 700) on servers set up before this check: the next run gives
it to root (`root:olyvr`, 750), so the `olyvr` user can no longer swap the scripts or tools root runs.

## The sandbox

Skills on the server run their commands in Olyvr's sandbox. A cloud VM has no `/dev/kvm`, so it is the lighter one, which
needs Node, libatomic, bubblewrap, socat, ripgrep and an AppArmor profile that lets bubblewrap make user namespaces (any user of the
server can then make them through `bwrap`). The bootstrap sets these up with `teammind-sandbox install`, from the
bundle's tools. TeamMind's memory doesn't need the sandbox, so a failure there is a warning, and `teammind-check` repeats it.
After fixing the cause, run `sudo teammind-sandbox install` again: it also starts a sandbox Olyvr had given up on.

An existing server that has `/dev/kvm` isn't covered: Olyvr uses its VM there, and the tool says so and changes nothing.

On a server set up before this, copy `bootstrap/teammind-sandbox.sh` to it and run it once. It restarts Olyvr:

```bash
sudo install -m 755 teammind-sandbox.sh /usr/local/bin/teammind-sandbox
sudo teammind-sandbox install
```

## Opening the server's Olyvr

The server's Olyvr (Settings, the memory server, its data sources, Insights) answers on the VM's loopback port
9420 only, and by default only to the desktop shell, which a server doesn't have: a browser gets
`401 launch this app through its local desktop shell`. To open it in a browser, give the service the setting
`OLYVR_BROWSER_SESSION=1` in a systemd drop-in of its own, which a later bootstrap run leaves alone, and tunnel to
the port from your machine:

```bash
# on the VM, once
sudo install -d /etc/systemd/system/olyvr.service.d
printf '[Service]\nEnvironment=OLYVR_BROWSER_SESSION=1\n' | sudo tee /etc/systemd/system/olyvr.service.d/browser.conf
sudo systemctl daemon-reload && sudo systemctl restart olyvr

# on your machine
ssh -N -L 9420:127.0.0.1:9420 <ssh_user>@<public_ip>     # or: gcloud compute ssh <vm> -- -N -L 9420:127.0.0.1:9420
# then open http://127.0.0.1:9420/
```

No token is asked for: opening the page starts a session, kept in a cookie. The tunnel is what keeps others out.
The port is never opened in the firewall and the backend still refuses any host but loopback, so with the setting
on, whoever can ssh to the VM (or run a process on it) can open its Olyvr. Leave it off on a server where that is
too many people.

## Day to day, on the VM

| | |
| --- | --- |
| Status | `sudo teammind-check`: readiness, which is health plus a backup within `backup_max_age_hours`, a passing restore check within 8 days and no secret rotation outstanding; exit 0 ready, 2 healthy but not ready (with the reasons), 1 unhealthy. `sudo teammind-check --health`: the backend, storage, model and gate only. From a laptop: `teammind-check https://host:8013 <token> [gate.crt]`; a self-signed gate is pinned by its certificate, fetched from the server when none is given, with the fingerprint printed to compare with the host's pane |
| Logs | `journalctl -u olyvr -f`; the memory API's `/var/lib/olyvr/state/memory/server.log` |
| The local API | `curl -s -H "Authorization: Bearer $(sudo cat /etc/olyvr/session-token)" http://127.0.0.1:9420/api/memory-server` |
| Rotate the reader token | share the secondary first: `… -d '{"action":"token","slot":"secondary"}'`, then regenerate the primary |
| Backups | `/etc/cron.d/teammind-backup` at `backup_schedule`: one encrypted, signed set to `/var/backups/teammind/<set>` (a week) and to every `backup_targets` entry. Status: `/var/lib/olyvr/backup-status.json`. Log: `/var/log/teammind-backup.log`. By hand: `sudo teammind-backup [--verify]` |
| Monitoring | `systemctl status alloy teammind-collect.timer`; Alloy's own UI on `127.0.0.1:12345` (ssh -L); the last check `/run/teammind-check.last`; the metrics it wrote `/var/lib/alloy/textfile/teammind.prom` |
| Certificates | `/etc/cron.d/teammind-certbot` runs `certbot renew` at 03:17 and 15:17 UTC (Ubuntu's `certbot.timer` is turned off); `/etc/letsencrypt/renewal-hooks/deploy/olyvr.sh` copies the new pair and restarts `olyvr`, since the gate serves the certificate it started with (log: `/var/log/teammind-certbot.log`) |

## Backups

Each run makes one **set**, `teammind-<host>-<UTC time>`: the database dump, the portable state (Olyvr's store with the
reader-token rows, the vault key, the reader token, the memory server's settings and its self-signed pair), and a
manifest, each encrypted with [age](https://age-encryption.org) to `backup_age_recipients`; the manifest is signed with
the server's own key, and `SHA256SUMS` lists the four files. Host configuration (`bootstrap.env`, `pg.env`,
`server.env`, TLS) is not in it: a restore keeps the target's own. The dump and the manifest's row counts come from one
snapshot, the whole archive is read back before upload, and once a week (and on the bootstrap's first run) the dump is
restored into a scratch database and its rows compared.

**Destinations.** `backup_targets` lists `<remote>:<path>` entries, pushed with rclone:

- `cloud:<bucket>/<host>`: this cloud's `backup_bucket`, through the VM's identity, which may create objects and do
  nothing else. The default when `backup_targets` is empty.
- Any other remote: an rclone config section in the secret `backup_remote_secret` names (`[aws_backup] type = s3 …`,
  `[nas_backup] type = sftp …`), with a credential that can write and not read or delete. The name `cloud` is reserved.
  The bootstrap refuses a target whose remote isn't defined, and takes the first backup before it reports ready, so a
  wrong credential fails the apply.
- **An SFTP destination** is OpenSSH's own SFTP server, restricted so the backup user can create and write files and
  nothing else:

  ```
  # /srv/teammind-backups            root:root 755
  # /srv/teammind-backups/incoming   teammind-backup:teammind-backup 700
  Match User teammind-backup
      ChrootDirectory /srv/teammind-backups
      ForceCommand internal-sftp -d /incoming -u 0777 -p open,close,write,fsync,realpath,stat,lstat,fstat,limits
      AllowTcpForwarding no
      AllowAgentForwarding no
      X11Forwarding no
      PermitTTY no
  ```

  Its rclone section sets `shell_type = none`, `disable_hashcheck = true`, `set_modtime = false` and
  `known_hosts_file`; the target is the folder, `nas_backup:/incoming`, and sets land there as flat `<set>.<file>`
  names. Before first use, and after an OpenSSH upgrade there, `sudo teammind-check-sftp nas_backup:/incoming` on the
  server must pass every line (create and write; read, list, overwrite, rename, mkdir and delete refused). Tested with
  OpenSSH 9.6p1 and rclone 1.75.2.
- **A PC or NAS pulls** with `operator/teammind-pull.sh -i <key> teammind-pull@<server> <folder>` from cron or launchd
  (Windows: in WSL). `pull_ssh_public_key` is that key; on the server it may only `rrsync -ro` the sets. The machine
  must be in `admin_cidrs`. Keeps 14 sets plus one a week for 8 weeks; watch `<folder>/.last-success`.

**Alerts.** `backup_ping_url` (healthchecks.io, Better Stack, Cronitor, or self-hosted) gets a ping after each good run
and `<url>/fail` after a bad one, and alerts when pings stop, including when the VM is gone. `teammind-check` reports
not ready when the last good backup is older than `backup_max_age_hours` (26).

## Restore

On your machine, with your own credentials, the age key and an `allowed_signers` file holding each server's
`signing_key_command` line (keep an old server's line while its sets exist):

```bash
rclone copy aws_backup:teammind-backups/<host>/teammind-<host>-<time> ./teammind-<host>-<time>   # or the pull folder
operator/teammind-unpack.py ./teammind-<host>-<time> | ssh ubuntu@<ip> sudo teammind-restore -
```

`teammind-unpack.py` (defaults: `~/.config/teammind/age.key`, `~/.config/teammind/allowed_signers`) refuses a set whose
signature is from no key in your file, whose manifest names another set, or whose files don't match it; it shows the
set's host, time and row counts and asks before streaming. Nothing decrypted is written to your disk. For a folder of
flat SFTP names, give `--set <name>`.

`teammind-restore` stages the database in a scratch database and the state in a folder and checks both (row counts,
the store's integrity and schema, the vault key, the gate pair) while the server keeps running; then it stops Olyvr,
swaps them in (the old ones kept as `teammind_before_<time>` and `<file>.before_<time>`), starts it and waits for
`teammind-check --health`. If that fails it puts everything back and starts the server as it was. On success it takes
a backup and prints what to drop when happy. Options:

- `--db-only`: the database alone. A plain `.dump` file from before sets is restored this way:
  `sudo teammind-restore <file>.dump`.
- `--sanitize`, after a compromise: restore a set from before it. Vault rows are deleted, every restored reader token
  is revoked and new ones are made, and the server stays not ready until each secret in
  `/var/lib/olyvr/rotation-required` is rotated and confirmed with `sudo teammind-restore --rotation-done` (`ssh -t`).
  The marker is written before the sanitized server starts and stays on every failure, a rollback included.
- `--allow-version-skew`: a set made by another Olyvr build is refused otherwise; better, rerun the bootstrap on the
  set's bundle, restore, then upgrade.

## Monitoring

Grafana Alloy on the VM sends its metrics (CPU, memory, disk, network, the `olyvr` and PostgreSQL units, and
`teammind-check`'s result every minute) and its logs (those units' journal, the memory API's `server.log`, the
bootstrap and backup logs) to Grafana Cloud, labelled `teammind_server` = `name`. Document titles and other names
of a team's content are redacted on the VM before the logs leave it. `monitoring/` makes the alerts,
sends them to PagerDuty, and calls each gate from Grafana's probes. The plan, with the alert list:
[docs/teammind-monitoring.md](docs/teammind-monitoring.md).

**Keys, made by hand, never committed:**

| Key | Where to make it | Where it goes |
| --- | --- | --- |
| Access policy token, scopes `metrics:write` and `logs:write` | Grafana Cloud portal → Access Policies | the `grafana_secret` secret, below |
| Service account token, role Editor | the stack's Grafana → Administration → Service accounts | `grafana_auth` in `monitoring/terraform.tfvars` |
| Synthetic Monitoring access token | the stack's Grafana → Testing & synthetics → Config | `sm_access_token` there |
| PagerDuty Events API v2 integration key | PagerDuty → the TeamMind service → Integrations | `pagerduty_integration_key` there |

**On each server.** Put the connection in the cloud's secret store as one secret, lines of `KEY=value` (the URLs
and IDs are on the stack's Prometheus and Loki *Details* pages in the portal):

```
GRAFANA_METRICS_URL=https://prometheus-prod-….grafana.net/api/prom/push
GRAFANA_METRICS_USER=<Prometheus instance ID>
GRAFANA_LOGS_URL=https://logs-prod-….grafana.net/loki/api/v1/push
GRAFANA_LOGS_USER=<Loki user ID>
GRAFANA_TOKEN=glc_…
```

and set `grafana_secret` to its name; the VM's identity gets read access to it like the others. One secret, not five
variables: each variable costs user data, and AWS caps that at 16 KiB. A running server: apply (for the read
access), add `GRAFANA_SECRET='<name>'` and `NAME='<name>'` to `/etc/olyvr/bootstrap.env`, and rerun the bootstrap.
The bundle must be staged from a checkout that has `teammind-monitoring.sh`.

A hand-built VM (dogfood): copy `bootstrap/teammind-check.sh` and `bootstrap/teammind-monitoring.sh` to
`/usr/local/bin/teammind-check` and `/usr/local/bin/teammind-monitoring`, write the lines above to
`/etc/olyvr/grafana.env` (mode 600) and `TEAMMIND_SERVER`, `CLOUD`, `GATE_PORT` and `DOMAIN` to
`/etc/olyvr/monitoring.env`, then `sudo teammind-monitoring install`. `teammind-check` needs the session token in
`/etc/olyvr/session-token`.

**The alerts.** Once, and again when a server is added:

```bash
cd olyvr-teammind/monitoring
cp terraform.tfvars.example terraform.tfvars && $EDITOR terraform.tfvars   # git-ignored
cp backend.hcl.example backend.hcl && $EDITOR backend.hcl                   # git-ignored
terraform init -backend-config=backend.hcl && terraform apply
```

`servers` lists the gates to call from outside, keyed by `teammind_server`; the probes in `probes` must get through
the server's `reader_cidrs`. Rules route to the PagerDuty contact point by their own notification settings, so the
stack's notification policies stay as they are. In PagerDuty, give `warning` events low urgency (an event rule on
severity) so only `critical` ones wake someone.

## Destroy

`terraform destroy` in the server root removes the VM, address, firewall, identity and DNS record. The
database goes with the disk; the sets in the bucket and every other destination stay.

## Checks in CI

`.github/workflows/olyvr-teammind.yml`: the three roots' shared files are identical, `terraform fmt`,
`terraform validate` on all seven roots, tflint, shellcheck (bootstrap and operator scripts), `teammind-unpack.py`
compiles, and the cloud-init template renders to YAML under AWS's user-data cap (about 14.5 of its 15 KiB budget:
`teammind-check.sh` comes from the bundle to stay under it). Applies are by hand: a VM plus a venv build costs real time and money.
