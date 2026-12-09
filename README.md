# Causal Dynamics Terraform

Customer-facing Terraform modules from Causal Dynamics Lab: [Cielara](https://cielara.ai) deployments and
[Olyvr](https://olyvr.ai) TeamMind servers.

- [`cielara-prepare/`](cielara-prepare/) — prepares your cloud account for a
  Cielara deployment (GKE, GCP VM, EKS, AKS). Start here if the Cielara deploy
  form sent you to this repository.
- [`cielara-enterprise-cloud-network/`](cielara-enterprise-cloud-network/) —
  bring-your-own network modules for enterprise deployments (Azure VNet +
  private endpoints, AWS VPC + remote-cluster connectivity, GCP VPC).
- [`olyvr-teammind/`](olyvr-teammind/) — a TeamMind server (Olyvr's shared team
  memory) on one VM in Google Cloud, AWS or Azure, with its backup bucket, or
  on an Ubuntu server you already have. See [Olyvr TeamMind](#olyvr-teammind)
  below.
- [`cdl-registry-prepare/`](cdl-registry-prepare/) and
  [`cdl-registry-networking/`](cdl-registry-networking/) — Terraform Registry
  editions of the prepare and network modules. Each subdirectory is the exact
  content of its read-only mirror repo (`terraform-<provider>-cielara-*`), from
  which the registry publishes; the release workflow fans them out on every
  tag. No provider blocks, consumed as child modules — never commit to a
  mirror by hand.

Every module is a standalone root module: clone the repository, enter the
module directory, and follow its README.

PRs land on `main` (the pre-release line); releases are cut from the
`release` branch and tagged `vX.Y.Z`, `vX.Y.Z-beta.N`, or `vX.Y.Z-alpha.N` —
see [RELEASING.md](RELEASING.md).

## Olyvr TeamMind

[`olyvr-teammind/`](olyvr-teammind/) sets up a TeamMind server: one VM running
PostgreSQL 16 with pgvector and Olyvr headless, with the memory server behind
its gate, TLS, a reader token, and encrypted, signed backups. One
`terraform apply` launches the VM and waits until it reports ready. It is
applied by hand from its own roots and is not part of a release.

| Where the server runs | Root | Entry point |
|---|---|---|
| Google Cloud | [`olyvr-teammind/gcp/`](olyvr-teammind/gcp/) | `operator/teammind-prepare.sh`, `terraform apply`, `operator/teammind-finish.sh` |
| AWS | [`olyvr-teammind/aws/`](olyvr-teammind/aws/) | the same, from `teammind.conf.aws.example` |
| Azure | [`olyvr-teammind/azure/`](olyvr-teammind/azure/) | the same, from `teammind.conf.azure.example` |
| An existing Ubuntu 24.04 server (DigitalOcean, Hostinger, Hetzner, an office machine) | none: nothing is created | `operator/teammind-host.sh` over ssh, no Terraform |

Each cloud also has a `backups/` root for the durable backup bucket, applied
once per environment, and
[`olyvr-teammind/monitoring/`](olyvr-teammind/monitoring/) holds the Grafana
Cloud alerts, PagerDuty and outside checks for every server.

Start with [olyvr-teammind/README.md](olyvr-teammind/README.md). Backups and
restore are planned in
[docs/teammind-backup-recovery.md](olyvr-teammind/docs/teammind-backup-recovery.md),
monitoring in [docs/teammind-monitoring.md](olyvr-teammind/docs/teammind-monitoring.md).
