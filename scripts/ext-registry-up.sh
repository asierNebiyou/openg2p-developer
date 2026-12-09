#!/usr/bin/env bash
# Piece 1 of 3: bring up the social registry (SR) for one extension.
#
# Independent on purpose: run this alone, or skip it entirely when the SR is
# already running and go straight to ext-pbms-up.sh / ext-connector-up.sh.
#
#   EXT=vsss bash scripts/ext-registry-up.sh
#
# Already-healthy stacks are left alone. Pass FORCE_RECREATE=1 to tear the
# Docker stack down and rebuild it.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

# shellcheck disable=SC1091
source "${ROOT_DIR}/scripts/lib/ext-stack.sh"
ext_stack_resolve "${EXT:-${1:-}}"
ext_stack_banner

# Probe /ping (same as the Compose healthcheck). /docs can lag or 404 while
# the process is already healthy — that used to fail ext-up with partner up.
STAFF_URL="http://127.0.0.1:${EXT_STAFF_API_PORT}/ping"
PARTNER_URL="http://127.0.0.1:${EXT_PARTNER_API_PORT}/ping"

if [[ "${FORCE_RECREATE:-0}" != "1" ]] \
   && ext_stack_http_ok "$STAFF_URL" 200 \
   && ext_stack_http_ok "$PARTNER_URL" 200; then
  echo "SR for ${EXT_LABEL} is already up:"
  echo "  staff API   ${STAFF_URL}"
  echo "  partner API ${PARTNER_URL}"
  echo "Nothing to do. FORCE_RECREATE=1 to rebuild it anyway."
  exit 0
fi

if [[ "$EXT_IS_BUILTIN" == "true" ]]; then
  # Built-ins have published (or locally built) images and a Compose profile.
  echo "==> Starting the Docker ${EXT_LABEL} stack ..."
  case "$EXT_DOCKER_PROFILE" in
    vsss)   bash "${ROOT_DIR}/scripts/docker-vsss-up.sh" ;;
    nsr)    bash "${ROOT_DIR}/scripts/docker-nsr-up.sh" ;;
    farmer) bash "${ROOT_DIR}/scripts/docker-farmer-up.sh" ;;
    *)      echo "No Docker profile for ${EXT_VARIANT}" >&2; exit 1 ;;
  esac
else
  # Custom extensions run natively off the manifest.
  echo "==> Bootstrapping the native ${EXT_LABEL} stack ..."
  if [[ ! -d "${EXT_PRODUCT_REPO_PATH}" ]]; then
    echo "Product repo missing at ${EXT_PRODUCT_REPO_PATH}." >&2
    echo "Create it with: make extension-package NAME=${EXT_VARIANT}" >&2
    exit 1
  fi
  make extension-setup NAME="${EXT_VARIANT}"
  bash "${ROOT_DIR}/scripts/run-registry-variant.sh" "${EXT_VARIANT}"
fi

echo "==> Waiting for the registry APIs ..."
fail=0
ext_stack_wait_http "$STAFF_URL" 200 90 || { echo "FAIL staff API ${STAFF_URL}" >&2; fail=1; }
ext_stack_wait_http "$PARTNER_URL" 200 90 || { echo "FAIL partner API ${PARTNER_URL}" >&2; fail=1; }

if [[ "$fail" -ne 0 ]]; then
  echo "SR did not come up." >&2
  echo "Partner can be up while staff is not: staff depends on IAM + AWE + master-data." >&2
  echo "Check:" >&2
  echo "  docker ps -a --filter name=openg2p --format '{{.Names}} {{.Status}}' | grep -E 'vsss-registry-staff-api|iam-staff|awe|vsss-master|postgres'" >&2
  echo "  docker logs --tail 80 openg2p-${EXT_TOKEN}-registry-staff-api" >&2
  echo "  docker logs --tail 40 openg2p-iam-staff-api" >&2
  echo "  docker logs --tail 40 openg2p-awe" >&2
  echo "  docker logs --tail 40 openg2p-${EXT_TOKEN}-master-data-api" >&2
  exit 1
fi

echo
echo "SR is up."
echo "  Staff API   http://127.0.0.1:${EXT_STAFF_API_PORT}/ping  (docs: /docs)"
echo "  Partner API http://127.0.0.1:${EXT_PARTNER_API_PORT}/ping"
echo "  Staff UI    http://127.0.0.1:${EXT_UI_PORT}"
echo "Next (either order, both independent):"
echo "  EXT=${EXT_TOKEN} make ext-pbms-up"
echo "  EXT=${EXT_TOKEN} make ext-connector-up"
