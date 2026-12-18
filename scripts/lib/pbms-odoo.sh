#!/usr/bin/env bash
# Shared helpers for native PBMS Odoo (init + run).
# Paths are always rooted at this repo (PBMS_DEV_ROOT), never at the caller's
# cwd, so the same script works from any machine and any working directory.

# Retry pip on flaky git+https clones (see lib/pip-retry.sh).
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/pip-retry.sh"

# Absolutize a workspace path, tolerating one that is not cloned yet.
# A bare `cd` here dies under `set -e` before the caller can say anything
# useful, and these helpers are only safe today because the scripts that
# source them clone the repos first. Keeping the unresolved path removes that
# ordering dependency; callers already check for the files they need.
_pbms_odoo_abs_or_keep() {
  local _p="$1" _root="$2"
  if [[ -d "$_p" ]]; then
    (cd "$_p" && pwd)
  elif [[ "$_p" = /* ]]; then
    printf '%s\n' "$_p"
  else
    printf '%s\n' "${_root}/${_p#./}"
  fi
}

pbms_odoo_load_env() {
  PBMS_DEV_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

  if [[ -f "${PBMS_DEV_ROOT}/.env" ]]; then
    set -a
    # shellcheck disable=SC1091
    source "${PBMS_DEV_ROOT}/.env"
    set +a
  fi

  # Relative workspace paths are relative to the developer repo, not cwd.
  OPENG2P_WORKSPACE="${OPENG2P_WORKSPACE:-../openg2p-workspace}"
  OPENG2P_WORKSPACE="$(_pbms_odoo_abs_or_keep "$OPENG2P_WORKSPACE" "${PBMS_DEV_ROOT}")"

  ODOO_PATH="${ODOO_PATH:-${OPENG2P_WORKSPACE}/odoo17}"
  ODOO_PATH="$(_pbms_odoo_abs_or_keep "$ODOO_PATH" "${PBMS_DEV_ROOT}")"

  PBMS_PATH="${PBMS_PATH:-${OPENG2P_WORKSPACE}/pbms}"
  PBMS_PATH="$(_pbms_odoo_abs_or_keep "$PBMS_PATH" "${PBMS_DEV_ROOT}")"

  PBMS_ODOO_CONF="${PBMS_DEV_ROOT}/generated/odoo/pbms-odoo.conf"
  PBMS_DB_NAME="${PBMS_DB_NAME:-pbmsdb}"
  PBMS_DB_USER="${PBMS_DB_USER:-pbmsuser}"
  PBMS_DB_PASSWORD="${PBMS_DB_PASSWORD:-pbmspass}"
  POSTGRES_HOST="${POSTGRES_HOST:-localhost}"
  POSTGRES_PORT="${POSTGRES_PORT:-5432}"
}

pbms_odoo_python_bin() {
  if [[ -x "${ODOO_PATH}/venv/bin/python" ]]; then
    echo "${ODOO_PATH}/venv/bin/python"
  else
    echo "python3"
  fi
}

pbms_odoo_require_paths() {
  if [[ ! -f "${ODOO_PATH}/odoo-bin" ]]; then
    echo "Odoo not found at ${ODOO_PATH}. Run: make clone PROFILE=pbms" >&2
    return 1
  fi
  if [[ ! -d "${PBMS_PATH}/odoo/g2p_pbms" ]]; then
    echo "PBMS Odoo modules not found at ${PBMS_PATH}/odoo. Run: make clone PROFILE=pbms" >&2
    return 1
  fi
  if [[ ! -f "$PBMS_ODOO_CONF" ]]; then
    echo "Missing ${PBMS_ODOO_CONF}. Run: make generate" >&2
    return 1
  fi
}

pbms_odoo_db_initialized() {
  PGPASSWORD="${PBMS_DB_PASSWORD}" psql \
    -h "${POSTGRES_HOST}" \
    -p "${POSTGRES_PORT}" \
    -U "${PBMS_DB_USER}" \
    -d "${PBMS_DB_NAME}" \
    -tc "SELECT 1 FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'ir_module_module'" \
    | grep -q 1
}

pbms_odoo_ensure_venv() {
  local python_bin="${OPENG2P_PYTHON:-python3}"
  if [[ ! -d "${ODOO_PATH}/venv" ]]; then
    echo "Creating Odoo virtualenv at ${ODOO_PATH}/venv"
    "${python_bin}" -m venv "${ODOO_PATH}/venv"
  fi

  # A venv can exist with no pip in it. `pip install --upgrade pip` uninstalls
  # the old pip before installing the new one, so an install interrupted at
  # that moment (Ctrl-C, a killed CI step, a laptop sleeping) leaves the venv
  # permanently pip-less, and every later run died with
  #   scripts/lib/pbms-odoo.sh: line NNN: pip: command not found
  # which looks like a PATH problem and is not. Put pip back instead.
  if [[ ! -x "${ODOO_PATH}/venv/bin/pip" ]]; then
    echo "Repairing ${ODOO_PATH}/venv: pip is missing, bootstrapping it ..."
    # An interrupted pip leaves half-renamed "~ip" directories behind. pip
    # refuses to treat them as a real distribution but still warns on every
    # call, and they can shadow a reinstall, so clear them first.
    rm -rf "${ODOO_PATH}"/venv/lib/python*/site-packages/~*
    # ensurepip alone is not enough: when the pip PACKAGE is present but the
    # bin/pip CONSOLE SCRIPT is not, it reports "already satisfied" and exits
    # without recreating the script. --force-reinstall rewrites both.
    "${ODOO_PATH}/venv/bin/python" -m ensurepip --upgrade >/dev/null 2>&1 || true
    "${ODOO_PATH}/venv/bin/python" -m pip install --force-reinstall --quiet pip \
      || "${python_bin}" -m venv --upgrade-deps "${ODOO_PATH}/venv"
  fi
}

pbms_odoo_reconcile_python_deps() {
  # PBMS community-addons pin boto3<=1.15.18, which pulls urllib3<1.26 and breaks
  # Odoo 17 on Python 3.11+ (expects urllib3 1.26.5 or 2.0.7). Re-apply Odoo pins,
  # then install a modern boto3 for local dev (S3 storage addons).
  echo "Reconciling Odoo core pins with PBMS addon dependencies ..."
  pip install 'boto3>=1.34'
  pip install -r "${ODOO_PATH}/requirements.txt"
  # community-addons pin pydantic>=2.0.0 and extendable-pydantic<=1.3.0.
  # 1.3.0 patches pydantic._internal._generate_schema.get_type_ref, which
  # pydantic 2.11 removed. Leave the venv on the last series that still has it,
  # and drop the broken 1.3.0 .pth so every later pip/python invoke stays clean.
  local site
  site="$(python -c 'import site; print(site.getsitepackages()[0])')"
  rm -f "${site}/extendable_pydantic_patcher.pth"
  pip install 'pydantic>=2.10.6,<2.11' 'extendable-pydantic>=1.3.2'
  # g2p_pbms imports openg2p_g2p_bridge_models, which pulls SQLAlchemy.
  # 2.0.20 crashes on Python 3.13 (TypingOnly). Prefer a 3.13-safe release;
  # keep the old pin only on <3.13 so existing envs stay unchanged.
  if python -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 13) else 1)'; then
    pip install 'SQLAlchemy>=2.0.41,<2.1'
  else
    pip install 'sqlalchemy==2.0.20'
  fi
}

pbms_odoo_install_python_deps() {
  pbms_odoo_ensure_venv
  # shellcheck disable=SC1091
  source "${ODOO_PATH}/venv/bin/activate"

  echo "Installing Odoo core Python dependencies ..."
  python -m pip install --upgrade pip wheel
  pip install -r "${ODOO_PATH}/requirements.txt"

  # Match PBMS Docker image behaviour: pip install every requirements.txt under
  # each custom addons directory on addons_path (see pbms-odoo.conf.tpl).
  local -a addon_roots=(
    "${PBMS_PATH}/odoo/community-addons"
    "${PBMS_PATH}/odoo"
    "${PBMS_PATH}/odoo/extensions"
    "${OPENG2P_WORKSPACE}/openg2p-odoo-commons"
    "${OPENG2P_WORKSPACE}/pbms-connectors/odoo"
  )

  local root req
  for root in "${addon_roots[@]}"; do
    [[ -d "$root" ]] || continue
    while IFS= read -r req; do
      echo "Installing addon Python dependencies from ${req} ..."
      pip install -r "$req"
    done < <(find "$root" -name requirements.txt -type f | sort -u)
  done

  pbms_odoo_reconcile_python_deps
}

pbms_odoo_run() {
  local python_bin
  python_bin="$(pbms_odoo_python_bin)"
  exec "${python_bin}" "${ODOO_PATH}/odoo-bin" -c "$PBMS_ODOO_CONF" "$@"
}

pbms_odoo_set_staff_portal_api_url() {
  local url="$1"

  if ! pbms_odoo_db_initialized; then
    return 1
  fi

  PGPASSWORD="${PBMS_DB_PASSWORD}" psql \
    -h "${POSTGRES_HOST}" \
    -p "${POSTGRES_PORT}" \
    -U "${PBMS_DB_USER}" \
    -d "${PBMS_DB_NAME}" \
    -v ON_ERROR_STOP=1 \
    -c "DELETE FROM ir_config_parameter WHERE key = 'g2p_pbms.staff_portal_api_url';" \
    -c "INSERT INTO ir_config_parameter (key, value, create_uid, write_uid, create_date, write_date)
        VALUES ('g2p_pbms.staff_portal_api_url', '${url}', 1, 1, NOW() AT TIME ZONE 'UTC', NOW() AT TIME ZONE 'UTC');"
}

pbms_odoo_set_g2p_bridge_api_url() {
  local url="$1"

  if ! pbms_odoo_db_initialized; then
    return 1
  fi

  PGPASSWORD="${PBMS_DB_PASSWORD}" psql \
    -h "${POSTGRES_HOST}" \
    -p "${POSTGRES_PORT}" \
    -U "${PBMS_DB_USER}" \
    -d "${PBMS_DB_NAME}" \
    -v ON_ERROR_STOP=1 \
    -c "DELETE FROM ir_config_parameter WHERE key = 'g2p_pbms.g2p_bridge_api_url';" \
    -c "INSERT INTO ir_config_parameter (key, value, create_uid, write_uid, create_date, write_date)
        VALUES ('g2p_pbms.g2p_bridge_api_url', '${url}', 1, 1, NOW() AT TIME ZONE 'UTC', NOW() AT TIME ZONE 'UTC');"
}
