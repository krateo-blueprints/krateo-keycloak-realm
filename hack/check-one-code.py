#!/usr/bin/env python3
"""CI gate: a person who gives the code in the same sign-in is asked for it once (secondFactor.enabled together with the levels flow).

WHAT.
  - with secondFactor.enabled, the realm's flow, the portal's flow and every post broker login flow render, at level 2:
      * "have" with one more REQUIRED condition (conditional-sub-flow-executed, not-executed) on the "<level 2>-given" sub-flow, and "setup" with one more REQUIRED condition
        (conditional-credential, a code or key not used in the sign-in): the two conditions of "setup" are of two kinds;
      * a third CONDITIONAL sub-flow "<level 2>-given" that comes BEFORE "have" (a lower priority: Keycloak counts a flow that is missing, disabled or not successful as not
        executed, so while it is being written "have" still asks) whose steps are the condition "executed" on the have flow of the block FIRST and allow-access-authenticator SECOND,
        and which waits (waitFor) for its own two steps, so it is DISABLED while it is half built;
      * the flow that is checked exists in the rendered tree;
      * level 2 keeps its own condition (level 2, loa-max-age 0) as its first step, and no allow-access-authenticator that stands alone in it;
  - every step added here is deleted with its object (deletion-policy delete);
  - without secondFactor.enabled (all three switches off, or amr and oidcConfig only) none of this renders: no "given" flow, no extra condition.

SELF-TEST. Mutants must each be detected: the "given" flow with a bare allow-access-authenticator (no condition), the condition "executed" turned into "not-executed", the
extra condition missing from "setup", a "given" flow that checks a flow that does not exist.
"""
import copy, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

CHART = Path("helm/krateo-keycloak-realm")
G = "keycloak.ogen.krateo.io/v1alpha1/"
APIS = [G + k + "Configuration" for k in ("KeycloakClientFlowBinding", "KeycloakRealmFlowBinding", "KeycloakIdentityProvider", "KeycloakIdentityProviderMapper")] + ["oidc.authn.krateo.io/v1alpha1/OIDCConfig"]
BASE = ["--set", "parentClient.redirectUris[0]=https://cmp.example.com/auth?kind=oidc", "--set", "oidcConfig.keycloakUrl=https://keycloak.example.com"]
ON = {
    "realm": {"attributes": {"acr.loa.map": '{"silver":1,"gold":2}'}},
    "stepUpLadder": {"enabled": True, "realmFlow": True, "realmFlowSecurityKeys": True},
    "userProfile": {"enabled": True},
    "resetCredentials": {"disableOtpReset": True, "forceLogin": True},
    "groups": [{"name": "alpha"}],
    "identityProviders": [{"alias": "up", "providerId": "oidc", "firstBrokerLoginFlowAlias": "first broker login"}],
    "secondFactor": {"amr": {"enabled": True}, "oidcConfig": {"enabled": True}, "enabled": True, "groups": ["alpha"]},
}
errors = []


def render(values, chart=CHART):
    work = Path(tempfile.mkdtemp(prefix="oc-"))
    try:
        dst = work / "c"
        shutil.copytree(chart, dst)
        cy = dst / "Chart.yaml"
        cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
        (work / "v.yaml").write_text(yaml.safe_dump(values))
        args = ["helm", "template", "r", str(dst), "-n", "krateo-system", *BASE, "-f", str(work / "v.yaml")]
        for a in APIS:
            args += ["--api-versions", a]
        p = subprocess.run(args, capture_output=True, text=True)
        if p.returncode != 0:
            sys.exit(f"::error::render failed: {p.stderr.strip()[:600]}")
        return [d for d in yaml.safe_load_all(p.stdout) if d]
    finally:
        shutil.rmtree(work, ignore_errors=True)


def execs(ds):
    out = {}
    for d in ds:
        if d["kind"] == "KeycloakAuthenticationExecution":
            out.setdefault(d["spec"]["flowAlias"], []).append(d)
    return {k: sorted(v, key=lambda x: x["spec"].get("priority", 0)) for k, v in out.items()}


def check(ds, label, expect):
    k = execs(ds)
    given = [a for a in k if a.endswith("-loa2-given")]
    extra = [d for v in k.values() for d in v if (d["spec"].get("config") or {}).get("flow_to_check", "").endswith(("-block-have", "-loa2-given"))]
    if not expect:
        if given or extra:
            errors.append(f"{label}: renders the once-only steps without secondFactor.enabled: {given} {len(extra)}")
        return
    # the level 2 flows: realm, portal, one post broker login flow
    l2 = sorted(a[:-len("-given")] for a in given)
    want = ["krateo-portal-stepup-levels-loa2", "krateo-realm-levels-loa2"]
    pbl = [a for a in l2 if "-pbl-" in a]
    if sorted(a for a in l2 if "-pbl-" not in a) != want or len(pbl) != 1:
        errors.append(f"{label}: level 2 flows with the once-only steps: {l2}")
    all_flows = set(k)
    for l in l2:
        top = l[:-len("-loa2")]
        have_flow = f"{top}-loa1-block-have"
        first = k[l][0]["spec"]
        if first.get("provider") != "conditional-level-of-authentication" or first["config"] != {"loa-condition-level": "2", "loa-max-age": "0"}:
            errors.append(f"{l}: the first step is not the level 2 condition with loa-max-age 0")
        if [s["spec"].get("provider") for s in k[l] if s["spec"].get("provider") == "allow-access-authenticator"]:
            errors.append(f"{l}: an allow-access-authenticator stands alone in level 2")
        nb = [s["spec"] for s in k[l + "-have"] if (s["spec"].get("config") or {}).get("check_result") == "not-executed"]
        if len(nb) != 1 or nb[0]["config"] != {"flow_to_check": l + "-given", "check_result": "not-executed"} or nb[0]["requirement"] != "REQUIRED":
            errors.append(f"{l}-have: the condition 'not-executed' on {l}-given is missing or wrong: {nb}")
        # "given" comes BEFORE "have" and "setup" (the lower priority), so that the condition of "have" never looks at a flow that is evaluated later
        pr = {s["spec"].get("alias"): s["spec"].get("priority") for s in k[l] if s["spec"].get("subFlow")}
        if not (pr.get(l + "-given") is not None and pr.get(l + "-given") < pr.get(l + "-have") < pr.get(l + "-setup")):
            errors.append(f"{l}: the order of the sub-flows (priorities) is not given < have < setup: {pr}")
        if l + "-given" not in all_flows:
            errors.append(f"{l}: the flow its 'have' condition checks, {l}-given, is not rendered")
        nc = [s["spec"] for s in k[l + "-setup"] if s["spec"].get("provider") == "conditional-credential"]
        if len(nc) != 1 or nc[0]["config"] != {"credentials": "otp##webauthn", "included": "false"} or nc[0]["requirement"] != "REQUIRED":
            errors.append(f"{l}-setup: the condition 'no code or key used in this sign-in' is missing or wrong: {nc}")
        # never two steps of one provider in one flow
        for part in ("", "-have", "-setup", "-given"):
            provs = [s["spec"].get("provider") for s in k[l + part] if s["spec"].get("provider")]
            if len(provs) != len(set(provs)):
                errors.append(f"{l + part}: two steps of one provider in one flow: {provs}")
        steps = [(s["spec"].get("provider"), s["spec"]["requirement"], (s["spec"].get("config") or {})) for s in k[l + "-given"]]
        if steps != [("conditional-sub-flow-executed", "REQUIRED", {"flow_to_check": have_flow, "check_result": "executed"}), ("allow-access-authenticator", "REQUIRED", {})]:
            errors.append(f"{l}-given: {steps}: the condition 'executed' must come first, then allow-access-authenticator")
        sub = [s["spec"] for s in k[l] if s["spec"].get("alias") == l + "-given"]
        if len(sub) != 1 or sub[0]["requirement"] != "CONDITIONAL" or sub[0].get("waitFor") != {"executions": 2, "configured": 1}:
            errors.append(f"{l}-given: the sub-flow is not CONDITIONAL with waitFor 2/1: {sub}")
        # the checked flow exists, and it is the block's have flow with its code and key steps
        if have_flow not in all_flows:
            errors.append(f"{l}: the flow it checks, {have_flow}, is not rendered")
    for v in k.values():
        for d in v:
            c = (d["spec"].get("config") or {}).get("flow_to_check", "")
            if (c.endswith(("-block-have", "-loa2-given")) or d["spec"].get("provider") == "conditional-credential" or d["spec"]["flowAlias"].endswith("-loa2-given")) and d["metadata"]["annotations"].get("krateo.io/deletion-policy") != "delete":
                errors.append(f"{d['metadata']['name']}: not deleted with its object")


def mutant(label, rel, old, new, expect_error):
    m = Path(tempfile.mkdtemp(prefix="ocm-")) / "c"
    shutil.copytree(CHART, m)
    f = m / rel
    t = f.read_text()
    assert old in t, f"mutant {label}: pattern not found"
    f.write_text(t.replace(old, new, 1))
    before = len(errors)
    check(render(ON, chart=m), "mutant", True)
    caught = len(errors) > before
    del errors[before:]
    shutil.rmtree(m.parent, ignore_errors=True)
    if not caught:
        errors.append(f"self-test: mutant '{label}' was not detected")


check(render(ON), "switch 3", True)
off = copy.deepcopy(ON)
off["secondFactor"]["enabled"] = False
check(render(off), "amr + oidcConfig only", False)
off["secondFactor"]["oidcConfig"]["enabled"] = False
check(render(off), "amr only", False)
off["secondFactor"]["amr"]["enabled"] = False
check(render(off), "all off", False)
check(render({k: v for k, v in ON.items() if k != "secondFactor"}), "no secondFactor", False)

mutant("bare allow-access", "templates/_helpers.tpl", '(dict "n" (printf "%s-given-done" $t) "flow" $gf "provider" "conditional-sub-flow-executed"', '(dict "n" (printf "%s-given-done" $t) "flow" $gf "provider" "allow-access-authenticator"', True)
mutant("executed turned", "templates/_helpers.tpl", '"check_result" "executed"', '"check_result" "not-executed"', True)
mutant("setup with another condition", "templates/_helpers.tpl", '(dict "credentials" "otp##webauthn" "included" "false")', '(dict "credentials" "otp" "included" "false")', True)
mutant("two conditions of one provider in setup", "templates/_helpers.tpl", '"provider" "conditional-credential" "req" "REQUIRED" "prio" 15 "del" true "config" (dict "credentials" "otp##webauthn" "included" "false")', '"provider" "conditional-sub-flow-executed" "req" "REQUIRED" "prio" 15 "del" true "config" (dict "flow_to_check" .given "check_result" "not-executed")', True)
mutant("wrong flow", "templates/_helpers.tpl", '"config" (dict "flow_to_check" (printf "%s-given" $f) "check_result" "not-executed")) -}}\n{{- end -}}\n{{- $otp := dict', '"config" (dict "flow_to_check" (printf "%s-x" $f) "check_result" "not-executed")) -}}\n{{- end -}}\n{{- $otp := dict', True)
mutant("have looks at the block's flow", "templates/_helpers.tpl", '"config" (dict "flow_to_check" (printf "%s-given" $f) "check_result" "not-executed")) -}}\n{{- end -}}\n{{- $otp := dict', '"config" (dict "flow_to_check" .given "check_result" "not-executed")) -}}\n{{- end -}}\n{{- $otp := dict', True)
mutant("given after have", "templates/_helpers.tpl", '"sub" $gf "req" "CONDITIONAL" "prio" 15', '"sub" $gf "req" "CONDITIONAL" "prio" 40', True)

if errors:
    for e in errors:
        print("::error::" + e)
    sys.exit(1)
print("one-code gate: ok")
