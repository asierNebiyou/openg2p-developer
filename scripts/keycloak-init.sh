#!/usr/bin/env bash
# Idempotently create the OpenG2P local "staff" Keycloak realm, OIDC clients,
# roles, and a default developer user. Safe to re-run on every `make infra-up`.
set -euo pipefail

KEYCLOAK_URL="${KEYCLOAK_URL:-http://keycloak:8080}"
KEYCLOAK_ADMIN="${KEYCLOAK_ADMIN:-admin}"
KEYCLOAK_ADMIN_PASSWORD="${KEYCLOAK_ADMIN_PASSWORD:-admin}"
KEYCLOAK_REALM="${KEYCLOAK_REALM:-staff}"
IAM_STAFF_PORT="${IAM_STAFF_PORT:-8020}"
FARMER_REGISTRY_UI_PORT="${FARMER_REGISTRY_UI_PORT:-3001}"
NSR_REGISTRY_UI_PORT="${NSR_REGISTRY_UI_PORT:-3002}"
VSSS_REGISTRY_UI_PORT="${VSSS_REGISTRY_UI_PORT:-3020}"
STAFF_PORTAL_UI_PORT="${STAFF_PORTAL_UI_PORT:-3000}"
PBMS_HTTP_PORT="${PBMS_HTTP_PORT:-8069}"
G2P_BRIDGE_API_PORT="${G2P_BRIDGE_API_PORT:-8002}"
SPAR_MAPPER_API_PORT="${SPAR_MAPPER_API_PORT:-8004}"
SPAR_BENE_API_PORT="${SPAR_BENE_API_PORT:-8005}"
KEYCLOAK_IAM_CLIENT_SECRET="${KEYCLOAK_IAM_CLIENT_SECRET:-dev-iam-staff-secret}"
KEYCLOAK_AWE_RESOLVER_CLIENT_SECRET="${KEYCLOAK_AWE_RESOLVER_CLIENT_SECRET:-dev-awe-resolver-secret}"
AWE_UI_PORT="${AWE_UI_PORT:-8031}"
KEYCLOAK_DEV_USER="${KEYCLOAK_DEV_USER:-staff}"
KEYCLOAK_DEV_PASSWORD="${KEYCLOAK_DEV_PASSWORD:-staff}"
# AWE demo approvers (Stage 1 / Stage 2) — password matches helm aweApproverUserPassword.
KEYCLOAK_AWE_APPROVER_PASSWORD="${KEYCLOAK_AWE_APPROVER_PASSWORD:-pass}"
AWE_APPROVER_ROLES=(
  "Operations Administrator"
  "Technical Administrator"
)

if [[ -f /scripts/lib/keycloak-registry-roles.sh ]]; then
  # shellcheck disable=SC1091
  source /scripts/lib/keycloak-registry-roles.sh
elif [[ -f "$(dirname "${BASH_SOURCE[0]}")/lib/keycloak-registry-roles.sh" ]]; then
  # shellcheck disable=SC1091
  source "$(dirname "${BASH_SOURCE[0]}")/lib/keycloak-registry-roles.sh"
else
  echo "[keycloak-init] Missing keycloak-registry-roles.sh" >&2
  exit 1
fi

KCADM_BIN="${KCADM:-/opt/keycloak/bin/kcadm.sh}"

# Every kcadm call spawns its own JVM, and one of them can wedge indefinitely
# even while Keycloak itself answers the admin API in milliseconds — seen here
# hanging 25+ minutes on a single add-roles, after which the whole bring-up sits
# forever with the realm half-populated and no AWE approver users. Bound each
# call so a stuck one fails the step instead of stalling the run. 120s is far
# above a normal call (a few seconds, mostly JVM start).
KCADM_TIMEOUT="${KCADM_TIMEOUT:-120}"
kcadm() {
  # `|| rc=$?` keeps set -e from aborting here, so callers that already handle
  # a non-zero kcadm (|| true, if !, $(...)) keep behaving exactly as before.
  local rc=0
  timeout --kill-after=10s "${KCADM_TIMEOUT}s" "${KCADM_BIN}" "$@" || rc=$?
  if (( rc == 124 || rc == 137 )); then
    echo "[keycloak-init] kcadm timed out after ${KCADM_TIMEOUT}s: $*" >&2
  fi
  return "$rc"
}
KCADM=kcadm

wait_for_keycloak() {
  local host="${KEYCLOAK_HOST:-keycloak}"
  local port="${KEYCLOAK_PORT:-8080}"
  local attempt

  for attempt in $(seq 1 60); do
    if (echo >"/dev/tcp/${host}/${port}") >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  echo "Keycloak did not become ready at ${KEYCLOAK_URL}" >&2
  return 1
}

kc_login() {
  "${KCADM}" config credentials \
    --server "${KEYCLOAK_URL}" \
    --realm master \
    --user "${KEYCLOAK_ADMIN}" \
    --password "${KEYCLOAK_ADMIN_PASSWORD}" >/dev/null
}

realm_exists() {
  "${KCADM}" get "realms/${KEYCLOAK_REALM}" >/dev/null 2>&1
}

ensure_realm() {
  if realm_exists; then
    echo "[keycloak-init] Realm '${KEYCLOAK_REALM}' already exists"
    return 0
  fi

  echo "[keycloak-init] Creating realm '${KEYCLOAK_REALM}' ..."
  "${KCADM}" create realms \
    -s "realm=${KEYCLOAK_REALM}" \
    -s enabled=true \
    -s sslRequired=none \
    -s registrationAllowed=false \
    -s loginWithEmailAllowed=true \
    -s duplicateEmailsAllowed=false \
    -s resetPasswordAllowed=true \
    -s editUsernameAllowed=false \
    -s bruteForceProtected=false
}

client_internal_id() {
  local client_id="$1"
  "${KCADM}" get clients -r "${KEYCLOAK_REALM}" -q "clientId=${client_id}" --fields id 2>/dev/null \
    | sed -n 's/.*"id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' \
    | head -1
}

ensure_client() {
  local client_id="$1"
  shift
  local internal_id
  internal_id="$(client_internal_id "${client_id}" || true)"

  if [[ -z "${internal_id}" ]]; then
    echo "[keycloak-init]   + client ${client_id}"
    "${KCADM}" create clients -r "${KEYCLOAK_REALM}" -s "clientId=${client_id}" "$@"
  else
    echo "[keycloak-init]   ~ client ${client_id}"
    "${KCADM}" update "clients/${internal_id}" -r "${KEYCLOAK_REALM}" "$@"
  fi
}

ensure_client_role() {
  local client_id="$1"
  local role_name="$2"
  local client_uuid
  client_uuid="$(client_internal_id "${client_id}")"
  [[ -n "${client_uuid}" ]] || return 0

  if "${KCADM}" get "clients/${client_uuid}/roles/${role_name}" -r "${KEYCLOAK_REALM}" >/dev/null 2>&1; then
    return 0
  fi

  echo "[keycloak-init]   + client role ${client_id}/${role_name}"
  "${KCADM}" create "clients/${client_uuid}/roles" -r "${KEYCLOAK_REALM}" -s "name=${role_name}" >/dev/null 2>&1 || true
}

assign_client_role() {
  local username="$1"
  local client_id="$2"
  local role_name="$3"

  if ! "${KCADM}" get users -r "${KEYCLOAK_REALM}" -q "username=${username}" --fields id >/dev/null 2>&1; then
    return 0
  fi

  "${KCADM}" add-roles \
    -r "${KEYCLOAK_REALM}" \
    --uusername "${username}" \
    --cclientid "${client_id}" \
    --rolename "${role_name}" >/dev/null 2>&1 || true
}

assign_realm_management_role() {
  local service_account_username="$1"
  local role_name="$2"

  "${KCADM}" add-roles \
    -r "${KEYCLOAK_REALM}" \
    --uusername "${service_account_username}" \
    --cclientid realm-management \
    --rolename "${role_name}" >/dev/null 2>&1 || true
}

ensure_user() {
  # ensure_user <username> <password> <email> <firstName> <lastName>
  local username="$1"
  local password="$2"
  local email="$3"
  local first_name="$4"
  local last_name="$5"
  local user_id

  user_id="$("${KCADM}" get users -r "${KEYCLOAK_REALM}" -q "username=${username}" --fields id 2>/dev/null \
    | sed -n 's/.*"id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' \
    | head -1)"

  if [[ -z "${user_id}" ]]; then
    echo "[keycloak-init] Creating user '${username}'"
    "${KCADM}" create users -r "${KEYCLOAK_REALM}" \
      -s "username=${username}" \
      -s enabled=true \
      -s "email=${email}" \
      -s emailVerified=true \
      -s "firstName=${first_name}" \
      -s "lastName=${last_name}"
  else
    echo "[keycloak-init] User '${username}' already exists"
  fi

  echo "[keycloak-init]   ~ password for '${username}'"
  "${KCADM}" set-password -r "${KEYCLOAK_REALM}" \
    --username "${username}" \
    --new-password "${password}" \
    --temporary=false
}

# Comma/space-separated registry staff clients to ensure. Empty = all three.
# Used by docker bring-up when iam-staff-portal already exists but a variant
# (e.g. vsss) was never fully role-seeded — full init was skipped too early.
keycloak_registry_clients() {
  local raw="${KEYCLOAK_ENSURE_REGISTRY_CLIENTS:-}"
  if [[ -z "${raw}" ]]; then
    echo "nsr-registry-staff-portal farmer-registry-staff-portal vsss-registry-staff-portal"
    return 0
  fi
  echo "${raw}" | tr ',;' ' ' 
}

ensure_dev_user() {
  ensure_user \
    "${KEYCLOAK_DEV_USER}" \
    "${KEYCLOAK_DEV_PASSWORD}" \
    "${KEYCLOAK_DEV_USER}@localhost" \
    "Local" \
    "Developer"

  local -a clients=()
  # shellcheck disable=SC2207
  clients=( $(keycloak_registry_clients) )
  local role_n="${#REGISTRY_STAFF_CLIENT_ROLES[@]}"
  local client_n="${#clients[@]}"
  local total=$((role_n * client_n))
  local assign_awe=1
  if [[ -n "${KEYCLOAK_ENSURE_REGISTRY_CLIENTS:-}" ]]; then
    # Focused ensure: only the named registry client(s); skip AWE_ADMIN spam.
    assign_awe=0
  else
    total=$((total + 1))
  fi
  local i=0
  echo "[keycloak-init] Assigning registry roles to '${KEYCLOAK_DEV_USER}' (${total} kcadm calls) ..."
  for role in "${REGISTRY_STAFF_CLIENT_ROLES[@]}"; do
    for client in "${clients[@]}"; do
      i=$((i + 1))
      echo "[keycloak-init]   [${i}/${total}] ${KEYCLOAK_DEV_USER} <- ${client}/${role}"
      assign_client_role "${KEYCLOAK_DEV_USER}" "${client}" "${role}"
    done
  done
  if [[ "$assign_awe" -eq 1 ]]; then
    i=$((i + 1))
    echo "[keycloak-init]   [${i}/${total}] ${KEYCLOAK_DEV_USER} <- awe-admin-portal/AWE_ADMIN"
    assign_client_role "${KEYCLOAK_DEV_USER}" "awe-admin-portal" "AWE_ADMIN"
  fi
}

# AWE seeded policies use alex.carter (Stage 1) and nina.patel (Stage 2).
ensure_awe_approver_users() {
  local username role
  local role_n="${#AWE_APPROVER_ROLES[@]}"
  local total=$((2 * role_n * 3))
  local i=0

  echo "[keycloak-init] Ensuring AWE approver users (Op Admin + Tech Admin) ..."

  ensure_user "alex.carter" "${KEYCLOAK_AWE_APPROVER_PASSWORD}" \
    "alex.carter@email.com" "Alex" "Carter"
  ensure_user "nina.patel" "${KEYCLOAK_AWE_APPROVER_PASSWORD}" \
    "nina.patel@email.com" "Nina" "Patel"

  echo "[keycloak-init] Assigning AWE approver roles (${total} kcadm calls) ..."
  for username in alex.carter nina.patel; do
    for role in "${AWE_APPROVER_ROLES[@]}"; do
      for client in farmer-registry-staff-portal nsr-registry-staff-portal vsss-registry-staff-portal; do
        i=$((i + 1))
        echo "[keycloak-init]   [${i}/${total}] ${username} <- ${client}/${role}"
        assign_client_role "${username}" "${client}" "${role}"
      done
    done
  done
}

ensure_awe_clients() {
  ensure_client "awe-admin-portal" \
    -s enabled=true \
    -s publicClient=true \
    -s standardFlowEnabled=true \
    -s directAccessGrantsEnabled=true \
    -s 'redirectUris=["http://localhost:'"${AWE_UI_PORT}"'/*"]' \
    -s 'webOrigins=["http://localhost:'"${AWE_UI_PORT}"'"]'

  ensure_client_role "awe-admin-portal" "AWE_ADMIN"
  ensure_client_role "awe-admin-portal" "AWE_VIEWER"

  ensure_client "awe-admin-resolver" \
    -s enabled=true \
    -s publicClient=false \
    -s secret="${KEYCLOAK_AWE_RESOLVER_CLIENT_SECRET}" \
    -s serviceAccountsEnabled=true \
    -s standardFlowEnabled=false \
    -s directAccessGrantsEnabled=false

  for role in view-users view-clients query-groups; do
    assign_realm_management_role "service-account-awe-admin-resolver" "${role}"
  done
}

echo "[keycloak-init] Waiting for Keycloak at ${KEYCLOAK_URL} ..."
wait_for_keycloak
kc_login
ensure_realm

echo "[keycloak-init] Ensuring OIDC clients in realm '${KEYCLOAK_REALM}' ..."

# Focused mode: only iam-staff-portal + named registry client(s) + roles for staff.
# Set KEYCLOAK_ENSURE_REGISTRY_CLIENTS=vsss-registry-staff-portal (comma-separated OK).
FOCUSED_ENSURE=0
if [[ -n "${KEYCLOAK_ENSURE_REGISTRY_CLIENTS:-}" ]]; then
  FOCUSED_ENSURE=1
  echo "[keycloak-init] Focused ensure: ${KEYCLOAK_ENSURE_REGISTRY_CLIENTS}"
fi

# IAM Staff Portal API — confidential client used for the browser SSO code flow.
# Include Staff/Farmer/NSR/VSSS UI URLs so Keycloak accepts post_logout_redirect_uri
# (IAM logout uses login_providers.default_redirect_uri).
# Keycloak 26 kcadm rejects dotted -s 'attributes.foo=...'; pass attributes as JSON.
IAM_POST_LOGOUT_REDIRECT_URIS="http://localhost:${STAFF_PORTAL_UI_PORT}/*##http://localhost:${FARMER_REGISTRY_UI_PORT}/*##http://localhost:${NSR_REGISTRY_UI_PORT}/*##http://localhost:${VSSS_REGISTRY_UI_PORT}/*##http://localhost:${IAM_STAFF_PORT}/auth/callback"
IAM_CLIENT_ATTRIBUTES="$(printf '{"post.logout.redirect.uris":"%s"}' "${IAM_POST_LOGOUT_REDIRECT_URIS}")"
ensure_client "iam-staff-portal" \
  -s enabled=true \
  -s publicClient=false \
  -s secret="${KEYCLOAK_IAM_CLIENT_SECRET}" \
  -s standardFlowEnabled=true \
  -s directAccessGrantsEnabled=true \
  -s serviceAccountsEnabled=false \
  -s 'redirectUris=["http://localhost:'"${IAM_STAFF_PORT}"'/auth/callback","http://localhost:'"${STAFF_PORTAL_UI_PORT}"'/*","http://localhost:'"${FARMER_REGISTRY_UI_PORT}"'/*","http://localhost:'"${NSR_REGISTRY_UI_PORT}"'/*","http://localhost:'"${VSSS_REGISTRY_UI_PORT}"'/*"]' \
  -s 'webOrigins=["+"]' \
  -s "attributes=${IAM_CLIENT_ATTRIBUTES}"

ensure_registry_staff_client() {
  local client_id="$1"
  local ui_port="$2"
  ensure_client "${client_id}" \
    -s enabled=true \
    -s publicClient=true \
    -s standardFlowEnabled=true \
    -s directAccessGrantsEnabled=true \
    -s 'redirectUris=["http://localhost:'"${ui_port}"'/*"]' \
    -s 'webOrigins=["http://localhost:'"${ui_port}"'"]'
}

# shellcheck disable=SC2207
REGISTRY_CLIENTS_TO_ENSURE=( $(keycloak_registry_clients) )
for client in "${REGISTRY_CLIENTS_TO_ENSURE[@]}"; do
  case "$client" in
    nsr-registry-staff-portal)
      ensure_registry_staff_client "$client" "${NSR_REGISTRY_UI_PORT}" ;;
    farmer-registry-staff-portal)
      ensure_registry_staff_client "$client" "${FARMER_REGISTRY_UI_PORT}" ;;
    vsss-registry-staff-portal)
      ensure_registry_staff_client "$client" "${VSSS_REGISTRY_UI_PORT}" ;;
    *)
      echo "[keycloak-init] Unknown registry client '${client}' — creating with UI :${VSSS_REGISTRY_UI_PORT}" >&2
      ensure_registry_staff_client "$client" "${VSSS_REGISTRY_UI_PORT}" ;;
  esac
done

if [[ "$FOCUSED_ENSURE" -eq 0 ]]; then
  ensure_client "g2p-bridge" \
    -s enabled=true \
    -s publicClient=false \
    -s secret=dev-g2p-bridge-secret \
    -s serviceAccountsEnabled=true \
    -s standardFlowEnabled=false \
    -s directAccessGrantsEnabled=true \
    -s 'redirectUris=["http://localhost:'"${G2P_BRIDGE_API_PORT}"'/*"]' \
    -s 'webOrigins=["+"]'

  ensure_client "spar-mapper" \
    -s enabled=true \
    -s publicClient=false \
    -s secret=dev-spar-mapper-secret \
    -s serviceAccountsEnabled=true \
    -s standardFlowEnabled=false \
    -s directAccessGrantsEnabled=true \
    -s 'redirectUris=["http://localhost:'"${SPAR_MAPPER_API_PORT}"'/*"]' \
    -s 'webOrigins=["+"]'

  ensure_client "spar-bene-portal" \
    -s enabled=true \
    -s publicClient=true \
    -s standardFlowEnabled=true \
    -s directAccessGrantsEnabled=true \
    -s 'redirectUris=["http://localhost:'"${SPAR_BENE_API_PORT}"'/*"]' \
    -s 'webOrigins=["+"]'

  ensure_client "openg2p-pbms-local" \
    -s enabled=true \
    -s publicClient=true \
    -s standardFlowEnabled=true \
    -s directAccessGrantsEnabled=true \
    -s 'redirectUris=["http://localhost:'"${PBMS_HTTP_PORT}"'/*"]' \
    -s 'webOrigins=["http://localhost:'"${PBMS_HTTP_PORT}"'"]'

  ensure_awe_clients
fi

for role in "${REGISTRY_STAFF_CLIENT_ROLES[@]}"; do
  for client in "${REGISTRY_CLIENTS_TO_ENSURE[@]}"; do
    ensure_client_role "${client}" "${role}"
  done
done

ensure_dev_user

if [[ "$FOCUSED_ENSURE" -eq 0 ]]; then
  ensure_awe_approver_users
  if [[ -f /keycloak-ensure-extension-clients.sh ]]; then
    OPENG2P_WORKSPACE="${OPENG2P_WORKSPACE:-/workspace}" \
      bash /keycloak-ensure-extension-clients.sh || true
  fi
fi

echo "[keycloak-init] Done. Realm: ${KEYCLOAK_URL}/realms/${KEYCLOAK_REALM}"
echo "[keycloak-init] Dev login: ${KEYCLOAK_DEV_USER} / ${KEYCLOAK_DEV_PASSWORD}"
if [[ "$FOCUSED_ENSURE" -eq 0 ]]; then
  echo "[keycloak-init] AWE Stage 1 approver: alex.carter / ${KEYCLOAK_AWE_APPROVER_PASSWORD}"
  echo "[keycloak-init] AWE Stage 2 approver: nina.patel / ${KEYCLOAK_AWE_APPROVER_PASSWORD}"
fi
