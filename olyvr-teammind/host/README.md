# host/

Settings for TeamMind servers that already exist (`CLOUD=host`), for `operator/teammind-host.sh`. No Terraform here:
the server is yours, and the script sets it up over ssh.

| Path | What |
| --- | --- |
| `<name>.conf` | a server's settings, from `operator/teammind.conf.host.example` (git-ignored) |
| `<name>.bundle` | which bundle was staged for it, and from which runs (git-ignored) |
| `bundles/` | the staged bundles, copied from here to the server's `/opt/olyvr/staged/` (git-ignored) |
| `.known-hosts/<name>` | the server's ssh host key, written from its console before the first run, or pinned on first contact with `TRUST_FIRST_CONTACT=1` (git-ignored); after rebuilding the server, put its new key there |
