#!/usr/bin/env bash
# Re-seed Vault with the OpenCTI secrets at secret/opencti.
# Vault is in dev mode (in-memory storage) — every Vault pod restart wipes the
# KV store, so run this script after any restart to repopulate.
#
# Secrets are read from .env (gitignored). Required keys:
#   APP__ADMIN__EMAIL, APP__ADMIN__PASSWORD, APP__ADMIN__TOKEN,
#   APP__ENCRYPTION_KEY, MINIO__ACCESS_KEY, MINIO__SECRET_KEY,
#   ALIENVAULT_API_KEY
#
# Usage:  ./populate-vault.sh
set -euo pipefail

ENV_FILE="${ENV_FILE:-.env}"
if [[ ! -f "$ENV_FILE" ]]; then
  echo "ERROR: $ENV_FILE not found" >&2
  exit 1
fi

# Source .env into the shell (KEY=value lines, no quoting required for these
# values but we let bash interpret it normally).
set -a
# shellcheck disable=SC1090
source "$ENV_FILE"
set +a

req=(
  APP__ADMIN__EMAIL APP__ADMIN__PASSWORD APP__ADMIN__TOKEN
  APP__ENCRYPTION_KEY MINIO__ACCESS_KEY MINIO__SECRET_KEY
  ALIENVAULT_API_KEY UDM_API_KEY
)
for k in "${req[@]}"; do
  if [[ -z "${!k:-}" ]]; then
    echo "ERROR: $k missing from $ENV_FILE" >&2; exit 1
  fi
done

KUBECTL="minikube kubectl --"
$KUBECTL -n vault exec vault-0 -- sh -c "
  set -e
  export VAULT_ADDR=http://127.0.0.1:8200 VAULT_TOKEN=root
  vault kv put secret/opencti \
    admin_email='${APP__ADMIN__EMAIL}' \
    admin_password='${APP__ADMIN__PASSWORD}' \
    admin_token='${APP__ADMIN__TOKEN}' \
    encryption_key='${APP__ENCRYPTION_KEY}' \
    minio_access_key='${MINIO__ACCESS_KEY}' \
    minio_secret_key='${MINIO__SECRET_KEY}' \
    alienvault_api_key='${ALIENVAULT_API_KEY}' \
    udm_api_key='${UDM_API_KEY}'
"
echo "Vault re-seeded. ESO will sync within its refresh interval (1h) or"
echo "trigger an immediate refresh:"
echo "  kubectl annotate externalsecret opencti-platform-secrets force-sync=\$(date +%s) --overwrite"
echo "  kubectl annotate externalsecret opencti-connector-alienvault-secrets force-sync=\$(date +%s) --overwrite"
