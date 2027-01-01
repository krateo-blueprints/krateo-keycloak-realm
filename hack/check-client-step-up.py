#!/usr/bin/env python3
"""CI gate for clients[].stepUp: a confidential client can ask for a minimum sign-in level.

  default   without stepUp the render has the same objects as the merge base's (defaults, clients[] with the ladder, the ladder with realmFlow).
  render    stepUp {acr} adds to the client's own spec exactly the attribute minimum.acr.value; every client, with or without it, has the two attributes that switch the device and
            CIBA sign-ins off, and renders one KeycloakClientFlowBinding of the ladder's flow for it (with the same waitFor as the portal's under
            stepUpLadder.realmFlow); a client without stepUp has neither; other clients are unchanged.
  refusals  stepUp without stepUpLadder.enabled, an acr that is not in the map, an acr that is not level 2, an empty stepUp, two clientIds that give the same binding name, an undeclared key
            (a maximum age is not part of it); each fires with its sentence; the valid input passes (positive control).
  off       stepUp {acr: ""} renders minimum.acr.value empty and no binding, with or without the ladder (the first step of taking it off).
  schema    stepUp is closed, acr is required and has a maxLength; values.yaml equals files/values.defaults.yaml.
Usage: hack/check-client-step-up.py   (from the repo root; needs helm, git and pyyaml)
"""
from _norm import objects, strip_new_events as _sn
import copy, json, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

CHART = Path("helm/krateo-keycloak-realm")
KFB = "keycloak.ogen.krateo.io/v1alpha1/KeycloakClientFlowBindingConfiguration"
LOA = '{"silver":1,"gold":2,"bronze":0}'
BASE = ["--set", "parentClient.redirectUris[0]=https://cmp.example.com/auth?kind=oidc"]
RFB = "keycloak.ogen.krateo.io/v1alpha1/KeycloakRealmFlowBindingConfiguration"
APIS = ["--api-versions", KFB, "--api-versions", RFB, "--api-versions", "keycloak.ogen.krateo.io/v1alpha1/KeycloakIdentityProviderConfiguration"]
LADDER = {"stepUpLadder": {"enabled": True}, "realm": {"attributes": {"acr.loa.map": LOA}}}
PLAIN = {"clientId": "console-a", "redirectUris": ["https://a.example.com/cb"]}
MARKED = {"clientId": "console-b", "redirectUris": ["https://b.example.com/cb"], "stepUp": {"acr": "gold"}}
errors = []
work = Path(tempfile.mkdtemp(prefix="clstep-"))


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


def helm(chart, values=None, apis=()):
    args = ["helm", "template", "r", str(chart), "-n", "krateo-system", *BASE, *APIS, *apis]
    if values is not None:
        vf = work / "values.yaml"
        vf.write_text(yaml.safe_dump(values))
        args += ["-f", str(vf)]
    return subprocess.run(args, capture_output=True, text=True)


def docs(values, apis=()):
    p = helm(cur, values, apis)
    if p.returncode:
        sys.exit(f"::error::render failed: {p.stderr.strip()[:600]}")
    return [d for d in yaml.safe_load_all(p.stdout) if d]


def refused(label, values, *needles):
    p = helm(cur, values)
    if p.returncode == 0:
        errors.append(f"{label}: rendered, expected a refusal")
    elif not all(n in p.stderr for n in needles):
        errors.append(f"{label}: refused without {needles}: {p.stderr.strip()[:300]}")
    else:
        print(f"refused: {label}")


def ok(cond, msg):
    if not cond:
        errors.append(msg)


def of(ds, kind):
    return [d for d in ds if d["kind"] == kind]


def cl(ds, cid):
    return [d for d in of(ds, "KeycloakClient") if d["spec"]["clientId"] == cid][0]


try:
    cur = stamp(CHART, "cur")

    mb = subprocess.run(["git", "merge-base", "origin/main", "HEAD"], capture_output=True, text=True)
    if mb.returncode:
        errors.append("default: no merge base with origin/main here (the lint job checks out the whole history): cannot prove the render is unchanged")
    else:
        subprocess.run(f"git archive {mb.stdout.strip()} {CHART} | tar -x -C {work}", shell=True, check=True)
        old_src = work / "old-src"
        shutil.move(str(work / CHART), str(old_src))
        old = stamp(old_src, "old")
        for label, vals in {"defaults": {}, "clients with the ladder": merge(LADDER, {"clients": [PLAIN]}),
                            "clients with the ladder and realmFlow": merge(LADDER, {"stepUpLadder": {"realmFlow": True}, "clients": [PLAIN]})}.items():
            vf = work / "v.yaml"
            vf.write_text(yaml.safe_dump(vals))
            a = subprocess.run(["helm", "template", "r", str(old), "-n", "krateo-system", *BASE, *APIS, "-f", str(vf)], capture_output=True, text=True)
            b = helm(cur, vals)
            if a.returncode or b.returncode:
                errors.append(f"default ({label}): render failed: base {a.stderr[:200]}; current {b.stderr[:200]}")
                continue
            if "realmFlow" in label:
                # with the realm's flow on, the ladder's own flows are the subject of check-realm-flow and check-second-factor; what this check proves here is that the clients are rendered as before
                same = lambda t: objects(_sn(t), only="KeycloakClient")
                ok(same(a.stdout) == same(b.stdout), f"default ({label}): the clients render differently from the merge base")
                # control: one changed line in a client document must turn this comparison red
                docs_b = b.stdout.split("\n---\n"); k = next((i for i, x in enumerate(docs_b) if "\nkind: KeycloakClient\n" in x), None)
                if k is None: errors.append(f"default ({label}): control: no client document to change")
                else:
                    docs_b[k] += "\ncontrol: true"
                    ok(same(a.stdout) != same("\n---\n".join(docs_b)), f"default ({label}): control: a changed client document did not turn the comparison red")
            else:
                ok(objects(_sn(a.stdout)) == objects(_sn(b.stdout)), f"default ({label}): the render differs from the merge base")
            print(f"default ({label}): {'the same objects as' if objects(_sn(a.stdout)) == objects(_sn(b.stdout)) else 'DIFFERENT from'} the merge base")

    # render
    ds = docs(merge(LADDER, {"clients": [PLAIN, MARKED]}))
    a, b = cl(ds, "console-a"), cl(ds, "console-b")
    sa, sb = copy.deepcopy(a["spec"]), copy.deepcopy(b["spec"])
    for k in ("clientId", "name", "redirectUris", "clientSecretRef"):
        sa.pop(k, None)
        sb.pop(k, None)
    added = {k: v for k, v in sb["attributes"].items() if k not in sa["attributes"]}
    ok(added == {"minimum.acr.value": "gold"}, f"render: attributes added by stepUp: {added}")
    for s in (sa, sb):
        s["attributes"] = {k: v for k, v in s["attributes"].items() if not k.startswith(("minimum.acr", "oauth2.device", "oidc.ciba"))}
    ok(sa == sb, "render: stepUp changes something else of the client")
    ok(not [k for k in a["spec"]["attributes"] if k.startswith("minimum.acr")], "render: a client without stepUp carries a level attribute")
    # the device grant and CIBA are off on every client the chart makes, of every kind, with everything that makes a client switched on
    # identity-lifecycle's client needs the membership kind, the three service account clients the default client scope kind (the other renders here keep
    # proving that they need neither)
    more = [x for k in ("KeycloakUserGroupMembershipConfiguration", "KeycloakClientDefaultClientScopeConfiguration") for x in ("--api-versions", "keycloak.ogen.krateo.io/v1alpha1/" + k)]
    every = docs(merge(LADDER, {"identityLifecycle": {"enabled": True, "baseURL": "http://keycloak.example.com:8080"}, "clients": [PLAIN, MARKED], "mcp": {"audience": "https://cmp.example.com/mcp"}, "ideClient": {"enabled": True}, "hermesClient": {"enabled": True},
                                "publicClients": [{"clientId": "cli-a", "redirectUris": ["http://127.0.0.1/callback"]}], "groupsClient": {"enabled": True}, "eventsReaderClient": {"enabled": True}}), more)
    kcs = of(every, "KeycloakClient")
    for c in kcs:
        at = c["spec"].get("attributes") or {}
        ok(at.get("oauth2.device.authorization.grant.enabled") == "false" and at.get("oidc.ciba.grant.enabled") == "false", f"render: client {c['spec']['clientId']}: device grant and CIBA not off: {at}")
    ok(len(kcs) >= 10, f"render: only {len(kcs)} clients in the render with every client switched on")
    for k, want in (("publicClient", False), ("directAccessGrantsEnabled", False), ("implicitFlowEnabled", False), ("serviceAccountsEnabled", False)):
        ok(b["spec"][k] is want, f"render: the marked client has {k} {b['spec'][k]}")
    binds = [d for d in of(ds, "KeycloakClientFlowBinding") if d["spec"]["clientId"].startswith("console-")]
    ok([d["spec"]["clientId"] for d in binds] == ["console-b"], f"render: bindings {[d['spec']['clientId'] for d in binds]}")
    portal = [d for d in of(ds, "KeycloakClientFlowBinding") if d["spec"]["clientId"] not in ("console-b",)][0]
    ok(binds[0]["spec"]["flowAlias"] == portal["spec"]["flowAlias"] and binds[0]["spec"]["type"] == "browser", "render: the binding is not the ladder's browser flow")
    ok(len(binds[0]["metadata"]["name"]) <= 63, "render: binding name too long")
    # with realmFlow: the same waitFor as the portal's
    ds = docs(merge(LADDER, {"stepUpLadder": {"realmFlow": True}, "clients": [MARKED]}))
    binds = {d["spec"]["clientId"]: d for d in of(ds, "KeycloakClientFlowBinding")}
    pb = [d for k, d in binds.items() if k != "console-b"][0]
    ok(binds["console-b"]["spec"].get("waitFor") and binds["console-b"]["spec"]["waitFor"] == pb["spec"].get("waitFor"), "render: with realmFlow the binding waits for what the portal's waits for")
    # a second marked client: two bindings, distinct names
    two = docs(merge(LADDER, {"clients": [MARKED, dict(MARKED, clientId="console-c")]}))
    names = [d["metadata"]["name"] for d in of(two, "KeycloakClientFlowBinding")]
    ok(len(names) == len(set(names)) == 3, f"render: two marked clients give {names}")

    # refusals
    good = merge(LADDER, {"clients": [MARKED]})
    ok(helm(cur, good).returncode == 0, "refusals: the valid input does not render")
    refused("stepUp without the ladder", {"realm": {"attributes": {"acr.loa.map": LOA}}, "clients": [MARKED]}, "clients, entry number 1: stepUp needs stepUpLadder.enabled")
    prov = [{"alias": "up", "providerId": "oidc", "firstBrokerLoginFlowAlias": "first broker login"}]
    refused("stepUp with an outside provider and no realmFlow", merge(good, {"identityProviders": prov}), "stepUp together with identityProviders needs stepUpLadder.realmFlow")
    ok(helm(cur, merge(good, {"identityProviders": prov, "stepUpLadder": {"realmFlow": True}})).returncode == 0, "refusals: stepUp with an outside provider and realmFlow does not render")
    long_a = {"clientId": "console-with-a-very-long-identifier-a", "redirectUris": ["https://la.example.com/cb"], "stepUp": {"acr": "gold"}}
    long_b = {"clientId": "console-with-a-very-long-identifier-b", "redirectUris": ["https://lb.example.com/cb"], "stepUp": {"acr": "gold"}}
    refused("two clientIds that give the same binding name", merge(LADDER, {"clients": [long_a, long_b]}), "would get the same object name")
    # the way back: an empty acr renders the attribute with the empty value, no binding, and needs no ladder
    off = {"clientId": "console-b", "redirectUris": ["https://b.example.com/cb"], "stepUp": {"acr": ""}}
    for label, vals in (("with the ladder", merge(LADDER, {"clients": [off]})), ("without the ladder", {"clients": [off]})):
        p = helm(cur, vals)
        ok(p.returncode == 0, f"off: stepUp acr \"\" ({label}) did not render: {p.stderr[:200]}")
        if p.returncode == 0:
            ds = [d for d in yaml.safe_load_all(p.stdout) if d]
            kc = [d for d in ds if d["kind"] == "KeycloakClient" and d["spec"]["clientId"] == "console-b"]
            ok(kc and kc[0]["spec"]["attributes"].get("minimum.acr.value") == "", f"off: the attribute is not rendered empty ({label})")
            ok(not [d for d in ds if d["kind"] == "KeycloakClientFlowBinding" and d["spec"]["clientId"] == "console-b"], f"off: a binding is rendered for an empty acr ({label})")
    refused("an acr that is not in the map", merge(LADDER, {"clients": [dict(MARKED, stepUp={"acr": "platinum"})]}), "clients, entry number 1: stepUp.acr is not a key")
    refused("an acr of level 1", merge(LADDER, {"clients": [dict(MARKED, stepUp={"acr": "silver"})]}), "clients, entry number 1: stepUp.acr must map to level 2")
    refused("an acr of level 0", merge(LADDER, {"clients": [dict(MARKED, stepUp={"acr": "bronze"})]}), "must map to level 2")
    refused("an empty stepUp", merge(LADDER, {"clients": [dict(MARKED, stepUp={})]}), "acr")
    refused("a maximum age is not part of it", merge(LADDER, {"clients": [dict(MARKED, stepUp={"acr": "gold", "maxAge": "5m"})]}), "maxAge")
    refused("an acr over 255 characters", merge(LADDER, {"clients": [dict(MARKED, stepUp={"acr": "g" * 256})]}), "maxLength")

    # schema
    sch = json.loads((CHART / "values.schema.json").read_text())
    su = sch["properties"]["clients"]["items"]["properties"]["stepUp"]
    ok(su.get("additionalProperties") is False and su.get("required") == ["acr"] and su["properties"]["acr"].get("maxLength"), "schema: stepUp is not closed, or acr is not required with a maxLength")
    ok(yaml.safe_load((CHART / "values.yaml").read_text()) == yaml.safe_load((CHART / "files/values.defaults.yaml").read_text()), "schema: values.yaml differs from files/values.defaults.yaml")
finally:
    shutil.rmtree(work, ignore_errors=True)

if errors:
    for e in errors:
        print("::error::" + e)
    sys.exit(1)
print("clients[].stepUp: OK")
