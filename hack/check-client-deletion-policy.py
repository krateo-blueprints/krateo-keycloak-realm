#!/usr/bin/env python3
"""CI gate: <client>.deletionPolicy of the three service clients (identityLifecycle, groupsClient, eventsReaderClient), which share one template.

For each client, with all three on:
  (a) delete reaches exactly that client's objects (the client, its role mapping, its default scope); every other object is unchanged.
  (b) unset and orphan render the same as each other while the chart's deletionPolicy is orphan, and the objects carry orphan.
  (c) the client's own orphan wins over a chart-wide delete.
  (d) an unknown value is refused, naming the key.
Usage: hack/check-client-deletion-policy.py   (from the repo root; needs helm and pyyaml)
"""
import shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

CHART = Path("helm/krateo-keycloak-realm")
G = "keycloak.ogen.krateo.io/v1alpha1/"
APIS = ["--api-versions", G + "KeycloakClientDefaultClientScopeConfiguration", "--api-versions", G + "KeycloakUserGroupMembershipConfiguration"]
BASE = ["--set", "parentClient.redirectUris[0]=https://x/auth", "--set", "oidcConfig.keycloakUrl=https://kc.example.com"]
CLIENTS = {"identityLifecycle": "identity-lifecycle", "groupsClient": "identity-lifecycle-groups", "eventsReaderClient": "identity-lifecycle-events"}
KINDS = {"KeycloakClient", "KeycloakServiceAccountRoleMapping", "KeycloakClientDefaultClientScope"}
POLICY = "krateo.io/deletion-policy"
work = Path(tempfile.mkdtemp(prefix="clientpolicy-"))
dst = work / "c"
shutil.copytree(CHART, dst)
cy = dst / "Chart.yaml"
cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
errors = []


def run(*extra):
    on = [a for k in CLIENTS for a in ("--set", k + ".enabled=true")]
    return subprocess.run(["helm", "template", "r", str(dst), "-n", "krateo-system", *BASE, *APIS, *on, *extra], capture_output=True, text=True)


def render(*extra):
    p = run(*extra)
    if p.returncode:
        raise SystemExit(f"::error::render {extra}: {p.stderr.strip()[:300]}")
    docs = {}
    for d in yaml.safe_load_all(p.stdout):
        if d:
            docs[(d["kind"], d["metadata"]["name"])] = d
    return docs


def policy(d):
    return (d["metadata"].get("annotations") or {}).get(POLICY)


try:
    base = render()
    for key, cid in CLIENTS.items():
        mine = {k for k, d in base.items() if k[0] in KINDS and d["spec"].get("clientId") == cid}
        if len(mine) != 3:
            errors.append(f"{key}: {len(mine)} objects, want 3: {sorted(mine)}")
            continue
        dele = render("--set", key + ".deletionPolicy=delete")
        changed = {k for k in base.keys() | dele.keys() if base.get(k) != dele.get(k)}
        if changed != mine or any(policy(dele[k]) != "delete" for k in mine):
            errors.append(f"(a) {key}: delete changed {sorted(changed)}, want exactly {sorted(mine)}, all carrying delete")
        else:
            print(f"(a) {key}.deletionPolicy=delete reaches exactly its three objects")
        if render("--set", key + ".deletionPolicy=orphan") != base or any(policy(base[k]) != "orphan" for k in mine):
            errors.append(f"(b) {key}: orphan and unset differ, or an object does not carry orphan")
        else:
            print(f"(b) {key}: orphan equals unset, the objects carry orphan")
        wide = render("--set", "deletionPolicy=delete", "--set", key + ".deletionPolicy=orphan")
        others = [k for k, d in wide.items() if k[0] in KINDS and k not in mine and d["spec"].get("clientId") in CLIENTS.values()]
        if any(policy(wide[k]) != "orphan" for k in mine) or not others or any(policy(wide[k]) != "delete" for k in others):
            errors.append(f"(c) {key}: its own orphan does not hold under a chart-wide delete, or the others do not follow the chart")
        else:
            print(f"(c) {key}: its own orphan wins over a chart-wide delete, the other two follow the chart")
        p = run("--set", key + ".deletionPolicy=keep")
        if p.returncode == 0 or key not in p.stderr or "deletionPolicy" not in p.stderr:
            errors.append(f"(d) {key}: an unknown value is not refused by name: rc={p.returncode} {p.stderr.strip()[:200]}")
        else:
            print(f"(d) {key}: an unknown value is refused, naming the key")
finally:
    shutil.rmtree(work, ignore_errors=True)

if errors:
    for e in errors:
        print("::error::" + e)
    sys.exit(1)
print("OK")
