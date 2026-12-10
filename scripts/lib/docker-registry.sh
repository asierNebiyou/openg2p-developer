#!/usr/bin/env bash
# Shared helpers for Docker-only Farmer / NSR stacks.
# shellcheck shell=bash

# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/ensure-free-ports.sh"

docker_registry_resolve_compose() {
  # Prefer Compose V2 plugin (`docker compose`). Fall back to legacy binary.
  # IMPORTANT: use an array — quoting "docker compose" as one string fails.
  if [[ -n "${COMPOSE:-}" ]]; then
    # Allow override from Make/env: COMPOSE="docker compose" or COMPOSE=docker-compose
    # shellcheck disable=SC2206
    COMPOSE_CMD=(${COMPOSE})
  elif docker compose version >/dev/null 2>&1; then
    COMPOSE_CMD=(docker compose)
  elif command -v docker-compose >/dev/null 2>&1; then
    COMPOSE_CMD=(docker-compose)
  else
    echo "ERROR: neither 'docker compose' nor 'docker-compose' is available." >&2
    return 1
  fi
}

docker_registry_compose() {
  "${COMPOSE_CMD[@]}" "$@"
}

docker_registry_compose_files() {
  COMPOSE_FILES=(
    -f compose/docker-compose.infra.yml
    -f compose/docker-compose.commons.yml
    -f compose/docker-compose.registry.yml
    -f compose/docker-compose.pbms.yml
    -f compose/docker-compose.bridge.yml
    -f compose/docker-compose.spar.yml
  )
}

docker_registry_prepare_env() {
  local variant="${1:-both}"

  if [[ ! -f .env ]]; then
    cp .env.example .env
    echo "Created .env from .env.example"
  fi

  # Export every .env assignment so `docker compose` interpolation sees them.
  set -a
  # shellcheck disable=SC1091
  source .env
  set +a

  if [[ "${USE_EXTERNAL_REDIS:-true}" == "true" ]]; then
    echo "Docker registry requires Compose Redis — setting USE_EXTERNAL_REDIS=false in .env"
    _env_set_var "${ROOT_DIR}/.env" USE_EXTERNAL_REDIS false
  fi
  export USE_EXTERNAL_REDIS=false

  # Defaults before port scan
  POSTGRES_PORT="${POSTGRES_PORT:-5433}"
  REDIS_PORT="${REDIS_PORT:-6379}"
  MINIO_API_PORT="${MINIO_API_PORT:-9000}"
  MINIO_CONSOLE_PORT="${MINIO_CONSOLE_PORT:-9001}"
  KEYCLOAK_PORT="${KEYCLOAK_PORT:-8080}"
  ID_GENERATOR_PORT="${ID_GENERATOR_PORT:-8040}"
  MASTER_DATA_API_PORT="${MASTER_DATA_API_PORT:-8042}"
  NSR_MASTER_DATA_API_PORT="${NSR_MASTER_DATA_API_PORT:-8043}"
  VSSS_MASTER_DATA_API_PORT="${VSSS_MASTER_DATA_API_PORT:-8044}"
  FARMER_REGISTRY_STAFF_API_PORT="${FARMER_REGISTRY_STAFF_API_PORT:-8001}"
  FARMER_REGISTRY_PARTNER_API_PORT="${FARMER_REGISTRY_PARTNER_API_PORT:-8006}"
  FARMER_REGISTRY_UI_PORT="${FARMER_REGISTRY_UI_PORT:-3001}"
  NSR_REGISTRY_STAFF_API_PORT="${NSR_REGISTRY_STAFF_API_PORT:-8011}"
  NSR_REGISTRY_PARTNER_API_PORT="${NSR_REGISTRY_PARTNER_API_PORT:-8012}"
  NSR_REGISTRY_UI_PORT="${NSR_REGISTRY_UI_PORT:-3002}"
  VSSS_REGISTRY_STAFF_API_PORT="${VSSS_REGISTRY_STAFF_API_PORT:-8021}"
  VSSS_REGISTRY_PARTNER_API_PORT="${VSSS_REGISTRY_PARTNER_API_PORT:-8022}"
  VSSS_REGISTRY_UI_PORT="${VSSS_REGISTRY_UI_PORT:-3020}"
  IAM_STAFF_PORT="${IAM_STAFF_PORT:-8020}"
  AWE_API_PORT="${AWE_API_PORT:-8030}"
  AWE_UI_PORT="${AWE_UI_PORT:-8031}"
  STAFF_PORTAL_UI_PORT="${STAFF_PORTAL_UI_PORT:-3000}"
  LOAD_SAMPLE_DATA="${LOAD_SAMPLE_DATA:-true}"
  LOAD_GEO_DATA="${LOAD_GEO_DATA:-true}"
  LOAD_TEMPLATES="${LOAD_TEMPLATES:-true}"
  LOAD_IMAGES="${LOAD_IMAGES:-false}"
  AWE_REGISTRY_CALLBACK_SECRET_ID="${AWE_REGISTRY_CALLBACK_SECRET_ID:-00000000-0000-4000-8000-000000000001}"
  AWE_REGISTRY_CALLBACK_HMAC_SECRET="${AWE_REGISTRY_CALLBACK_HMAC_SECRET:-dev-registry-awe-callback-secret}"
  AWE_CALLBACK_CALLER_SERVICE="${AWE_CALLBACK_CALLER_SERVICE:-registry}"
  POSTGRES_SUPERUSER="${POSTGRES_SUPERUSER:-postgres}"

  docker_registry_ensure_ports "$variant"

  # Re-load after port rewrites
  set -a
  # shellcheck disable=SC1091
  source "${ROOT_DIR}/.env"
  set +a
  export USE_EXTERNAL_REDIS=false
}

docker_registry_wait_http() {
  local url="$1"
  local label="$2"
  local attempts="${3:-60}"
  echo "Waiting for ${label} (${url}) ..."
  for _ in $(seq 1 "$attempts"); do
    if curl -sf "$url" >/dev/null 2>&1; then
      echo "  ${label} is ready."
      return 0
    fi
    sleep 2
  done
  echo "ERROR: ${label} did not become ready" >&2
  return 1
}

# Docker Hub (and GitLab registry) often flake with "context deadline exceeded"
# mid-`compose up`. Pull missing images up-front with retries, then start with
# `--pull missing` so a transient Hub blip does not abort the whole stack.
docker_registry_pull_image() {
  local img="$1"
  local attempts="${2:-6}"
  local i delay

  [[ -n "$img" ]] || return 0
  if docker image inspect "$img" >/dev/null 2>&1; then
    echo "  present: ${img}"
    return 0
  fi

  for i in $(seq 1 "$attempts"); do
    echo "  pulling ${img} (attempt ${i}/${attempts}) ..."
    if docker pull "$img"; then
      return 0
    fi
    delay=$((i * 8))
    echo "  pull failed; retrying in ${delay}s ..."
    sleep "$delay"
  done
  echo "ERROR: could not pull ${img} after ${attempts} attempts" >&2
  return 1
}

docker_registry_ensure_variant_images() {
  local variant="$1"
  local -a images=()
  local img

  echo "Ensuring Docker images for ${variant} (pull with retries if missing) ..."

  # Shared infra + commons
  images+=(
    "${ID_GENERATOR_IMAGE:-openg2p/openg2p-id-generator:1.1.2}"
    "${IAM_STAFF_PORTAL_API_IMAGE:-openg2p/iam-staff-portal-api:1.4.4-rc.125}"
    "${AWE_API_IMAGE:-}"
    "${AWE_UI_IMAGE:-}"
    "${STAFF_PORTAL_UI_IMAGE:-}"
    "${MASTER_DATA_API_IMAGE:-}"
    "${REGISTRY_STAFF_PORTAL_UI_IMAGE:-}"
  )

  case "$variant" in
    farmer)
      images+=(
        "${FARMER_REGISTRY_STAFF_API_IMAGE:-}"
        "${FARMER_REGISTRY_PARTNER_API_IMAGE:-}"
        "${FARMER_REGISTRY_CELERY_IMAGE:-}"
        "${FARMER_REGISTRY_DB_SEED_IMAGE:-}"
      )
      ;;
    nsr)
      images+=(
        "${NSR_REGISTRY_STAFF_API_IMAGE:-}"
        "${NSR_REGISTRY_PARTNER_API_IMAGE:-}"
        "${NSR_REGISTRY_CELERY_IMAGE:-}"
        "${NSR_REGISTRY_DB_SEED_IMAGE:-}"
      )
      ;;
    vsss)
      images+=(
        "${VSSS_REGISTRY_STAFF_API_IMAGE:-openg2p/openg2p-vsss-staff-portal-api:1.2.0}"
        "${VSSS_REGISTRY_PARTNER_API_IMAGE:-openg2p/openg2p-vsss-partner-api:1.2.0}"
        "${VSSS_REGISTRY_CELERY_IMAGE:-openg2p/openg2p-vsss-celery:1.2.0}"
        "${VSSS_REGISTRY_DB_SEED_IMAGE:-openg2p/openg2p-vsss-db-seed:1.2.0}"
      )
      ;;
  esac

  for img in "${images[@]}"; do
    [[ -n "$img" ]] || continue
    docker_registry_pull_image "$img" || return 1
  done
}

# Stop existing containers for this variant (+ shared infra/commons) before a clean up.
# Volumes are kept (no -v); variant DBs are reset on the next up for a clean migrate+seed.
docker_registry_down_variant() {
  local variant="$1"
  local profile seed_profile label

  case "$variant" in
    farmer)
      profile="farmer-registry"
      seed_profile="farmer-registry-seed"
      label="Farmer"
      ;;
    nsr)
      profile="nsr-registry"
      seed_profile="nsr-registry-seed"
      label="NSR"
      ;;
    vsss)
      profile="vsss-registry"
      seed_profile="vsss-registry-seed"
      label="VSSS"
      ;;
    *)
      echo "Unknown variant for down: ${variant}" >&2
      return 1
      ;;
  esac

  echo "Stopping any existing ${label} Docker stack (infra + IAM/AWE + ${label}) ..."
  docker_registry_compose "${COMPOSE_FILES[@]}" \
    --profile infra --profile with-redis --profile commons \
    --profile "${profile}" --profile "${seed_profile}" \
    down --remove-orphans || true
  echo "  Previous ${label} stack stopped (volumes kept; variant DBs reset on next up)."
}

# Drop + recreate this variant's registry/master DBs so migrate creates current schema
# (kept volumes otherwise leave stale columns and seed hits duplicate keys).
docker_registry_reset_variant_dbs() {
  local variant="$1"
  local reg_db md_db

  case "$variant" in
    farmer)
      reg_db="farmer_registry_db"
      md_db="farmer_master_data_db"
      ;;
    nsr)
      reg_db="nsr_registry_db"
      md_db="nsr_master_data_db"
      ;;
    vsss)
      reg_db="vsss_registry_db"
      md_db="vsss_master_data_db"
      ;;
    *)
      echo "Unknown variant for DB reset: ${variant}" >&2
      return 1
      ;;
  esac

  echo "Resetting ${reg_db} + ${md_db} for clean migrate+seed ..."
  docker_registry_compose "${COMPOSE_FILES[@]}" --profile infra exec -T postgres \
    psql -U "${POSTGRES_SUPERUSER}" -v ON_ERROR_STOP=1 <<SQL
SELECT pg_terminate_backend(pid)
FROM pg_stat_activity
WHERE datname IN ('${reg_db}', '${md_db}')
  AND pid <> pg_backend_pid();
DROP DATABASE IF EXISTS ${reg_db};
DROP DATABASE IF EXISTS ${md_db};
CREATE DATABASE ${reg_db} OWNER postgres;
CREATE DATABASE ${md_db} OWNER postgres;
\\c ${reg_db}
CREATE EXTENSION IF NOT EXISTS pg_trgm;
SQL
  echo "  ${reg_db} and ${md_db} recreated."
}

docker_registry_container_publishes() {
  local name="$1"
  local port="$2"
  docker port "$name" 2>/dev/null | grep -Eq "(0\\.0\\.0\\.0|\\[::\\]|127\\.0\\.0\\.1):${port}$"
}

# Run keycloak-init once, with a hard timeout. A wedged kcadm (no log after
# "User already exists") previously blocked docker-*-up for 20+ minutes.
# Optional: KEYCLOAK_ENSURE_REGISTRY_CLIENTS=vsss-registry-staff-portal for a
# focused client+roles pass (skips bridge/spar/AWE seed work).
docker_registry_run_keycloak_init() {
  local timeout_s="${KEYCLOAK_INIT_TIMEOUT_SECS:-600}"
  if [[ -n "${KEYCLOAK_ENSURE_REGISTRY_CLIENTS:-}" ]]; then
    timeout_s="${KEYCLOAK_INIT_TIMEOUT_SECS:-300}"
  fi
  docker rm -f openg2p-keycloak-init >/dev/null 2>&1 || true
  echo "  Running keycloak-init (timeout ${timeout_s}s${KEYCLOAK_ENSURE_REGISTRY_CLIENTS:+; ensure ${KEYCLOAK_ENSURE_REGISTRY_CLIENTS}}) ..."
  # Always background + poll so macOS (no GNU timeout) and Linux behave the same.
  # Export ensure filter into compose (.env substitution for the service).
  KEYCLOAK_ENSURE_REGISTRY_CLIENTS="${KEYCLOAK_ENSURE_REGISTRY_CLIENTS:-}" \
  docker_registry_compose -f compose/docker-compose.infra.yml --profile infra \
    up keycloak-init --abort-on-container-exit --pull missing &
  local pid=$!
  local waited=0
  while kill -0 "$pid" 2>/dev/null; do
    if [[ "$waited" -ge "$timeout_s" ]]; then
      echo "  keycloak-init exceeded ${timeout_s}s — stopping (clients/users may already exist)." >&2
      kill "$pid" 2>/dev/null || true
      sleep 2
      kill -9 "$pid" 2>/dev/null || true
      docker rm -f openg2p-keycloak-init >/dev/null 2>&1 || true
      wait "$pid" 2>/dev/null || true
      return 0
    fi
    sleep 5
    waited=$((waited + 5))
  done
  wait "$pid" 2>/dev/null || true
  docker rm -f openg2p-keycloak-init >/dev/null 2>&1 || true
}

# Admin token for Keycloak checks (empty on failure).
docker_registry_keycloak_admin_token() {
  curl -sf -X POST "http://localhost:${KEYCLOAK_PORT}/realms/master/protocol/openid-connect/token" \
    -d "client_id=admin-cli" \
    -d "username=${KEYCLOAK_ADMIN:-admin}" \
    -d "password=${KEYCLOAK_ADMIN_PASSWORD:-admin}" \
    -d "grant_type=password" \
    | python3 -c 'import sys,json; print(json.load(sys.stdin).get("access_token",""))' 2>/dev/null || true
}

# True when the given OIDC clientId exists in the staff realm.
docker_registry_keycloak_client_ready() {
  local client_id="$1"
  local token realm
  token="$(docker_registry_keycloak_admin_token)"
  [[ -n "${token}" ]] || return 1
  realm="${KEYCLOAK_REALM:-staff}"
  curl -sf -H "Authorization: Bearer ${token}" \
    "http://localhost:${KEYCLOAK_PORT}/admin/realms/${realm}/clients?clientId=${client_id}&max=1" \
    | python3 -c 'import sys,json; raise SystemExit(0 if json.load(sys.stdin) else 1)' 2>/dev/null
}

# True when the IAM SSO client exists (init already did the important work).
docker_registry_keycloak_staff_client_ready() {
  docker_registry_keycloak_client_ready "iam-staff-portal"
}

# Ensure Keycloak client + staff roles and IAM application row for one variant.
# Safe to re-run when APIs are already healthy (ext-registry-up early path).
docker_registry_ensure_variant_auth() {
  local variant="$1"
  local profile seed_profile staff_port partner_port ui_port label seed_service mnemonic master_data_port
  docker_registry_variant_meta "$variant"

  echo "Ensuring Keycloak + IAM login wiring for ${label} (${mnemonic}) ..."
  if ! docker_registry_keycloak_client_ready "iam-staff-portal" \
     || ! docker_registry_keycloak_client_ready "${mnemonic}"; then
    echo "  Keycloak client missing for ${mnemonic} — running focused keycloak-init ..."
    KEYCLOAK_ENSURE_REGISTRY_CLIENTS="${mnemonic}" docker_registry_run_keycloak_init
  else
    # Client can exist while staff still lacks roles (init timed out / was skipped).
    echo "  Keycloak clients present — re-applying ${mnemonic} roles on staff ..."
    KEYCLOAK_ENSURE_REGISTRY_CLIENTS="${mnemonic}" docker_registry_run_keycloak_init
  fi

  local variants_json
  variants_json="$(
    python3 - <<PY
import json
print(json.dumps([
  {"mnemonic": "${mnemonic}", "url": "http://localhost:${ui_port}"},
]))
PY
  )"
  docker_registry_register_iam_apps "${variants_json}" || {
    echo "  WARN: IAM app registration for ${mnemonic} failed" >&2
    return 1
  }
  echo "  Login wiring ready for ${mnemonic}."
}

docker_registry_start_infra() {
  echo "Starting infra (Postgres, Redis, MinIO, Keycloak, ID Generator) ..."
  echo "  Postgres host port: ${POSTGRES_PORT}  Redis: ${REDIS_PORT}  Keycloak: ${KEYCLOAK_PORT}"
  # --pull missing: images were ensured (with retries) before this; do not abort
  # the stack if Hub flakes on a re-check of an already-local pin.
  docker_registry_compose "${COMPOSE_FILES[@]}" --profile infra --profile with-redis \
    up -d --remove-orphans --force-recreate --pull missing
  bash "${ROOT_DIR}/scripts/infra-wait.sh"
  docker_registry_run_keycloak_init
}

docker_registry_start_commons() {
  echo "Starting commons (IAM + AWE + Staff Portal hub) ..."
  docker_registry_compose "${COMPOSE_FILES[@]}" \
    --profile infra --profile with-redis --profile commons \
    up -d --remove-orphans --force-recreate --pull missing
  docker_registry_wait_http "http://localhost:${IAM_STAFF_PORT}/ping" "IAM staff API"
  docker_registry_wait_http "http://localhost:${AWE_API_PORT}/v1/awe/health" "AWE API"
  docker_registry_wait_staff_portal_hub
  # IAM seed_if_empty never updates existing IdP rows; sync Docker metadata URL.
  if [[ -x "${ROOT_DIR}/scripts/iam-sync-login-providers.sh" ]] || [[ -f "${ROOT_DIR}/scripts/iam-sync-login-providers.sh" ]]; then
    echo "Syncing IAM login_providers URLs from generated JSON ..."
    POSTGRES_HOST=localhost POSTGRES_PORT="${POSTGRES_PORT}" \
      bash "${ROOT_DIR}/scripts/iam-sync-login-providers.sh" || true
  fi
}

docker_registry_seed_awe_callback() {
  echo "Seeding AWE callback secret ..."
  local tmp_sql
  tmp_sql="$(mktemp)"
  export AWE_CALLBACK_SECRET_ID="$AWE_REGISTRY_CALLBACK_SECRET_ID"
  export AWE_CALLBACK_HMAC_SECRET="$AWE_REGISTRY_CALLBACK_HMAC_SECRET"
  export AWE_CALLBACK_CALLER_SERVICE
  envsubst '${AWE_CALLBACK_HMAC_SECRET} ${AWE_CALLBACK_SECRET_ID} ${AWE_CALLBACK_CALLER_SERVICE}' \
    < "${ROOT_DIR}/scripts/sql/awe-callback-secret.sql.tpl" > "$tmp_sql"

  for _ in $(seq 1 30); do
    if docker_registry_compose "${COMPOSE_FILES[@]}" --profile infra exec -T postgres \
      psql -U "${POSTGRES_SUPERUSER}" -d awe -tc "SELECT to_regclass('public.callback_secret')" \
      | grep -q callback_secret; then
      break
    fi
    sleep 2
  done

  docker_registry_compose "${COMPOSE_FILES[@]}" --profile infra exec -T postgres \
    psql -U "${POSTGRES_SUPERUSER}" -d awe -v ON_ERROR_STOP=1 < "$tmp_sql"
  rm -f "$tmp_sql"
  echo "  AWE callback secret ready."
}

docker_registry_register_iam_apps() {
  # Args: JSON array of {mnemonic,url}
  local variants_json="$1"
  local payload_file="${ROOT_DIR}/config/registry_registration_payload.json"

  if [[ ! -f "$payload_file" ]]; then
    echo "Missing ${payload_file}" >&2
    return 1
  fi

  echo "Registering IAM staff portal application(s) ..."
  docker_registry_compose "${COMPOSE_FILES[@]}" --profile commons run --rm --no-deps \
    -v "${ROOT_DIR}/scripts:/opt/openg2p-scripts:ro" \
    -v "${payload_file}:/opt/registry_registration_payload.json:ro" \
    -v "${ROOT_DIR}/generated/iam/docker/staff-portal-api.env:/opt/iam.env:ro" \
    -e IAM_STAFF_ENV_FILE=/opt/iam.env \
    -e REGISTRY_IAM_PAYLOAD=/opt/registry_registration_payload.json \
    -e REGISTRY_IAM_VARIANTS="${variants_json}" \
    --entrypoint python \
    iam-staff-api \
    /opt/openg2p-scripts/lib/iam_register_registry_apps.py
}

docker_registry_variant_meta() {
  # Sets: profile seed_profile staff_port partner_port ui_port label seed_service mnemonic master_data_port
  local variant="$1"
  case "$variant" in
    farmer)
      profile="farmer-registry"
      seed_profile="farmer-registry-seed"
      staff_port="${FARMER_REGISTRY_STAFF_API_PORT}"
      partner_port="${FARMER_REGISTRY_PARTNER_API_PORT}"
      ui_port="${FARMER_REGISTRY_UI_PORT}"
      master_data_port="${MASTER_DATA_API_PORT}"
      label="Farmer Registry"
      seed_service="farmer-registry-db-seed"
      mnemonic="farmer-registry-staff-portal"
      ;;
    nsr)
      profile="nsr-registry"
      seed_profile="nsr-registry-seed"
      staff_port="${NSR_REGISTRY_STAFF_API_PORT}"
      partner_port="${NSR_REGISTRY_PARTNER_API_PORT}"
      ui_port="${NSR_REGISTRY_UI_PORT}"
      master_data_port="${NSR_MASTER_DATA_API_PORT}"
      label="National Social Registry"
      seed_service="nsr-registry-db-seed"
      mnemonic="nsr-registry-staff-portal"
      ;;
    vsss)
      profile="vsss-registry"
      seed_profile="vsss-registry-seed"
      staff_port="${VSSS_REGISTRY_STAFF_API_PORT}"
      partner_port="${VSSS_REGISTRY_PARTNER_API_PORT}"
      ui_port="${VSSS_REGISTRY_UI_PORT}"
      master_data_port="${VSSS_MASTER_DATA_API_PORT}"
      label="Village Social Security System"
      seed_service="vsss-registry-db-seed"
      mnemonic="vsss-registry-staff-portal"
      ;;
    *)
      echo "Unknown variant: ${variant} (expected farmer|nsr|vsss)" >&2
      return 1
      ;;
  esac
}

docker_registry_print_urls() {
  local label="$1"
  local ui_port="$2"
  local staff_port="$3"
  local partner_port="$4"
  local master_data_port="$5"
  echo
  echo "${label} is up and seeded."
  echo "  Staff Portal : http://localhost:${STAFF_PORTAL_UI_PORT:-3000}  (hub — links to apps)"
  echo "  ${label} UI  : http://localhost:${ui_port}  (staff / staff)"
  echo "  Staff API    : http://localhost:${staff_port}/docs"
  echo "  Partner API  : http://localhost:${partner_port}/docs"
  echo "  Master Data  : http://localhost:${master_data_port}/docs"
  echo "  IAM          : http://localhost:${IAM_STAFF_PORT}"
  echo "  AWE API      : http://localhost:${AWE_API_PORT}/v1/awe/health"
  echo "  AWE Admin    : http://localhost:${AWE_UI_PORT}/"
  echo "  Keycloak     : http://localhost:${KEYCLOAK_PORT:-8080}  (staff / staff)"
  echo "  Postgres     : localhost:${POSTGRES_PORT}"
  echo "  Redis        : localhost:${REDIS_PORT}"
}

docker_registry_seed_variant() {
  local seed_profile="$1"
  local seed_service="$2"
  local label="$3"

  # The platform db-seed loader reads individuals/households straight out of
  # the openg2p-data country pack and indexes fixed keys
  # (internal_record_id, functional_record_id). The packs and the loader have
  # drifted: packs/ETH/samples/individuals.json still uses individual_id, so
  # the load dies with
  #     KeyError: 'internal_record_id'
  # Only the farmer variant has bridging scripts for this
  # (openg2p-data-demography-to-farmer-csv.py + ...-remap-farmer-seed-data.py);
  # every other variant hands the pack to the loader untouched. Since
  # LOAD_SAMPLE_DATA defaults to TRUE on this path, that meant a loud Python
  # traceback in the middle of an otherwise good bring-up, for sample rows that
  # were never going to load.
  #
  # Check the pack before asking for it, and say exactly why it is skipped.
  if [[ "${LOAD_SAMPLE_DATA}" == "true" ]]; then
    local _pack _samples
    _pack="${SAMPLE_COUNTRY_PACK:-${COUNTRY_PACK:-ETH}}"
    _samples="${OPENG2P_DATA_DIR:-${ROOT_DIR}/../openg2p-workspace/openg2p-data}/packs/${_pack}/samples/individuals.json"
    if [[ ! -f "$_samples" ]]; then
      echo "Sample data: skipping — no samples in country pack '${_pack}' (${_samples} not found)."
      LOAD_SAMPLE_DATA=false
    elif ! grep -q '"internal_record_id"' "$_samples" 2>/dev/null; then
      echo "Sample data: skipping — pack '${_pack}' predates the db-seed loader"
      echo "             (its individuals.json has no internal_record_id, so the load would"
      echo "             fail with KeyError). Set LOAD_SAMPLE_DATA=true to attempt it anyway."
      LOAD_SAMPLE_DATA=false
    fi
  fi

  echo "Seeding ${label} (LOAD_SAMPLE_DATA=${LOAD_SAMPLE_DATA}) ..."

  # The AWE tables, callback_secret included, are created by the AWE service
  # itself on startup (Base.metadata.create_all in its lifespan) — nothing else
  # creates them. The seed runs with --no-deps, so without this wait it can
  # reach the AWE step before AWE has ever started and fail with
  # `relation "public.callback_secret" does not exist`.
  if [[ "${AWE_DB_SEED_ENABLED:-true}" == "true" ]]; then
    docker_registry_wait_http \
      "http://localhost:${AWE_API_PORT:-8030}/v1/awe/health" "AWE API (schema owner)" 90
  fi

  # Seed services depend_on postgres/minio (infra). Even with --no-deps, Compose
  # still requires those services to be *defined* in the project, so the infra
  # profile must be enabled alongside the seed profile.
  docker_registry_compose "${COMPOSE_FILES[@]}" \
    --profile infra --profile with-redis --profile "${seed_profile}" \
    run --rm --no-deps --pull missing \
    -e "LOAD_SAMPLE_DATA=${LOAD_SAMPLE_DATA}" \
    -e "LOAD_GEO_DATA=${LOAD_GEO_DATA}" \
    -e "LOAD_TEMPLATES=${LOAD_TEMPLATES}" \
    -e "LOAD_IMAGES=${LOAD_IMAGES}" \
    -e "AWE_DB_SEED_ENABLED=true" \
    "${seed_service}"

  # Farmer sample JSON still ships legacy enums and skips history tables.
  if [[ "$seed_service" == "farmer-registry-db-seed" && "${LOAD_SAMPLE_DATA}" == "true" ]]; then
    echo "Post-processing Farmer sample seed (enums + history) ..."
    PGHOST=localhost \
      PGPORT="${POSTGRES_PORT}" \
      PGDATABASE=farmer_registry_db \
      PGUSER="${POSTGRES_SUPERUSER}" \
      PGPASSWORD="${POSTGRES_PASSWORD}" \
      bash "${ROOT_DIR}/scripts/farmer-post-seed.sh"
  fi
}

# Ensure infra/commons are running without tearing them down (no --force-recreate).
# Optional arg: registry Keycloak client id / IAM mnemonic (e.g. vsss-registry-staff-portal).
# When set, do not skip keycloak-init merely because iam-staff-portal exists — that
# left VSSS (and other late clients) without roles after a timed-out or skipped init.
docker_registry_ensure_infra_commons() {
  local required_client="${1:-}"
  echo "Ensuring infra is up (no recreate) ..."
  docker_registry_compose "${COMPOSE_FILES[@]}" --profile infra --profile with-redis \
    up -d --remove-orphans --pull missing
  bash "${ROOT_DIR}/scripts/infra-wait.sh"
  docker rm -f openg2p-keycloak-init >/dev/null 2>&1 || true
  if docker_registry_keycloak_staff_client_ready \
     && { [[ -z "${required_client}" ]] || docker_registry_keycloak_client_ready "${required_client}"; }; then
    echo "  Keycloak iam-staff-portal${required_client:+ + ${required_client}} present; skipping full keycloak-init."
  else
    echo "  Keycloak clients missing or incomplete${required_client:+ (need ${required_client})}; running keycloak-init ..."
    if [[ -n "${required_client}" ]]; then
      KEYCLOAK_ENSURE_REGISTRY_CLIENTS="${required_client}" docker_registry_run_keycloak_init
    else
      docker_registry_run_keycloak_init
    fi
  fi

  echo "Ensuring commons (IAM + AWE + Staff Portal hub) are up (no recreate) ..."
  docker_registry_compose "${COMPOSE_FILES[@]}" \
    --profile infra --profile with-redis --profile commons \
    up -d --remove-orphans --pull missing
  docker_registry_wait_http "http://localhost:${IAM_STAFF_PORT}/ping" "IAM staff API"
  docker_registry_wait_http "http://localhost:${AWE_API_PORT}/v1/awe/health" "AWE API"
  docker_registry_wait_staff_portal_hub
  if [[ -f "${ROOT_DIR}/scripts/iam-sync-login-providers.sh" ]]; then
    echo "Syncing IAM login_providers URLs from generated JSON ..."
    POSTGRES_HOST=localhost POSTGRES_PORT="${POSTGRES_PORT}" \
      bash "${ROOT_DIR}/scripts/iam-sync-login-providers.sh" || true
  fi
  docker_registry_seed_awe_callback
}

docker_registry_wait_staff_portal_hub() {
  # Hub is optional-ish for API work but required for the app-launcher experience.
  docker_registry_wait_http "http://localhost:${STAFF_PORTAL_UI_PORT:-3000}/" "Staff Portal hub" 60 || true
}

# Resume after a failed *-up: keep running containers, start missing ones, seed.
# Optional: RESET_DBS=1 to drop/recreate variant DBs and recreate apps (migrate) first.
docker_registry_continue_variant() {
  local variant="$1"
  local profile seed_profile staff_port partner_port ui_port label seed_service mnemonic master_data_port
  local recreate_flag=()

  docker_registry_variant_meta "$variant"

  echo "============================================="
  echo " Continue ${label} (resume; no full teardown)"
  echo "============================================="

  bash "${ROOT_DIR}/scripts/sync-image-env.sh"
  bash "${ROOT_DIR}/scripts/generate-docker-config.sh"
  set -a
  # shellcheck disable=SC1091
  source "${ROOT_DIR}/.env"
  set +a
  export USE_EXTERNAL_REDIS=false

  docker_registry_ensure_variant_images "$variant"
  docker_registry_variant_meta "$variant"
  docker_registry_ensure_infra_commons "${mnemonic}"

  # Re-resolve ports after env sync / generate
  docker_registry_variant_meta "$variant"

  if [[ "${RESET_DBS:-0}" == "1" || "${RESET_DBS:-}" == "true" ]]; then
    echo "RESET_DBS=1 — resetting ${variant} DBs and recreating app containers ..."
    docker_registry_reset_variant_dbs "$variant"
    recreate_flag=(--force-recreate)
  fi

  echo "Starting/ensuring ${label} containers (master-data, APIs, Celery, UI) ..."
  if [[ ${#recreate_flag[@]} -gt 0 ]]; then
    docker_registry_compose "${COMPOSE_FILES[@]}" \
      --profile infra --profile with-redis --profile commons --profile "${profile}" \
      up -d --remove-orphans --pull missing "${recreate_flag[@]}"
  else
    docker_registry_compose "${COMPOSE_FILES[@]}" \
      --profile infra --profile with-redis --profile commons --profile "${profile}" \
      up -d --remove-orphans --pull missing
  fi

  docker_registry_wait_http "http://localhost:${master_data_port}/ping" "Master Data API" 90
  docker_registry_wait_http "http://localhost:${staff_port}/ping" "${label} staff API" 90

  docker_registry_ensure_variant_auth "$variant"
  docker_registry_seed_variant "$seed_profile" "$seed_service" "$label"
  docker_registry_print_urls "$label" "$ui_port" "$staff_port" "$partner_port" "$master_data_port"
}

# Stop every OpenG2P compose profile (infra, commons, farmer, nsr, pbms, bridge, spar).
docker_registry_down_all() {
  echo "Stopping all OpenG2P Docker Compose services ..."
  docker_registry_compose "${COMPOSE_FILES[@]}" \
    --profile infra --profile with-redis --profile commons \
    --profile farmer-registry --profile farmer-registry-seed \
    --profile nsr-registry --profile nsr-registry-seed \
    --profile vsss-registry --profile vsss-registry-seed \
    --profile pbms --profile bridge --profile spar --profile full \
    down --remove-orphans || true
  echo "  All OpenG2P compose services stopped (volumes kept)."
  echo "  Remove volumes too: make docker-clean"
}

# VARIANT=farmer|nsr
docker_registry_up_variant() {
  local variant="$1"
  local profile seed_profile staff_port partner_port ui_port label seed_service mnemonic master_data_port

  docker_registry_variant_meta "$variant"

  echo "============================================="
  echo " Docker-only ${label}"
  echo "============================================="

  bash "${ROOT_DIR}/scripts/sync-image-env.sh"

  # Always stop first so port maps / images / env are applied cleanly on up.
  docker_registry_down_variant "$variant"

  # Regenerate after port selection so UI/IAM/AWE env match published ports.
  bash "${ROOT_DIR}/scripts/generate-docker-config.sh"

  # Re-load .env after sync/generate so image pins used below match compose.
  set -a
  # shellcheck disable=SC1091
  source "${ROOT_DIR}/.env"
  set +a
  export USE_EXTERNAL_REDIS=false

  docker_registry_ensure_variant_images "$variant"

  docker_registry_start_infra
  docker_registry_start_commons
  docker_registry_seed_awe_callback
  docker_registry_reset_variant_dbs "$variant"

  # Refresh ports from env (may have been rewritten)
  docker_registry_variant_meta "$variant"

  echo "Starting ${label} containers (master-data, staff API, partner API, Celery, UI) ..."
  docker_registry_compose "${COMPOSE_FILES[@]}" \
    --profile infra --profile with-redis --profile commons --profile "${profile}" \
    up -d --remove-orphans --force-recreate --pull missing

  docker_registry_wait_http "http://localhost:${master_data_port}/ping" "Master Data API" 90
  docker_registry_wait_http "http://localhost:${staff_port}/ping" "${label} staff API" 90

  docker_registry_ensure_variant_auth "$variant"
  docker_registry_seed_variant "$seed_profile" "$seed_service" "$label"
  docker_registry_print_urls "$label" "$ui_port" "$staff_port" "$partner_port" "$master_data_port"
}
