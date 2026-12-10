#!/usr/bin/env bash
# Give the Odoo admin user the PBMS roles.
#
# Installing g2p_pbms does NOT grant them: every PBMS menu is gated behind the
# groups in g2p_pbms (Program Super Administration, program_viewer/editor, the
# Enrolment/Disbursement stage groups ...), and Odoo hides a parent menu whose
# children the user cannot reach. The result is that a fresh setup finishes,
# the modules report "installed", and the PBMS app is still MISSING from the
# Odoo apps menu -- admin lands on Discuss with no way into PBMS at all.
# Being in Settings/Administrator does not help, because these are ordinary
# application groups, not system ones.
#
# Idempotent: re-granting an existing membership is a no-op.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck disable=SC1091
[[ -f "${ROOT_DIR}/.env" ]] && { set -a; . "${ROOT_DIR}/.env"; set +a; }

PBMS_DB_NAME="${PBMS_DB_NAME:-pbmsdb}"
PBMS_ADMIN_LOGIN="${PBMS_ADMIN_LOGIN:-admin}"
POSTGRES_CONTAINER="${POSTGRES_CONTAINER:-openg2p-postgres}"
POSTGRES_USER="${POSTGRES_USER:-postgres}"

# Full PBMS access for a developer box. Narrow this for a real deployment.
GROUPS_XMLIDS="${PBMS_ADMIN_GROUPS:-\
g2p_pbms.group_program_super_administration,\
g2p_pbms.group_program_administration,\
g2p_pbms.group_program_viewer,\
g2p_pbms.group_program_editor,\
g2p_pbms.group_enrolment_operation,\
g2p_pbms.group_enrolment_verification,\
g2p_pbms.group_enrolment_approval,\
g2p_pbms.group_disbursement_operation,\
g2p_pbms.group_disbursement_verification,\
g2p_pbms.group_disbursement_approval,\
g2p_pbms.group_beneficiary_list_viewer,\
g2p_pbms.group_beneficiary_list_editor,\
g2p_pbms.group_agency_viewer,\
g2p_pbms.group_agency_editor,\
g2p_pbms.group_benefit_code_viewer,\
g2p_pbms.group_benefit_code_editor,\
g2p_pbms.group_geography_viewer,\
g2p_pbms.group_geography_editor,\
g2p_pbms.group_warehouse_viewer,\
g2p_pbms.group_warehouse_editor,\
g2p_pbms.group_priority_rules_viewer,\
g2p_pbms.group_priority_rules_editor}"

psql_db() {
  docker exec -e PGPASSWORD="${POSTGRES_PASSWORD:-postgres}" "${POSTGRES_CONTAINER}" \
    psql -U "${POSTGRES_USER}" -d "${PBMS_DB_NAME}" "$@"
}

if ! psql_db -tAc "SELECT 1 FROM ir_module_module WHERE name='g2p_pbms' AND state='installed'" 2>/dev/null | grep -q 1; then
  echo "[pbms-groups] g2p_pbms is not installed in ${PBMS_DB_NAME}; nothing to grant."
  exit 0
fi

# Build a VALUES list of (module, name) from the xmlids.
values=""
IFS=',' read -r -a xmlids <<< "${GROUPS_XMLIDS}"
for x in "${xmlids[@]}"; do
  x="$(echo "$x" | tr -d '[:space:]')"
  [[ -z "$x" ]] && continue
  values="${values:+${values},}('${x%%.*}','${x#*.}')"
done

granted="$(psql_db -tAc "
WITH wanted(module, name) AS (VALUES ${values}),
ins AS (
  INSERT INTO res_groups_users_rel (gid, uid)
  SELECT d.res_id, u.id
  FROM wanted w
  JOIN ir_model_data d ON d.module = w.module AND d.name = w.name AND d.model = 'res.groups'
  JOIN res_users u ON u.login = '${PBMS_ADMIN_LOGIN}'
  ON CONFLICT DO NOTHING
  RETURNING 1
)
SELECT count(*) FROM ins;" 2>&1 | tr -d '[:space:]')"

echo "[pbms-groups] granted ${granted} new PBMS group membership(s) to '${PBMS_ADMIN_LOGIN}' in ${PBMS_DB_NAME}"
echo "[pbms-groups] NOTE: Odoo caches menus per session - reload the browser (hard refresh) to see the PBMS app."
