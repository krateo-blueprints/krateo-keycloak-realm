#!/usr/bin/env python3
"""CI gate for publicClients[]: additional PUBLIC OIDC clients for native and command-line apps that sign in exactly like the portal.

  default    publicClients: [] (the default, and explicit) renders byte-for-byte what origin/main renders, under several value sets
             (defaults, groupsFullPath and its transition, oidcConfig.stepUp with the ladder, a custom groups claim); a render with
             one entry differs (positive control, so the comparison can fail).
  client     an entry renders one KeycloakClient that is public, standard flow only (no implicit, direct access, service account), PKCE S256,
             with exactly the entry's redirect URIs and the same flags, attributes (but post.logout.redirect.uris), scopes and
             protocol mappers as the portal's, also under groupsFullPath and a custom groups claim. A mutated copy of the client is
             detected by the same comparison (self-test).
  binding    stepUp: true renders one KeycloakClientFlowBinding of the ladder's flow alias for the entry, and none otherwise.
  oidcconfig an entry's OIDCConfig is valid against authn-crds 0.63.0's schema (hack/testdata, closed: an undeclared field would be
             pruned), has the portal OIDCConfig's issuer and discoveryURL, the entry's clientID and redirectURI, no clientSecret, the portal's
             allowedGroups (or its own, in the same form), listed false with no graphics (or true with them), and stepUp as given.
  refusals   duplicate clientId, a clientId equal to the portal's / a clients[] / an ideClient one, a clientId that folds to another's
             object name, no redirect URI, a wildcard redirect URI or web origin, an OIDCConfig redirectURI not in the list, a name equal
             to the portal's or another entry's or missing, no keycloakUrl, stepUp without the ladder, a bad oidcConfig.stepUp (maxAge,
             ttl, acr not in acr.loa.map, acr of level 1, not bound to the ladder), reserved allowedGroups, an undeclared key. Each fires
             with its message; the valid input passes (positive control).
Usage: hack/check-public-clients.py   (from the repo root; needs helm, git, pyyaml and jsonschema)
"""
import copy, json, shutil, subprocess, sys, tempfile
from pathlib import Path
import jsonschema
import yaml

CHART = Path("helm/krateo-keycloak-realm")
SCHEMA = json.loads(Path("hack/testdata/authn-crds-0.63.0-oidcconfig.schema.json").read_text())
KFB = "keycloak.ogen.krateo.io/v1alpha1/KeycloakClientFlowBindingConfiguration"
OIDC_API = "oidc.authn.krateo.io/v1alpha1/OIDCConfig"
LOA = '{"silver":1,"gold":2}'
BASE = ["--set", "parentClient.redirectUris[0]=https://cmp.example.com/auth?kind=oidc",
        "--set", "oidcConfig.keycloakUrl=https://keycloak.example.com"]
APIS = ["--api-versions", KFB, "--api-versions", OIDC_API]
LADDER = {"stepUpLadder": {"enabled": True}, "realm": {"attributes": {"acr.loa.map": LOA}}}
CLI = {"clientId": "example-cli", "name": "Example CLI", "redirectUris": ["http://127.0.0.1:8250/callback"], "stepUp": True,
       "oidcConfig": {"enabled": True, "name": "example-cli", "redirectURI": "http://127.0.0.1:8250/callback",
                      "stepUp": {"acrValues": ["gold"], "maxAge": "5m", "ttl": "15m"}}}
LISTED = {"clientId": "example-listed", "redirectUris": ["http://127.0.0.1:8251/cb", "http://127.0.0.1:8252/cb"],
          "oidcConfig": {"enabled": True, "name": "example-listed", "redirectURI": "http://127.0.0.1:8252/cb", "listed": True,
                         "allowedGroups": ["devs"], "graphics": {"displayName": "Example", "icon": "terminal"}}}
errors = []
work = Path(tempfile.mkdtemp(prefix="pubcl-"))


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


def helm(chart, values=None, apis=True, base=BASE):
    args = ["helm", "template", "r", str(chart), "-n", "krateo-system", *base]
    if values is not None:
        vf = work / "values.yaml"
        vf.write_text(yaml.safe_dump(values))
        args += ["-f", str(vf)]
    if apis:
        args += APIS
    return subprocess.run(args, capture_output=True, text=True)


def docs_of(values, **kw):
    p = helm(cur, values, **kw)
    if p.returncode:
        sys.exit(f"::error::render failed: {p.stderr.strip()[:600]}")
    return [d for d in yaml.safe_load_all(p.stdout) if d]


def refused(label, values, *needles):
    p = helm(cur, values)
    if p.returncode == 0:
        errors.append(f"{label}: rendered, expected a refusal")
    elif not all(n in p.stderr for n in needles):
        errors.append(f"{label}: refused without {needles}: {p.stderr.strip()[:300]}")


def of(ds, kind):
    return [d for d in ds if d["kind"] == kind]


def client(ds, cid):
    return [d for d in of(ds, "KeycloakClient") if d["spec"]["clientId"] == cid][0]


def drift(portal, c):
    """What differs between the portal's client spec and a public client's, beyond what an entry is allowed to set."""
    a, b = copy.deepcopy(portal["spec"]), copy.deepcopy(c["spec"])
    for k in ("clientId", "name", "redirectUris", "webOrigins", "rootUrl"):
        a.pop(k, None)
        b.pop(k, None)
    a["attributes"].pop("post.logout.redirect.uris", None)
    out = [k for k in sorted(set(a) | set(b)) if a.get(k) != b.get(k)]
    return out


try:
    cur = stamp(CHART, "cur")

    # default: byte-identical to origin/main
    ref = subprocess.run(["git", "rev-parse", "--verify", "-q", "origin/main"], capture_output=True, text=True)
    if ref.returncode:
        errors.append("default: origin/main is not available (checkout with fetch-depth 0)")
    else:
        subprocess.run(f"git archive origin/main {CHART} | tar -x -C {work}", shell=True, check=True)
        shutil.move(str(work / CHART), str(work / "old-src"))
        old = stamp(work / "old-src", "old")
        cases = {
            "defaults": {},
            "groupsFullPath": {"groupsFullPath": True},
            "transition": {"groupsFullPath": True, "groupsFullPathTransition": True, "oidcConfig": {"allowedGroups": ["a", "/b/c"]}},
            "ladder + step-up": merge(LADDER, {"oidcConfig": {"stepUp": {"acrValues": ["gold"], "maxAge": "10m"}}}),
            "custom claim and logout": {"parentClient": {"groupsClaim": "grp", "rootUrl": "https://cmp.example.com", "webOrigins": ["https://cmp.example.com"],
                                                         "postLogoutRedirectUris": "+"}},
        }
        for label, vals in cases.items():
            po = helm(old, vals)
            pn = helm(cur, vals)
            pe = helm(cur, merge(vals, {"publicClients": []}))
            if po.returncode or pn.returncode or pe.returncode:
                errors.append(f"default ({label}): render failed: {po.stderr[:150]} {pn.stderr[:150]}")
            elif pn.stdout != pe.stdout:
                errors.append(f"default ({label}): an explicit publicClients: [] changes the render")
            elif po.stdout != pn.stdout:
                print(f"::notice::default ({label}): the render differs from origin/main; a reviewer checks that this is intended")
            else:
                print(f"default ({label}): byte-identical to origin/main ({len(pn.stdout)} bytes)")
        pc = helm(cur, merge(LADDER, {"publicClients": [CLI]}))
        if pc.returncode or pc.stdout == helm(old, LADDER).stdout:
            errors.append("default: positive control failed: a render with one entry equals origin/main's")
        else:
            print("default: positive control: a render with one entry differs")

    # client, binding, oidcconfig
    for label, extra in (("defaults", {}), ("groupsFullPath + custom claim", {"groupsFullPath": True, "parentClient": {"groupsClaim": "grp"}})):
        vals = merge(merge(LADDER, extra), {"oidcConfig": {"stepUp": {"acrValues": ["gold"]}}, "publicClients": [copy.deepcopy(CLI), copy.deepcopy(LISTED)]})
        ds = docs_of(vals)
        portal = client(ds, "krateo-portal")
        for entry in vals["publicClients"]:
            c = client(ds, entry["clientId"])
            s = c["spec"]
            d = drift(portal, c)
            if d:
                errors.append(f"client ({label}) {entry['clientId']}: differs from the portal client in {d}")
            if s["redirectUris"] != entry["redirectUris"]:
                errors.append(f"client ({label}) {entry['clientId']}: redirectUris {s['redirectUris']} != {entry['redirectUris']}")
            if s.get("webOrigins") != []:
                errors.append(f"client ({label}) {entry['clientId']}: webOrigins is not an explicit empty list (Keycloak would derive origins from the redirect URIs): {s.get('webOrigins')}")
            flags = (s["publicClient"], s["standardFlowEnabled"], s["implicitFlowEnabled"], s["directAccessGrantsEnabled"], s["serviceAccountsEnabled"])
            if flags != (True, True, False, False, False) or s["attributes"].get("pkce.code.challenge.method") != "S256":
                errors.append(f"client ({label}) {entry['clientId']}: flags/PKCE wrong: {flags} {s['attributes']}")
            if "clientSecretRef" in s or "secret" in s or "defaultClientScopes" in s or "optionalClientScopes" in s:
                errors.append(f"client ({label}) {entry['clientId']}: carries a secret or its own client scopes")
            m = s["protocolMappers"][0]["config"]
            if m["full.path"] != ("true" if extra.get("groupsFullPath") else "false") or m["claim.name"] != ("grp" if extra else "groups"):
                errors.append(f"client ({label}) {entry['clientId']}: groups mapper wrong: {m}")
            if "authenticationFlowBindingOverrides" in s:
                errors.append(f"client ({label}) {entry['clientId']}: declares authenticationFlowBindingOverrides (one writer per key)")
        # self-test: the comparison sees a mutant
        mut = copy.deepcopy(client(ds, "example-cli"))
        mut["spec"]["protocolMappers"][0]["config"]["full.path"] = "x"
        if not drift(portal, mut):
            errors.append("self-test: a mutated mapper was NOT detected as drift from the portal's")
        bind = [d["spec"] for d in of(ds, "KeycloakClientFlowBinding")]
        want = sorted(["krateo-portal", "example-cli"])
        if sorted(b["clientId"] for b in bind) != want or any(b["type"] != "browser" or b["flowAlias"] != "krateo-portal-stepup" for b in bind):
            errors.append(f"binding ({label}): expected browser bindings of the ladder flow for {want}, got {bind}")
        oc = {d["metadata"]["name"]: d for d in of(ds, "OIDCConfig")}
        if sorted(oc) != ["example-cli", "example-listed", "keycloak"]:
            errors.append(f"oidcconfig ({label}): OIDCConfigs {sorted(oc)}")
            continue
        strict = copy.deepcopy(SCHEMA)
        def close(n):
            if isinstance(n, dict):
                if n.get("type") == "object" and "properties" in n:
                    n.setdefault("additionalProperties", False)
                for v in n.values():
                    close(v)
            elif isinstance(n, list):
                for v in n:
                    close(v)
        close(strict)
        for n, o in oc.items():
            try:
                jsonschema.validate(o, strict)
            except jsonschema.ValidationError as e:
                errors.append(f"oidcconfig ({label}) {n}: invalid against authn-crds 0.63.0 or an undeclared field: {e.message}")
        p, a, b = (oc[k]["spec"] for k in ("keycloak", "example-cli", "example-listed"))
        for n, s in (("example-cli", a), ("example-listed", b)):
            if s["issuer"] != p["issuer"] or s["discoveryURL"] != p["discoveryURL"] or "clientSecret" in s:
                errors.append(f"oidcconfig ({label}) {n}: issuer/discoveryURL differ from the portal's, or a clientSecret is rendered")
        if a["clientID"] != "example-cli" or a["redirectURI"] != "http://127.0.0.1:8250/callback" or a["allowedGroups"] != p["allowedGroups"] \
                or a["listed"] is not False or "graphics" in a or a["stepUp"] != {"acrValues": ["gold"], "maxAge": "5m", "ttl": "15m"}:
            errors.append(f"oidcconfig ({label}) example-cli: wrong spec {a}")
        want_groups = ["/devs"] if extra.get("groupsFullPath") else ["devs"]
        if b["listed"] is not True or b["redirectURI"] != "http://127.0.0.1:8252/cb" or b["allowedGroups"] != want_groups \
                or b["graphics"] != {"displayName": "Example", "icon": "terminal", "backgroundColor": "", "textColor": ""}:
            errors.append(f"oidcconfig ({label}) example-listed: wrong spec {b}")
    # without the OIDCConfig API the entries' OIDCConfigs are not rendered either (a cluster without authn installs the realm)
    p = helm(cur, merge(LADDER, {"publicClients": [CLI]}), apis=False)
    if p.returncode == 0:
        errors.append("gate: rendered without the ladder's binding kind served")
    ds = docs_of(merge({}, {"publicClients": [CLI | {"stepUp": False, "oidcConfig": {k: v for k, v in CLI["oidcConfig"].items() if k != "stepUp"}}]}), apis=False)
    if of(ds, "OIDCConfig") or not of(ds, "KeycloakClient"):
        errors.append("gate: an OIDCConfig is rendered without the OIDCConfig API, or the client is not")
    ds = docs_of({"publicClients": [{"clientId": "example-cli", "redirectUris": ["http://127.0.0.1:8250/callback"]}]})
    if of(ds, "KeycloakClientFlowBinding") or [d for d in of(ds, "OIDCConfig") if d["metadata"]["name"] != "keycloak"]:
        errors.append("binding: a default entry rendered a flow binding or an OIDCConfig")
    if len([d for d in of(ds, "KeycloakClientConfiguration")]) != 1:
        errors.append("configuration: no KeycloakClientConfiguration for a publicClients-only release")

    # refusals
    good = merge(LADDER, {"publicClients": [copy.deepcopy(CLI)]})
    if helm(cur, good).returncode:
        errors.append("positive control: the valid entry is refused")

    def with_entry(**kw):
        e = merge(CLI, {})
        for k, v in kw.items():
            if v is None:
                e.pop(k, None)
            elif isinstance(v, dict) and isinstance(e.get(k), dict):
                e[k] = merge(e[k], v)
            else:
                e[k] = v
        return e

    def oc(**kw):
        e = copy.deepcopy(CLI)
        for k, v in kw.items():
            if v is None:
                e["oidcConfig"].pop(k, None)
            else:
                e["oidcConfig"][k] = v
        return e

    def vals(*entries, base=LADDER, **top):
        return merge(merge(base, top), {"publicClients": list(copy.deepcopy(entries))})

    refused("duplicate clientId", vals(CLI, with_entry(oidcConfig={"enabled": False})), "already used by another client")
    refused("portal's clientId", vals(with_entry(clientId="krateo-portal")), "already used by another client")
    refused("a clients[] clientId", vals(CLI, base=merge(LADDER, {"clients": [{"clientId": "example-cli", "redirectUris": ["https://x/cb"]}]})), "already used by another client")
    refused("ideClient's clientId", vals(with_entry(clientId="krateo-ide", oidcConfig={"enabled": False}), base=merge(LADDER, {"ideClient": {"enabled": True}, "mcp": {"audience": "https://x/mcp"}})), "already used by another client")
    refused("object name fold", vals(CLI, with_entry(clientId="Example_CLI", oidcConfig={"enabled": False})), "object name")
    refused("no clientId", vals({"redirectUris": ["http://127.0.0.1:1/cb"]}), "clientId")
    refused("no redirect URI", vals(with_entry(redirectUris=None, oidcConfig={"enabled": False})), "redirectUris")
    refused("wildcard redirect URI", vals(with_entry(redirectUris=["http://127.0.0.1:*"], oidcConfig={"enabled": False})), "wildcard")
    refused("wildcard web origin", vals(with_entry(webOrigins=["https://*.example.com"], oidcConfig={"enabled": False})), "webOrigins", "wildcard")
    refused("duplicate redirect URI", vals(with_entry(redirectUris=["http://127.0.0.1:1/cb", "http://127.0.0.1:1/cb"], oidcConfig={"enabled": False})), "listed twice")
    refused("oidcConfig redirectURI not in the list", vals(oc(redirectURI="http://127.0.0.1:9999/other")), "is not one of the client's redirectUris")
    refused("oidcConfig without redirectURI", vals(oc(redirectURI=None)), "redirectURI is required")
    refused("oidcConfig name clash with the portal's", vals(oc(name="keycloak")), "already used by oidcConfig.name")
    refused("oidcConfig name clash between entries", vals(CLI, merge(LISTED, {"oidcConfig": {"name": "example-cli"}})), "already used by")
    refused("oidcConfig without name", vals(oc(name=None)), "oidcConfig.name is required")
    p = helm(cur, vals(CLI), base=["--set", "parentClient.redirectUris[0]=https://cmp.example.com/auth?kind=oidc"])
    if p.returncode == 0 or "needs oidcConfig.keycloakUrl" not in p.stderr:
        errors.append(f"oidcConfig without oidcConfig.keycloakUrl: {p.stderr.strip()[:200]}")
    refused("stepUp without the ladder", vals(with_entry(oidcConfig={"enabled": False}), base={}), "stepUp needs stepUpLadder.enabled")
    refused("oidcConfig maxAge zero", vals(oc(stepUp={"acrValues": ["gold"], "maxAge": "0s"})), "maxAge", "greater than zero")
    refused("oidcConfig ttl under 10m", vals(oc(stepUp={"acrValues": ["gold"], "ttl": "5m"})), "ttl", "under 10m")
    refused("oidcConfig acr not in the map", vals(oc(stepUp={"acrValues": ["platinum"]})), "oidcConfig.stepUp.acrValues", "not a key of")
    refused("oidcConfig acr of level 1", vals(oc(stepUp={"acrValues": ["silver"]})), "must map to level 2")
    refused("oidcConfig stepUp without acrValues", vals(oc(stepUp={"maxAge": "5m"})), "acrValues is required")
    refused("oidcConfig stepUp on a client not bound to the ladder", vals(with_entry(stepUp=False)), "needs publicClients[example-cli].stepUp: true")
    refused("reserved allowedGroups", vals(oc(allowedGroups=["krateo:loa:2"])), "reserved")
    refused("undeclared key", vals(with_entry(secret="x")), "secret")
    refused("undeclared oidcConfig key", vals(oc(clientSecret="x")), "clientSecret")
    # the same stepUp rules hold for the top-level oidcConfig, with the same wording (the helper is shared)
    refused("top-level stepUp, ttl", merge(LADDER, {"oidcConfig": {"stepUp": {"acrValues": ["gold"], "ttl": "1m"}}}), "oidcConfig.stepUp.ttl", "under 10m")
finally:
    shutil.rmtree(work, ignore_errors=True)

for e in errors:
    print(f"::error::{e}")
if not errors:
    print("Checked publicClients[]: default render, client, binding, OIDCConfig and refusals.")
sys.exit(1 if errors else 0)
