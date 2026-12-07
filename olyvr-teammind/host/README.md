# host/

Settings for TeamMind servers that already exist (`CLOUD=host`), for `operator/teammind-host.sh`. No Terraform here:
the server is yours, and the script sets it up over ssh.

| Path | What |
| --- | --- |
| `<name>.conf` | a server's settings, from `operator/teammind.conf.host.example` (git-ignored) |
| `<name>.bundle` | which bundle was staged for it, and from which runs (git-ignored) |
| `bundles/` | the staged bundles, copied from here to the server's `/opt/olyvr/staged/` (git-ignored) |
| `.known-hosts/<name>` | the server's ssh host key, pinned on first contact (git-ignored); delete it after rebuilding the server |
