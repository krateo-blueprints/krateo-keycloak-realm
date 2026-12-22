#!/usr/bin/env python3
"""CI gate: secondFactor renders the same block into every way in, binds the realm flows through KeycloakRealmFlowBinding, or renders nothing.

WHAT.
  - off (the default): none of the second factor's objects, no group attribute, no postBrokerLoginFlowAlias, no OIDCConfig spec.secondFactor;
    and the render with stepUpLadder on is the ladder's own (hack/check-stepup-ladder.py);
  - on: (1) the group attribute on exactly the named groups; (2) the realm browser flow and the portal flow are ladders (level 1 = password
    with reference pwd, the block, level 2 LAST = code or key with loa-max-age 0); the block is a CONDITIONAL sub-flow whose FIRST child is the
    group condition (a REQUIRED block with only conditional children locks every ordinary person out); (3) every reference carries the
    realm's longest session as max age (default 36000), not the level-2 loa-max-age; (4) two bindings (browser, directGrant) and no other
    binding kind; (5) per identity provider a post broker login flow starting with allow-access-authenticator REQUIRED, and the
    provider's postBrokerLoginFlowAlias names it; an upstream adds the silent upstream_mfa step and one anchored escaped regex;
    (6) the user-profile attribute of an upstream is admin-only; (7) every OIDCConfig carries spec.secondFactor;
  - refused, naming the key: a group not declared, a group that already declares the attribute, no stepUpLadder, no userProfile, no
    acr.loa.map, an upstream that is not an OIDC provider, an upstream without values, a cluster that does not serve the binding kind.

SELF-TEST. A mutant that makes the block REQUIRED must be detected, so a gate that reads nothing cannot pass.
"""
import copy, json, re, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

CHART = Path("helm/krateo-keycloak-realm")
G = "keycloak.ogen.krateo.io/v1alpha1/"
APIS = [G + k + "Configuration" for k in ("KeycloakClientFlowBinding", "KeycloakRealmFlowBinding", "KeycloakIdentityProvider", "KeycloakIdentityProviderMapper")] \
    + ["oidc.authn.krateo.io/v1alpha1/OIDCConfig"]
BASE = ["--set", "parentClient.redirectUris[0]=https://cmp.example.com/auth?kind=oidc", "--set", "oidcConfig.keycloakUrl=https://keycloak.example.com"]
ON = {
    "realm": {"attributes": {"acr.loa.map": '{"silver":1,"gold":2}'}},
    "stepUpLadder": {"enabled": True},
    "userProfile": {"enabled": True},
    "groups": [{"name": "alpha"}, {"name": "beta"}],
    "identityProviders": [{"alias": "up", "providerId": "oidc"}, {"alias": "plain", "providerId": "oidc"}, {"alias": "saml", "providerId": "saml"}],
    "secondFactor": {"enabled": True, "groups": ["alpha"], "upstreams": [{"alias": "up", "acceptedValues": ["otp", "m.fa"]}]},
}


def merge(a, b):
    a = copy.deepcopy(a)
    for k, v in b.items():
        a[k] = merge(a[k], v) if isinstance(v, dict) and isinstance(a.get(k), dict) else v
    return a


def render(values, apis=APIS, chart=CHART):
    work = Path(tempfile.mkdtemp(prefix="sf-"))
    try:
        dst = work / "c"
        shutil.copytree(chart, dst)
        cy = dst / "Chart.yaml"
        cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
        vf = work / "values.yaml"
        vf.write_text(yaml.safe_dump(values))
        args = ["helm", "template", "r", str(dst), "-n", "krateo-system", *BASE, "-f", str(vf)]
        for a in apis:
            args += ["--api-versions", a]
        return subprocess.run(args, capture_output=True, text=True)
    finally:
        shutil.rmtree(work, ignore_errors=True)


def docs(values, **kw):
    p = render(values, **kw)
    if p.returncode != 0:
        sys.exit(f"::error::render failed: {p.stderr.strip()[:600]}")
    return [d for d in yaml.safe_load_all(p.stdout) if d]


errors = []


def refused(label, values, *needles, **kw):
    p = render(values, **kw)
    if p.returncode == 0:
        errors.append(f"{label}: rendered, expected a refusal")
    elif not all(n in p.stderr for n in needles):
        errors.append(f"{label}: refused without {needles}: {p.stderr.strip()[:300]}")


def kids(ds):
    out = {}
    for d in ds:
        if d["kind"] == "KeycloakAuthenticationExecution":
            s = d["spec"]
            out.setdefault((s["realm"], s["flowAlias"]), []).append(s)
    return {k: sorted(v, key=lambda x: x["priority"]) for k, v in out.items()}


def check(ds):
    byk = {}
    for d in ds:
        byk.setdefault(d["kind"], []).append(d)
    k = kids(ds)
    F = "krateo-second-factor"
    # (1) group attribute
    for g in byk["KeycloakGroup"]:
        has = (g["spec"].get("attributes") or {}).get("second-factor") == ["required"]
        if has != (g["spec"]["name"] == "alpha"):
            errors.append(f"group {g['spec']['name']}: attribute second-factor={'present' if has else 'absent'}")
    # (2) ladders
    for alias, ordinary in ((F, True), ("krateo-portal-stepup", False)):
        loa1 = k[("krateo", f"{alias}-loa1")]
        names = [s.get("provider") or "sub:" + s["alias"] for s in loa1]
        want = ["conditional-level-of-authentication", "auth-username-password-form", f"sub:{alias}-loa1-block"] + ([f"sub:{alias}-loa1-code"] if ordinary else [])
        if names != want:
            errors.append(f"{alias}-loa1: {names}, expected {want}")
        loa2 = k[("krateo", f"{alias}-loa2")]
        if loa2[0].get("config", {}).get("loa-max-age") != "0" or loa2[0]["config"]["loa-condition-level"] != "2":
            errors.append(f"{alias}-loa2: first child is not the level 2 condition with loa-max-age 0")
        blk = [s for s in loa1 if s.get("alias") == f"{alias}-loa1-block"][0]
        if blk["requirement"] != "CONDITIONAL":
            errors.append(f"{alias}: the block is {blk['requirement']}, it must be CONDITIONAL")
        first = k[("krateo", f"{alias}-loa1-block")][0]
        if first["provider"] != "conditional-user-attribute" or first["config"].get("attribute_expected_value") != "required" or first["config"].get("include_group_attributes") != "true" or "not" in first["config"]:
            errors.append(f"{alias}: the block's first child is not the group condition")
    # (3) reference max age
    for (r, f), ss in k.items():
        for s in ss:
            c = s.get("config") or {}
            if "default.reference.value" in c:
                if c["default.reference.maxAge"] != "36000":
                    errors.append(f"{f}: reference max age {c['default.reference.maxAge']}, expected the longest session (36000)")
                if c["default.reference.value"] not in ("pwd", "otp", "pop", "upstream_mfa"):
                    errors.append(f"{f}: reference value {c['default.reference.value']}")
    # (4) bindings
    b = {x["spec"]["type"]: x["spec"]["flowAlias"] for x in byk["KeycloakRealmFlowBinding"]}
    if b != {"browser": F, "directGrant": "krateo-second-factor-direct"}:
        errors.append(f"realm flow bindings: {b}")
    # (5) post broker flows
    idps = {d["spec"]["alias"]: d["spec"] for d in byk["KeycloakIdentityProvider"]}
    for a, s in idps.items():
        pf = s.get("postBrokerLoginFlowAlias")
        if not pf or not pf.startswith(F + "-pbl-"):
            errors.append(f"identity provider {a}: postBrokerLoginFlowAlias {pf!r}")
            continue
        top = k[("krateo", pf)]
        if top[0]["provider"] != "allow-access-authenticator" or top[0]["requirement"] != "REQUIRED":
            errors.append(f"{pf}: does not start with allow-access-authenticator REQUIRED")
        silent = [s2 for ss in k.values() for s2 in ss if s2["flowAlias"] == pf + "-confirmed-ref" or (s2.get("config") or {}).get("default.reference.value") == "upstream_mfa"]
        if (a == "up") != bool([s2 for s2 in silent if (s2.get("config") or {}).get("default.reference.value") == "upstream_mfa" and s2["flowAlias"].startswith(pf)]):
            errors.append(f"{a}: upstream_mfa step {'missing' if a == 'up' else 'present'}")
    rx = [s["config"]["attribute_expected_value"] for ss in k.values() for s in ss if (s.get("config") or {}).get("regex") == "true"]
    if not rx or set(rx) != {r"^(otp|m\.fa)$"}:
        errors.append(f"the accepted values are not one anchored, escaped expression: {rx}")
    # (6) profile attribute
    up = [a for a in byk["KeycloakUserProfile"][0]["spec"]["attributes"] if a["name"] == "idp-up-confirmed"]
    if len(up) != 1 or up[0]["permissions"] != {"view": ["admin"], "edit": ["admin"]}:
        errors.append("idp-up-confirmed is not an admin-only user-profile attribute")
    # (7) OIDCConfig
    for o in byk["OIDCConfig"]:
        sf = o["spec"].get("secondFactor")
        if not sf or sf["claim"] != "amr" or [(m["value"], m["method"]) for m in sf["methods"]] != [("pwd", "password"), ("otp", "otp"), ("pop", "security_key"), ("upstream_mfa", "external_second_factor")]:
            errors.append(f"OIDCConfig/{o['metadata']['name']}: spec.secondFactor is {sf}")
    return byk


def main():
    # off
    off = docs({})
    bad = [d["kind"] for d in off if d["kind"] in ("KeycloakRealmFlowBinding", "KeycloakAuthenticationFlow", "KeycloakAuthenticationExecution")]
    if bad or "second-factor" in yaml.safe_dump(off) or "secondFactor" in yaml.safe_dump(off) or "postBrokerLoginFlowAlias" in yaml.safe_dump(off):
        errors.append(f"the default renders second factor objects: {bad}")
    # the default render, and the ladder's, equal origin/main's (second factor off changes nothing)
    old = Path(tempfile.mkdtemp(prefix="sfo-"))
    subprocess.run(f"git archive origin/main helm | tar -x -C {old}", shell=True, check=True)
    for label, vals in (("defaults", {}), ("ladder", {"realm": ON["realm"], "stepUpLadder": {"enabled": True}})):
        a, b = render(vals, chart=old / CHART), render(vals)
        if a.returncode or b.returncode or a.stdout != b.stdout:
            errors.append(f"{label}: the render with secondFactor off differs from origin/main's")
    ds = docs(ON)
    byk = check(ds)
    if len(byk["OIDCConfig"]) < 1:
        errors.append("no OIDCConfig rendered")
    # with a public client's own OIDCConfig the block is there too
    pc = docs(merge(ON, {"publicClients": [{"clientId": "cli", "redirectUris": ["http://127.0.0.1/cb"], "oidcConfig": {"enabled": True, "name": "cli", "redirectURI": "http://127.0.0.1/cb"}}]}))
    if len([d for d in pc if d["kind"] == "OIDCConfig"]) != 2:
        errors.append("expected the portal's and the public client's OIDCConfig")
    else:
        check(pc)
    # reference max age follows the longest session
    ds2 = docs(merge(ON, {"realm": {"sessions": {"ssoSessionMaxLifespan": 7200}}}))
    ages = {(s.get("config") or {}).get("default.reference.maxAge") for ss in kids(ds2).values() for s in ss} - {None}
    if ages != {"7200"}:
        errors.append(f"reference max age with ssoSessionMaxLifespan 7200: {ages}")
    ds3 = docs(merge(ON, {"realm": {"sessions": {"ssoSessionMaxLifespan": 7200}, "rememberMe": True, "rememberMeSessions": {"maxLifespan": 90000}}}))
    ages = {(s.get("config") or {}).get("default.reference.maxAge") for ss in kids(ds3).values() for s in ss} - {None}
    if ages != {"90000"}:
        errors.append(f"reference max age with remember-me 90000: {ages}")
    # refusals
    refused("group not declared", merge(ON, {"secondFactor": {"groups": ["nope"]}}), "secondFactor.groups", "nope")
    refused("no groups", merge(ON, {"secondFactor": {"groups": []}}), "secondFactor.groups")
    refused("attribute already on the group", merge(ON, {"groups": [{"name": "alpha", "attributes": {"second-factor": ["x"]}}]}), "groups[alpha].attributes")
    refused("no ladder", merge(ON, {"stepUpLadder": {"enabled": False}}), "stepUpLadder.enabled")
    refused("no user profile", merge(ON, {"userProfile": {"enabled": False}}), "userProfile.enabled")
    refused("no loa map", {**ON, "realm": {"sessions": {"ssoSessionMaxLifespan": 36000}}}, "acr.loa.map")
    refused("saml upstream", merge(ON, {"secondFactor": {"upstreams": [{"alias": "saml", "acceptedValues": ["x"]}]}}), "saml", "OIDC")
    refused("unknown upstream", merge(ON, {"secondFactor": {"upstreams": [{"alias": "zzz", "acceptedValues": ["x"]}]}}), "zzz")
    refused("no kind", ON, "KeycloakRealmFlowBinding", apis=[a for a in APIS if "RealmFlowBinding" not in a])
    # self-test: a mutant with a REQUIRED block must be caught
    n = len(errors)
    mut = Path(tempfile.mkdtemp(prefix="sfm-")) / "c"
    shutil.copytree(CHART, mut)
    h = mut / "templates/_helpers.tpl"
    t = h.read_text()
    assert '"sub" $b "req" "CONDITIONAL"' in t
    h.write_text(t.replace('"sub" $b "req" "CONDITIONAL"', '"sub" $b "req" "REQUIRED"'))
    pm = render(ON, chart=mut)
    if pm.returncode != 0:
        sys.exit(f"::error::self-test render failed: {pm.stderr[:300]}")
    before = list(errors)
    check([d for d in yaml.safe_load_all(pm.stdout) if d])
    caught = len(errors) > len(before)
    del errors[len(before):]
    if not caught:
        errors.append("self-test: a REQUIRED block was not detected")
    if errors:
        for e in errors:
            print(f"::error::{e}")
        sys.exit(1)
    print("second factor: off renders nothing; on renders the block into every way in")


main()
