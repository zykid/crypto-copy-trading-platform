#!/usr/bin/env bash

set -Eeuo pipefail
umask 077

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/../.." && pwd)"
ENV_FILE=""
STORAGE_ROOT=""
MIN_FREE_GB=20
DEPLOY=false
INSTALL_BACKUP_TIMER=true
PROJECT_NAME="trading-prod"

usage() {
  cat <<'EOF'
Usage:
  production_bootstrap.sh --env-file PATH [options]

Default behavior is check-only. No container is started unless --deploy is set.

Required:
  --env-file PATH       Production environment file (must be chmod 600).

Options:
  --storage-root PATH   Stable Linux filesystem root for all persistent data.
                        Defaults to TRADING_DATA_ROOT from the environment file.
  --min-free-gb N       Minimum free disk space required (default: 20).
  --deploy              Create storage directories and deploy production services.
  --skip-backup-timer   Do not install the daily systemd PostgreSQL backup timer.
  -h, --help            Show this help.

Safety boundaries:
  - TESTNET_ADAPTERS_ENABLED must remain false.
  - This script never enables live trading, opens an order window, or submits orders.
  - This script never runs docker prune or docker compose down -v.
EOF
}

fail() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

info() {
  printf '[production-bootstrap] %s\n' "$*"
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || fail "required command not found: $1"
}

reject_path_whitespace() {
  local label="$1"
  local value="$2"
  [[ ! "${value}" =~ [[:space:]] ]] || fail "${label} must not contain whitespace: ${value}"
}

env_value() {
  local key="$1"
  awk -F= -v wanted="${key}" '
    $1 == wanted {
      sub(/^[^=]*=/, "")
      sub(/\r$/, "")
      if (($0 ~ /^".*"$/) || ($0 ~ /^\047.*\047$/)) {
        print substr($0, 2, length($0) - 2)
      } else {
        print
      }
      exit
    }
  ' "${ENV_FILE}"
}

require_env() {
  local key="$1"
  local value
  value="$(env_value "${key}")"
  [[ -n "${value}" ]] || fail "${key} is missing or empty in ${ENV_FILE}"
  printf '%s' "${value}"
}

reject_placeholder() {
  local key="$1"
  local value="$2"
  case "${value}" in
    *replace-with*|*example.com*|*changeme*|*CHANGE_ME*)
      fail "${key} still contains a placeholder"
      ;;
  esac
}

nearest_existing_path() {
  local candidate="$1"
  while [[ ! -e "${candidate}" ]]; do
    candidate="$(dirname -- "${candidate}")"
  done
  printf '%s' "${candidate}"
}

wait_for_service() {
  local service="$1"
  local expected="$2"
  local deadline=$((SECONDS + 180))
  local container_id status health

  while (( SECONDS < deadline )); do
    container_id="$("${COMPOSE[@]}" ps -q "${service}" 2>/dev/null || true)"
    if [[ -n "${container_id}" ]]; then
      status="$(docker inspect --format '{{.State.Status}}' "${container_id}" 2>/dev/null || true)"
      health="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "${container_id}" 2>/dev/null || true)"
      if [[ "${expected}" == "healthy" && "${status}" == "running" && "${health}" == "healthy" ]]; then
        info "${service} is healthy"
        return 0
      fi
      if [[ "${expected}" == "running" && "${status}" == "running" ]]; then
        info "${service} is running"
        return 0
      fi
      if [[ "${status}" == "exited" || "${status}" == "dead" ]]; then
        "${COMPOSE[@]}" logs --tail=100 "${service}" >&2 || true
        fail "${service} stopped before becoming ${expected}"
      fi
    fi
    sleep 3
  done

  "${COMPOSE[@]}" ps >&2 || true
  "${COMPOSE[@]}" logs --tail=100 "${service}" >&2 || true
  fail "timed out waiting for ${service} to become ${expected}"
}

install_backup_timer() {
  local docker_bin service_file timer_file
  docker_bin="$(command -v docker)"
  service_file="/etc/systemd/system/crypto-trading-postgres-backup.service"
  timer_file="/etc/systemd/system/crypto-trading-postgres-backup.timer"

  cat >"${service_file}" <<EOF
[Unit]
Description=Crypto trading platform daily PostgreSQL backup
After=docker.service
Requires=docker.service

[Service]
Type=oneshot
WorkingDirectory=${REPO_ROOT}
ExecStart=${docker_bin} compose -p ${PROJECT_NAME} --env-file ${ENV_FILE} -f ${REPO_ROOT}/docker-compose.prod.yml -f ${REPO_ROOT}/docker-compose.prod.storage.yml --profile backup run --rm postgres-backup
EOF

  cat >"${timer_file}" <<'EOF'
[Unit]
Description=Daily crypto trading platform PostgreSQL backup

[Timer]
OnCalendar=*-*-* 03:15:00
Persistent=true
RandomizedDelaySec=5m
Unit=crypto-trading-postgres-backup.service

[Install]
WantedBy=timers.target
EOF

  chmod 0644 "${service_file}" "${timer_file}"
  systemctl daemon-reload
  systemctl enable --now crypto-trading-postgres-backup.timer
  systemctl is-enabled --quiet crypto-trading-postgres-backup.timer || fail "backup timer is not enabled"
  systemctl is-active --quiet crypto-trading-postgres-backup.timer || fail "backup timer is not active"
  info "daily backup timer installed"
}

while (($#)); do
  case "$1" in
    --env-file)
      (($# >= 2)) || fail "--env-file requires a value"
      ENV_FILE="$2"
      shift 2
      ;;
    --storage-root)
      (($# >= 2)) || fail "--storage-root requires a value"
      STORAGE_ROOT="$2"
      shift 2
      ;;
    --min-free-gb)
      (($# >= 2)) || fail "--min-free-gb requires a value"
      MIN_FREE_GB="$2"
      shift 2
      ;;
    --deploy)
      DEPLOY=true
      shift
      ;;
    --skip-backup-timer)
      INSTALL_BACKUP_TIMER=false
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      fail "unknown argument: $1"
      ;;
  esac
done

[[ -n "${ENV_FILE}" ]] || fail "--env-file is required"
[[ "${MIN_FREE_GB}" =~ ^[0-9]+$ ]] || fail "--min-free-gb must be a non-negative integer"

require_command awk
require_command curl
require_command df
require_command docker
require_command find
require_command grep
require_command realpath
require_command sort
require_command stat

docker compose version >/dev/null 2>&1 || fail "Docker Compose v2 is not available"

[[ -f "${ENV_FILE}" ]] || fail "environment file not found: ${ENV_FILE}"
ENV_FILE="$(realpath -- "${ENV_FILE}")"
reject_path_whitespace "repository path" "${REPO_ROOT}"
reject_path_whitespace "environment file path" "${ENV_FILE}"

env_mode="$(stat -c '%a' "${ENV_FILE}")"
(( (10#${env_mode} % 100) == 0 )) || fail "${ENV_FILE} must not be readable or writable by group/other (use chmod 600)"

environment="$(require_env ENVIRONMENT)"
postgres_password="$(require_env POSTGRES_PASSWORD)"
database_url="$(require_env DATABASE_URL)"
public_domain="$(require_env PUBLIC_DOMAIN)"
api_base_url="$(require_env NEXT_PUBLIC_API_BASE_URL)"
jwt_secret="$(require_env JWT_SECRET_KEY)"
encryption_key="$(require_env SECRET_ENCRYPTION_KEY)"
backup_dir="$(require_env POSTGRES_BACKUP_DIR)"
testnet_enabled="$(require_env TESTNET_ADAPTERS_ENABLED)"

[[ "${environment}" == "production" ]] || fail "ENVIRONMENT must be production"
[[ "${testnet_enabled}" == "false" ]] || fail "TESTNET_ADAPTERS_ENABLED must remain false during bootstrap"
[[ "${public_domain}" == *.* ]] || fail "PUBLIC_DOMAIN must be a fully qualified DNS hostname"
[[ "${public_domain}" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || fail "PUBLIC_DOMAIN contains invalid hostname characters"
[[ "${public_domain}" != *".."* ]] || fail "PUBLIC_DOMAIN contains an empty DNS label"
[[ ! "${public_domain}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "PUBLIC_DOMAIN must not be an IPv4 address"
[[ "${api_base_url%/}" == "https://${public_domain}" ]] || fail "NEXT_PUBLIC_API_BASE_URL must equal https://${public_domain}"
[[ "${backup_dir}" == /* ]] || fail "POSTGRES_BACKUP_DIR must be an absolute path"
(( ${#postgres_password} >= 20 )) || fail "POSTGRES_PASSWORD must contain at least 20 characters"
(( ${#jwt_secret} >= 32 )) || fail "JWT_SECRET_KEY must contain at least 32 characters"
(( ${#encryption_key} >= 32 )) || fail "SECRET_ENCRYPTION_KEY must contain at least 32 characters"

reject_placeholder POSTGRES_PASSWORD "${postgres_password}"
reject_placeholder DATABASE_URL "${database_url}"
reject_placeholder PUBLIC_DOMAIN "${public_domain}"
reject_placeholder JWT_SECRET_KEY "${jwt_secret}"
reject_placeholder SECRET_ENCRYPTION_KEY "${encryption_key}"

if [[ -z "${STORAGE_ROOT}" ]]; then
  STORAGE_ROOT="$(require_env TRADING_DATA_ROOT)"
fi
[[ "${STORAGE_ROOT}" == /* && "${STORAGE_ROOT}" != "/" ]] || fail "storage root must be an absolute path other than /"
reject_path_whitespace "storage root" "${STORAGE_ROOT}"
[[ "${backup_dir}" == "${STORAGE_ROOT%/}/backups" ]] || fail "POSTGRES_BACKUP_DIR must equal ${STORAGE_ROOT%/}/backups when using the storage override"

storage_probe="$(nearest_existing_path "${STORAGE_ROOT}")"
free_kb="$(df -Pk "${storage_probe}" | awk 'NR == 2 {print $4}')"
required_kb=$((MIN_FREE_GB * 1024 * 1024))
(( free_kb >= required_kb )) || fail "storage filesystem has less than ${MIN_FREE_GB} GiB free"

COMPOSE=(
  docker compose
  -p "${PROJECT_NAME}"
  --env-file "${ENV_FILE}"
  -f "${REPO_ROOT}/docker-compose.prod.yml"
  -f "${REPO_ROOT}/docker-compose.prod.storage.yml"
)

export TRADING_DATA_ROOT="${STORAGE_ROOT}"
"${COMPOSE[@]}" config --quiet

info "preflight passed"
info "domain: ${public_domain}"
info "storage root: ${STORAGE_ROOT}"
info "free space: $((free_kb / 1024 / 1024)) GiB"
info "real trading remains locked; TESTNET adapters remain disabled"

if [[ "${DEPLOY}" != "true" ]]; then
  info "check-only complete; re-run with --deploy after reviewing the output"
  exit 0
fi

(( EUID == 0 )) || fail "--deploy must be run as root (use sudo)"
env_owner_uid="$(stat -c '%u' "${ENV_FILE}")"
[[ "${env_owner_uid}" == "0" ]] || fail "${ENV_FILE} must be owned by root for deployment"
require_command install
if [[ "${INSTALL_BACKUP_TIMER}" == "true" ]]; then
  require_command systemctl
fi

for directory in postgres redis backups caddy-data caddy-config prometheus grafana; do
  install -d -m 0750 "${STORAGE_ROOT%/}/${directory}"
done
chmod 0700 "${STORAGE_ROOT%/}/backups"

"${COMPOSE[@]}" up --build -d postgres redis backend frontend caddy
wait_for_service postgres healthy
wait_for_service redis healthy
wait_for_service backend healthy
wait_for_service frontend running
wait_for_service caddy running

curl -fsS --max-time 20 "https://${public_domain}/api/v1/health" >/dev/null || fail "HTTPS health check failed"
info "HTTPS health check passed"

"${COMPOSE[@]}" --profile backup run --rm postgres-backup
latest_backup="$(find "${backup_dir}" -maxdepth 1 -type f -name 'backup_*.sql' -printf '%T@ %p\n' | sort -nr | awk 'NR == 1 {$1=""; sub(/^ /, ""); print}')"
[[ -n "${latest_backup}" && -s "${latest_backup}" ]] || fail "initial PostgreSQL backup was not created"
grep -q 'PostgreSQL database dump' "${latest_backup}" || fail "initial backup does not look like a PostgreSQL plain-text dump"
info "initial PostgreSQL backup verified: ${latest_backup}"

if [[ "${INSTALL_BACKUP_TIMER}" == "true" ]]; then
  install_backup_timer
fi

"${COMPOSE[@]}" ps
info "production bootstrap completed"
info "live trading is still locked and requires a separate audited release decision"
