#!/usr/bin/env python3
"""Idempotently create the OpenG2P local "staff" realm, clients, roles and users.

Replaces the kcadm-based keycloak-init.sh. Same env contract, same end state.

WHY NOT kcadm
-------------
kcadm.sh is a JVM CLI with no batch mode, so every single operation pays a
fresh JVM start: measured at ~1.55s against a warm local Keycloak. A full init
(11 roles x 3 registry clients, their role assignments, the dev user, the two
AWE approvers, plus 11 clients) issues ~220 of those -> ~6 minutes, every time
the Keycloak volume is new. It was also prone to wedging: a single add-roles
was seen hanging 25+ minutes while Keycloak itself answered in milliseconds.

The Admin REST API does the same work over plain HTTP with one bearer token.
This script issues ~50 requests, because role assignment and role listing are
batched, and finishes in a couple of seconds.

Only the standard library is used, so this runs in any python image.
"""

from __future__ import annotations

import json
import os
import re
import socket
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

KEYCLOAK_URL = os.environ.get("KEYCLOAK_URL", "http://keycloak:8080").rstrip("/")
ADMIN_USER = os.environ.get("KEYCLOAK_ADMIN", "admin")
ADMIN_PASSWORD = os.environ.get("KEYCLOAK_ADMIN_PASSWORD", "admin")
REALM = os.environ.get("KEYCLOAK_REALM", "staff")

IAM_STAFF_PORT = os.environ.get("IAM_STAFF_PORT", "8020")
FARMER_UI_PORT = os.environ.get("FARMER_REGISTRY_UI_PORT", "3001")
NSR_UI_PORT = os.environ.get("NSR_REGISTRY_UI_PORT", "3002")
VSSS_UI_PORT = os.environ.get("VSSS_REGISTRY_UI_PORT", "3020")
STAFF_PORTAL_UI_PORT = os.environ.get("STAFF_PORTAL_UI_PORT", "3000")
PBMS_HTTP_PORT = os.environ.get("PBMS_HTTP_PORT", "8069")
BRIDGE_API_PORT = os.environ.get("G2P_BRIDGE_API_PORT", "8002")
SPAR_MAPPER_PORT = os.environ.get("SPAR_MAPPER_API_PORT", "8004")
SPAR_BENE_PORT = os.environ.get("SPAR_BENE_API_PORT", "8005")
AWE_UI_PORT = os.environ.get("AWE_UI_PORT", "8031")

IAM_CLIENT_SECRET = os.environ.get("KEYCLOAK_IAM_CLIENT_SECRET", "dev-iam-staff-secret")
AWE_RESOLVER_SECRET = os.environ.get(
    "KEYCLOAK_AWE_RESOLVER_CLIENT_SECRET", "dev-awe-resolver-secret"
)
DEV_USER = os.environ.get("KEYCLOAK_DEV_USER", "staff")
DEV_PASSWORD = os.environ.get("KEYCLOAK_DEV_PASSWORD", "staff")
AWE_APPROVER_PASSWORD = os.environ.get("KEYCLOAK_AWE_APPROVER_PASSWORD", "pass")

AWE_APPROVER_ROLES = ["Operations Administrator", "Technical Administrator"]

REGISTRY_UI_PORTS = {
    "farmer-registry-staff-portal": FARMER_UI_PORT,
    "nsr-registry-staff-portal": NSR_UI_PORT,
    "vsss-registry-staff-portal": VSSS_UI_PORT,
}


def log(msg: str) -> None:
    print(f"[keycloak-init] {msg}", flush=True)


def load_registry_roles() -> list[str]:
    """Read REGISTRY_STAFF_CLIENT_ROLES out of the bash file.

    That file stays the single source of truth so the role list cannot drift
    between this script and anything else that sources it.
    """
    candidates = [
        "/scripts/lib/keycloak-registry-roles.sh",
        os.path.join(os.path.dirname(os.path.abspath(__file__)),
                     "lib", "keycloak-registry-roles.sh"),
    ]
    for path in candidates:
        if not os.path.isfile(path):
            continue
        body = open(path, encoding="utf-8").read()
        match = re.search(
            r"REGISTRY_STAFF_CLIENT_ROLES=\((.*?)\)", body, re.S
        )
        if match:
            roles = re.findall(r'"([^"]+)"', match.group(1))
            if roles:
                return roles
    log("Missing or unreadable keycloak-registry-roles.sh")
    sys.exit(1)


# ---------------------------------------------------------------------------
# HTTP
# ---------------------------------------------------------------------------

class Keycloak:
    def __init__(self, base: str) -> None:
        self.base = base
        self.token = ""

    def _request(self, method: str, path: str, body=None, form=None,
                 expect_json=True):
        url = f"{self.base}{path}"
        data = None
        headers = {}
        if form is not None:
            data = urllib.parse.urlencode(form).encode()
            headers["Content-Type"] = "application/x-www-form-urlencoded"
        elif body is not None:
            data = json.dumps(body).encode()
            headers["Content-Type"] = "application/json"
        if self.token:
            headers["Authorization"] = f"Bearer {self.token}"

        req = urllib.request.Request(url, data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=60) as resp:
                raw = resp.read()
                if not expect_json or not raw:
                    return resp.status, None
                return resp.status, json.loads(raw)
        except urllib.error.HTTPError as exc:
            detail = exc.read().decode("utf-8", "replace")[:400]
            return exc.code, detail
        except urllib.error.URLError as exc:
            raise RuntimeError(f"{method} {path}: {exc.reason}") from exc

    def login(self) -> None:
        status, body = self._request(
            "POST",
            "/realms/master/protocol/openid-connect/token",
            form={
                "client_id": "admin-cli",
                "username": ADMIN_USER,
                "password": ADMIN_PASSWORD,
                "grant_type": "password",
            },
        )
        if status != 200 or not isinstance(body, dict):
            raise RuntimeError(f"Admin login failed ({status}): {body}")
        self.token = body["access_token"]

    def get(self, path):
        return self._request("GET", path)

    def post(self, path, body):
        return self._request("POST", path, body=body, expect_json=False)

    def put(self, path, body):
        return self._request("PUT", path, body=body, expect_json=False)


def wait_for_keycloak() -> None:
    parsed = urllib.parse.urlparse(KEYCLOAK_URL)
    host = parsed.hostname or "keycloak"
    port = parsed.port or (443 if parsed.scheme == "https" else 80)
    for _ in range(120):
        try:
            with socket.create_connection((host, port), timeout=2):
                return
        except OSError:
            time.sleep(2)
    raise RuntimeError(f"Keycloak did not become ready at {KEYCLOAK_URL}")


# ---------------------------------------------------------------------------
# Ensure helpers
# ---------------------------------------------------------------------------

class Initializer:
    def __init__(self, kc: Keycloak) -> None:
        self.kc = kc
        self._client_uuids: dict[str, str] = {}

    # -- realm ------------------------------------------------------------
    def ensure_realm(self) -> None:
        status, _ = self.kc.get(f"/admin/realms/{REALM}")
        if status == 200:
            log(f"Realm '{REALM}' already exists")
            return
        log(f"Creating realm '{REALM}' ...")
        status, body = self.kc.post(
            "/admin/realms",
            {
                "realm": REALM,
                "enabled": True,
                "sslRequired": "none",
                "registrationAllowed": False,
                "loginWithEmailAllowed": True,
                "duplicateEmailsAllowed": False,
                "resetPasswordAllowed": True,
                "editUsernameAllowed": False,
                "bruteForceProtected": False,
            },
        )
        if status not in (201, 409):
            raise RuntimeError(f"Could not create realm ({status}): {body}")

    # -- clients ----------------------------------------------------------
    def client_uuid(self, client_id: str, refresh: bool = False) -> str | None:
        if not refresh and client_id in self._client_uuids:
            return self._client_uuids[client_id]
        query = urllib.parse.urlencode({"clientId": client_id})
        status, body = self.kc.get(f"/admin/realms/{REALM}/clients?{query}")
        if status == 200 and isinstance(body, list) and body:
            self._client_uuids[client_id] = body[0]["id"]
            return body[0]["id"]
        return None

    def ensure_client(self, client_id: str, **attrs) -> str | None:
        uuid = self.client_uuid(client_id)
        payload = dict(attrs)
        payload["clientId"] = client_id
        if uuid is None:
            log(f"  + client {client_id}")
            status, body = self.kc.post(f"/admin/realms/{REALM}/clients", payload)
            if status not in (201, 409):
                log(f"  ! client {client_id} failed ({status}): {body}")
                return None
            return self.client_uuid(client_id, refresh=True)
        log(f"  ~ client {client_id}")
        status, body = self.kc.put(
            f"/admin/realms/{REALM}/clients/{uuid}", payload
        )
        if status not in (204, 200):
            log(f"  ! client {client_id} update failed ({status}): {body}")
        return uuid

    def ensure_client_roles(self, client_id: str, roles: list[str]) -> None:
        """One listing, then only the missing roles get created."""
        uuid = self.client_uuid(client_id)
        if uuid is None:
            return
        status, body = self.kc.get(f"/admin/realms/{REALM}/clients/{uuid}/roles")
        existing = {r["name"] for r in body} if status == 200 and isinstance(body, list) else set()
        for role in roles:
            if role in existing:
                continue
            log(f"  + client role {client_id}/{role}")
            self.kc.post(
                f"/admin/realms/{REALM}/clients/{uuid}/roles", {"name": role}
            )

    # -- users ------------------------------------------------------------
    def user_id(self, username: str) -> str | None:
        query = urllib.parse.urlencode({"username": username, "exact": "true"})
        status, body = self.kc.get(f"/admin/realms/{REALM}/users?{query}")
        if status == 200 and isinstance(body, list) and body:
            return body[0]["id"]
        return None

    def ensure_user(self, username: str, password: str, email: str,
                    first: str, last: str) -> str | None:
        uid = self.user_id(username)
        if uid is None:
            log(f"Creating user '{username}'")
            status, body = self.kc.post(
                f"/admin/realms/{REALM}/users",
                {
                    "username": username,
                    "enabled": True,
                    "email": email,
                    "emailVerified": True,
                    "firstName": first,
                    "lastName": last,
                },
            )
            if status not in (201, 409):
                log(f"  ! user {username} failed ({status}): {body}")
                return None
            uid = self.user_id(username)
        else:
            log(f"User '{username}' already exists")
        if uid is None:
            return None
        self.kc.put(
            f"/admin/realms/{REALM}/users/{uid}/reset-password",
            {"type": "password", "value": password, "temporary": False},
        )
        return uid

    def assign_client_roles(self, username: str, client_id: str,
                            roles: list[str]) -> None:
        """Assign every role for one client in a SINGLE request.

        The kcadm version did one add-roles call (one JVM) per role per client,
        which is where most of the old runtime went.
        """
        uid = self.user_id(username)
        client = self.client_uuid(client_id)
        if uid is None or client is None or not roles:
            return
        status, available = self.kc.get(
            f"/admin/realms/{REALM}/clients/{client}/roles"
        )
        if status != 200 or not isinstance(available, list):
            return
        wanted = {r["name"]: r for r in available if r["name"] in roles}
        missing = [r for r in roles if r not in wanted]
        if missing:
            log(f"  ! {client_id} has no role(s): {', '.join(missing)}")
        if not wanted:
            return
        payload = [
            {"id": r["id"], "name": r["name"], "containerId": client,
             "clientRole": True, "composite": r.get("composite", False)}
            for r in wanted.values()
        ]
        log(f"  {username} <- {client_id}: {len(payload)} role(s)")
        self.kc.post(
            f"/admin/realms/{REALM}/users/{uid}/role-mappings/clients/{client}",
            payload,
        )

    def assign_realm_management_roles(self, service_account_username: str,
                                      roles: list[str]) -> None:
        self.assign_client_roles(service_account_username, "realm-management", roles)


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

def registry_clients_to_ensure() -> list[str]:
    raw = os.environ.get("KEYCLOAK_ENSURE_REGISTRY_CLIENTS", "").strip()
    if not raw:
        return [
            "nsr-registry-staff-portal",
            "farmer-registry-staff-portal",
            "vsss-registry-staff-portal",
        ]
    return [c for c in re.split(r"[,;\s]+", raw) if c]


def extension_clients() -> list[tuple[str, str]]:
    """(client_id, ui_port) for every custom extension in the workspace.

    Mirrors keycloak-ensure-extension-clients.sh, which could only run in an
    image that shipped kcadm — under any other image it hit its
    "kcadm not available; skip" guard and silently provisioned nothing.
    """
    workspace = os.environ.get("OPENG2P_WORKSPACE", "/workspace")
    found: list[tuple[str, str]] = []
    if not os.path.isdir(workspace):
        return found
    for entry in sorted(os.listdir(workspace)):
        manifest = os.path.join(workspace, entry, ".openg2p-extension.yaml")
        if not os.path.isfile(manifest):
            continue
        values: dict[str, str] = {}
        for line in open(manifest, encoding="utf-8"):
            match = re.match(r"\s*([A-Za-z0-9_]+)\s*:\s*(.+?)\s*$", line)
            if match:
                values[match.group(1)] = match.group(2).strip().strip("\"'")
        client_id = values.get("keycloak_client_id")
        ui_port = values.get("ui_port")
        if client_id and ui_port:
            found.append((client_id, ui_port))
    return found


def main() -> int:
    started = time.monotonic()
    registry_roles = load_registry_roles()

    log(f"Waiting for Keycloak at {KEYCLOAK_URL} ...")
    wait_for_keycloak()

    kc = Keycloak(KEYCLOAK_URL)
    kc.login()
    init = Initializer(kc)
    init.ensure_realm()

    focused = bool(os.environ.get("KEYCLOAK_ENSURE_REGISTRY_CLIENTS", "").strip())
    if focused:
        log(f"Focused ensure: {os.environ['KEYCLOAK_ENSURE_REGISTRY_CLIENTS']}")

    log(f"Ensuring OIDC clients in realm '{REALM}' ...")

    # IAM Staff Portal API — confidential client for the browser SSO code flow.
    # The UI URLs are listed so Keycloak accepts post_logout_redirect_uri.
    post_logout = "##".join([
        f"http://localhost:{STAFF_PORTAL_UI_PORT}/*",
        f"http://localhost:{FARMER_UI_PORT}/*",
        f"http://localhost:{NSR_UI_PORT}/*",
        f"http://localhost:{VSSS_UI_PORT}/*",
        f"http://localhost:{IAM_STAFF_PORT}/auth/callback",
    ])
    init.ensure_client(
        "iam-staff-portal",
        enabled=True,
        publicClient=False,
        secret=IAM_CLIENT_SECRET,
        standardFlowEnabled=True,
        directAccessGrantsEnabled=True,
        serviceAccountsEnabled=False,
        redirectUris=[
            f"http://localhost:{IAM_STAFF_PORT}/auth/callback",
            f"http://localhost:{STAFF_PORTAL_UI_PORT}/*",
            f"http://localhost:{FARMER_UI_PORT}/*",
            f"http://localhost:{NSR_UI_PORT}/*",
            f"http://localhost:{VSSS_UI_PORT}/*",
        ],
        webOrigins=["+"],
        attributes={"post.logout.redirect.uris": post_logout},
    )

    clients = registry_clients_to_ensure()
    for client_id in clients:
        ui_port = REGISTRY_UI_PORTS.get(client_id)
        if ui_port is None:
            log(f"Unknown registry client '{client_id}' — using UI :{VSSS_UI_PORT}")
            ui_port = VSSS_UI_PORT
        init.ensure_client(
            client_id,
            enabled=True,
            publicClient=True,
            standardFlowEnabled=True,
            directAccessGrantsEnabled=True,
            redirectUris=[f"http://localhost:{ui_port}/*"],
            webOrigins=[f"http://localhost:{ui_port}"],
        )

    if not focused:
        init.ensure_client(
            "g2p-bridge", enabled=True, publicClient=False,
            secret="dev-g2p-bridge-secret", serviceAccountsEnabled=True,
            standardFlowEnabled=False, directAccessGrantsEnabled=True,
            redirectUris=[f"http://localhost:{BRIDGE_API_PORT}/*"],
            webOrigins=["+"],
        )
        init.ensure_client(
            "spar-mapper", enabled=True, publicClient=False,
            secret="dev-spar-mapper-secret", serviceAccountsEnabled=True,
            standardFlowEnabled=False, directAccessGrantsEnabled=True,
            redirectUris=[f"http://localhost:{SPAR_MAPPER_PORT}/*"],
            webOrigins=["+"],
        )
        init.ensure_client(
            "spar-bene-portal", enabled=True, publicClient=True,
            standardFlowEnabled=True, directAccessGrantsEnabled=True,
            redirectUris=[f"http://localhost:{SPAR_BENE_PORT}/*"],
            webOrigins=["+"],
        )
        init.ensure_client(
            "openg2p-pbms-local", enabled=True, publicClient=True,
            standardFlowEnabled=True, directAccessGrantsEnabled=True,
            redirectUris=[f"http://localhost:{PBMS_HTTP_PORT}/*"],
            webOrigins=[f"http://localhost:{PBMS_HTTP_PORT}"],
        )
        init.ensure_client(
            "awe-admin-portal", enabled=True, publicClient=True,
            standardFlowEnabled=True, directAccessGrantsEnabled=True,
            redirectUris=[f"http://localhost:{AWE_UI_PORT}/*"],
            webOrigins=[f"http://localhost:{AWE_UI_PORT}"],
        )
        init.ensure_client_roles("awe-admin-portal", ["AWE_ADMIN", "AWE_VIEWER"])
        init.ensure_client(
            "awe-admin-resolver", enabled=True, publicClient=False,
            secret=AWE_RESOLVER_SECRET, serviceAccountsEnabled=True,
            standardFlowEnabled=False, directAccessGrantsEnabled=False,
        )
        init.assign_realm_management_roles(
            "service-account-awe-admin-resolver",
            ["view-users", "view-clients", "query-groups"],
        )

    for client_id in clients:
        init.ensure_client_roles(client_id, registry_roles)

    # Dev user
    init.ensure_user(DEV_USER, DEV_PASSWORD, f"{DEV_USER}@localhost",
                     "Local", "Developer")
    log(f"Assigning registry roles to '{DEV_USER}' ...")
    for client_id in clients:
        init.assign_client_roles(DEV_USER, client_id, registry_roles)
    if not focused:
        init.assign_client_roles(DEV_USER, "awe-admin-portal", ["AWE_ADMIN"])

    if not focused:
        # AWE seeded policies use alex.carter (Stage 1) and nina.patel (Stage 2).
        log("Ensuring AWE approver users (Op Admin + Tech Admin) ...")
        init.ensure_user("alex.carter", AWE_APPROVER_PASSWORD,
                         "alex.carter@email.com", "Alex", "Carter")
        init.ensure_user("nina.patel", AWE_APPROVER_PASSWORD,
                         "nina.patel@email.com", "Nina", "Patel")
        for username in ("alex.carter", "nina.patel"):
            for client_id in REGISTRY_UI_PORTS:
                init.assign_client_roles(username, client_id, AWE_APPROVER_ROLES)

    if not focused:
        for client_id, ui_port in extension_clients():
            log(f"Custom extension client {client_id} (UI :{ui_port})")
            init.ensure_client(
                client_id, enabled=True, publicClient=True,
                standardFlowEnabled=True, directAccessGrantsEnabled=True,
                redirectUris=[f"http://localhost:{ui_port}/*"],
                webOrigins=[f"http://localhost:{ui_port}"],
            )
            init.ensure_client_roles(client_id, registry_roles)
            init.assign_client_roles(DEV_USER, client_id, registry_roles)

    log(f"Done in {time.monotonic() - started:.1f}s")
    return 0


if __name__ == "__main__":
    sys.exit(main())
