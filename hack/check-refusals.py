#!/usr/bin/env python3
"""CI gate: the ordinary refusals of the realm chart that no other gate provokes, each with the sentence a person reads.

WHAT. Each case renders the chart with one wrong input and requires the render to FAIL with a sentence that names the key and, where the
sentence has one, the entry number (the position of the entry, from 1, of the second entry when the case has two). The schema refuses some
of these first, so every case skips it to reach the template's own check. Control: the same base values render.
Not covered here, because they cannot be reached from values: the general "breaks a rule of this chart" sentences that close each marker
(an unknown marker). The refusals that depend on the cluster's CRDs are checked against a real API server by the chart's e2e.
Usage: hack/check-refusals.py   (from the repo root; needs helm)"""
import json, shutil, subprocess, sys, tempfile
from pathlib import Path

CHART = Path("helm/krateo-keycloak-realm")
G = "keycloak.ogen.krateo.io/v1alpha1/"
BASE = ["--set", "parentClient.redirectUris[0]=https://x.example.com/auth", "--set", "oidcConfig.keycloakUrl=https://kc.example.com",
        "--skip-schema-validation"]
APIS = []
for k in ("KeycloakUserGroupMembershipConfiguration", "KeycloakClientDefaultClientScopeConfiguration", "KeycloakIdentityProviderConfiguration",
          "KeycloakIdentityProviderMapperConfiguration", "KeycloakSubGroupConfiguration"):
    APIS += ["--api-versions", G + k]
S = "--set-json"
errors = []
work = Path(tempfile.mkdtemp(prefix="refusals-"))
dst = work / "c"
shutil.copytree(CHART, dst)
cy = dst / "Chart.yaml"
cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))


def helm(*extra):
    p = subprocess.run(["helm", "template", "r", str(dst), "-n", "krateo-system", *BASE, *APIS, *extra], capture_output=True, text=True)
    return p.returncode, p.stderr


def j(key, value):
    return [S, f"{key}={json.dumps(value)}"]


RU = ["https://a.example.com/cb"]
EVENTS = ["--set", "realm.events.enabled=true", "--set", "realm.events.expiration=1209600", "--set", "realm.adminEvents.enabled=true",
          "--set", "mcp.audience=https://mcp.example.com"]
SMTP = {"enabled": True, "host": "smtp.example.invalid", "from": "a@example.invalid"}
deep = {"name": "g0"}
node = deep
for i in range(1, 7):  # the parent path of the last one is longer than 1024
    node["children"] = [{"name": f"{i}" + "a" * 250}]
    node = node["children"][0]

CASES = [
    ("a client without a clientId", "clients, entry number 1: every client needs a clientId", j("clients", [{"redirectUris": RU}])),
    ("a second client with the clientId of the first", "clients, entry number 2: clientId is declared twice",
     j("clients", [{"clientId": "a", "redirectUris": RU}, {"clientId": "a", "redirectUris": RU}])),
    ("a client without redirectUris", "clients, entry number 1: redirectUris is required", j("clients", [{"clientId": "a"}])),
    ("a client stepUp without acr", "clients, entry number 1: stepUp.acr is required", j("clients", [{"clientId": "a", "redirectUris": RU, "stepUp": {"x": 1}}])),
    ("an enabled ideClient without a clientId", "ideClient.clientId is required when ideClient.enabled", j("ideClient", {"enabled": True, "clientId": ""})),
    ("an enabled ideClient without redirectUris", "ideClient.redirectUris is required when ideClient.enabled",
     ["--set", "mcp.audience=https://mcp.example.com", *j("ideClient", {"enabled": True, "redirectUris": []})]),
    ("a username declared twice", "users, entry number 2: the username is declared twice",
     j("users", [{"username": "Ada", "groups": []}, {"username": "ada", "groups": []}])),
    ("two usernames that render one KeycloakUser name", "users, entry number 2: it renders the same KeycloakUser object name as an earlier entry",
     j("users", [{"username": "a", "name": "same", "groups": []}, {"username": "b", "name": "same", "groups": []}])),
    ("an empty extra default client scope", "identityLifecycle.extraDefaultClientScopes, entry number 2 is empty",
     j("identityLifecycle", {"enabled": True, "baseURL": "http://keycloak.example.svc:8080", "extraDefaultClientScopes": ["a", ""]})),
    ("an extra default client scope listed twice", "identityLifecycle.extraDefaultClientScopes, entry number 2: the value is listed twice",
     j("identityLifecycle", {"enabled": True, "baseURL": "http://keycloak.example.svc:8080", "extraDefaultClientScopes": ["a", "a"]})),
    ("agentRegistration.maxClients below 1", "agentRegistration.maxClients must be >= 1", [*EVENTS, *j("agentRegistration", {"enabled": True, "maxClients": 0})]),
    ("a group name that starts with a slash", "groups, entry number 1: a group name must not start with", j("groups", [{"name": "/x"}])),
    ("a userProfile attribute without a name", "userProfile.attributes, entry number 2: every attribute needs a name",
     j("userProfile", {"enabled": True, "attributes": [{"name": "a"}, {}]})),
    ("a userProfile attribute declared twice", "userProfile.attributes, entry number 2: the name is declared twice",
     j("userProfile", {"enabled": True, "attributes": [{"name": "a"}, {"name": "a"}]})),
    ("smtp enabled without host and from", "realm.smtp.host and realm.smtp.from are required when realm.smtp.enabled", j("realm.smtp", {"enabled": True})),
    ("smtp token login without auth", "realm.smtp.authType token needs realm.smtp.auth",
     j("realm.smtp", {**SMTP, "authType": "token", "auth": "false", "token": {"url": "https://t.example.invalid", "clientId": "c", "scope": "s"}})),
    ("an identity provider without an alias", "identityProviders, entry number 1: alias is required", j("identityProviders", [{"providerId": "oidc"}])),
    ("a clientSecretRef with a name only", "identityProviders, entry number 1: clientSecretRef needs both name and key",
     j("identityProviders", [{"alias": "idp", "providerId": "oidc", "clientSecretRef": {"name": "s"}}])),
    ("an unknown brute-force preset", "realm.bruteForce.preset is not a known preset", ["--set", "realm.bruteForce.preset=bogus"]),
    ("a public client without a clientId", "publicClients, entry number 1: clientId is required", j("publicClients", [{"redirectUris": ["http://127.0.0.1:8250/cb"]}])),
    ("a public client without redirectUris", "publicClients, entry number 1: redirectUris is required", j("publicClients", [{"clientId": "a"}])),
    ("a reading client with a role that writes", "peopleClient.roles, entry number 2: only view-users, view-identity-providers and view-clients are accepted",
     j("peopleClient", {"enabled": True, "roles": ["view-users", "manage-users"]})),
    ("a reading client with another owner of the roles", "peopleClient.roleClientId must be realm-management", j("peopleClient", {"enabled": True, "roleClientId": "account"})),
    ("a subgroup without a name", "groups, entry number 1: one of its subgroups (children, at any depth) has no name", j("groups", [{"name": "g", "children": [{}]}])),
    ("a subgroup path longer than 1024 characters", "groups, entry number 1: a subgroup (children, at any depth) has a parent path longer than 1024",
     j("groups", [deep])),
]
try:
    rc, err = helm()
    if rc != 0:
        errors.append(f"control: the base values must render: {err.strip()[:300]}")
    for what, want, extra in CASES:
        rc, err = helm(*extra)
        if rc == 0:
            errors.append(f"{what}: rendered, expected a refusal")
        elif want not in err:
            errors.append(f"{what}: refused, but the message lacks {want!r}: {err.strip()[:300]}")
finally:
    shutil.rmtree(work, ignore_errors=True)

if errors:
    print("\n".join("::error::" + e for e in errors))
    sys.exit(1)
print(f"check-refusals: {len(CASES)} refusals name their key (and their entry number)")
