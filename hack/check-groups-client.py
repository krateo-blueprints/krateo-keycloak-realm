#!/usr/bin/env python3
"""CI gate: groupsClient, the client of identity-lifecycle's groups service, built by the same template as identityLifecycle's.

Cases, each rendered with `helm template`:
  (a) off (default): nothing of it renders.
  (b) on: a generated Secret (identity-lifecycle-groups-idp / clientSecret), ONE confidential service-account-only client, a role mapping holding
      exactly manage-users and view-identity-providers of realm-management, the kc-admin-api default scope, and one of each Configuration.
  (c) with identityLifecycle on too: two clients, two Secrets, two role mappings, and still ONE Configuration of each kind.
  (d) extraDefaultClientScopes []: no scope CR and no KeycloakClientDefaultClientScopeConfiguration; the client still renders.
  (e) refusals, each naming its key: the same clientId as another client, a duplicate role, no roles, an empty Secret name, the scope kind unserved.
  (f) schema: an unknown key under groupsClient, a clientId over 255 characters and a Secret name over 253 are refused.
Usage: hack/check-groups-client.py   (from the repo root; needs helm and pyyaml)
"""
import shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

CHART = Path("helm/krateo-keycloak-realm")
G = "keycloak.ogen.krateo.io/v1alpha1/"
KDC = G + "KeycloakClientDefaultClientScopeConfiguration"
UGM = G + "KeycloakUserGroupMembershipConfiguration"
BASE = ["--set", "parentClient.redirectUris[0]=https://x/auth", "--set", "oidcConfig.keycloakUrl=https://kc.example.com"]
work = Path(tempfile.mkdtemp(prefix="groupsclient-"))
dst = work / "c"
shutil.copytree(CHART, dst)
cy = dst / "Chart.yaml"
cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
errors = []


def render(extra, apis=(KDC,)):
    args = []
    for a in apis:
        args += ["--api-versions", a]
    p = subprocess.run(["helm", "template", "r", str(dst), "-n", "krateo-system", *BASE, *args, *extra], capture_output=True, text=True)
    return p.returncode, [d for d in yaml.safe_load_all(p.stdout) if d] if p.returncode == 0 else [], p.stderr


def of(docs, kind, client=None):
    return [d for d in docs if d["kind"] == kind and (client is None or d["spec"].get("clientId") == client)]


def refused(label, extra, want, apis=(KDC,)):
    rc, _, err = render(extra, apis)
    if rc == 0:
        errors.append(f"{label}: rendered, want a refusal containing {want!r}")
    elif want not in err:
        errors.append(f"{label}: refused, but not naming {want!r}: {err.strip()[:300]}")
    else:
        print(f"{label}: refused, naming {want}")


try:
    rc, docs, err = render([])
    if rc or [d for d in docs if "groups" in d["metadata"]["name"] and d["kind"] in ("KeycloakClient", "ExternalSecret", "Password", "KeycloakServiceAccountRoleMapping")]:
        errors.append(f"(a) off: rc={rc} {err.strip()[:200]} or a groups-client object rendered")
    else:
        print("(a) off: nothing of it renders")

    rc, docs, err = render(["--set", "groupsClient.enabled=true"])
    if rc:
        errors.append(f"(b) render failed: {err.strip()[:300]}")
    else:
        cl = of(docs, "KeycloakClient", "identity-lifecycle-groups")
        rm = of(docs, "KeycloakServiceAccountRoleMapping", "identity-lifecycle-groups")
        sc = of(docs, "KeycloakClientDefaultClientScope", "identity-lifecycle-groups")
        es = [d for d in docs if d["kind"] == "ExternalSecret" and d["metadata"]["name"].endswith("identity-lifecycle-groups-secret")]
        s = cl[0]["spec"] if cl else {}
        ok = (len(cl) == 1 and s.get("publicClient") is False and s.get("serviceAccountsEnabled") is True and s.get("standardFlowEnabled") is False
              and s.get("implicitFlowEnabled") is False and s.get("directAccessGrantsEnabled") is False
              and s["clientSecretRef"] == {"name": "identity-lifecycle-groups-idp", "key": "clientSecret"})
        if not ok:
            errors.append(f"(b) the client is not confidential, service-account only, with the default Secret: {s}")
        elif len(rm) != 1 or rm[0]["spec"]["roleClientId"] != "realm-management" or sorted(rm[0]["spec"]["roles"]) != ["manage-users", "view-identity-providers"]:
            errors.append(f"(b) role mapping: {[r['spec'] for r in rm]}")
        elif len(sc) != 1 or sc[0]["spec"]["clientScope"] != "kc-admin-api" or len(es) != 1:
            errors.append(f"(b) scope CRs {len(sc)}, ExternalSecrets {len(es)}")
        elif [len(of(docs, k)) for k in ("KeycloakClientConfiguration", "KeycloakServiceAccountRoleMappingConfiguration", "KeycloakClientDefaultClientScopeConfiguration")] != [1, 1, 1]:
            errors.append("(b) want exactly one Configuration of each kind")
        else:
            print("(b) on: Secret, confidential service-account client, roles manage-users + view-identity-providers, kc-admin-api, one Configuration of each kind")

    rc, docs, err = render(["--set", "groupsClient.enabled=true", "--set", "identityLifecycle.enabled=true"], (KDC, UGM))
    if rc:
        errors.append(f"(c) render failed: {err.strip()[:300]}")
    else:
        ids = sorted(d["spec"]["clientId"] for d in of(docs, "KeycloakClient") if d["spec"]["clientId"].startswith("identity-lifecycle"))
        names = [d["metadata"]["name"] for d in of(docs, "KeycloakServiceAccountRoleMapping")]
        cfg = [len(of(docs, k)) for k in ("KeycloakClientConfiguration", "KeycloakServiceAccountRoleMappingConfiguration", "KeycloakClientDefaultClientScopeConfiguration")]
        if ids != ["identity-lifecycle", "identity-lifecycle-groups"] or len(set(names)) != 2 or cfg != [1, 1, 1]:
            errors.append(f"(c) clients {ids}, role mappings {names}, Configurations {cfg}")
        else:
            print("(c) with identityLifecycle: two clients, two role mappings, still one Configuration of each kind")

    rc, docs, err = render(["--set", "groupsClient.enabled=true", "--set-json", "groupsClient.extraDefaultClientScopes=[]"], ())
    if rc or of(docs, "KeycloakClientDefaultClientScope") or of(docs, "KeycloakClientDefaultClientScopeConfiguration") or not of(docs, "KeycloakClient", "identity-lifecycle-groups"):
        errors.append(f"(d) []: rc={rc} {err.strip()[:200]}")
    else:
        print("(d) []: no scope CR, no scope Configuration, the client still renders")

    on = ["--set", "groupsClient.enabled=true"]
    refused("(e1) the same clientId as identityLifecycle", on + ["--set", "identityLifecycle.enabled=true", "--set", "groupsClient.clientId=identity-lifecycle"], "is already used by another client of this chart", (KDC, UGM))
    refused("(e2) a duplicate role", on + ["--set-json", 'groupsClient.roles=["manage-users","manage-users"]'], "groupsClient.roles")
    refused("(e3) no roles", on + ["--set-json", "groupsClient.roles=[]"], "groupsClient.roleClientId and .roles")
    refused("(e4) an empty Secret name", on + ["--set", "groupsClient.secret.name="], "groupsClient.secret.name")
    refused("(e5) the scope kind unserved", on, "groupsClient.extraDefaultClientScopes", ())
    refused("(f1) an unknown key", on + ["--set", "groupsClient.bogus=1"], "bogus")
    refused("(f2) a clientId over 255 characters", on + ["--set", "groupsClient.clientId=" + "a" * 256], "clientId")
    refused("(f3) a Secret name over 253 characters", on + ["--set", "groupsClient.secret.name=" + "a" * 254], "name")
finally:
    shutil.rmtree(work, ignore_errors=True)

if errors:
    for e in errors:
        print("::error::" + e)
    sys.exit(1)
print("OK")
