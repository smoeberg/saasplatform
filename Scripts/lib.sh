#!/usr/bin/env bash
# lib.sh -- faelles funktioner for alle SellYourSaaS "kubernetes"-package remote-action scripts.
# Alle 8 scripts starter med: source "$(dirname "$0")/lib.sh" "$@"
#
# ANTAGELSE DER SKAL VERIFICERES mod jeres faktiske SellYourSaaS-installation:
# Dette lib antager at agenten kalder scriptet med contract-id som positionsparameter $1.
# Hvis jeres SellYourSaaS-version i stedet eksporterer det som miljovariabel (fx
# $SELLYOURSAAS_INSTANCE_NAME eller lignende -- tjek DoliCloud's remote-action-dokumentation), 
# sa vil scriptet bruge miljovariablen som fallback.
# Se ogsa README.md i denne mappe for den fulde liste af antagelser.

set -euo pipefail

# ---- Konfiguration (overstyres via miljovariabler pa K8s-runneren, ?3.7) ----
KUBECONFIG="${KUBECONFIG:-/etc/saasplatform/kubeconfig}"
CHART_DIR="${CHART_DIR:-/opt/saasplatform/Helm/erp-tenant}"
VALUES_DIR="${VALUES_DIR:-/etc/saasplatform/values}"
STATUS_DIR="${STATUS_DIR:-/var/lib/saasplatform/status}"
TENANT_DOMAIN="${TENANT_DOMAIN:-tenants.example.com}"   # ANTAGELSE: ret til jeres faktiske DNS-skema
HEALTHZ_TIMEOUT="${HEALTHZ_TIMEOUT:-180}"                # sekunder at vente pa gront healthz
HEALTHZ_INTERVAL=5
DUMP_DIR="${DUMP_DIR:-/var/backups/saasplatform/pre-undeploy}"

# S3/Backup konfiguration
S3_ENDPOINT="${S3_ENDPOINT:-}"
S3_BUCKET="${S3_BUCKET:-}"
S3_ACCESS_KEY="${S3_ACCESS_KEY:-}"
S3_SECRET_KEY="${S3_SECRET_KEY:-}"

# DNS konfiguration (Cloudflare)
CLOUDFLARE_API_TOKEN="${CLOUDFLARE_API_TOKEN:-}"
CLOUDFLARE_ZONE_ID="${CLOUDFLARE_ZONE_ID:-}"

# SealedSecrets konfiguration
KUBESEAL_CERT="${KUBESEAL_CERT:-/etc/saasplatform/kubeseal-cert.pem}"

export KUBECONFIG

# ---- Instans-id ----
# Prov positionsparameter $1 forst, derefter miljovariabler
if [[ $# -ge 1 && -n "$1" ]]; then
  INSTANCE="$1"
elif [[ -n "${SELLYOURSAAS_INSTANCE_NAME:-}" ]]; then
  INSTANCE="$SELLYOURSAAS_INSTANCE_NAME"
elif [[ -n "${SELLYOURSAAS_CONTRACT_ID:-}" ]]; then
  INSTANCE="$SELLYOURSAAS_CONTRACT_ID"
else
  echo "FATAL: Mangler contract-id som argument 1 eller som miljovariabel (SELLYOURSAAS_INSTANCE_NAME eller SELLYOURSAAS_CONTRACT_ID)" >&2
  exit 2
fi

# Sanitize: kun a-z, 0-9, bindestreg -- undgar ugyldige K8s-navne / injection via navnet
if [[ ! "$INSTANCE" =~ ^[a-z0-9-]+$ ]]; then
  echo "FATAL: INSTANCE '$INSTANCE' indeholder ugyldige tegn (kun a-z, 0-9, -)" >&2
  exit 2
fi

NAMESPACE="tenant-${INSTANCE}"
RELEASE="tenant-${INSTANCE}"
VALUES_FILE="${VALUES_DIR}/${NAMESPACE}.yaml"
STATUS_FILE="${STATUS_DIR}/${NAMESPACE}.status"

mkdir -p "$STATUS_DIR"
mkdir -p "$DUMP_DIR"
mkdir -p "$VALUES_DIR"

# ---- Lock mechanism for parallel execution prevention (designvalg #6) ----
# Creates a per-instance lock file to prevent concurrent helm/kubectl operations
# on the same tenant, which could corrupt release history
LOCK_DIR="${STATUS_DIR}/locks"
mkdir -p "$LOCK_DIR"
LOCK_FILE="${LOCK_DIR}/${NAMESPACE}.lock"

# Acquire lock - exits if already locked
acquire_lock() {
  # Use flock to acquire exclusive lock (fd 200)
  exec 200>"$LOCK_FILE"
  if ! flock -n 200; then
    log "err" "Tenant $NAMESPACE er allerede laast - vent eller prov igen senere"
    exit 1
  fi
  # Lock acquired - store PID for debugging
  echo $$ > "$LOCK_FILE"
  log "debug" "Lock acquired for $NAMESPACE (PID: $$)"
}

# Release lock (called automatically on exit)
release_lock() {
  if [[ -f "$LOCK_FILE" ]]; then
    # Check if this process owns the lock
    if [[ "$(cat "$LOCK_FILE" 2>/dev/null)" == "$$" ]]; then
      rm -f "$LOCK_FILE"
      log "debug" "Lock released for $NAMESPACE"
    fi
  fi
}

# Register cleanup on exit
trap release_lock EXIT

# ---- Logging: journald (+ evt. fjernt syslog via logger-relae, ?3.7) ----
log() {
  local level="$1"; shift
  local msg="[$NAMESPACE] $*"
  # Fix: syslog prioritet - 'warn' er ugyldig, brug 'warning'
  local syslog_level="$level"
  if [[ "$syslog_level" == "warn" ]]; then
    syslog_level="warning"
  fi
  logger -t saasplatform-k8s -p "user.${syslog_level}" "$msg" 2>/dev/null || true
  echo "$(date -Is) [$level] $msg"
}

fail() {
  log "err" "$*"
  exit 1
}

trap 'log "err" "Script fejlede ved linje $LINENO (exit-kode $?)"' ERR

# ---- Helpers ----
require_values_file() {
  [[ -f "$VALUES_FILE" ]] || fail "Values-fil mangler: $VALUES_FILE (skal vaere renderet af SellYourSaaS' config-template for scriptet kaldes)"
}

namespace_exists() {
  kubectl get namespace "$NAMESPACE" >/dev/null 2>&1
}

release_exists() {
  helm status "$RELEASE" -n "$NAMESPACE" >/dev/null 2>&1
}

tenant_healthz_url() {
  echo "https://${INSTANCE}.${TENANT_DOMAIN}/healthz"
}

wait_for_healthz() {
  local url="$1"
  local waited=0
  log "info" "Venter pa 200 fra $url (timeout ${HEALTHZ_TIMEOUT}s)"
  until curl -fsS -o /dev/null -m 5 "$url"; do
    sleep "$HEALTHZ_INTERVAL"
    waited=$((waited + HEALTHZ_INTERVAL))
    if (( waited >= HEALTHZ_TIMEOUT )); then
      fail "Healthz aldrig gron efter ${HEALTHZ_TIMEOUT}s: $url"
    fi
  done
  log "info" "Healthz OK efter ${waited}s"
}

write_status() {
  echo "$1" > "$STATUS_FILE"
  log "info" "Status skrevet: $1 -> $STATUS_FILE"
}

# ---- DNS Helpers (Cloudflare) ----
dns_create() {
  local ns="$1"
  local domain="${ns#tenant-}.${TENANT_DOMAIN}"
  
  if [[ -z "$CLOUDFLARE_API_TOKEN" || -z "$CLOUDFLARE_ZONE_ID" ]]; then
    log "warn" "Cloudflare API token eller zone ID ikke konfigureret - springer DNS-oprettelse over"
    return 0
  fi
  
  # Opret A-record for tenant-domain
  local record_id
  record_id=$(curl -s -X GET "https://api.cloudflare.com/client/v4/zones/${CLOUDFLARE_ZONE_ID}/dns_records?name=${domain}" \
    -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}" \
    -H "Content-Type: application/json" | jq -r '.result[0].id // empty')
  
  if [[ -n "$record_id" ]]; then
    log "info" "DNS-record for ${domain} findes allerede (ID: ${record_id})"
    return 0
  fi
  
  # Opret ny record
  local ip
  ip=$(kubectl get svc -n ingress-nginx ingress-nginx-controller -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || \
       kubectl get svc -n traefik traefik -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || \
       echo "${CLOUDFLARE_INGRESS_IP:-}")
  
  if [[ -z "$ip" ]]; then
    log "warn" "Kunne ikke bestemme ingress-IP - springer DNS-oprettelse over"
    return 0
  fi
  
  local response
  response=$(curl -s -X POST "https://api.cloudflare.com/client/v4/zones/${CLOUDFLARE_ZONE_ID}/dns_records" \
    -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}" \
    -H "Content-Type: application/json" \
    -d "{\"type\":\"A\",\"name\":\"${domain}\",\"content\":\"${ip}\",\"ttl\":300,\"proxied\":false}")
  
  local success
  success=$(echo "$response" | jq -r '.success // false')
  
  if [[ "$success" == "true" ]]; then
    log "info" "DNS-record oprettet: ${domain} -> ${ip}"
    
    # Vent pa propagation (max 10 minutter)
    local waited=0
    while ! dig +short "${domain}" | grep -q "${ip}"; do
      sleep 10
      waited=$((waited + 10))
      if (( waited >= 600 )); then
        log "warn" "DNS propagation timeout for ${domain}"
        break
      fi
    done
    log "info" "DNS propagation bekraeftet for ${domain}"
  else
    log "err" "DNS-record oprettelse fejlede for ${domain}: $(echo "$response" | jq -r '.errors[0].message // "ukendt fejl"')"
    return 1
  fi
}

dns_delete() {
  local ns="$1"
  local domain="${ns#tenant-}.${TENANT_DOMAIN}"
  
  if [[ -z "$CLOUDFLARE_API_TOKEN" || -z "$CLOUDFLARE_ZONE_ID" ]]; then
    log "warn" "Cloudflare API token eller zone ID ikke konfigureret - springer DNS-sletning over"
    return 0
  fi
  
  # Find og slet record
  local record_id
  record_id=$(curl -s -X GET "https://api.cloudflare.com/client/v4/zones/${CLOUDFLARE_ZONE_ID}/dns_records?name=${domain}" \
    -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}" \
    -H "Content-Type: application/json" | jq -r '.result[0].id // empty')
  
  if [[ -z "$record_id" ]]; then
    log "info" "DNS-record for ${domain} findes ikke - intet at slette"
    return 0
  fi
  
  local response
  response=$(curl -s -X DELETE "https://api.cloudflare.com/client/v4/zones/${CLOUDFLARE_ZONE_ID}/dns_records/${record_id}" \
    -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}" \
    -H "Content-Type: application/json")
  
  local success
  success=$(echo "$response" | jq -r '.success // false')
  
  if [[ "$success" == "true" ]]; then
    log "info" "DNS-record slettet: ${domain}"
  else
    log "err" "DNS-record sletning fejlede for ${domain}: $(echo "$response" | jq -r '.errors[0].message // "ukendt fejl"')"
    return 1
  fi
}

# ---- S3/Backup Helpers ----
s3_upload() {
  local file="$1"
  local dest="$2"
  
  if [[ -z "$S3_ENDPOINT" || -z "$S3_BUCKET" || -z "$S3_ACCESS_KEY" || -z "$S3_SECRET_KEY" ]]; then
    log "warn" "S3 konfiguration ikke fuldstaendig - springer upload over"
    return 0
  fi
  
  if [[ ! -f "$file" ]]; then
    log "err" "Fil findes ikke: $file"
    return 1
  fi
  
  # Upload til S3 (Wasabi/Mino)
  local url="${S3_ENDPOINT}/${S3_BUCKET}/${dest}"
  
  if curl -s -X PUT -T "$file" "$url" \
    -H "Host: ${S3_BUCKET}.${S3_ENDPOINT#*//}" \
    -u "${S3_ACCESS_KEY}:${S3_SECRET_KEY}"; then
    log "info" "S3 upload: $file -> $url"
    return 0
  else
    log "err" "S3 upload fejlede: $file -> $url"
    return 1
  fi
}

# ---- SealedSecrets Helpers ----
create_sealed_secret() {
  local name="$1"
  local namespace="$2"
  shift 2
  local literals=("$@")
  
  if [[ ! -f "$KUBESEAL_CERT" ]]; then
    log "warn" "kubeseal cert ikke fundet: $KUBESEAL_CERT - springer SealedSecret over"
    return 0
  fi
  
  # Opret klartekst secret
  local temp_file
  temp_file=$(mktemp)
  local -a secret_args=()
  for lit in "${literals[@]}"; do
    secret_args+=("--from-literal=$lit")
  done

  kubectl create secret generic "$name" -n "$namespace" "${secret_args[@]}" \
    --dry-run=client -o yaml > "$temp_file"
  
  # Konverter til SealedSecret
  local sealed_file
  sealed_file=$(mktemp)
  kubeseal --cert "$KUBESEAL_CERT" --format yaml < "$temp_file" > "$sealed_file"
  
  # Apply SealedSecret
  kubectl apply -f "$sealed_file" -n "$namespace"
  
  # Slet klartekst
  rm -f "$temp_file" "$sealed_file"
  
  log "info" "SealedSecret oprettet: $namespace/$name"
}

# ---- Namespace resolution (extrafields) ----
resolve_namespace() {
  # Prov at laese fra extrafields i Dolibarr (via API)
  # For nu: brug standard mapping
  echo "tenant-${INSTANCE}"
}

# ---- Migration helpers ----
check_migration_required() {
  # Tjek om den nye version kraever DB-migrering
  local new_version="$1"
  local current_version
  current_version=$(helm get values "$RELEASE" -n "$NAMESPACE" -o json 2>/dev/null | jq -r '.image.tag // ""' || echo "")
  
  if [[ "$new_version" == "$current_version" ]]; then
    return 1  # Ingen migrering nodvendig
  fi
  
  # Tjek om versionerne indikerer en migrering
  # (Dolibarr major/minor version aendring)
  local new_major new_minor current_major current_minor
  new_major=$(echo "$new_version" | cut -d. -f1)
  new_minor=$(echo "$new_version" | cut -d. -f2)
  current_major=$(echo "$current_version" | cut -d. -f1)
  current_minor=$(echo "$current_version" | cut -d. -f2)
  
  if [[ "$new_major" != "$current_major" || "$new_minor" != "$current_minor" ]]; then
    return 0  # Migrering nodvendig
  fi
  
  return 1  # Ingen migrering
}

get_pre_migration_snapshot() {
  # Hent seneste pre-migration snapshot for denne tenant
  local ns="$1"
  
  if [[ -z "$S3_ENDPOINT" || -z "$S3_BUCKET" ]]; then
    echo ""
    return 1
  fi
  
  # List filer i S3 (simplificeret - i praksis brug AWS CLI eller lignende)
  # For nu: returner det der star i values-filen
  if [[ -f "$VALUES_FILE" ]]; then
    yq eval '.dolibarr.migration.preMigrationSnapshot // ""' "$VALUES_FILE"
  else
    echo ""
  fi
}
