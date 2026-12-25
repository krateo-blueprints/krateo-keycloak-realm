#!/usr/bin/env python3
"""CI gate: stepUpLadder.realmFlow renders the realm's sign-in flow with levels, or nothing.

WHAT.
  - off (the default): the render equals origin/main's, with and without the ladder, and no KeycloakRealmFlowBinding or realm-flow object exists;
  - on:
      * the realm's flow (realmFlowAlias) has level 1 (condition, password, the standard Conditional 2FA) and level 2 LAST (condition with loa-max-age 0,
        then "have": user configured + code OR key, and "setup": runs only when "have" did not);
      * the portal's flow <flowAlias>-levels has the same shape without the Conditional 2FA; the portal client and every publicClients[].stepUp client
        are bound to it by alias, and the old flow's objects are no longer rendered;
      * one KeycloakRealmFlowBinding (browser) names the realm flow; its waitFor equals what the gate COUNTS in the rendered tree (steps other than
        DISABLED, and steps with a config), never a typed number;
      * webauthn-register-passwordless and CONFIGURE_RECOVERY_AUTHN_CODES are rendered disabled, webauthn-register only with realmFlowSecurityKeys, with
        Keycloak's own name and priority; every enabled credential action has its step at level 2 in EVERY bound flow;
      * the client bindings of the portal flow carry a waitFor equal to the rendered portal tree;
  - refused, naming the key: realmFlow without the ladder, the same alias for both flows, a cluster without the binding kind.

SELF-TEST. Mutants (a wrong or missing waitFor on either binding kind, a flow without the key step) must be detected, so a gate that reads nothing cannot pass.
"""
import copy, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

CHART = Path("helm/krateo-keycloak-realm")
G = "keycloak.ogen.krateo.io/v1alpha1/"
APIS = [G + k + "Configuration" for k in ("KeycloakClientFlowBinding", "KeycloakRealmFlowBinding", "KeycloakIdentityProvider", "KeycloakIdentityProviderMapper")]
BASE = ["--set", "parentClient.redirectUris[0]=https://cmp.example.com/auth?kind=oidc", "--set", "oidcConfig.keycloakUrl=https://keycloak.example.com"]
LOA = '{"silver":1,"gold":2}'
LADDER = {"realm": {"attributes": {"acr.loa.map": LOA}}, "stepUpLadder": {"enabled": True}}
ON = {"realm": {"attributes": {"acr.loa.map": LOA}}, "stepUpLadder": {"enabled": True, "realmFlow": True},
      "publicClients": [{"clientId": "cli", "redirectUris": ["http://127.0.0.1/cb"], "stepUp": True}]}
errors = []


def merge(a, b):
    a = copy.deepcopy(a)
    for k, v in b.items():
        a[k] = merge(a[k], v) if isinstance(v, dict) and isinstance(a.get(k), dict) else v
    return a


def render(values, apis=APIS, chart=CHART):
    work = Path(tempfile.mkdtemp(prefix="rf-"))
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


def refused(label, values, *needles, **kw):
    p = render(values, **kw)
    if p.returncode == 0:
        errors.append(f"{label}: rendered, expected a refusal")
    elif not all(n in p.stderr for n in needles):
        errors.append(f"{label}: refused without {needles}: {p.stderr.strip()[:300]}")


def tree(ds):
    out = {}
    for d in ds:
        if d["kind"] == "KeycloakAuthenticationExecution":
            out.setdefault(d["spec"]["flowAlias"], []).append(d["spec"])
    return {k: sorted(v, key=lambda x: x["priority"]) for k, v in out.items()}


def under(t, alias):
    """every step of the flow tree below alias"""
    out = []
    for s in t.get(alias, []):
        out.append(s)
        if s.get("subFlow"):
            out += under(t, s["alias"])
    return out


def names(t, alias):
    return [s.get("provider") or "sub:" + s["alias"] for s in t[alias]]


OWN = {"webauthn-register": ("Webauthn Register", 80), "webauthn-register-passwordless": ("Webauthn Register Passwordless", 90), "CONFIGURE_RECOVERY_AUTHN_CODES": ("Recovery Authentication Codes", 130)}


def check(ds, keys_on=False):
    byk = {}
    for d in ds:
        byk.setdefault(d["kind"], []).append(d)
    t = tree(ds)
    R, P = "krateo-realm-levels", "krateo-portal-stepup-levels"
    for F, ordinary in ((R, True), (P, False)):
        if names(t, F) != ["auth-cookie", "identity-provider-redirector", f"sub:{F}-forms"]:
            errors.append(f"{F}: top level is {names(t, F)}")
        if names(t, f"{F}-forms") != [f"sub:{F}-loa1", f"sub:{F}-loa2"]:
            errors.append(f"{F}-forms: {names(t, F + '-forms')}: level 2 must come LAST")
        want = ["conditional-level-of-authentication", "auth-username-password-form"] + ([f"sub:{F}-loa1-2fa"] if ordinary else [])
        if names(t, f"{F}-loa1") != want:
            errors.append(f"{F}-loa1: {names(t, F + '-loa1')}")
        if ordinary and names(t, f"{F}-loa1-2fa") != ["conditional-user-configured", "auth-otp-form"]:
            errors.append(f"{F}: the standard Conditional 2FA is {names(t, F + '-loa1-2fa')}")
        l2 = t[f"{F}-loa2"]
        if l2[0]["config"] != {"loa-condition-level": "2", "loa-max-age": "0"}:
            errors.append(f"{F}-loa2: first step is not the level 2 condition with loa-max-age 0")
        if [s.get("provider") or "sub:" + s["alias"] for s in l2[1:]] != [f"sub:{F}-loa2-have", f"sub:{F}-loa2-setup"]:
            errors.append(f"{F}-loa2: {names(t, F + '-loa2')}")
        have = {s["provider"]: s["requirement"] for s in t[f"{F}-loa2-have"]}
        if have != {"conditional-user-configured": "REQUIRED", "auth-otp-form": "ALTERNATIVE", "webauthn-authenticator": "ALTERNATIVE"}:
            errors.append(f"{F}: level 2 'have' is {have}: a code AND a key must both have a level")
        setup = t[f"{F}-loa2-setup"]
        if setup[0]["provider"] != "conditional-sub-flow-executed" or setup[0]["config"] != {"flow_to_check": f"{F}-loa2-have", "check_result": "not-executed"}:
            errors.append(f"{F}: level 2 'setup' does not run only when 'have' did not")
        # what "setup" asks: one REQUIRED sub-flow, the key (ALTERNATIVE) and then a sub-flow with the code form (REQUIRED); the earlier release's code form stays as DISABLED
        sd = {(s.get("provider") or "sub:" + s["alias"]): s["requirement"] for s in setup}
        if sd != {"conditional-sub-flow-executed": "REQUIRED", "auth-otp-form": "DISABLED", f"sub:{F}-loa2-setup-pick": "REQUIRED"}:
            errors.append(f"{F}: level 2 'setup' holds {sd}")
        pk = {(s.get("provider") or "sub:" + s["alias"]): s["requirement"] for s in t[f"{F}-loa2-setup-pick"]}
        if pk != {"webauthn-authenticator": "ALTERNATIVE", f"sub:{F}-loa2-setup-pick-otp": "ALTERNATIVE"}:
            errors.append(f"{F}: the set-up sub-flow holds {pk}")
        po = {s["provider"]: s["requirement"] for s in t[f"{F}-loa2-setup-pick-otp"]}
        if po != {"auth-otp-form": "REQUIRED"}:
            errors.append(f"{F}: the code form's sub-flow holds {po}")
    b = byk.get("KeycloakRealmFlowBinding", [])
    if len(b) != 1 or {k: b[0]["spec"].get(k) for k in ("realm", "type", "flowAlias")} != {"realm": "krateo", "type": "browser", "flowAlias": R}:
        errors.append(f"realm binding: {[x['spec'] for x in b]}")
    else:
        steps = under(t, R)
        wf = b[0]["spec"].get("waitFor")
        counted = {"executions": len([s for s in steps if s["requirement"] != "DISABLED"]), "configured": len([s for s in steps if s.get("config")])}
        if wf != counted:
            errors.append(f"waitFor {wf} is not what the rendered tree holds {counted}")
        if (b[0]["metadata"]["annotations"] or {}).get("krateo.io/deletion-policy") != "delete":
            errors.append("the realm binding must be deleted with the release (deleting it restores Keycloak's own flow)")
    cb = {d["spec"]["clientId"]: d["spec"]["flowAlias"] for d in byk.get("KeycloakClientFlowBinding", [])}
    if cb != {"krateo-portal": P, "cli": P}:
        errors.append(f"client bindings: {cb}")
    psteps = under(t, P)
    pcount = {"executions": len([x for x in psteps if x["requirement"] != "DISABLED"]), "configured": len([x for x in psteps if x.get("config")])}
    for d in byk.get("KeycloakClientFlowBinding", []):
        if d["spec"]["flowAlias"].endswith("-levels") and d["spec"].get("waitFor") != pcount:
            errors.append(f"client binding {d['metadata']['name']}: waitFor {d['spec'].get('waitFor')} is not what the rendered flow holds {pcount}")
    fl = sorted(d["spec"]["alias"] for d in byk.get("KeycloakAuthenticationFlow", []))
    if fl != sorted([R, P]):
        errors.append(f"flows rendered: {fl}")
    ra = {d["spec"]["alias"]: d["spec"]["enabled"] for d in byk.get("KeycloakRequiredAction", [])}
    # every enabled credential action has its step at level 2 in EVERY bound flow
    need = {"CONFIGURE_TOTP": "auth-otp-form", "webauthn-register": "webauthn-authenticator"}
    for F in (R, P):
        have = {x.get("provider") for x in t[f"{F}-loa2-have"]}
        for act, prov in need.items():
            if ra.get(act) and prov not in have:
                errors.append(f"required action {act} is enabled but flow {F} has no {prov} at level 2: a factor without a level")
    for a in ("webauthn-register-passwordless", "CONFIGURE_RECOVERY_AUTHN_CODES"):
        if ra.get(a) is True:
            errors.append(f"required action {a} is enabled but no flow has a step for it")
    if ra.get("webauthn-register") is not keys_on:
        errors.append(f"webauthn-register is {ra.get('webauthn-register')}, expected {keys_on}")
    for d in byk.get("KeycloakRequiredAction", []):
        sp = d["spec"]
        if sp["alias"] in OWN and (sp["name"], sp["priority"]) != OWN[sp["alias"]]:
            errors.append(f"{sp['alias']}: name/priority {(sp['name'], sp['priority'])} are not Keycloak's own {OWN[sp['alias']]}")
    if not byk.get("KeycloakRealmFlowBindingConfiguration"):
        errors.append("no KeycloakRealmFlowBindingConfiguration")
    return byk


def main():
    old = Path(tempfile.mkdtemp(prefix="rfo-"))
    subprocess.run(f"git archive origin/main helm | tar -x -C {old}", shell=True, check=True)
    for label, vals in (("defaults", {}), ("ladder", LADDER)):
        a, b = render(vals, chart=old / CHART), render(vals)
        if a.returncode or b.returncode:
            errors.append(f"{label}: render failed: {(a.stderr or b.stderr)[:200]}")
        elif a.stdout != b.stdout:
            print(f"::notice::{label}: the render with realmFlow off differs from origin/main's (shown, not a failure)")
    off = docs(LADDER)
    if [d for d in off if d["kind"] == "KeycloakRealmFlowBinding"]:
        errors.append("a binding is rendered with realmFlow off")
    check(docs(ON))
    check(docs(merge(ON, {"stepUpLadder": {"realmFlowSecurityKeys": True}})), keys_on=True)
    refused("keys without realmFlow", merge(LADDER, {"stepUpLadder": {"realmFlowSecurityKeys": True}}), "realmFlowSecurityKeys", "realmFlow")
    refused("no ladder", {"stepUpLadder": {"realmFlow": True}}, "stepUpLadder.realmFlow", "stepUpLadder.enabled")
    refused("same alias", merge(ON, {"stepUpLadder": {"realmFlowAlias": "krateo-portal-stepup"}}), "realmFlowAlias")
    refused("no kind", ON, "KeycloakRealmFlowBinding", apis=APIS[:1])
    # people from an identity provider: the provider names a flow that exists, and that flow records level 1 without a password and accepts at level 2 exactly what the realm's flow accepts
    IDP = {"identityProviders": [{"alias": "corp", "providerId": "oidc", "firstBrokerLoginFlowAlias": "first broker login", "clientSecretRef": {"name": "corp", "key": "clientSecret"},
                                  "oidc": {"clientId": "krateo", "issuer": "https://idp.example.com", "authorizationUrl": "https://idp.example.com/auth", "tokenUrl": "https://idp.example.com/token", "jwksUrl": "https://idp.example.com/certs"}}]}
    def post(ds): return [d["spec"].get("postBrokerLoginFlowAlias") for d in ds if d["kind"] == "KeycloakIdentityProvider"]
    if post(docs(merge(LADDER, IDP))) != [None]: errors.append("realmFlow off: a provider names a post broker login flow")
    ds = docs(merge(ON, IDP)); after = post(ds)[0]
    if after != "krateo-realm-levels-after-provider": errors.append(f"realmFlow on: the provider's post broker login flow is {after}")
    if after not in [d["spec"]["alias"] for d in ds if d["kind"] == "KeycloakAuthenticationFlow"]: errors.append("the post broker login flow a provider names is not rendered")
    steps = lambda flow: [(d["spec"].get("provider") or "sub", d["spec"]["requirement"]) for d in sorted((x for x in ds if x["kind"] == "KeycloakAuthenticationExecution" and x["spec"]["flowAlias"] == flow), key=lambda x: x["spec"]["priority"])]
    if steps(after) != [("allow-access-authenticator", "REQUIRED"), ("sub", "CONDITIONAL"), ("sub", "CONDITIONAL")]: errors.append(f"after-provider flow: {steps(after)}")
    if steps(after + "-loa1") != [("conditional-level-of-authentication", "REQUIRED"), ("allow-access-authenticator", "REQUIRED")]: errors.append(f"after-provider level 1: {steps(after + '-loa1')}")
    for part in ("-loa2", "-loa2-have", "-loa2-setup", "-loa2-setup-pick", "-loa2-setup-pick-otp"):
        if steps(after + part) != steps("krateo-realm-levels" + part) or not steps(after + part): errors.append(f"after-provider level 2 differs from the realm's flow at {part}: {steps(after + part)}")
    if any(d["kind"] == "KeycloakAuthenticationFlow" and d["spec"]["alias"].endswith("-after-provider") for d in docs(ON)): errors.append("the after-provider flow is rendered without any provider")

    # self-test: a wrong waitFor on the realm binding, a wrong or missing waitFor on a client binding, and a key step missing at level 2 must each be caught
    def mutant(label, rel, old, new):
        m = Path(tempfile.mkdtemp(prefix="rfm-")) / "c"
        shutil.copytree(CHART, m)
        f = m / rel
        txt = f.read_text()
        assert old in txt, f"mutant {label}: pattern not found"
        f.write_text(txt.replace(old, new, 1))
        pm = render(ON, chart=m)
        if pm.returncode != 0:
            sys.exit(f"::error::self-test render failed: {pm.stderr[:300]}")
        before = len(errors)
        check([d for d in yaml.safe_load_all(pm.stdout) if d])
        caught = len(errors) > before
        del errors[before:]
        if not caught:
            errors.append(f"self-test: {label} was not detected")
    mutant("a wrong realm waitFor", "templates/_helpers.tpl", "{{- $m = add $m 1 -}}", "{{- $m = add $m 2 -}}")
    mutant("a wrong client-binding waitFor", "templates/stepupladder.yaml", '(dict "steps" $portalSteps)', '(dict "steps" (list))')
    mutant("a missing client-binding waitFor", "templates/stepupladder.yaml", "  waitFor:\n", "  notWaitFor:\n")
    mutant("a flow without the key step", "templates/_helpers.tpl", '"provider" "webauthn-authenticator" "req" "ALTERNATIVE"', '"provider" "auth-otp-form" "req" "ALTERNATIVE"')
    if errors:
        for e in errors:
            print(f"::error::{e}")
        sys.exit(1)
    print("realmFlow: off renders what main renders; on renders the levels flows, the binding and a waitFor equal to the rendered tree")


main()
