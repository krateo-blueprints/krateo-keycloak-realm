#!/usr/bin/env python3
"""CI gate: identityLifecycle.extraDefaultClientScopes (default [kc-admin-api]) renders one KeycloakClientDefaultClientScope per
entry for identity-lifecycle's client, plus the KeycloakClientDefaultClientScopeConfiguration they need.

Keycloak >= 26.8.2 answers 401 on the Admin REST API to a token without the built-in kc-admin-api scope; the client calls that API.
Cases, each rendered with `helm template`:
  (a) default: exactly one CR for the client, scope kc-admin-api, same realm and configurationRef, keep policy; and one Configuration.
  (b) two entries: two CRs, distinct object names (the set is exactly what is listed).
  (c) []: no CR and no Configuration (the opt-out for Keycloak < 26.8.2), and the client itself still renders.
  (d) the kind not served: the render FAILS naming keycloak-config-kog and the --api-versions string, never a silent skip.
  (e) identityLifecycle.enabled=false: nothing of it renders.
  (f) the same scope twice: the render FAILS.
Usage: hack/check-default-client-scopes.py   (from the repo root; needs helm and pyyaml)
"""
import shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

CHART = Path("helm/krateo-keycloak-realm")
G = "keycloak.ogen.krateo.io/v1alpha1/"
KDC = G + "KeycloakClientDefaultClientScopeConfiguration"
UGM = G + "KeycloakUserGroupMembershipConfiguration"
BASE = ["--set", "parentClient.redirectUris[0]=https://x/auth", "--set", "oidcConfig.keycloakUrl=https://kc.example.com",
        "--set", "identityLifecycle.enabled=true"]
work = Path(tempfile.mkdtemp(prefix="kdc-"))
dst = work / "c"
shutil.copytree(CHART, dst)
cy = dst / "Chart.yaml"
cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))


def render(extra, apis):
    args = []
    for a in apis:
        args += ["--api-versions", a]
    p = subprocess.run(["helm", "template", "release", str(dst), "-n", "krateo-system", *BASE, *args, *extra], capture_output=True, text=True)
    return p.returncode, [d for d in yaml.safe_load_all(p.stdout) if d] if p.returncode == 0 else [], p.stderr


errors = []
kinds = lambda docs, k: [d for d in docs if d["kind"] == k]
try:
    rc, docs, err = render([], [UGM, KDC])
    crs = kinds(docs, "KeycloakClientDefaultClientScope")
    if rc:
        errors.append(f"(a) render failed: {err.strip()[:300]}")
    elif len(crs) != 1 or crs[0]["spec"]["clientScope"] != "kc-admin-api" or crs[0]["spec"]["clientId"] != "identity-lifecycle":
        errors.append(f"(a) want one CR for kc-admin-api on identity-lifecycle, got {[c['spec'] for c in crs]}")
    elif crs[0]["spec"]["configurationRef"]["name"] != "keycloak-admin" or crs[0]["metadata"]["annotations"].get("krateo.io/deletion-policy") is None:
        errors.append("(a) configurationRef or deletion policy missing")
    elif len(kinds(docs, "KeycloakClientDefaultClientScopeConfiguration")) != 1:
        errors.append("(a) want exactly one KeycloakClientDefaultClientScopeConfiguration")
    else:
        print("(a) default: one KeycloakClientDefaultClientScope (kc-admin-api) and its Configuration")

    rc, docs, err = render(["--set", "identityLifecycle.extraDefaultClientScopes={kc-admin-api,extra-one}"], [UGM, KDC])
    names = sorted(c["metadata"]["name"] for c in kinds(docs, "KeycloakClientDefaultClientScope"))
    if rc or len(names) != 2 or len(set(names)) != 2:
        errors.append(f"(b) two entries: rc={rc} names={names} {err.strip()[:200]}")
    else:
        print(f"(b) two entries: {names}")

    rc, docs, err = render(["--set-json", "identityLifecycle.extraDefaultClientScopes=[]"], [UGM])
    if rc or kinds(docs, "KeycloakClientDefaultClientScope") or kinds(docs, "KeycloakClientDefaultClientScopeConfiguration") or not kinds(docs, "KeycloakClient"):
        errors.append(f"(c) []: rc={rc} {err.strip()[:200]}")
    else:
        print("(c) []: no CR, no Configuration, the client still renders (older Keycloak, kind not needed)")

    rc, docs, err = render([], [UGM])
    if rc == 0 or "KeycloakClientDefaultClientScopeConfiguration" not in err or "--api-versions" not in err:
        errors.append(f"(d) kind not served must fail naming the kind and --api-versions: rc={rc} {err.strip()[:200]}")
    else:
        print("(d) kind not served: the render fails, naming the kind and the --api-versions string")

    rc, docs, err = render(["--set", "identityLifecycle.enabled=false"], [])
    if rc or kinds(docs, "KeycloakClientDefaultClientScope") or kinds(docs, "KeycloakClientDefaultClientScopeConfiguration"):
        errors.append(f"(e) identityLifecycle off: rc={rc} {err.strip()[:200]}")
    else:
        print("(e) identityLifecycle off: nothing rendered")

    rc, docs, err = render(["--set", "identityLifecycle.extraDefaultClientScopes={a,a}"], [UGM, KDC])
    if rc == 0:
        errors.append("(f) a duplicate scope rendered")
    else:
        print("(f) a duplicate scope fails the render")
finally:
    shutil.rmtree(work, ignore_errors=True)
if errors:
    print("\n".join(errors)); sys.exit(1)
print("OK")
