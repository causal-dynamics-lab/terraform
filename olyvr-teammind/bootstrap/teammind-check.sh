#!/usr/bin/env bash
# Smoke test. On the VM, two levels (olyvr-teammind/docs/teammind-backup-recovery.md, "Health and readiness"):
#
#   teammind-check --health   the application: the backend, the memory API on PostgreSQL with its model (when the
#                             server was given one: LLM_BASE_URL), the gate
#                             serving and refusing a request without a token. What a restore's rollback decides on.
#   teammind-check            readiness: health, plus a model (also on a server given none: one set up in Olyvr's
#                             Settings afterwards), no secret rotation outstanding, a fully successful backup within
#                             BACKUP_MAX_AGE_HOURS, and a passing restore check within 8 days.
#
# Exit 0 healthy/ready, 1 unhealthy, 2 healthy but not ready (with the reasons).
#
# From a laptop: teammind-check https://host:8013 <token> [gate.crt]: /health, /collections with and without the
# token. A self-signed gate (the default) is pinned, as readers do: give its certificate (the host's
# /var/lib/olyvr/state/memory/tls/gate.crt), or none to fetch it from the server and print its SHA-256 fingerprint
# to compare with the one the host's Settings → Server pane shows. TEAMMIND_CHECK_RESOLVE=<address> connects there
# instead of where the name resolves, with the same name for TLS: on the server itself, 127.0.0.1, since its own public
# address may be closed to it (a firewall that lets only readers in, or no NAT hairpin).
set -euo pipefail
if [ $# -eq 0 ] || [ "$1" = --health ]; then
  health_only=0; [ "${1:-}" = --health ] && health_only=1
  SESSION=$(sudo cat /etc/olyvr/session-token)
  s=$(curl -fsS -m 10 -H "Authorization: Bearer $SESSION" http://127.0.0.1:9420/api/memory-server) \
    || { echo "UNHEALTHY: the backend doesn't answer on 127.0.0.1:9420"; exit 1; }
  # Which Olyvr and bundle the server runs (bootstrap.sh, teammind-stage.sh).
  [ "$health_only" = 1 ] || echo "bundle: $(sudo cat /opt/olyvr/olyvr-release /opt/olyvr/bundle/BUNDLE 2>/dev/null | tr '\n' ' ')"
  [ "$health_only" = 1 ] || echo "$s" | jq '{running, installed, storage, storage_backend, storage_error, llm, shared, shared_port, domain, gate, start_error}'
  # The model is part of health only when the server was given one (LLM_BASE_URL in bootstrap.env). Without one it
  # answers by keywords until someone sets a model up in Olyvr's Settings, which is how it was meant to come up.
  model_given=$(sudo sh -c '. /etc/olyvr/bootstrap.env 2>/dev/null; printf %s "${LLM_BASE_URL:-}"')
  llm_needed=true; [ -n "$model_given" ] || llm_needed=false
  [ "$(echo "$s" | jq -r --argjson need "$llm_needed" '[.running, .storage_backend, (.llm or ($need | not)), .gate.running] | @tsv')" = "true	postgres	true	true" ] \
    || { echo "UNHEALTHY: $(echo "$s" | jq -c '{running, storage_backend, llm, gate: .gate.running, storage_error, start_error}')"; exit 1; }
  # Without one, health passes on keywords; readiness still wants a model, so a subscription signed out or expired
  # later shows (teammind_ready 0) instead of the server quietly answering by keywords.
  no_model=""
  [ "$llm_needed" = true ] || [ "$(echo "$s" | jq -r .llm)" = true ] \
    || no_model="no model yet: sign in to a subscription (or save an API key) in Olyvr's Settings, then: sudo systemctl restart olyvr"
  [ -z "$no_model" ] || [ "$health_only" = 0 ] || echo "note: $no_model"
  port=$(echo "$s" | jq -r '.shared_port // .gate.port // empty')
  code=$(curl -ksS -m 10 -o /dev/null -w '%{http_code}' "https://127.0.0.1:$port/collections" || true)
  [ "$code" = 401 ] || { echo "UNHEALTHY: the gate on $port answered $code without a token, not 401"; exit 1; }
  if [ "$health_only" = 1 ]; then echo HEALTHY; exit 0; fi

  # TeamMind's memory works without the sandbox, so this is a warning. An Olyvr without one answers null.
  sandbox=$(curl -fsS -m 10 -H "Authorization: Bearer $SESSION" http://127.0.0.1:9420/api/sandbox 2>/dev/null || echo null)
  case $(echo "$sandbox" | jq -r '.state // empty') in
    failed|missing|crashed) echo "warning: the sandbox isn't on, so skills can't run commands: $(echo "$sandbox" | jq -r .reason) (sudo teammind-sandbox check)" ;;
  esac

  reasons=()
  [ -z "$no_model" ] || reasons+=("$no_model")
  max_hours=$(sudo bash -c '. /etc/olyvr/bootstrap.env; echo "${BACKUP_MAX_AGE_HOURS:-26}"')
  if sudo test -f /var/lib/olyvr/rotation-required; then
    reasons+=("secrets to rotate after a --sanitize restore (sudo cat /var/lib/olyvr/rotation-required; then sudo teammind-restore --rotation-done)")
  fi
  # An existing server (CLOUD=host) keeps its secrets in files: root's alone, or anyone with that access has them.
  if sudo test -d /etc/olyvr/secrets; then
    loose=$(sudo find /etc/olyvr/secrets \( ! -user root -o -perm /077 \) -printf '%p ' 2>/dev/null)
    [ -z "$loose" ] || reasons+=("not root's alone: ${loose% } (sudo chown -R root:root /etc/olyvr/secrets; sudo chmod -R go= /etc/olyvr/secrets)")
  fi
  status=$(sudo cat /var/lib/olyvr/backup-status.json 2>/dev/null || echo '{}')
  hours_since() { echo $(( ($(date +%s) - $(date -d "$1" +%s)) / 3600 )); }
  last=$(echo "$status" | jq -r '.last_success.time // empty')
  if [ -z "$last" ]; then
    reasons+=("no successful backup yet (sudo teammind-backup; log /var/log/teammind-backup.log)")
  elif [ "$(hours_since "$last")" -ge "$max_hours" ]; then
    reasons+=("last successful backup $(hours_since "$last") h ago, over $max_hours h (/var/log/teammind-backup.log)")
  fi
  [ "$(echo "$status" | jq -r '.ok // true')" = true ] || echo "warning: the last backup run failed: $(echo "$status" | jq -r .errors)"
  check=$(echo "$status" | jq -r '.restore_check | if . == null then "" else "\(.time) \(.ok)" end')
  if [ -z "$check" ]; then
    reasons+=("no restore check yet (sudo teammind-backup --verify)")
  elif [ "${check#* }" != true ]; then
    reasons+=("the last restore check failed (${check% *}): the dump didn't load or its rows differ")
  elif [ "$(hours_since "${check% *}")" -ge $((8 * 24)) ]; then
    reasons+=("the last restore check is $(( $(hours_since "${check% *}") / 24 )) days old")
  fi
  # The gate's certificate, as it serves it, with a timeout like every other call here (monitoring runs this each
  # minute). letsencrypt renews 30 days before expiry, so under 14 means renewals have been failing; a provided
  # certificate is the client's to renew; a self-signed one lasts ten years.
  enddate=$(timeout 10 openssl s_client -connect "127.0.0.1:$port" </dev/null 2>/dev/null | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2 || true)
  if [ -n "$enddate" ]; then
    days=$(( ($(date -d "$enddate" +%s) - $(date +%s)) / 86400 ))
    echo "gate certificate: expires $enddate ($days days)"
    if [ "$days" -lt 14 ]; then
      tls_mode=$(sudo sh -c '. /etc/olyvr/bootstrap.env 2>/dev/null; printf %s "${TLS_MODE:-}"')
      case $tls_mode in
        letsencrypt) reasons+=("the gate's certificate expires in $days days: renewals are failing (/var/log/teammind-certbot.log; is port 80 free and open?)") ;;
        provided) reasons+=("the provided certificate expires in $days days: put the renewed pair in the TLS secret (TLS_PEM_FILE on an existing server) and rerun the setup") ;;
        *) reasons+=("the gate's certificate expires in $days days") ;;
      esac
    fi
  fi
  if [ ${#reasons[@]} -gt 0 ]; then
    echo "HEALTHY, NOT READY:"; printf '  - %s\n' "${reasons[@]}"; exit 2
  fi
  echo "READY (last backup $(echo "$status" | jq -r .last_success.set))"; exit 0
fi
BASE=${1%/}; TOKEN=$2; CERT=${3:-}
hostport=${BASE#https://}; hostport=${hostport%%/*}
[[ $hostport == *:* ]] || hostport=$hostport:443
connect=$hostport; resolve=()
if [ -n "${TEAMMIND_CHECK_RESOLVE:-}" ]; then
  connect=$TEAMMIND_CHECK_RESOLVE:${hostport##*:}; resolve=(--resolve "$hostport:$TEAMMIND_CHECK_RESOLVE")
fi
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
pin=()
if ! curl "${resolve[@]}" -fsS -o /dev/null -H "Authorization: Bearer $TOKEN" "$BASE/health" 2>/dev/null; then
  # The system's CAs refuse it (self-signed), so pin the certificate's public key, as readers do.
  if [ -z "$CERT" ]; then
    openssl s_client -connect "$connect" -servername "${hostport%%:*}" </dev/null 2>/dev/null | openssl x509 > "$tmp/gate.crt"
    CERT=$tmp/gate.crt
    echo "no certificate given; using the server's, with fingerprint $(openssl x509 -in "$CERT" -noout -fingerprint -sha256 | cut -d= -f2)"
    echo "compare it with the one the host's Settings → Server pane shows"
  fi
  openssl x509 -in "$CERT" -pubkey -noout > "$tmp/gate.pub"
  pin=(--insecure --pinnedpubkey "$tmp/gate.pub")
fi
c() { curl "${resolve[@]}" "${pin[@]}" "$@"; }
c -fsS -o /dev/null -w "/health %{http_code}\n" -H "Authorization: Bearer $TOKEN" "$BASE/health"
code=$(c -sS -o /dev/null -w '%{http_code}' "$BASE/collections"); echo "/collections without a token: $code"; [ "$code" = 401 ]
c -fsS -H "Authorization: Bearer $TOKEN" "$BASE/collections" | head -c 300; echo
c -fsS -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' -d '{"query":"zzqx-nothing-matches","collection":"default"}' "$BASE/retrieve" | head -c 300; echo
echo OK
