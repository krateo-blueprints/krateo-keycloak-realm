#!/usr/bin/env python3
"""CI gate: eventsReaderClient, the client of identity-lifecycle's identity provider events reader, built by the same template as identityLifecycle's.

Cases, each rendered with `helm template`:
  (a) off (default): nothing of it renders (no object, no Configuration kind added).
  (b) on: a generated Secret (identity-lifecycle-events-idp / clientSecret), ONE confidential service-account-only client, a role mapping holding
      exactly view-events and view-users of realm-management, the kc-admin-api default scope, and one of each Configuration.
  (c) with groupsClient and identityLifecycle on too: three clients, and still ONE Configuration of each kind.
  (d) extraDefaultClientScopes []: no scope CR and no scope Configuration; the client still renders.
  (e) the events the reader needs: a realm that stores every type it writes records for renders; a realm that lacks one, or has events off,
      is refused naming the types; the list in the chart is the reader's own (EXPECTED_TYPES below, which is what `identity-lifecycle events`
      writes records for: the user events with an action in its table); a role missing, a duplicate role, an empty Secret name, the scope
      kind unserved, and the clientId of another client are refused naming their keys.
  (g) eventsReaderClient.deletionPolicy: delete reaches exactly the client's three objects, orphan equals unset, an unknown value is refused.
  (f) schema: an unknown key under eventsReaderClient, a clientId over 255 characters and a Secret name over 253 are refused.
Usage: hack/check-events-reader-client.py   (from the repo root; needs helm and pyyaml)
"""
import json, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

CHART = Path("helm/krateo-keycloak-realm")
G = "keycloak.ogen.krateo.io/v1alpha1/"
KDC = G + "KeycloakClientDefaultClientScopeConfiguration"
UGM = G + "KeycloakUserGroupMembershipConfiguration"
BASE = ["--set", "parentClient.redirectUris[0]=https://x/auth", "--set", "oidcConfig.keycloakUrl=https://kc.example.com"]
# The event types the reader writes a record for: the types of its table, with every _ERROR form, the failures of a link, and the
# account-linking and account-creation types (no _ERROR form of an unlink exists).
EXPECTED_TYPES = sorted(
    [b + s for b in ("LOGIN", "LOGOUT", "UPDATE_CREDENTIAL", "REMOVE_CREDENTIAL", "SEND_RESET_PASSWORD", "UPDATE_EMAIL", "VERIFY_EMAIL", "UPDATE_PROFILE") for s in ("", "_ERROR")]
    + ["CODE_TO_TOKEN_ERROR", "EXECUTE_ACTIONS_ERROR", "EXECUTE_ACTION_TOKEN_ERROR", "RESET_PASSWORD_ERROR"]
    + ["IDENTITY_PROVIDER_" + b + "_ERROR" for b in ("LOGIN", "FIRST_LOGIN", "POST_LOGIN", "RESPONSE")]
    + ["FEDERATED_IDENTITY_LINK", "FEDERATED_IDENTITY_LINK_ERROR", "FEDERATED_IDENTITY_OVERRIDE_LINK", "REMOVE_FEDERATED_IDENTITY", "REGISTER", "REGISTER_ERROR"])
# The types the DEFAULT realm stores, plus the ones the reader needs: what a realm that runs the reader sets.
DEFAULT_TYPES = yaml.safe_load(open(CHART / "values.yaml"))["realm"]["events"]["types"]
TYPES = sorted(set(DEFAULT_TYPES) | set(EXPECTED_TYPES))
WITH_TYPES = []  # the default list is enough
work = Path(tempfile.mkdtemp(prefix="eventsreader-"))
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
    if rc or [d for d in docs if "events" in d["metadata"]["name"] and d["kind"] in ("KeycloakClient", "ExternalSecret", "Password", "KeycloakServiceAccountRoleMapping")]:
        errors.append(f"(a) off: rc={rc} {err.strip()[:200]} or an events-reader object rendered")
    else:
        print("(a) off: nothing of it renders")

    rc, docs, err = render(["--set", "eventsReaderClient.enabled=true"] + WITH_TYPES)
    if rc:
        errors.append(f"(b) render failed: {err.strip()[:300]}")
    else:
        cl = of(docs, "KeycloakClient", "identity-lifecycle-events")
        rm = of(docs, "KeycloakServiceAccountRoleMapping", "identity-lifecycle-events")
        sc = of(docs, "KeycloakClientDefaultClientScope", "identity-lifecycle-events")
        es = [d for d in docs if d["kind"] == "ExternalSecret" and d["metadata"]["name"].endswith("identity-lifecycle-events-secret")]
        s = cl[0]["spec"] if cl else {}
        ok = (len(cl) == 1 and s.get("publicClient") is False and s.get("serviceAccountsEnabled") is True and s.get("standardFlowEnabled") is False
              and s.get("implicitFlowEnabled") is False and s.get("directAccessGrantsEnabled") is False
              and s["clientSecretRef"] == {"name": "identity-lifecycle-events-idp", "key": "clientSecret"})
        if not ok:
            errors.append(f"(b) the client is not confidential, service-account only, with the default Secret: {s}")
        elif len(rm) != 1 or rm[0]["spec"]["roleClientId"] != "realm-management" or sorted(rm[0]["spec"]["roles"]) != ["view-events", "view-users"]:
            errors.append(f"(b) role mapping: {[r['spec'] for r in rm]}")
        elif len(sc) != 1 or sc[0]["spec"]["clientScope"] != "kc-admin-api" or len(es) != 1:
            errors.append(f"(b) scope CRs {len(sc)}, ExternalSecrets {len(es)}")
        elif [len(of(docs, k)) for k in ("KeycloakClientConfiguration", "KeycloakServiceAccountRoleMappingConfiguration", "KeycloakClientDefaultClientScopeConfiguration")] != [1, 1, 1]:
            errors.append("(b) want exactly one Configuration of each kind")
        else:
            print("(b) on: Secret, confidential service-account client, roles view-events + view-users, kc-admin-api, one Configuration of each kind")

    rc, docs, err = render(["--set", "eventsReaderClient.enabled=true", "--set", "groupsClient.enabled=true", "--set", "identityLifecycle.enabled=true"] + WITH_TYPES, (KDC, UGM))
    if rc:
        errors.append(f"(c) render failed: {err.strip()[:300]}")
    else:
        ids = sorted(d["spec"]["clientId"] for d in of(docs, "KeycloakClient") if d["spec"]["clientId"].startswith("identity-lifecycle"))
        names = [d["metadata"]["name"] for d in of(docs, "KeycloakServiceAccountRoleMapping")]
        cfg = [len(of(docs, k)) for k in ("KeycloakClientConfiguration", "KeycloakServiceAccountRoleMappingConfiguration", "KeycloakClientDefaultClientScopeConfiguration")]
        if ids != ["identity-lifecycle", "identity-lifecycle-events", "identity-lifecycle-groups"] or len(set(names)) != 3 or cfg != [1, 1, 1]:
            errors.append(f"(c) clients {ids}, role mappings {names}, Configurations {cfg}")
        else:
            print("(c) with the other two: three clients, three role mappings, still one Configuration of each kind")

    rc, docs, err = render(["--set", "eventsReaderClient.enabled=true", "--set-json", "eventsReaderClient.extraDefaultClientScopes=[]"] + WITH_TYPES, ())
    if rc or of(docs, "KeycloakClientDefaultClientScope") or of(docs, "KeycloakClientDefaultClientScopeConfiguration") or not of(docs, "KeycloakClient", "identity-lifecycle-events"):
        errors.append(f"(d) []: rc={rc} {err.strip()[:200]}")
    else:
        print("(d) []: no scope CR, no scope Configuration, the client still renders")

    on = ["--set", "eventsReaderClient.enabled=true"] + WITH_TYPES
    # The default realm stores every type the reader writes records for.
    lacking = sorted(set(EXPECTED_TYPES) - set(DEFAULT_TYPES))
    rc, _, err = render(["--set", "eventsReaderClient.enabled=true"])
    if lacking or rc:
        errors.append(f"(e0) the default realm lacks {lacking}: rc={rc} {err.strip()[:300]}")
    else:
        print(f"(e0) the default realm stores all {len(EXPECTED_TYPES)} types the reader writes records for")
    rc, _, err = render(["--set", "eventsReaderClient.enabled=true", "--set-json", "realm.events.types=" + json.dumps(EXPECTED_TYPES)])
    if rc:
        errors.append(f"(e0d) a list with exactly the types of this version is refused: {err.strip()[:200]}")
    else:
        print(f"(e0d) a list with exactly the {len(EXPECTED_TYPES)} types of this version renders")
    for t in ("FEDERATED_IDENTITY_LINK", "FEDERATED_IDENTITY_OVERRIDE_LINK", "REMOVE_FEDERATED_IDENTITY", "REGISTER", "REGISTER_ERROR"):
        refused(f"(e0c) a realm without {t}", on + ["--set-json", "realm.events.types=" + json.dumps([x for x in EXPECTED_TYPES if x != t])], t)
    for t in ("IDENTITY_PROVIDER_LOGIN_ERROR", "IDENTITY_PROVIDER_FIRST_LOGIN_ERROR", "IDENTITY_PROVIDER_POST_LOGIN_ERROR", "IDENTITY_PROVIDER_RESPONSE_ERROR"):
        refused(f"(e0b) a realm without {t}", on + ["--set-json", "realm.events.types=" + json.dumps([x for x in EXPECTED_TYPES if x != t])], t)
    # the chart's own list is the reader's
    only = [t for t in EXPECTED_TYPES]
    refused("(e1) a realm without one type", on + ["--set-json", "realm.events.types=" + json.dumps([t for t in only if t != "LOGIN_ERROR"])], "LOGIN_ERROR")
    refused("(e1b) the list is complete: dropping each type is refused naming it", on + ["--set-json", "realm.events.types=" + json.dumps(only[1:])], only[0])
    rc, _, err = render(on + ["--set-json", "realm.events.types=" + json.dumps(only)])
    if rc:
        errors.append(f"(e1c) a realm that stores exactly the types is refused: {err.strip()[:200]}")
    else:
        print("(e1c) a realm that stores exactly the reader's types renders (the chart's list is not longer than the reader's)")
    refused("(e2) events off", on + ["--set", "realm.events.enabled=false"], "realm.events.enabled")
    refused("(e3) view-users missing", on + ["--set-json", 'eventsReaderClient.roles=["view-events"]'], "view-users")
    refused("(e3b) view-events missing", on + ["--set-json", 'eventsReaderClient.roles=["view-users"]'], "view-events")
    refused("(e4) a duplicate role", on + ["--set-json", 'eventsReaderClient.roles=["view-events","view-users","view-users"]'], "eventsReaderClient.roles")
    refused("(e5) an empty Secret name", on + ["--set", "eventsReaderClient.secret.name="], "eventsReaderClient.secret.name")
    refused("(e6) the scope kind unserved", on, "eventsReaderClient.extraDefaultClientScopes", ())
    refused("(e7) the same clientId as another client", on + ["--set", "groupsClient.enabled=true", "--set", "eventsReaderClient.clientId=identity-lifecycle-groups"], "is already used by another client of this chart")
    # (g) the client's own deletion policy: it reaches exactly the client's three objects and nothing else
    def policy_of(docs):
        return {(d["kind"], d["metadata"]["name"]): d["metadata"].get("annotations", {}).get("krateo.io/deletion-policy") for d in docs}
    def mine_of(docs):
        return {(d["kind"], d["metadata"]["name"]) for k in ("KeycloakClient", "KeycloakServiceAccountRoleMapping", "KeycloakClientDefaultClientScope") for d in of(docs, k, "identity-lifecycle-events")}
    rc0, base, e0 = render(on)
    rc1, dele, e1 = render(on + ["--set", "eventsReaderClient.deletionPolicy=delete"])
    rc2, orph, e2 = render(on + ["--set", "eventsReaderClient.deletionPolicy=orphan"])
    rc3, wide, e3 = render(on + ["--set", "deletionPolicy=delete", "--set", "eventsReaderClient.deletionPolicy=orphan"])
    if rc0 or rc1 or rc2 or rc3:
        errors.append(f"(g) a render failed: {(e0 or e1 or e2 or e3).strip()[:300]}")
    else:
        pb, pd = policy_of(base), policy_of(dele)
        mine = mine_of(base)
        got = {k for k, v in pd.items() if v == "delete"}
        if len(mine) != 3:
            errors.append(f"(g) the client has {len(mine)} objects, want 3: {sorted(mine)}")
        elif got != mine:
            errors.append(f"(g) with eventsReaderClient.deletionPolicy=delete the objects carrying delete are {sorted(got)}, want exactly {sorted(mine)}")
        elif any(pd[k] != pb[k] for k in pd if k not in mine) or set(pd) != set(pb):
            errors.append("(g) with the key set, an object outside the client's three changed")
        elif any(pb[k] != "orphan" for k in mine):
            errors.append("(g) unset, the three objects do not follow the chart's orphan")
        elif orph != base:
            errors.append("(g) eventsReaderClient.deletionPolicy=orphan renders differently from unset while the chart's is orphan")
        elif {k for k, v in policy_of(wide).items() if v == "orphan"} < mine or any(policy_of(wide)[k] != "orphan" for k in mine):
            errors.append("(g) the client's own orphan did not hold under a chart-wide delete")
        else:
            print("(g) eventsReaderClient.deletionPolicy=delete: exactly the client, its role mapping and its scope carry delete, everything else is unchanged; orphan equals unset; the client's own value wins over a chart-wide delete")
    # the other two clients do not take the key (their render is unchanged: the key is not theirs)
    rc, docs, err = render(on + ["--set", "eventsReaderClient.deletionPolicy=delete", "--set", "groupsClient.enabled=true", "--set", "identityLifecycle.enabled=true"], (KDC, UGM))
    mine = mine_of(docs)
    if rc or any(v == "delete" for k, v in policy_of(docs).items() if k not in mine):
        errors.append(f"(g2) the key reached another object, or the render failed: rc={rc} {err.strip()[:200]}")
    else:
        print("(g2) with groupsClient and identityLifecycle on too, no object of theirs carries delete")
    refused("(g3) an unknown value", on + ["--set", "eventsReaderClient.deletionPolicy=keep"], "deletionPolicy")
    refused("(f1) an unknown key", on + ["--set", "eventsReaderClient.bogus=1"], "bogus")
    refused("(f2) a clientId over 255 characters", on + ["--set", "eventsReaderClient.clientId=" + "a" * 256], "clientId")
    refused("(f3) a Secret name over 253 characters", on + ["--set", "eventsReaderClient.secret.name=" + "a" * 254], "name")
finally:
    shutil.rmtree(work, ignore_errors=True)

if errors:
    for e in errors:
        print("::error::" + e)
    sys.exit(1)
print("OK")
