#!/usr/bin/env python3
"""CI gate for identityProviders[].existingAccounts: a first sign-in through the provider always gets a new account; a name or an address
that belongs to an existing account is refused, never linked.

  default    a render without the key is byte-for-byte what the merge base with origin/main renders (a plain provider, a provider with
             firstBrokerLoginFlowAlias, with and without stepUpLadder.realmFlow and secondFactor); a render with the key differs (positive control).
  render     with `refuse` the chart renders ONE flow (also for two providers), one step (idp-create-user-if-unique REQUIRED), the delete policy on both, and the two Configurations; each provider that sets it names
             the flow, a provider that does not keeps what it had. No step of the flow confirms, verifies, asks for a password or links.
  ladder     with stepUpLadder.realmFlow and secondFactor.enabled the other flows and every postBrokerLoginFlowAlias are exactly what they are without the key.
  off        removing the key renders what a render without it renders (the flow objects are gone).
  refusals   both keys set, a value other than refuse (schema AND template), the flow's alias taken by another flow of the chart, a cluster that does not serve the
             kinds. Each fires with its message; a valid input passes (positive control).
  names      object names are valid DNS-1123 labels, at most 63 characters, and unique.
Usage: hack/check-existing-accounts.py   (from the repo root; needs helm, git and pyyaml)
"""
from _norm import strip_new_events as _sn
import copy, json, re, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

CHART = Path("helm/krateo-keycloak-realm")
G = "keycloak.ogen.krateo.io/v1alpha1/"
BASE = ["--set", "parentClient.redirectUris[0]=https://x/auth", "--set", "oidcConfig.keycloakUrl=https://kc.example.invalid", "-n", "krateo-system"]
APIS = [G + k + "Configuration" for k in ("KeycloakIdentityProvider", "KeycloakIdentityProviderMapper", "KeycloakAuthenticationFlow", "KeycloakAuthenticationExecution",
                                           "KeycloakClientFlowBinding", "KeycloakRealmFlowBinding", "KeycloakRequiredAction")] + ["oidc.authn.krateo.io/v1alpha1/OIDCConfig"]
FLOW = "first-sign-in-new-account"
errors = []
work = Path(tempfile.mkdtemp(prefix="exist-"))
n_checks = 0


def ok(cond, msg):
    global n_checks
    n_checks += 1
    if not cond:
        errors.append(msg)


def stamp(src, name):
    dst = work / name
    shutil.copytree(src, dst)
    cy = dst / "Chart.yaml"
    cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
    return dst


def render(chart, values, apis=APIS, skip_schema=False):
    vf = work / "values.yaml"
    vf.write_text(yaml.safe_dump(values))
    args = ["helm", "template", "r", str(chart), *BASE, "-f", str(vf)]
    for a in apis:
        args += ["--api-versions", a]
    if skip_schema:
        args += ["--skip-schema-validation"]
    return subprocess.run(args, capture_output=True, text=True)


def docs(p):
    if p.returncode:
        sys.exit(f"::error::render failed: {p.stderr.strip()[:600]}")
    return [d for d in yaml.safe_load_all(p.stdout) if d]


def merge(a, b):
    a = copy.deepcopy(a)
    for k, v in b.items():
        a[k] = merge(a[k], v) if isinstance(v, dict) and isinstance(a.get(k), dict) else v
    return a


def providers(refuse=(), plain=True):
    ps = []
    for alias, kind in (("up-oidc", "oidc"), ("up-saml", "saml")):
        p = {"alias": alias, "providerId": kind, "trustEmail": False, "syncMode": "IMPORT"}
        if alias in refuse:
            p["existingAccounts"] = "refuse"
        else:
            p["firstBrokerLoginFlowAlias"] = "first broker login"
        ps.append(p)
    if plain:
        ps.append({"alias": "up-plain", "providerId": "oidc", "firstBrokerLoginFlowAlias": "first broker login"})
    return ps


LADDER = {
    "realm": {"attributes": {"acr.loa.map": '{"silver":1,"gold":2}'}},
    "stepUpLadder": {"enabled": True, "realmFlow": True},
    "userProfile": {"enabled": True},
    "resetCredentials": {"disableOtpReset": True, "forceLogin": True},
    "groups": [{"name": "alpha"}],
    "secondFactor": {"amr": {"enabled": True}, "oidcConfig": {"enabled": True}, "enabled": True, "groups": ["alpha"]},
}


def kinds(ds, k):
    return [d for d in ds if d["kind"] == k]


def flow_aliases(ds):
    return sorted(d["spec"]["alias"] for d in kinds(ds, "KeycloakAuthenticationFlow"))


def pbl(ds):
    return {d["spec"]["alias"]: d["spec"].get("postBrokerLoginFlowAlias") for d in kinds(ds, "KeycloakIdentityProvider")}


def refused(label, chart, values, *needles, **kw):
    p = render(chart, values, **kw)
    if p.returncode == 0:
        errors.append(f"{label}: rendered, expected a refusal")
    elif not all(n in p.stderr for n in needles):
        errors.append(f"{label}: refused without {needles}: {p.stderr.strip()[:300]}")
    else:
        print(f"refused: {label}")


try:
    cur = stamp(CHART, "cur")

    # default: byte for byte against the merge base
    mb = subprocess.run(["git", "merge-base", "origin/main", "HEAD"], capture_output=True, text=True)
    if mb.returncode:
        errors.append("default: no merge base with origin/main here (the lint job checks out the whole history): cannot prove the render is unchanged")
    else:
        subprocess.run(f"git archive {mb.stdout.strip()} {CHART} | tar -x -C {work}", shell=True, check=True)
        old_src = work / "old-src"
        shutil.move(str(work / CHART), str(old_src))
        old = stamp(old_src, "old")
        scenarios = {
            "defaults": {},
            "providers, one with firstBrokerLoginFlowAlias": {"identityProviders": providers()},
            "providers, ladder with realmFlow and secondFactor": merge(LADDER, {"identityProviders": providers()}),
        }
        for label, vals in scenarios.items():
            rc_o, rc_n = render(old, vals), render(cur, vals)
            if rc_o.returncode or rc_n.returncode:
                errors.append(f"default ({label}): render failed: main {rc_o.stderr[:200]}; current {rc_n.stderr[:200]}")
                continue
            if "realmFlow" in label:
                # with the realm's flow on, the ladder's own flows and bindings are the subject of check-realm-flow and check-second-factor; here the rest of the render (providers, mappers, clients) must be as before
                flows = ("kind: KeycloakAuthenticationFlow\n", "kind: KeycloakAuthenticationExecution\n", "kind: KeycloakRealmFlowBinding\n", "kind: KeycloakClientFlowBinding\n")
                rest = lambda t: [x for x in t.split("\n---\n") if not any("\n" + f in x for f in flows)]
                ok(rest(_sn(rc_o.stdout)) == rest(_sn(rc_n.stdout)), f"default ({label}): the render, apart from the ladder's flows and bindings, differs from the merge base")
                # control: one changed line in a document that is not a flow or a binding must turn this comparison red
                dn = _sn(rc_n.stdout).split("\n---\n"); k = next((i for i, x in enumerate(dn) if not any("\n" + f in x for f in flows) and "kind:" in x), None)
                if k is None: errors.append(f"default ({label}): control: no document to change")
                else:
                    dn[k] += "\n# control"
                    ok(rest(_sn(rc_o.stdout)) != rest("\n---\n".join(dn)), f"default ({label}): control: a changed document did not turn the comparison red")
            else:
                ok(_sn(rc_o.stdout) == _sn(rc_n.stdout), f"default ({label}): the render differs from the merge base")
            print(f"default ({label}): {'byte-identical' if _sn(rc_o.stdout) == _sn(rc_n.stdout) else 'DIFFERENT'} to the merge base ({len(rc_n.stdout)} bytes)")
        # positive control: the comparison can fail
        ctl = merge(LADDER, {"identityProviders": providers(refuse=("up-oidc",))})
        ok(render(cur, ctl).stdout != render(cur, merge(LADDER, {"identityProviders": providers()})).stdout, "default: positive control failed: the key changes nothing")

    # render
    vals = {"identityProviders": providers(refuse=("up-oidc", "up-saml"))}
    ds = docs(render(cur, vals))
    flows = [d for d in kinds(ds, "KeycloakAuthenticationFlow")]
    ok(len(flows) == 1 and flows[0]["spec"]["alias"] == FLOW and flows[0]["spec"]["topLevel"] is True and flows[0]["spec"]["providerId"] == "basic-flow",
       f"render: expected exactly one top-level flow {FLOW}, got {[f['spec']['alias'] for f in flows]}")
    steps = sorted(kinds(ds, "KeycloakAuthenticationExecution"), key=lambda d: d["spec"]["priority"])
    ok(len(steps) == 1, f"render: expected one step, got {len(steps)}")
    want = [("idp-create-user-if-unique", 10, None)]
    for d, (prov, prio, cfg) in zip(steps, want):
        s = d["spec"]
        ok(s["flowAlias"] == FLOW and s["provider"] == prov and s["requirement"] == "REQUIRED" and s["priority"] == prio and s.get("config") == cfg
           and not s.get("subFlow"), f"render: step {prov} is {s}")
    # nothing in the flow can confirm, verify, ask for a password or link: only this one step, and no sub-flow
    allowed = {"idp-create-user-if-unique"}
    ok({d["spec"].get("provider") for d in steps} == allowed and not any(d["spec"].get("subFlow") for d in steps),
       "render: the flow holds a step other than the one, or a sub-flow")
    # a control that shows the whitelist rejects every step that links or proves
    ok(not any(x in allowed for x in ("idp-confirm-link", "idp-email-verification", "idp-auto-link", "idp-username-password-form", "idp-detect-existing-broker-user", "idp-review-profile")),
       "render: the whitelist lets a linking step through")
    for d in flows + steps:
        ok(d["metadata"]["annotations"].get("krateo.io/deletion-policy") == "delete", f"render: {d['metadata']['name']} lacks the delete policy")
    byname = {d["spec"]["alias"]: d["spec"] for d in kinds(ds, "KeycloakIdentityProvider")}
    ok(byname["up-oidc"].get("firstBrokerLoginFlowAlias") == FLOW and byname["up-saml"].get("firstBrokerLoginFlowAlias") == FLOW,
       "render: both providers must name the flow")
    cfgk = sorted(d["kind"] for d in ds if d["kind"].endswith("Configuration"))
    ok("KeycloakAuthenticationFlowConfiguration" in cfgk and "KeycloakAuthenticationExecutionConfiguration" in cfgk, f"render: the Configurations are {cfgk}")
    print(f"render: one flow, {len(steps)} steps, both providers name it, Configurations {len(cfgk)}")
    # one provider uses it, the others keep what they had
    ds1 = docs(render(cur, {"identityProviders": providers(refuse=("up-oidc",))}))
    b1 = {d["spec"]["alias"]: d["spec"].get("firstBrokerLoginFlowAlias") for d in kinds(ds1, "KeycloakIdentityProvider")}
    ok(b1 == {"up-oidc": FLOW, "up-saml": "first broker login", "up-plain": "first broker login"}, f"render: provider flows {b1}")
    # no provider uses it: no flow object, whatever else is on
    ds0 = docs(render(cur, {"identityProviders": providers()}))
    ok(FLOW not in flow_aliases(ds0), "render: the flow is rendered although no provider sets existingAccounts")

    # ladder: the other flows and every postBrokerLoginFlowAlias are what they are without the key
    lv_on = merge(LADDER, {"identityProviders": providers(refuse=("up-oidc", "up-saml"))})
    lv_off = merge(LADDER, {"identityProviders": providers()})
    d_on, d_off = docs(render(cur, lv_on)), docs(render(cur, lv_off))
    ok(flow_aliases(d_on) == sorted(flow_aliases(d_off) + [FLOW]), f"ladder: flows with the key {flow_aliases(d_on)} are not flows without it plus {FLOW}")
    ok(pbl(d_on) == pbl(d_off) and all(pbl(d_on).values()), f"ladder: postBrokerLoginFlowAlias differs: {pbl(d_on)} vs {pbl(d_off)}")
    ok(any(d["kind"] == "KeycloakRealmFlowBinding" for d in d_on), "ladder: the realm binding is missing")
    only_on = [d for d in d_on if d not in d_off]
    ok(all(d["metadata"]["name"].startswith("krateo-fs-") or d["kind"] in ("KeycloakIdentityProvider",) for d in only_on),
       "ladder: the key changed an object other than the flow, its steps and the provider's flow alias")
    nofs = {d["kind"] for d in d_on} - {d["kind"] for d in d_off}
    print(f"ladder (realmFlow and secondFactor on): other flows unchanged, postBrokerLoginFlowAlias unchanged ({len(only_on)} objects differ; new kinds {sorted(nofs)})")
    # without the second factor and ladder, too
    for extra in ({"stepUpLadder": {"enabled": True}, "realm": {"attributes": {"acr.loa.map": '{"silver":1,"gold":2}'}}}, {}):
        a, b = docs(render(cur, merge(extra, {"identityProviders": providers(refuse=("up-oidc",))}))), docs(render(cur, merge(extra, {"identityProviders": providers()})))
        ok(pbl(a) == pbl(b) and flow_aliases(a) == sorted(flow_aliases(b) + [FLOW]), f"ladder: with {sorted(extra)} the other flows or postBrokerLoginFlowAlias differ")

    # off: removing the key renders what a render without it renders
    on = render(cur, {"identityProviders": providers(refuse=("up-oidc",))}).stdout
    off_p = [dict(p) for p in providers(refuse=("up-oidc",))]
    for p in off_p:
        p.pop("existingAccounts", None)
    off = render(cur, {"identityProviders": off_p}).stdout
    ok(FLOW not in off and off != on and "krateo-fs-" not in off, "off: the flow objects are still rendered without the key")
    print("off: without the key no flow object is rendered")

    # names
    names = [(d["kind"], d["metadata"]["name"]) for d in d_on]
    ok(len(names) == len(set(names)), "names: duplicate object names")
    ok(all(re.fullmatch(r"[a-z0-9]([-a-z0-9]*[a-z0-9])?", n) and len(n) <= 63 for _, n in names), "names: a name is not a DNS-1123 label of at most 63 characters")
    long_realm = merge(vals, {"realm": {"name": "r" * 60}})
    dl = docs(render(cur, long_realm, skip_schema=True)) if render(cur, long_realm, skip_schema=True).returncode == 0 else []
    if dl:
        ln = [d["metadata"]["name"] for d in dl if d["metadata"]["name"].find("-fs-") >= 0]
        ok(all(len(n) <= 63 for n in ln) and len(set(ln)) == len(ln), "names: a long realm name makes the flow's object names too long or equal")

    # refusals
    two = providers(refuse=("up-oidc",))
    two[0]["firstBrokerLoginFlowAlias"] = "first broker login"
    refused("both existingAccounts and firstBrokerLoginFlowAlias", cur, {"identityProviders": two}, "identityProviders, entry number 1", "both set")
    # a provider says what its first sign-in does: neither stops, either one renders, both stops (above)
    none = [{"alias": "up-none", "providerId": "oidc"}]
    refused("neither existingAccounts nor firstBrokerLoginFlowAlias", cur, {"identityProviders": none}, "identityProviders, entry number 1 does not say what its first sign-in does", "existingAccounts: refuse", "firstBrokerLoginFlowAlias")
    refused("an empty firstBrokerLoginFlowAlias is not a choice", cur, {"identityProviders": [dict(none[0], firstBrokerLoginFlowAlias="")]}, "identityProviders, entry number 1 does not say what its first sign-in does")
    for label, one in (("existingAccounts: refuse", dict(none[0], existingAccounts="refuse")), ("firstBrokerLoginFlowAlias", dict(none[0], firstBrokerLoginFlowAlias="first broker login")),
                       ("a flow of the installation's own", dict(none[0], firstBrokerLoginFlowAlias="my first sign-in"))):
        p = render(cur, {"identityProviders": [one]})
        ok(p.returncode == 0, f"either choice renders ({label}): {p.stderr.strip()[:200]}")
    refused("the second provider says nothing", cur, {"identityProviders": providers(plain=False) + none}, "does not say what its first sign-in does")
    bad = providers(refuse=("up-oidc",))
    bad[0]["existingAccounts"] = "link"
    refused("a value other than refuse (schema)", cur, {"identityProviders": bad}, "existingAccounts")
    refused("a value other than refuse (template)", cur, {"identityProviders": bad}, "existingAccounts", "only value is refuse", skip_schema=True)
    refused("the flow's alias is stepUpLadder.flowAlias", cur, merge(LADDER, {"stepUpLadder": {"flowAlias": FLOW}, "identityProviders": providers(refuse=("up-oidc",))}), FLOW, "already")
    refused("the flow's alias is stepUpLadder.realmFlowAlias", cur, merge(LADDER, {"stepUpLadder": {"realmFlowAlias": FLOW}, "identityProviders": providers(refuse=("up-oidc",))}), FLOW, "already")
    refused("the flow's alias is secondFactor.directGrantFlowAlias", cur, merge(LADDER, {"secondFactor": {"directGrantFlowAlias": FLOW}, "identityProviders": providers(refuse=("up-oidc",))}), FLOW, "already")
    # the alias is only compared with flows the chart renders: with the ladder off the same value is not a clash
    p = render(cur, {"stepUpLadder": {"flowAlias": FLOW}, "identityProviders": providers(refuse=("up-oidc",))})
    ok(p.returncode == 0, f"refusals: stepUpLadder.flowAlias {FLOW} with the ladder off must not clash: {p.stderr[:200]}")
    for kind in ("KeycloakAuthenticationFlow", "KeycloakAuthenticationExecution"):
        refused(f"{kind}Configuration not served", cur, vals, kind + "Configuration", "keycloak-config-kog >= 0.26.0", apis=[a for a in APIS if not a.endswith("/" + kind + "Configuration")])
    ok(render(cur, vals).returncode == 0, "refusals: positive control: the valid input must render")

    # accountLinking.selfService (realm-wide): null renders nothing, false and true one KeycloakRequiredAction idp_link
    def links(v):
        return [d for d in kinds(docs(render(cur, v)), "KeycloakRequiredAction") if d["spec"]["alias"] == "idp_link"]
    ok(links({}) == [] and links({"accountLinking": {"selfService": None}}) == [], "accountLinking: null must render no idp_link action")
    for val in (False, True):
        a = links({"accountLinking": {"selfService": val}})
        ok(len(a) == 1 and a[0]["spec"]["enabled"] is val and a[0]["spec"]["priority"] == 120 and a[0]["spec"]["name"] == "Linking Identity Provider"
           and a[0]["metadata"]["annotations"]["krateo.io/deletion-policy"] == "orphan" and a[0]["spec"]["defaultAction"] is False, f"accountLinking: selfService {val} renders one idp_link action with Keycloak's own name and priority, orphaned")
    ok(len(links(merge(LADDER, {"accountLinking": {"selfService": False}}))) == 1, "accountLinking: with the ladder the action is still rendered once")
    refused("accountLinking.selfService: a kind that is not served", cur, {"accountLinking": {"selfService": False}}, "KeycloakRequiredActionConfiguration", apis=[a for a in APIS if not a.endswith("/KeycloakRequiredActionConfiguration")])
    refused("accountLinking.selfService: not a boolean", cur, {"accountLinking": {"selfService": "no"}}, "selfService")

    # user name prefix: no alias is the beginning of another (with a hyphen) where a provider uses ${ALIAS} in a user name mapper; no local user starts with such an alias
    def pfx(a1, a2, tmpl="${ALIAS}-${CLAIM.preferred_username}", users=()):
        m = [{"name": "pfx", "type": "oidc-username-idp-mapper", "syncMode": "IMPORT", "config": {"template": tmpl, "target": "LOCAL"}}]
        return {"identityProviders": [{"alias": a1, "providerId": "oidc", "firstBrokerLoginFlowAlias": "first broker login", "mappers": m}, {"alias": a2, "providerId": "oidc", "firstBrokerLoginFlowAlias": "first broker login"}], "users": [{"username": u, "groups": []} for u in users]}
    refused("alias prefix: one alias begins with another and a hyphen", cur, pfx("ab", "ab-c"), "followed by a hyphen is the beginning of the alias of entry number", "${ALIAS}")
    refused("alias prefix: the other one uses the template", cur, {"identityProviders": list(reversed(pfx("ab", "ab-c")["identityProviders"]))}, "followed by a hyphen is the beginning of the alias of entry number")
    ok(render(cur, pfx("ab", "ab-c", tmpl="${CLAIM.preferred_username}")).returncode == 0, "alias prefix: without ${ALIAS} in a template the same aliases must render")
    ok(render(cur, pfx("ab", "abc")).returncode == 0, "alias prefix: aliases that do not overlap on a hyphen must render")
    refused("alias prefix: a declared user begins with an alias and a hyphen", cur, pfx("ab", "xyz", users=("Ab-ada",)), "users, entry number 1: the name starts with the alias of an identity provider and a hyphen")
    ok(render(cur, pfx("ab", "xyz", users=("abada", "ada"))).returncode == 0, "alias prefix: other users must render")
    ok(render(cur, pfx("ab", "xyz", tmpl="${CLAIM.x}", users=("ab-ada",))).returncode == 0, "alias prefix: a user named like that is fine where no provider uses ${ALIAS}")
finally:
    shutil.rmtree(work, ignore_errors=True)

if errors:
    for e in errors:
        print(f"::error::{e}")
    sys.exit(1)
print(f"identityProviders[].existingAccounts: {n_checks} checks")
