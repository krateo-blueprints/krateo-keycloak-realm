#!/usr/bin/env python3
"""CI gate: stepUpLadder renders the portal's step-up browser flow, bound to the portal client only, or nothing.

WHAT.
  - disabled (the default): no KeycloakAuthenticationFlow, KeycloakAuthenticationExecution, KeycloakClientFlowBinding or
    KeycloakRequiredAction, and none of their four Configurations (also under every previous release's values);
  - enabled: one flow, nine executions in the shape of Keycloak's own default browser flow plus the ladder
      cookie ALTERNATIVE 10, identity-provider-redirector ALTERNATIVE 25, forms subflow ALTERNATIVE 30 holding the
      CONDITIONAL subflows loa1 (condition level 1 + auth-username-password-form REQUIRED) and
      loa2 (condition level 2 + auth-otp-form REQUIRED),
    one KeycloakClientFlowBinding (type browser, by the flow's alias, portal clientId), CONFIGURE_TOTP enabled and NOT a
    default action, orphan-annotated, the four Configurations kept; the portal KeycloakClient declares no
    authenticationFlowBindingOverrides (one writer per key);
  - refused, naming the key: no acr.loa.map, a map without level 1 or without level 2, a map that is not JSON, stepUp
    acrValues that map to level 1, parentClient disabled, a built-in flow alias, a kind the cluster does not serve.
  - the conditions' loa-max-age are fixed (36000 and 0).

SELF-TEST. A mutant that drops the identity-provider-redirector must be detected, so a gate that reads nothing cannot pass.
"""
import copy, json, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

CHART = Path("helm/krateo-keycloak-realm")
KFB = "keycloak.ogen.krateo.io/v1alpha1/KeycloakClientFlowBindingConfiguration"
LOA = '{"silver":1,"gold":2}'
BASE = ["--set", "parentClient.redirectUris[0]=https://cmp.example.com/auth?kind=oidc",
        "--set", "oidcConfig.keycloakUrl=https://keycloak.example.com"]
LADDER = {"stepUpLadder": {"enabled": True}, "realm": {"attributes": {"acr.loa.map": LOA}}}


def merge(a, b):
    a = copy.deepcopy(a)
    for k, v in b.items():
        a[k] = merge(a[k], v) if isinstance(v, dict) and isinstance(a.get(k), dict) else v
    return a


def render(values, apis=(KFB,)):
    work = Path(tempfile.mkdtemp(prefix="ladder-"))
    try:
        dst = work / "c"
        shutil.copytree(CHART, dst)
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
        sys.exit(f"::error::render failed: {p.stderr.strip()[:500]}")
    return [d for d in yaml.safe_load_all(p.stdout) if d]


def refused(label, values, *needles, **kw):
    p = render(values, **kw)
    if p.returncode == 0:
        errors.append(f"{label}: rendered, expected a refusal")
    elif not all(n in p.stderr for n in needles):
        errors.append(f"{label}: refused without {needles}: {p.stderr.strip()[:300]}")


LADDER_KINDS = {"KeycloakAuthenticationFlow", "KeycloakAuthenticationExecution", "KeycloakClientFlowBinding", "KeycloakRequiredAction",
                "KeycloakAuthenticationFlowConfiguration", "KeycloakAuthenticationExecutionConfiguration",
                "KeycloakClientFlowBindingConfiguration", "KeycloakRequiredActionConfiguration"}


def tree(ds, alias):
    """The executions as {parent flow alias: [(provider or subflow alias, requirement, priority, config)]}."""
    out = {}
    for d in ds:
        if d["kind"] != "KeycloakAuthenticationExecution":
            continue
        s = d["spec"]
        name = ("subflow:" + s["alias"]) if s.get("subFlow") else s["provider"]
        out.setdefault(s["flowAlias"], []).append((name, s["requirement"], s["priority"], s.get("config")))
    return {k: sorted(v, key=lambda x: x[2]) for k, v in out.items()}


def expected(alias, l1=36000, l2=0):
    return {
        alias: [("auth-cookie", "ALTERNATIVE", 10, None), ("identity-provider-redirector", "ALTERNATIVE", 25, None),
                (f"subflow:{alias}-forms", "ALTERNATIVE", 30, None)],
        f"{alias}-forms": [(f"subflow:{alias}-loa1", "CONDITIONAL", 10, None), (f"subflow:{alias}-loa2", "CONDITIONAL", 20, None)],
        f"{alias}-loa1": [("conditional-level-of-authentication", "REQUIRED", 10, {"loa-condition-level": "1", "loa-max-age": str(l1)}),
                          ("auth-username-password-form", "REQUIRED", 20, None)],
        f"{alias}-loa2": [("conditional-level-of-authentication", "REQUIRED", 10, {"loa-condition-level": "2", "loa-max-age": str(l2)}),
                          ("auth-otp-form", "REQUIRED", 20, None)],
    }


errors = []

# disabled: nothing
off = docs({})
if [d["kind"] for d in off if d["kind"] in LADDER_KINDS]:
    errors.append("the default renders ladder objects: stepUpLadder must be off by default")
# on, with the full stack
ds = docs(merge(LADDER, {"oidcConfig": {"stepUp": {"acrValues": ["gold"], "maxAge": "5m", "ttl": "15m"}}}))
byk = {}
for d in ds:
    byk.setdefault(d["kind"], []).append(d)
alias = "krateo-portal-stepup"
if tree(ds, alias) != expected(alias):
    errors.append(f"the flow's executions are not the expected ladder: {json.dumps(tree(ds, alias), sort_keys=True)}")
flows = byk.get("KeycloakAuthenticationFlow", [])
if len(flows) != 1 or flows[0]["spec"]["alias"] != alias or flows[0]["spec"]["topLevel"] is not True or flows[0]["spec"]["providerId"] != "basic-flow":
    errors.append("expected one top-level basic-flow KeycloakAuthenticationFlow with the default alias")
bind = byk.get("KeycloakClientFlowBinding", [])
if len(bind) != 1 or {k: bind[0]["spec"].get(k) for k in ("clientId", "type", "flowAlias", "realm")} != {"clientId": "krateo-portal", "type": "browser", "flowAlias": alias, "realm": "krateo"}:
    errors.append(f"binding is not the portal client's browser flow by alias: {[b['spec'] for b in bind]}")
ra = byk.get("KeycloakRequiredAction", [])
if len(ra) != 1 or ra[0]["spec"]["alias"] != "CONFIGURE_TOTP" or ra[0]["spec"]["enabled"] is not True or ra[0]["spec"]["defaultAction"] is not False:
    errors.append("CONFIGURE_TOTP must be enabled and not a default action")
# the password is asked before the code app: Keycloak's UPDATE_PASSWORD has priority 57, its own CONFIGURE_TOTP 54
if ra and ra[0]["spec"].get("priority") != 58:
    errors.append(f"CONFIGURE_TOTP must run after UPDATE_PASSWORD (priority 57): priority {ra[0]['spec'].get('priority')!r}, want 58")
for d in byk.get("KeycloakClientFlowBinding", []) + flows + byk.get("KeycloakAuthenticationExecution", []):
    if (d["metadata"].get("annotations") or {}).get("krateo.io/deletion-policy") != "orphan":
        errors.append(f"{d['kind']}/{d['metadata']['name']} is not orphan by default")
if ra and ra[0]["metadata"]["annotations"].get("krateo.io/deletion-policy") != "orphan":
    errors.append("the CONFIGURE_TOTP required action is not orphan")
# a built-in action is never unregistered, even when the chart's deletionPolicy is delete
dd = docs(merge(LADDER, {"deletionPolicy": "delete"}))
if [d for d in dd if d["kind"] == "KeycloakRequiredAction" and d["metadata"]["annotations"]["krateo.io/deletion-policy"] != "orphan"]:
    errors.append("with deletionPolicy delete the built-in CONFIGURE_TOTP is no longer orphan")
if not [d for d in dd if d["kind"] == "KeycloakAuthenticationFlow" and d["metadata"]["annotations"]["krateo.io/deletion-policy"] == "delete"]:
    errors.append("the flow does not follow deletionPolicy")
for k in ("KeycloakAuthenticationFlowConfiguration", "KeycloakAuthenticationExecutionConfiguration", "KeycloakClientFlowBindingConfiguration", "KeycloakRequiredActionConfiguration"):
    c = byk.get(k, [])
    if len(c) != 1 or c[0]["metadata"]["annotations"].get("helm.sh/resource-policy") != "keep":
        errors.append(f"{k}: expected one Configuration with helm.sh/resource-policy: keep")
for d in byk.get("KeycloakClient", []):
    if d["spec"].get("clientId") == "krateo-portal" and "authenticationFlowBindingOverrides" in d["spec"]:
        errors.append("the portal KeycloakClient declares authenticationFlowBindingOverrides: the binding kind is its one writer")
# Every object of the ladder carries the chart's labels
for d in ds:
    if d["kind"] in LADDER_KINDS and d["metadata"]["labels"].get("app.kubernetes.io/name") != "krateo-keycloak-realm":
        errors.append(f"{d['kind']}/{d['metadata']['name']} lacks the chart's labels")
# Object names are unique
names = [(d["kind"], d["metadata"]["name"]) for d in ds]
if len(names) != len(set(names)):
    errors.append("two rendered objects share kind and name")
# alias
ds2 = docs(merge(LADDER, {"stepUpLadder": {"flowAlias": "my-ladder"}}))
if tree(ds2, "my-ladder") != expected("my-ladder"):
    errors.append(f"flowAlias not rendered: {json.dumps(tree(ds2, 'my-ladder'), sort_keys=True)}")
# self-test: a mutant without the redirector differs from the expected tree
mutant = [d for d in ds if not (d["kind"] == "KeycloakAuthenticationExecution" and d["spec"].get("provider") == "identity-provider-redirector")]
if tree(mutant, alias) == expected(alias):
    errors.append("self-test: a ladder without the identity provider redirector was NOT detected")

# refusals
refused("no acr.loa.map", {"stepUpLadder": {"enabled": True}}, "stepUpLadder.enabled", "acr.loa.map")
refused("map without level 2", merge(LADDER, {"realm": {"attributes": {"acr.loa.map": '{"silver":1}'}}}), "level 2")
refused("map without level 1", merge(LADDER, {"realm": {"attributes": {"acr.loa.map": '{"gold":2}'}}}), "level 1")
refused("map not JSON", merge(LADDER, {"realm": {"attributes": {"acr.loa.map": "gold=2"}}}), "acr.loa.map")
refused("stepUp acr at level 1", merge(LADDER, {"oidcConfig": {"stepUp": {"acrValues": ["silver"]}}}), "level 2")
refused("stepUp acr not in map", merge(LADDER, {"oidcConfig": {"stepUp": {"acrValues": ["platinum"]}}}), "an acr value is not a key", "acr.loa.map")
refused("portal client off", merge(LADDER, {"parentClient": {"enabled": False}}), "parentClient.enabled")
for _a in ("registration", "browser", "forms", "clients"):
    refused(f"built-in alias {_a}", merge(LADDER, {"stepUpLadder": {"flowAlias": _a}}), "built-in flow")
for _a in ("registration form", "direct grant", "reset credentials", "saml ecp", "first broker login", "docker auth"):
    refused(f"built-in alias {_a!r} (schema pattern)", merge(LADDER, {"stepUpLadder": {"flowAlias": _a}}), "flowAlias")
refused("kind not served", LADDER, "keycloak-config-kog >= 0.19.0", apis=())
refused("unknown stepUpLadder key", merge(LADDER, {"stepUpLadder": {"level": 3}}), "stepUpLadder")
refused("max age is not a value", merge(LADDER, {"stepUpLadder": {"level2MaxAge": 30}}), "stepUpLadder")
refused("bad alias", merge(LADDER, {"stepUpLadder": {"flowAlias": "Bad Alias"}}), "flowAlias")
ok = docs(merge(LADDER, {"oidcConfig": {"stepUp": {"acrValues": ["gold"]}}}))
if not ok:
    errors.append("gold at level 2 did not render")
# The portal without the ladder: stepUp alone does not need a level 2 acr in the map (0.7.6 behaviour is unchanged)
docs({"oidcConfig": {"stepUp": {"acrValues": ["anything"]}}})

print("Checked stepUpLadder: off by default, the ladder's flow, executions, binding and required action, the refusals.")
for e in errors:
    print(f"::error::{e}")
sys.exit(1 if errors else 0)
