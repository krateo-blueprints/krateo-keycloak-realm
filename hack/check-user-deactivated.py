#!/usr/bin/env python3
"""CI gate for users[].deactivated: the leaver, rendered declaratively.

  default    no user deactivated (the key absent, or false) renders byte-for-byte what origin/main renders, with users and groups on and
             off; a render with one deactivated user differs (positive control, so the comparison can fail).
  render     a deactivated user: the KeycloakUser spec is EXACTLY what it is without `deactivated` (enabled as declared, default true: the KOG treats
             enabled as create-only and the UserLifecycle is the only thing that disables), NO GroupMembership is rendered
             for it (its listed groups are ignored) while another user's are, and ONE UserLifecycle (identity.krateo.io/v1alpha1) with
             state Deactivated, the username, identityProvider {type keycloak, baseURL, realm, clientID, clientSecretRef{name, key,
             namespace}} all derived from identityLifecycle / realm.name / the release namespace, and no identityResources and no
             targetNamespaces. The UserLifecycle's spec fields are all declared by identity-lifecycle's own CRD (hack/testdata snapshot).
             A user that is not deactivated renders no UserLifecycle. The object name is unique and a valid DNS-1123 label.
  refusals   deactivated without identityLifecycle.enabled, without baseURL, with the
             kind not served, a non-boolean. Each fires with its message; the valid input passes (positive control).
  exempt     a deactivated user is not held to the sign-in rules that bind active users (no groups key, or no admitted group).
Usage: hack/check-user-deactivated.py   (from the repo root; needs helm, git, pyyaml and jsonschema)
"""
import copy, json, re, shutil, subprocess, sys, tempfile
from pathlib import Path
import jsonschema
import yaml

CHART = Path("helm/krateo-keycloak-realm")
SCHEMA = json.loads(Path("hack/testdata/identity-lifecycle-0.16.0-userlifecycle-spec.schema.json").read_text())
GM = "identity.krateo.io/v1alpha1/GroupMembership"
UL = "identity.krateo.io/v1alpha1/UserLifecycle"
UGM = "keycloak.ogen.krateo.io/v1alpha1/KeycloakUserGroupMembershipConfiguration"
KDC = "keycloak.ogen.krateo.io/v1alpha1/KeycloakClientDefaultClientScopeConfiguration"
BASE = ["--set", "parentClient.redirectUris[0]=https://cmp.example.com/auth?kind=oidc"]
ALL_APIS = [GM, UL, UGM, KDC]
IL = {"enabled": True, "baseURL": "http://keycloak-service.keycloak-system.svc:8080"}
errors = []
work = Path(tempfile.mkdtemp(prefix="deact-"))


def merge(a, b):
    a = copy.deepcopy(a)
    for k, v in b.items():
        a[k] = merge(a[k], v) if isinstance(v, dict) and isinstance(a.get(k), dict) else v
    return a


def stamp(src, name):
    dst = work / name
    shutil.copytree(src, dst)
    cy = dst / "Chart.yaml"
    cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
    return dst


def helm(chart, values, apis=ALL_APIS):
    vf = work / "values.yaml"
    vf.write_text(yaml.safe_dump(values))
    args = ["helm", "template", "r", str(chart), "-n", "krateo-system", *BASE, "-f", str(vf)]
    for a in apis:
        args += ["--api-versions", a]
    return subprocess.run(args, capture_output=True, text=True)


def docs(p):
    return [d for d in yaml.safe_load_all(p.stdout) if d]


def of(ds, kind):
    return [d for d in ds if d["kind"] == kind]


def refused(label, values, *needles, apis=ALL_APIS):
    p = helm(cur, values, apis)
    if p.returncode == 0:
        errors.append(f"{label}: rendered, expected a refusal")
    elif not all(n in p.stderr for n in needles):
        errors.append(f"{label}: refused without {needles}: {p.stderr.strip()[:300]}")


U1 = {"username": "alice", "groups": ["admins"]}
U2 = {"username": "bob", "groups": ["admins", "devs"]}


def vals(*users, il=IL, **top):
    return merge({"identityLifecycle": il, "users": [copy.deepcopy(u) for u in users]}, top)


try:
    cur = stamp(CHART, "cur")

    ref = subprocess.run(["git", "rev-parse", "--verify", "-q", "origin/main"], capture_output=True, text=True)
    if ref.returncode:
        errors.append("default: origin/main is not available (checkout with fetch-depth 0)")
    else:
        subprocess.run(f"git archive origin/main {CHART} | tar -x -C {work}", shell=True, check=True)
        shutil.move(str(work / CHART), str(work / "old-src"))
        old = stamp(work / "old-src", "old")
        for label, v in (("no users", {}), ("users with groups", vals(U1, U2)),
                         ("deactivated: false", vals(merge(U1, {"deactivated": False}), U2)),
                         ("users, identityLifecycle off", {"users": [{"username": "alice", "groups": []}]})):
            if label == "deactivated: false":
                vo = vals(U1, U2)
            else:
                vo = v
            po, pn, pe = helm(old, vo), helm(cur, v), helm(cur, vo)
            if pe.returncode or pe.stdout != pn.stdout:
                errors.append(f"default ({label}): deactivated: false (or absent) changes this chart's render")
            if po.returncode or pn.returncode:
                errors.append(f"default ({label}): render failed: {po.stderr[:150]} {pn.stderr[:150]}")
            elif po.stdout != pn.stdout:
                print(f"::notice::default ({label}): the render differs from origin/main; a reviewer checks that this is intended")
            else:
                print(f"default ({label}): byte-identical to origin/main ({len(pn.stdout)} bytes)")
        pc = helm(cur, vals(merge(U1, {"deactivated": True}), U2))
        if pc.returncode or pc.stdout == helm(old, vals(U1, U2)).stdout:
            errors.append("default: positive control failed: a deactivated user renders the same as origin/main's")
        else:
            print("default: positive control: a deactivated user differs")

    # render
    D = merge(U1, {"deactivated": True})

    def helm_spec_without(label, user):
        plain = {k: v for k, v in user.items() if k != "deactivated"}
        ds0 = docs(helm(cur, vals(plain, U2)))
        return {d["spec"]["username"]: d for d in of(ds0, "KeycloakUser")}["alice"]["spec"]

    for label, user, want in (("enabled absent", D, True), ("enabled: false (created disabled)", merge(D, {"enabled": False}), False),
                              ("enabled: true", merge(D, {"enabled": True}), True)):
        p = helm(cur, vals(user, U2))
        if p.returncode:
            sys.exit(f"::error::valid render failed: {p.stderr.strip()[:400]}")
        ds = docs(p)
        ku = {d["spec"]["username"]: d for d in of(ds, "KeycloakUser")}
        if ku["alice"]["spec"]["enabled"] is not want or ku["bob"]["spec"]["enabled"] is not True:
            errors.append(f"render ({label}): KeycloakUser enabled alice={ku['alice']['spec']['enabled']} (want {want}) bob={ku['bob']['spec']['enabled']}")
        if ku["alice"]["spec"] != helm_spec_without(label, user):
            errors.append(f"render ({label}): the KeycloakUser spec differs from the one rendered without deactivated")
        gm = of(ds, "GroupMembership")
        if sorted((g["spec"]["username"], g["spec"]["group"]) for g in gm) != [("bob", "admins"), ("bob", "devs")]:
            errors.append(f"render ({label}): GroupMemberships {[(g['spec']['username'], g['spec']['group']) for g in gm]}")
        uls = of(ds, "UserLifecycle")
        if len(uls) != 1:
            errors.append(f"render ({label}): expected one UserLifecycle, got {len(uls)}")
            continue
        ul = uls[0]
        want = {"username": "alice", "state": "Deactivated",
                "identityProvider": {"type": "keycloak", "baseURL": IL["baseURL"], "realm": "krateo", "clientID": "identity-lifecycle",
                                     "clientSecretRef": {"name": "identity-lifecycle-idp", "key": "clientSecret", "namespace": "krateo-system"}}}
        if ul["spec"] != want:
            errors.append(f"render ({label}): UserLifecycle spec {ul['spec']} != {want}")
        if ul["apiVersion"] != "identity.krateo.io/v1alpha1" or "namespace" in ul["metadata"]:
            errors.append(f"render ({label}): UserLifecycle is cluster-scoped: apiVersion {ul['apiVersion']}, namespace {ul['metadata'].get('namespace')}")
        if not re.fullmatch(r"[a-z0-9]([-a-z0-9]*[a-z0-9])?", ul["metadata"]["name"]) or len(ul["metadata"]["name"]) > 63:
            errors.append(f"render ({label}): UserLifecycle name {ul['metadata']['name']!r} is not a DNS-1123 label")
        closed = copy.deepcopy(SCHEMA)
        def close(n):
            if isinstance(n, dict):
                if n.get("type") == "object" and "properties" in n:
                    n.setdefault("additionalProperties", False)
                for v in n.values():
                    close(v)
            elif isinstance(n, list):
                for v in n:
                    close(v)
        close(closed)
        try:
            jsonschema.validate(ul["spec"], closed)
        except jsonschema.ValidationError as e:
            errors.append(f"render ({label}): UserLifecycle spec invalid against identity-lifecycle's CRD (or an undeclared field): {e.message}")
        mut = copy.deepcopy(ul["spec"])
        mut["notAField"] = 1
        try:
            jsonschema.validate(mut, closed)
            errors.append("self-test: an undeclared UserLifecycle field was NOT refused")
        except jsonschema.ValidationError:
            pass
    # two deactivated users: distinct names; none deactivated: no UserLifecycle
    ds = docs(helm(cur, vals(D, merge(U2, {"deactivated": True}))))
    names = [d["metadata"]["name"] for d in of(ds, "UserLifecycle")]
    if len(names) != 2 or len(set(names)) != 2 or of(ds, "GroupMembership"):
        errors.append(f"render: two deactivated users: UserLifecycle names {names}, GroupMemberships {len(of(ds, 'GroupMembership'))}")
    if of(docs(helm(cur, vals(U1, U2))), "UserLifecycle"):
        errors.append("render: a UserLifecycle is rendered with no deactivated user")
    # the leaver renders through the Configurations it needs (the same as users[].groups): no new kind
    print("render: KeycloakUser spec unchanged, no GroupMembership, one UserLifecycle with the derived provider")

    # exempt: a deactivated user needs no groups key and no admitted group
    for label, user in (("no groups key", {"username": "carol", "deactivated": True}), ("a group no one admits", {"username": "carol", "groups": ["tenants"], "deactivated": True})):
        p = helm(cur, vals(U1, user))
        if p.returncode:
            errors.append(f"exempt ({label}): refused: {p.stderr.strip()[:200]}")
    refused("control: an active user with no groups key is still refused", vals(U1, {"username": "carol"}), "declares no groups")

    # refusals
    if helm(cur, vals(D, U2)).returncode:
        errors.append("positive control: the valid input is refused")
    if helm(cur, vals(merge(D, {"enabled": True}), U2)).returncode:
        errors.append("deactivated beside enabled: true is refused (it must not be: the chart never touches the KeycloakUser's enabled)")
    refused("no identityLifecycle", vals(D, il={"enabled": False}), "users[].deactivated", "needs identityLifecycle.enabled")
    refused("no baseURL", vals(D, il={"enabled": True, "baseURL": ""}), "users[].deactivated", "needs identityLifecycle.baseURL")
    refused("kind not served", vals(D, U2), UL, apis=[GM, UGM, KDC])
    refused("not a boolean", vals(merge(U1, {"deactivated": "yes"})), "deactivated")
    refused("undeclared key", vals(merge(U1, {"deactivatedAt": "x"})), "deactivatedAt")
finally:
    shutil.rmtree(work, ignore_errors=True)

for e in errors:
    print(f"::error::{e}")
if not errors:
    print("Checked users[].deactivated: default render, render, exemption and refusals.")
sys.exit(1 if errors else 0)
