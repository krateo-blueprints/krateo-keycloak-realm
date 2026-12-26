#!/usr/bin/env python3
"""CI gate: secondFactor is three switches rolled one after the other, built into the ONE realm flow of stepUpLadder.realmFlow.

WHAT.
  - all three off (the default of secondFactor): none of the second factor's objects, no reference value, no group attribute, no postBrokerLoginFlowAlias,
    no OIDCConfig spec.secondFactor;
  - switch 1 (amr): the same objects as with all off (same kinds and names); every step that proves a factor carries a reference value whose max age is the
    realm's longest session (default 36000, not the level-2 loa-max-age); the OIDCConfig has no secondFactor yet;
  - switch 2 (oidcConfig): the same objects again; every OIDCConfig carries spec.secondFactor (pwd, otp, and pop only with realmFlowSecurityKeys);
  - switch 3 (enabled): the block in the realm's flow and the portal's flow (a CONDITIONAL sub-flow whose FIRST child is the group condition: a REQUIRED
    block with only conditional children raises an authentication flow exception), ONE browser binding for the realm (never two on one field), the direct grant
    binding (its own field), waitFor on every binding equal to the rendered tree, per identity provider a post broker login flow starting with
    allow-access-authenticator REQUIRED, an upstream adds the silent upstream_mfa step and one anchored escaped regex, the group attribute on exactly the
    named groups, the user-profile attribute of an upstream admin-only;
  - refused, naming the key: a switch without the one before it, no realmFlow, no resetCredentials values, a group not declared, a group that already
    declares the attribute, no userProfile, an upstream that is not an OIDC provider, an upstream without values (both only when UPSTREAMS is True), upstreams together with enabled (the render refuses it in this version), a cluster that lacks the binding kind.

SELF-TEST. Mutants (a REQUIRED block, a second browser binding, a wrong waitFor on the direct grant binding) must each be detected.
"""
import copy, json, re, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

CHART = Path("helm/krateo-keycloak-realm")
G = "keycloak.ogen.krateo.io/v1alpha1/"
APIS = [G + k + "Configuration" for k in ("KeycloakClientFlowBinding", "KeycloakRealmFlowBinding", "KeycloakIdentityProvider", "KeycloakIdentityProviderMapper")] \
    + ["oidc.authn.krateo.io/v1alpha1/OIDCConfig"]
BASE = ["--set", "parentClient.redirectUris[0]=https://cmp.example.com/auth?kind=oidc", "--set", "oidcConfig.keycloakUrl=https://keycloak.example.com"]
# secondFactor.upstreams is not available together with secondFactor.enabled in this version (kr.checkSecondFactorUpstreams refuses it). While that
# holds, ON leaves upstreams empty and the expectations about an upstream (its silent step, its regular expression, its user-profile attribute, the
# upstream_mfa method) are skipped; set UPSTREAMS = True when the refusal is lifted and they all apply again.
UPSTREAMS = False
UP_LIST = [{"alias": "up", "acceptedValues": ["otp", "m.fa"]}]
ON = {
    "realm": {"attributes": {"acr.loa.map": '{"silver":1,"gold":2}'}},
    "stepUpLadder": {"enabled": True, "realmFlow": True, "realmFlowSecurityKeys": True},
    "userProfile": {"enabled": True},
    "resetCredentials": {"disableOtpReset": True, "forceLogin": True},
    "groups": [{"name": "alpha"}, {"name": "beta"}],
    "identityProviders": [{"alias": "up", "providerId": "oidc", "firstBrokerLoginFlowAlias": "first broker login"}, {"alias": "plain", "providerId": "oidc", "firstBrokerLoginFlowAlias": "first broker login"}, {"alias": "saml", "providerId": "saml", "firstBrokerLoginFlowAlias": "first broker login"}],
    "secondFactor": {"amr": {"enabled": True}, "oidcConfig": {"enabled": True}, "enabled": True, "groups": ["alpha"], "upstreams": UP_LIST if UPSTREAMS else []},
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
    return {k: sorted(v, key=lambda x: x.get("priority", 0)) for k, v in out.items()}


def tree(ds, top):
    """Number of executions and of configured executions under the flow alias `top` (sub-flows followed), as a binding's waitFor counts them."""
    k = kids(ds)
    n = m = 0
    todo = [top]
    while todo:
        for st in k.get(("krateo", todo.pop()), []):
            if st["requirement"] != "DISABLED":
                n += 1
                m += 1 if st.get("config") else 0
            if st.get("subFlow"):
                todo.append(st["alias"])
    return {"executions": n, "configured": m}


def check(ds):
    byk = {}
    for d in ds:
        byk.setdefault(d["kind"], []).append(d)
    k = kids(ds)
    F = "krateo-realm-levels"
    P = "krateo-portal-stepup-levels"
    # (1) group attribute
    for g in byk["KeycloakGroup"]:
        has = (g["spec"].get("attributes") or {}).get("second-factor") == ["required"]
        if has != (g["spec"]["name"] == "alpha"):
            errors.append(f"group {g['spec']['name']}: attribute second-factor={'present' if has else 'absent'}")
    # (2) ladders
    for alias, ordinary in ((F, True), (P, False)):
        loa1 = k[("krateo", f"{alias}-loa1")]
        names = [s.get("provider") or "sub:" + s["alias"] for s in loa1]
        want = ["conditional-level-of-authentication", "auth-username-password-form", f"sub:{alias}-loa1-block"] + ([f"sub:{alias}-loa1-2fa"] if ordinary else [])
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
    # (3b) the block, the level 2 sub-flow that passes on the proof of the block (hack/check-one-code.py) and the set-up part's key-or-code sub-flow stay DISABLED until their own steps are there; no other sub-flow waits
    for x in ds:
        if x["kind"] == "KeycloakAuthenticationExecution":
            want = tree(ds, x["spec"]["alias"]) if x["spec"].get("subFlow") and x["spec"]["alias"].endswith(("-block", "-loa2-given", "-setup-pick")) else None
            if x["spec"].get("waitFor") != want:
                errors.append(f"{x['metadata']['name']}: waitFor {x['spec'].get('waitFor')}, want {want}")
    # (4) bindings: ONE browser binding for the realm, one directGrant; waitFor of every binding equals the rendered tree
    rb = byk["KeycloakRealmFlowBinding"]
    if sorted((x["spec"]["type"], x["spec"]["flowAlias"]) for x in rb) != [("browser", F), ("directGrant", "krateo-second-factor-direct")]:
        errors.append(f"realm flow bindings: {[(x['spec']['type'], x['spec']['flowAlias']) for x in rb]}")
    for x in rb + byk["KeycloakClientFlowBinding"]:
        if x["spec"].get("waitFor") != tree(ds, x["spec"]["flowAlias"]):
            errors.append(f"{x['metadata']['name']}: waitFor {x['spec'].get('waitFor')} is not the rendered tree {tree(ds, x['spec']['flowAlias'])}")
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
        # level 1 is the sign-in at the provider, with the block inside; level 2 stays what every provider has with realmFlow, so a critical action still works
        inner = [s2.get("provider") or "sub:" + s2["alias"] for s2 in k[("krateo", pf + "-loa1")]]
        want = ["conditional-level-of-authentication", "allow-access-authenticator", f"sub:{pf}-loa1-block"] + ([f"sub:{pf}-confirmed"] if UPSTREAMS and a == "up" else [])
        if inner != want:
            errors.append(f"{pf}-loa1: {inner}, expected {want}")
        # the steps that make a person who gave the code in the block be asked once (hack/check-one-code.py) are left out of this comparison
        def once(s2):  # exactly the steps added by hack/check-one-code.py, nothing else: any other extra step still turns the comparison red
            cf, fa, c = (s2.get("config") or {}), s2.get("flowAlias", ""), s2.get("config") or {}
            return ((fa.endswith("-loa2-have") and s2.get("provider") == "conditional-sub-flow-executed" and cf.get("flow_to_check", "").endswith("-loa2-given") and cf.get("check_result") == "not-executed")
                    or (fa.endswith("-loa2-setup") and s2.get("provider") == "conditional-credential" and c == {"credentials": "otp##webauthn", "included": "false"})
                    or fa.endswith("-loa2-given") or s2.get("alias", "").endswith("-loa2-given"))
        shape = lambda f: [(s2.get("provider") or "sub", s2["requirement"], s2["priority"], s2.get("config") and {c: v for c, v in s2["config"].items() if c != "flow_to_check"})
                           for g in ("-loa2", "-loa2-have", "-loa2-setup", "-loa2-setup-pick", "-loa2-setup-pick-otp") for s2 in k[("krateo", f + g)] if not once(s2)]
        if shape(pf) != shape(F + "-after-provider"):
            errors.append(f"{pf}: level 2 differs from {F}-after-provider's")
        silent = [s2 for ss in k.values() for s2 in ss if s2["flowAlias"] == pf + "-confirmed-ref" or (s2.get("config") or {}).get("default.reference.value") == "upstream_mfa"]
        if (UPSTREAMS and a == "up") != bool([s2 for s2 in silent if (s2.get("config") or {}).get("default.reference.value") == "upstream_mfa" and s2["flowAlias"].startswith(pf)]):
            errors.append(f"{a}: upstream_mfa step {'missing' if UPSTREAMS and a == 'up' else 'present'}")
    rx = [s["config"]["attribute_expected_value"] for ss in k.values() for s in ss if (s.get("config") or {}).get("regex") == "true"]
    if (UPSTREAMS and (not rx or set(rx) != {r"^(otp|m\.fa)$"})) or (not UPSTREAMS and rx):
        errors.append(f"the accepted values are not one anchored, escaped expression: {rx}")
    # (6) profile attribute
    up = [a for a in byk["KeycloakUserProfile"][0]["spec"]["attributes"] if a["name"] == "idp-up-confirmed"]
    if UPSTREAMS and (len(up) != 1 or up[0]["permissions"] != {"view": ["admin"], "edit": ["admin"]}):
        errors.append("idp-up-confirmed is not an admin-only user-profile attribute")
    # (7) OIDCConfig
    for o in byk["OIDCConfig"]:
        sf = o["spec"].get("secondFactor")
        if not sf or sf["claim"] != "amr" or [(m["value"], m["method"]) for m in sf["methods"]] != [("pwd", "password"), ("otp", "otp"), ("pop", "security_key")] + ([("upstream_mfa", "external_second_factor")] if UPSTREAMS else []):
            errors.append(f"OIDCConfig/{o['metadata']['name']}: spec.secondFactor is {sf}")
    return byk


def objs(ds):
    return sorted((d["kind"], d["metadata"]["name"]) for d in ds)


def amr_mappers(ds, on, label):
    """One oidc-amr-mapper per client the chart owns and renders an OIDCConfig for (none when the switch is off), next to the groups
    mapper, in the ID token and the access token; the groups mapper is the same either way."""
    want = {d["spec"]["clientID"] for d in ds if d["kind"] == "OIDCConfig"}
    for c in [d for d in ds if d["kind"] == "KeycloakClient"]:
        cid = c["spec"]["clientId"]
        ms = c["spec"].get("protocolMappers") or []
        n = [m for m in ms if m.get("protocolMapper") == "oidc-amr-mapper"]
        exp = 1 if on and cid in want else 0
        if len(n) != exp:
            errors.append(f"{label}: client {cid} has {len(n)} amr mappers, expected {exp}")
        for m in n:
            cfg = m.get("config") or {}
            if cfg.get("id.token.claim") != "true" or cfg.get("access.token.claim") != "true":
                errors.append(f"{label}: client {cid}: the amr mapper is not in the ID token and the access token")
        if cid in want and not any(m.get("protocolMapper") == "oidc-group-membership-mapper" for m in ms):
            errors.append(f"{label}: client {cid} lost its groups mapper")


def groups_mappers(ds):
    return sorted(yaml.safe_dump(m, sort_keys=True) for d in ds if d["kind"] == "KeycloakClient"
                  for m in (d["spec"].get("protocolMappers") or []) if m.get("protocolMapper") == "oidc-group-membership-mapper")


def block_deleted(ds, label):
    """What exists only with the block is deleted in Keycloak when it leaves the render, whatever deletionPolicy says: the block's steps, the not-member condition
    of the ordinary two-factor step, the steps that make a person who gave the code asked once (hack/check-one-code.py), and the direct grant and post broker login flows with their steps. Every other step follows deletionPolicy (orphan by default)."""
    import re
    for d in ds:
        n = d["metadata"]["name"]
        if d["kind"] == "KeycloakAuthenticationFlow":
            a = d["spec"]["alias"]
            want = "delete" if a.endswith("-direct") or "-pbl-" in a else "orphan"
        elif d["kind"] == "KeycloakAuthenticationExecution":
            fa = d["spec"]["flowAlias"]
            own = fa.endswith("-direct") or "-direct-" in fa or "-pbl-" in fa
            want = "delete" if own or re.search(r"-(block|2fa-grp|b-(have|setup)|l2-(have-nb|setup-nb|given))", n) else "orphan"
        else:
            continue
        got = (d["metadata"].get("annotations") or {}).get("krateo.io/deletion-policy")
        if got != want:
            errors.append(f"{label}: {n}: deletion policy {got}, expected {want}")


def main():
    LAD = {"realm": ON["realm"], "stepUpLadder": ON["stepUpLadder"]}
    # layers: all off, then switch 1, then 1 and 2: the same objects each time, only configs and the OIDCConfig block differ
    l0 = docs(LAD)
    t0 = yaml.safe_dump(l0)
    for needle in ("default.reference", "second-factor", "secondFactor", "postBrokerLoginFlowAlias"):
        if needle in t0:
            errors.append(f"with every secondFactor switch off the render holds {needle!r}")
    if any(d["kind"] == "KeycloakRealmFlowBinding" and d["spec"]["type"] == "directGrant" for d in l0):
        errors.append("the direct grant binding is rendered with every secondFactor switch off")
    l1 = docs(merge(LAD, {"secondFactor": {"amr": {"enabled": True}}}))
    amr_mappers(l0, False, "switch off")
    amr_mappers(l1, True, "switch 1")
    if groups_mappers(l0) != groups_mappers(l1):
        errors.append("the groups mapper differs between switch 1 off and on")
    if objs(l1) != objs(l0):
        errors.append("switch 1 (amr) changes the set of objects")
    refs = [(s.get("config") or {}).get("default.reference.value") for ss in kids(l1).values() for s in ss if "default.reference.value" in (s.get("config") or {})]
    if not refs or not {"pwd", "otp", "pop"} <= set(refs):
        errors.append(f"switch 1: reference values {sorted(set(refs))}")
    if "secondFactor" in yaml.safe_dump([d for d in l1 if d["kind"] == "OIDCConfig"]):
        errors.append("switch 1 puts secondFactor in an OIDCConfig")
    for x in l1:
        if x["kind"] in ("KeycloakRealmFlowBinding", "KeycloakClientFlowBinding") and x["spec"].get("waitFor") != tree(l1, x["spec"]["flowAlias"]):
            errors.append(f"switch 1: {x['metadata']['name']}: waitFor is not the rendered tree")
    l2 = docs(merge(LAD, {"secondFactor": {"amr": {"enabled": True}, "oidcConfig": {"enabled": True}}}))
    if objs(l2) != objs(l1):
        errors.append("switch 2 (oidcConfig) changes the set of objects")
    for o in [d for d in l2 if d["kind"] == "OIDCConfig"]:
        if [m["value"] for m in o["spec"]["secondFactor"]["methods"]] != ["pwd", "otp", "pop"]:
            errors.append(f"switch 2: methods {o['spec']['secondFactor']['methods']}")
        if "stepUp" in o["spec"]["secondFactor"]:
            errors.append("switch 2: stepUp is rendered without being set")
    rec = docs(merge(LAD, {"secondFactor": {"amr": {"enabled": True}, "oidcConfig": {"enabled": True, "stepUp": "Record"}}}))
    if {d["spec"]["secondFactor"].get("stepUp") for d in rec if d["kind"] == "OIDCConfig"} != {"Record"}:
        errors.append("stepUp Record is not in the OIDCConfig")
    nk = docs(merge(LAD, {"stepUpLadder": {"realmFlowSecurityKeys": False}, "secondFactor": {"amr": {"enabled": True}, "oidcConfig": {"enabled": True}}}))
    for o in [d for d in nk if d["kind"] == "OIDCConfig"]:
        if [m["value"] for m in o["spec"]["secondFactor"]["methods"]] != ["pwd", "otp"]:
            errors.append(f"keys off: methods {o['spec']['secondFactor']['methods']} (pop only with realmFlowSecurityKeys)")
    # people from an identity provider: their level 2 proves the factor too
    ap = docs(merge(LAD, {"identityProviders": [{"alias": "plain", "providerId": "oidc", "firstBrokerLoginFlowAlias": "first broker login"}], "secondFactor": {"amr": {"enabled": True}}}))
    got = sorted((s.get("config") or {}).get("default.reference.value") for (_, f), ss in kids(ap).items() if "-after-provider" in f for s in ss
                 if "default.reference.value" in (s.get("config") or {}))
    if got != ["otp", "otp", "pop", "pop"]:
        errors.append(f"switch 1: reference values after a provider's sign-in {got}, expected otp, otp, pop, pop")
    ds = docs(ON)
    # a step that exists with the block off keeps its priority with the block on (a priority cannot be changed in place: the provider would delete and create the sub-flow)
    pr = lambda x: {d["metadata"]["name"]: d["spec"].get("priority") for d in x if d["kind"] == "KeycloakAuthenticationExecution"}
    p2, p3 = pr(l2), pr(ds)
    for k in sorted(set(p2) & set(p3)):
        if p2[k] != p3[k]:
            errors.append(f"switch 3 changes the priority of {k}: {p2[k]} -> {p3[k]}")
    byk = check(ds)
    if len(byk["OIDCConfig"]) < 1:
        errors.append("no OIDCConfig rendered")
    amr_mappers(ds, True, "all switches on")
    block_deleted(ds, "all switches on")
    # with a public client's own OIDCConfig the block is there too
    pc = docs(merge(ON, {"publicClients": [{"clientId": "cli", "redirectUris": ["http://127.0.0.1/cb"], "oidcConfig": {"enabled": True, "name": "cli", "redirectURI": "http://127.0.0.1/cb"}}]}))
    if len([d for d in pc if d["kind"] == "OIDCConfig"]) != 2:
        errors.append("expected the portal's and the public client's OIDCConfig")
    else:
        check(pc)
        amr_mappers(pc, True, "public client")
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
    SF = lambda **k: merge(ON, {"secondFactor": k})
    refused("group not declared", SF(groups=["nope"]), "secondFactor.groups, entry number 1: the group is not declared in groups[]")
    refused("no groups", SF(groups=[]), "secondFactor.groups")
    refused("attribute already on the group", merge(ON, {"groups": [{"name": "alpha", "attributes": {"second-factor": ["x"]}}]}), "groups[].attributes")
    refused("no ladder", merge(ON, {"stepUpLadder": {"enabled": False}}), "stepUpLadder")
    refused("no realm flow", merge(ON, {"stepUpLadder": {"realmFlow": False, "realmFlowSecurityKeys": False}}), "stepUpLadder.realmFlow")
    refused("amr alone without realm flow", merge({"realm": ON["realm"], "stepUpLadder": {"enabled": True}, "secondFactor": {"amr": {"enabled": True}}}, {}), "stepUpLadder.realmFlow")
    refused("oidcConfig without amr", SF(amr={"enabled": False}, enabled=False), "secondFactor.amr.enabled")
    refused("stepUp unknown", SF(oidcConfig={"stepUp": "record"}), "stepUp")
    refused("enabled without amr", SF(amr={"enabled": False}), "secondFactor.amr.enabled")
    refused("enabled without oidcConfig", SF(oidcConfig={"enabled": False}), "secondFactor.oidcConfig.enabled")
    refused("reset check: disableOtpReset", merge(ON, {"resetCredentials": {"disableOtpReset": False}}), "resetCredentials.disableOtpReset")
    refused("reset check: forceLogin", merge(ON, {"resetCredentials": {"forceLogin": None}}), "resetCredentials.forceLogin")
    refused("no user profile", merge(ON, {"userProfile": {"enabled": False}}), "userProfile.enabled")
    if UPSTREAMS:
        refused("saml upstream", SF(upstreams=[{"alias": "saml", "acceptedValues": ["x"]}]), "saml", "OIDC")
        refused("unknown upstream", SF(upstreams=[{"alias": "zzz", "acceptedValues": ["x"]}]), "is not the alias of an identityProviders[] entry")
    else:
        msg = "secondFactor.upstreams is not available together with secondFactor.enabled in this version: leave upstreams empty"
        refused("upstreams together with enabled", SF(upstreams=UP_LIST), msg)
        refused("upstreams together with enabled, whatever they hold", SF(upstreams=[{"alias": "zzz", "acceptedValues": ["x"]}]), msg)
        # the combination is refused first, before any other check of the switches
        refused("upstreams together with enabled, with nothing else in place", merge(ON, {"secondFactor": {"upstreams": UP_LIST, "amr": {"enabled": False}}}), msg)
        # upstreams with enabled off renders, and renders what it does without them
        off = {"secondFactor": {"enabled": False, "upstreams": UP_LIST}}
        a = yaml.safe_dump(docs(merge(ON, off)), sort_keys=True)
        b = yaml.safe_dump(docs(merge(ON, {"secondFactor": {"enabled": False}})), sort_keys=True)
        if a != b:
            errors.append("upstreams with secondFactor.enabled false changes the render")
    if UPSTREAMS:  # the mapper kind is needed only by an upstream's mapper
        refused("no mapper kind", ON, "KeycloakIdentityProviderMapperConfiguration", apis=[a for a in APIS if "IdentityProviderMapper" not in a])
    refused("no kind", ON, "KeycloakRealmFlowBinding", apis=[a for a in APIS if "RealmFlowBinding" not in a])
    # self-test: each mutant must be caught
    def mutant(label, rel, old, new, values=ON, on=True):
        m = Path(tempfile.mkdtemp(prefix="sfm-")) / "c"
        shutil.copytree(CHART, m)
        f = m / rel
        txt = f.read_text()
        assert old in txt, f"mutant {label}: pattern not found"
        f.write_text(txt.replace(old, new, 1))
        pm = render(values, chart=m)
        if pm.returncode != 0:
            sys.exit(f"::error::self-test render failed: {pm.stderr[:300]}")
        before = len(errors)
        pd = [d for d in yaml.safe_load_all(pm.stdout) if d]
        if on:
            check(pd)
        amr_mappers(pd, on, label)
        if on:
            block_deleted(pd, label)
        caught = len(errors) > before
        del errors[before:]
        if not caught:
            errors.append(f"self-test: {label} was not detected")
    mutant("a REQUIRED block", "templates/_helpers.tpl", '"sub" $b "req" "CONDITIONAL"', '"sub" $b "req" "REQUIRED"')
    mutant("a block that does not wait for its steps", "templates/_helpers.tpl", '{{- $_ := set (first $s) "waitFor"', '{{- $_ := set (first $s) "ignored"')
    mutant("a wrong waitFor on the direct grant binding", "templates/secondfactor.yaml", '(dict "steps" $dg)', '(dict "steps" (list))')
    mutant("a second browser binding", "templates/secondfactor.yaml", "  type: directGrant\n", "  type: browser\n")
    mutant("no amr mapper", "templates/_helpers.tpl", '{{- include "kr.amrMapper" . | nindent 2 }}', "")
    mutant("a block step that follows deletionPolicy", "templates/_helpers.tpl", '"prio" 5 "del" true', '"prio" 5')
    mutant("an amr mapper with the switch off", "templates/client.yaml", '(and $v.secondFactor.amr.enabled $v.oidcConfig.enabled)', "true", values=merge(ON, {"secondFactor": {"amr": {"enabled": False}, "oidcConfig": {"enabled": False}, "enabled": False}}), on=False)
    if errors:
        for e in errors:
            print(f"::error::{e}")
        sys.exit(1)
    print("second factor: three switches, one realm flow and one browser binding; every refusal fires")


main()
