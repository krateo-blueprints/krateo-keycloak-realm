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
  regression the KeycloakUser objects of a users[] list without groups are byte-identical to the 0.11.0 render
             (git show 95c543c: the last release before users[].groups), and a user with groups renders the same
             KeycloakUser as without.
Usage: hack/check-user-groups.py   (from the repo root; needs helm, git and pyyaml)
"""
import json, re, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml, jsonschema

CHART = Path("helm/krateo-keycloak-realm")
GM_API = "identity.krateo.io/v1alpha1/GroupMembership"
BASE = ["--set", "parentClient.redirectUris[0]=https://x/auth", "--set", "oidcConfig.keycloakUrl=https://kc.example.com",
        "--set", "identityLifecycle.enabled=true", "--set", "identityLifecycle.baseURL=http://keycloak.example.svc:8080"]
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
        args += ["--api-versions", GM_API]
    p = subprocess.run(args, capture_output=True, text=True)
    return p.returncode, [d for d in yaml.safe_load_all(p.stdout) if d], p.stderr


def gms(docs):
    return [d for d in docs if d["kind"] == "GroupMembership"]


def users_of(docs):
    return [d for d in docs if d["kind"] == "KeycloakUser"]


try:
    cur = stamp(CHART, "cur")
    U = lambda *g, name="ada": {"username": name, "email": name + "@example.com", **({"groups": list(g)} if g else {})}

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
    nobase = ["--set", "parentClient.redirectUris[0]=https://x/auth", "--set", "identityLifecycle.baseURL=http://x:8080"]
    neg = [
        ("identityLifecycle.enabled false", [U("tenants")], [], True, nobase, "identityLifecycle.enabled"),
        ("empty baseURL", [U("tenants")], ["--set", "identityLifecycle.baseURL="], True, BASE, "identityLifecycle.baseURL"),
        ("undeclared group", [U("tenants", "nope")], [], True, BASE, '"nope" is not declared in groups[]'),
        ("kind not served", [U("tenants")], [], False, BASE, "--api-versions " + GM_API),
        ("duplicate group", [U("tenants", "tenants")], [], True, BASE, '"tenants" is listed twice'),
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
        rc, docs, err = render(cur, users, ["--set-json", "groups=" + json.dumps(groups), "--set", "realm.name=" + realm])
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
        _, docs2, _ = render(cur, users, ["--set-json", "groups=" + json.dumps(groups), "--set", "realm.name=" + realm])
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

    # regression vs 0.11.0
    base_sha = "95c543c"
    old = work / "old-src"
    old.mkdir()
    for part in ("Chart.yaml", "values.yaml", "values.schema.json"):
        (old / part).write_text(subprocess.run(["git", "show", f"{base_sha}:{CHART}/{part}"], capture_output=True, text=True, check=True).stdout)
    for sub in ("templates", "files"):
        (old / sub).mkdir()
        for f in subprocess.run(["git", "ls-tree", "--name-only", base_sha, f"{CHART}/{sub}/"], capture_output=True, text=True, check=True).stdout.split():
            (old / sub / Path(f).name).write_text(subprocess.run(["git", "show", f"{base_sha}:{f}"], capture_output=True, text=True, check=True).stdout)
    oldc = stamp(old, "old")
    plain = [{"username": "ada", "name": "persona-a", "firstName": "A", "lastName": "P", "email": "ada@example.com", "emailVerified": True},
             {"username": "bob", "enabled": False}]
    obase = ["--set", "parentClient.redirectUris[0]=https://x/auth", "--set", "oidcConfig.keycloakUrl=https://kc.example.com"]
    po = subprocess.run(["helm", "template", "r", str(oldc), *obase, "--set-json", "users=" + json.dumps(plain)], capture_output=True, text=True)
    rc, new, err = render(cur, plain, base=obase)
    if po.returncode or rc:
        errors.append(f"regression render failed: old rc={po.returncode} {po.stderr[:200]}; new rc={rc} {err[:200]}")
    else:
        old_users = [d for d in yaml.safe_load_all(po.stdout) if d and d["kind"] == "KeycloakUser"]
        dump = lambda ds: yaml.safe_dump(ds, sort_keys=True)
        if len(old_users) != 2 or dump(old_users) != dump(users_of(new)):
            errors.append("regression: KeycloakUsers for users without groups differ from the 0.11.0 render")
        # and the whole render: only the new kind may differ (none here)
        if dump([d for d in yaml.safe_load_all(po.stdout) if d]) != dump(new):
            errors.append("regression: a render without groups differs from 0.11.0 (the chart version label aside)")
        else:
            print("regression: render without groups is identical to 0.11.0")
    # a user's KeycloakUser does not change when it gains groups
    withg = [dict(plain[0], groups=["tenants"]), plain[1]]
    rc, g_docs, err = render(cur, withg)
    if rc or dump(users_of(g_docs)) != dump(users_of(new)):
        errors.append(f"adding groups changed the KeycloakUser objects: rc={rc} {err[:200]}")
finally:
    shutil.rmtree(work, ignore_errors=True)

if errors:
    for e in errors:
        print(f"::error::{e}")
    sys.exit(1)
print("users[].groups: OK")
