#!/usr/bin/env python3
"""CI gate for users[].groups: one identity-lifecycle GroupMembership per (user, group), authoritative.

  positive   a user with groups [tenants] renders exactly one GroupMembership carrying every field; two groups, two;
             no groups, none.
  negative   each of these FAILS the render, naming the key: identityLifecycle.enabled false, empty
             identityLifecycle.baseURL, a group not in groups[], the GroupMembership kind not served, a group listed
             twice, an empty group name.
  names      <= 63 characters, valid DNS-1123, unique across users whose readable prefixes truncate identically or
             differ only by case or by where a dash falls.
  update     removing a group from values removes exactly that object from the render; the membership is NOT kept
             (no helm.sh/resource-policy), unlike its KeycloakUser.
  requirement (0.13.0) a users[] entry with no `groups` key fails the render while sign-in is group-restricted, with the message;
             `groups: []` passes and renders no GroupMembership; the key stays optional with oidcConfig off.
  regression the render is byte-identical to 0.12.0 (git show 46cdcae) for values that set groups, and a user with groups renders the
             same KeycloakUser as without.
Usage: hack/check-user-groups.py   (from the repo root; needs helm, git and pyyaml)
"""
import json, re, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml, jsonschema

CHART = Path("helm/krateo-keycloak-realm")
GM_API = "identity.krateo.io/v1alpha1/GroupMembership"
UGM_KIND = "KeycloakUserGroupMembershipConfiguration"
UGM_API = "keycloak.ogen.krateo.io/v1alpha1/KeycloakUserGroupMembershipConfiguration"  # the Configuration identityLifecycle.enabled renders
KDC_API = "keycloak.ogen.krateo.io/v1alpha1/KeycloakClientDefaultClientScopeConfiguration"  # identityLifecycle.extraDefaultClientScopes (default kc-admin-api) renders this Configuration
BASE = ["--set", "parentClient.redirectUris[0]=https://x/auth", "--set", "oidcConfig.keycloakUrl=https://kc.example.com",
        "--set", "identityLifecycle.enabled=true",
 "--set", "identityLifecycle.baseURL=http://keycloak.example.svc:8080"]
BASE0 = BASE  # the chart's own admitted list: oidcConfig.allowedGroups default admins, devs, sre
# the tests that use tenants freely would be refused by that default (tenants is not admitted), so they admit all four
BASE = BASE0 + ["--set-json", 'oidcConfig.allowedGroups=["admins","devs","sre","tenants"]']
errors = []
work = Path(tempfile.mkdtemp(prefix="usergroups-"))


def stamp(src, name):
    dst = work / name
    shutil.copytree(src, dst)
    cy = dst / "Chart.yaml"
    cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
    return dst


def render(chart, users, extra=(), api=True, base=BASE):
    args = ["helm", "template", "r", str(chart), *base, "--set-json", "users=" + json.dumps(users), *extra]
    if api:
        args += ["--api-versions", GM_API, "--api-versions", UGM_API, "--api-versions", KDC_API]
    p = subprocess.run(args, capture_output=True, text=True)
    return p.returncode, [d for d in yaml.safe_load_all(p.stdout) if d], p.stderr


def gms(docs):
    return [d for d in docs if d["kind"] == "GroupMembership"]


def users_of(docs):
    return [d for d in docs if d["kind"] == "KeycloakUser"]


try:
    cur = stamp(CHART, "cur")
    U = lambda *g, name="ada": {"username": name, "email": name + "@example.com", "groups": list(g)}

    # positive
    rc, docs, err = render(cur, [U("tenants")])
    if rc:
        sys.exit(f"::error::positive render failed: {err[:400]}")
    g = gms(docs)
    if len(g) != 1:
        errors.append(f"one user, one group: expected 1 GroupMembership, rendered {len(g)}")
    else:
        d = g[0]
        m, s = d["metadata"], d["spec"]
        want_spec = {"username": "ada", "group": "tenants", "identityProvider": {
            "type": "keycloak", "baseURL": "http://keycloak.example.svc:8080", "realm": "krateo", "clientID": "identity-lifecycle",
            "clientSecretRef": {"name": "identity-lifecycle-idp", "key": "clientSecret", "namespace": "default"}}}
        # the spec against identity-lifecycle's GroupMembership CRD (hack/testdata snapshot of its CRDs chart, additionalProperties
        # closed so a field the CRD would prune fails here), then exactly
        try:
            jsonschema.validate(s, json.loads(Path("hack/testdata/identity-lifecycle-groupmembership-spec.schema.json").read_text()))
        except jsonschema.ValidationError as e:
            errors.append(f"GroupMembership spec is not valid against identity-lifecycle's CRD: {e.message}")
        if s != want_spec:
            errors.append(f"GroupMembership spec {s} != {want_spec}")
        if d["apiVersion"] != "identity.krateo.io/v1alpha1" or m["namespace"] != "default":
            errors.append(f"apiVersion/namespace wrong: {d['apiVersion']} {m['namespace']}")
        if m["labels"].get("identity.krateo.io/user") != "ada" or "helm.sh/chart" not in m["labels"] \
                or m["labels"].get("app.kubernetes.io/name") != "krateo-keycloak-realm":
            errors.append(f"labels wrong: {m['labels']}")
        if m.get("annotations"):
            errors.append(f"annotations {m['annotations']}: no helm.sh/resource-policy keep (the list is authoritative)")
        if not re.fullmatch(r"krateo-ada-tenants-[0-9a-f]{8}", m["name"]):
            errors.append(f"name {m['name']!r} is not krateo-ada-tenants-<8 hex>")
    print("positive: one user, one group ->", [d["metadata"]["name"] for d in g])

    rc, docs, err = render(cur, [U("tenants", "devs")])
    n = len(gms(docs))
    if rc or n != 2 or len({d["metadata"]["name"] for d in gms(docs)}) != 2:
        errors.append(f"two groups: expected 2 distinct GroupMembership, rc={rc} rendered {n} {err[:200]}")
    rc, docs, err = render(cur, [U()])
    if rc or gms(docs):
        errors.append(f"no groups: expected 0 GroupMembership, rc={rc} rendered {len(gms(docs))} {err[:200]}")
    # a user without groups renders without identityLifecycle or a baseURL, and without the kind served
    rc, docs, err = render(cur, [U()], api=False, base=["--set", "parentClient.redirectUris[0]=https://x/auth"])
    if rc or gms(docs) or len(users_of(docs)) != 1:
        errors.append(f"users without groups must render with none of the preconditions: rc={rc} {err[:200]}")

    # negative: (label, users, extra, api, base, text the failure must contain)
    nobase = ["--set", "parentClient.redirectUris[0]=https://x/auth", "--set", "identityLifecycle.baseURL=http://x:8080",
              "--set-json", 'oidcConfig.allowedGroups=["admins","devs","sre","tenants"]']
    neg = [
        ("identityLifecycle.enabled false", [U("tenants")], [], True, nobase, "identityLifecycle.enabled"),
        ("empty baseURL", [U("tenants")], ["--set", "identityLifecycle.baseURL="], True, BASE, "identityLifecycle.baseURL"),
        ("undeclared group", [U("tenants", "nope")], [], True, BASE, "users, entry number 1, groups entry number 2: the group is not declared in groups[]"),
        ("kind not served", [U("tenants")], [], False, BASE, "--api-versions " + GM_API),
        ("duplicate group", [U("tenants", "tenants")], [], True, BASE, "users, entry number 1, groups entry number 2: the group is listed twice"),
        ("empty group name", [U("")], [], True, BASE, "minLength"),
    ]
    neg[-1][1][0]["groups"] = [""]
    for label, users, extra, api, base, text in neg:
        rc, _, err = render(cur, users, extra, api, base)
        if rc == 0:
            errors.append(f"negative '{label}': the render SUCCEEDED")
        elif text not in err:
            errors.append(f"negative '{label}': failed, but without {text!r}: {err.strip()[:300]}")
        else:
            print(f"negative '{label}': fails ->", next(l for l in err.splitlines() if text in l)[:230])

    # names: unique, <= 63, DNS-1123, even when prefixes collide
    long = "r" + "x" * 40
    cases = [("a-b", "c"), ("a", "b-c"), ("ada", "Devs"), ("bob", "devs"), ("u" * 60 + "1", "tenants"), ("u" * 60 + "2", "tenants"),
             ("cat", "g" * 70), ("cat", "G" * 70), ("a.b@c", "x y"), ("a_b@c", "x-y")]
    groups = [{"name": gname} for _, gname in cases]  # note: "Devs" and "devs" are distinct Keycloak groups
    # one user per distinct username, listing every group paired with it
    byuser = {}
    for u, gname in cases:
        byuser.setdefault(u + ("" if len(u) >= 3 else "xx"), []).append(gname)
    # explicit KeycloakUser names: two long usernames truncate to one default object name, which the chart refuses on its own
    users = [{"username": u, "name": f"user-{i}", "groups": gs} for i, (u, gs) in enumerate(byuser.items())]
    for realm in ("krateo", long):
        rc, docs, err = render(cur, users, ["--set-json", "groups=" + json.dumps(groups), "--set", "realm.name=" + realm, "--set", "oidcConfig.enabled=false"])
        names = [d["metadata"]["name"] for d in gms(docs)]
        if rc or len(names) != len(cases):
            errors.append(f"names (realm {realm}): rc={rc} rendered {len(names)} of {len(cases)}: {err[:200]}")
            continue
        bad = [n for n in names if len(n) > 63 or not re.fullmatch(r"[a-z0-9]([-a-z0-9]*[a-z0-9])?", n)]
        if bad or len(set(names)) != len(names):
            errors.append(f"names (realm {realm}): invalid {bad} or collision among {names}")
        else:
            print(f"names (realm {realm[:12]}...): {len(names)} unique, longest {max(map(len, names))}")
        # the same input names the same objects on every render (a name that moved would delete and recreate)
        _, docs2, _ = render(cur, users, ["--set-json", "groups=" + json.dumps(groups), "--set", "realm.name=" + realm, "--set", "oidcConfig.enabled=false"])
        if [d["metadata"]["name"] for d in gms(docs2)] != names:
            errors.append(f"names (realm {realm}): not deterministic")

    # update path: removing a group removes exactly its object
    _, a, _ = render(cur, [U("tenants", "devs")])
    _, b, _ = render(cur, [U("tenants")])
    ga, gb = {d["metadata"]["name"]: d["spec"]["group"] for d in gms(a)}, {d["metadata"]["name"]: d["spec"]["group"] for d in gms(b)}
    gone = {n: grp for n, grp in ga.items() if n not in gb}
    if list(gone.values()) != ["devs"] or set(gb) - set(ga):
        errors.append(f"update: removing devs should drop exactly its membership; dropped {gone}, added {set(gb) - set(ga)}")
    else:
        print("update: removing 'devs' drops", list(gone), "and keeps", list(gb))
    _, c, _ = render(cur, [U()])
    if gms(c) or len(users_of(c)) != 1:
        errors.append("update: removing every group must leave the KeycloakUser and drop every GroupMembership")

    # requirement (0.13.0): a user with NO groups key cannot sign in where sign-in is group-restricted, so the render refuses it
    nokey = {"username": "ada", "email": "ada@example.com"}
    rc, _, err = render(cur, [nokey], base=BASE0)
    want = "users, entry number 1 declares no groups, so it can't sign in to the realm. Fix: add one of the admitted groups (oidcConfig.allowedGroups, or every name in groups[] when that is empty), or set groups: [] if its membership is managed elsewhere"
    if rc == 0 or want not in err:
        errors.append(f"requirement: a user without a groups key must fail with the message; rc={rc} {err.strip()[:300]}")
    else:
        print("requirement: no groups key + oidcConfig on -> fails:", want[:90])
    rc, _, err = render(cur, [nokey], base=BASE0 + ["--set-json", 'oidcConfig.allowedGroups=["admins"]'])
    if rc == 0 or want not in err:
        errors.append(f"requirement: with oidcConfig.allowedGroups set the message must say where the admitted groups come from; rc={rc} {err.strip()[:300]}")
    rc, docs, err = render(cur, [dict(nokey, groups=[])], base=BASE0)
    if rc or gms(docs) or len(users_of(docs)) != 1:
        errors.append(f"requirement: groups: [] must pass and render no GroupMembership: rc={rc} {err[:200]}")
    # the key stays optional where nothing restricts sign-in: oidcConfig off or no portal client
    for label, extra in (("oidcConfig off", ["--set", "oidcConfig.enabled=false"]),
                         ("portal client off", ["--set", "parentClient.enabled=false"])):
        rc, docs, err = render(cur, [nokey], extra, base=BASE0)
        if rc or len(users_of(docs)) != 1:
            errors.append(f"requirement: no groups key + {label} must pass: rc={rc} {err.strip()[:300]}")
    print("requirement: groups: [] passes; the key stays optional with oidcConfig off or no portal client")

    # admission (0.13.0): a non-empty groups list needs at least one ADMITTED group (default admitted: admins, devs, sre)
    def admit(label, groups, extra, ok, msg=None):
        user = {"username": "ada", "email": "ada@example.com", "groups": groups}
        rc, docs, err = render(cur, [user], extra, base=BASE0)
        n = len(gms(docs)) if rc == 0 else None
        if ok and (rc != 0 or len(users_of(docs)) != 1 or n != len(groups)):
            errors.append(f"admission '{label}': must pass with {len(groups)} GroupMemberships: rc={rc} n={n} {err.strip()[:300]}")
        elif not ok and (rc == 0 or msg not in err):
            errors.append(f"admission '{label}': must fail with {msg!r}: rc={rc} {err.strip()[:300]}")
        else:
            print(f"admission '{label}':", "passes" if ok else "fails -> " + msg[:110])
    admit("[devs], default admitted", ["devs"], [], True)
    admit("[tenants], default admitted", ["tenants"], [],
          False, "users, entry number 1: groups contains no group admitted to sign in to the realm (oidcConfig.allowedGroups, or every name in groups[] when that is empty). Add one of them, or set groups: [] if its membership is managed elsewhere")
    admit("[tenants], allowedGroups [tenants]", ["tenants"], ["--set-json", 'oidcConfig.allowedGroups=["tenants"]'], True)
    admit("[tenants, devs]", ["tenants", "devs"], [], True)
    admit("[tenants], oidcConfig off", ["tenants"], ["--set", "oidcConfig.enabled=false"], True)
    rc, docs, err = render(cur, [{"username": "ada", "email": "ada@example.com", "groups": []}], base=BASE0)
    if rc or gms(docs):
        errors.append(f"admission: groups: [] is exempt from the admission check: rc={rc} {err[:200]}")

    # regression vs 0.12.0 (46cdcae, the release before the requirement): byte-identical renders for values that set groups, and
    # for users without the key where sign-in is not restricted
    base_sha = "46cdcae"
    old = work / "old-src"
    old.mkdir()
    for part in ("Chart.yaml", "values.yaml", "values.schema.json"):
        (old / part).write_text(subprocess.run(["git", "show", f"{base_sha}:{CHART}/{part}"], capture_output=True, text=True, check=True).stdout)
    for sub in ("templates", "files"):
        (old / sub).mkdir()
        for f in subprocess.run(["git", "ls-tree", "--name-only", base_sha, f"{CHART}/{sub}/"], capture_output=True, text=True, check=True).stdout.split():
            (old / sub / Path(f).name).write_text(subprocess.run(["git", "show", f"{base_sha}:{f}"], capture_output=True, text=True, check=True).stdout)
    oldc = stamp(old, "old")
    dump = lambda ds: yaml.safe_dump(ds, sort_keys=True)
    # the regression is about the users' objects: the realm itself gets new defaults over the releases (e.g. recorded event types)
    not_realm = lambda ds: [d for d in ds if d["kind"] != "KeycloakRealm"]
    ada = {"username": "ada", "name": "persona-a", "firstName": "A", "lastName": "P", "email": "ada@example.com", "emailVerified": True}
    bob = {"username": "bob", "enabled": False}
    cases = [("groups set", [dict(ada, groups=["tenants", "devs"]), dict(bob, groups=[])], []),
             ("no key, oidcConfig off", [ada, bob], ["--set", "oidcConfig.enabled=false"])]
    for label, users, extra in cases:
        rc_o, old_docs, err_o = render(oldc, users, extra)
        rc_n, new_docs, err_n = render(cur, users, [*extra, "--set-json", "identityLifecycle.extraDefaultClientScopes=[]"])  # the regression is about everything else
        if rc_o or rc_n:
            errors.append(f"regression ({label}): render failed: old rc={rc_o} {err_o[:200]}; new rc={rc_n} {err_n[:200]}")
        elif (dump(not_realm(old_docs)) != dump(not_realm([d for d in new_docs if d["kind"] != UGM_KIND]))
              or len(new_docs) - len(old_docs) != (1 if any(d["kind"] == "KeycloakUserConfiguration" for d in old_docs) else 0)):
            # the one intended difference since 0.12.0 is the added KeycloakUserGroupMembershipConfiguration (identityLifecycle on)
            errors.append(f"regression ({label}): the render differs from 0.12.0 by more than the added {UGM_KIND}")
        else:
            print(f"regression ({label}): render identical to 0.12.0 apart from the realm and the added {UGM_KIND} ({len(new_docs)} objects)")
    # a user's KeycloakUser does not change when it gains groups
    _, no_g, _ = render(cur, [dict(ada, groups=[]), dict(bob, groups=[])])
    rc, g_docs, err = render(cur, [dict(ada, groups=["tenants"]), dict(bob, groups=[])])
    if rc or dump(users_of(g_docs)) != dump(users_of(no_g)):
        errors.append(f"adding groups changed the KeycloakUser objects: rc={rc} {err[:200]}")
finally:
    shutil.rmtree(work, ignore_errors=True)

if errors:
    for e in errors:
        print(f"::error::{e}")
    sys.exit(1)
print("users[].groups: OK")
