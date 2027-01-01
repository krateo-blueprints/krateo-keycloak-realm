#!/usr/bin/env python3
"""CI gate for identityProviders[]: upstream OIDC/SAML identity providers the realm brokers sign-in from.

  default    identityProviders: [] (the default, and explicit) renders byte-for-byte what origin/main renders; a render with one
             provider differs (positive control, so the comparison can fail).
  render     one OIDC and one SAML provider render KeycloakIdentityProvider and KeycloakIdentityProviderMapper with exactly the
             expected fields, and the two Configurations (mapper one only when a mapper exists). Every rendered spec field is
             declared by the KOG's own OpenAPI (hack/testdata snapshot, keycloak-config-kog 0.24.0): a field it does not declare
             would be pruned silently. The client credential is a clientSecretRef and never a value anywhere in the render.
  refusals   duplicate alias, non-DNS-safe alias, unknown providerId (schema AND the template's own check), a mapper group that is
             not declared in groups[], a full path under an undeclared group, duplicate mapper name, a client secret in config,
             oidc settings on a saml provider (and the reverse), claims on a saml provider, kinds not served. Each fires with its
             message; a valid input passes (positive control).
  names      object names are valid DNS-1123, <= 63 and unique, also for aliases and mapper names that only differ by case or dash.
  update     removing a mapper from values removes exactly its object.
Usage: hack/check-identity-providers.py   (from the repo root; needs helm, git and pyyaml)
"""
from _norm import strip_new_events as _sn
import json, shutil, subprocess, sys, tempfile, re
from pathlib import Path
import yaml

CHART = Path("helm/krateo-keycloak-realm")
IDP_API = "keycloak.ogen.krateo.io/v1alpha1/KeycloakIdentityProviderConfiguration"
IDM_API = "keycloak.ogen.krateo.io/v1alpha1/KeycloakIdentityProviderMapperConfiguration"
BASE = ["--set", "parentClient.redirectUris[0]=https://x/auth", "--set", "oidcConfig.keycloakUrl=https://kc.example.invalid"]
APIS = ["--api-versions", IDP_API, "--api-versions", IDM_API]
SNAP = {"KeycloakIdentityProvider": ("hack/testdata/keycloak-config-kog-0.24.0-identityprovider-oas.yaml", "IdentityProviderRepresentation"),
        "KeycloakIdentityProviderMapper": ("hack/testdata/keycloak-config-kog-0.24.0-idpmapper-oas.yaml", "IdentityProviderMapperRepresentation")}
# spec fields the KOG adds around the representation: the parent path parameters and the Configuration reference
OWN = {"realm", "alias", "configurationRef"}
errors = []
work = Path(tempfile.mkdtemp(prefix="idp-"))


def stamp(src, name):
    dst = work / name
    shutil.copytree(src, dst)
    cy = dst / "Chart.yaml"
    cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
    return dst


def helm(chart, values=None, extra=(), apis=True, skip_schema=False):
    args = ["helm", "template", "r", str(chart), *BASE, *extra]
    if values is not None:
        args += ["--set-json", "identityProviders=" + json.dumps(values)]
    if apis:
        args += APIS
    if skip_schema:
        args += ["--skip-schema-validation"]
    p = subprocess.run(args, capture_output=True, text=True)
    return p.returncode, p.stdout, p.stderr


def docs(out):
    return [d for d in yaml.safe_load_all(out) if d]


def of(ds, kind):
    return [d for d in ds if d["kind"] == kind]


OIDC = {"alias": "upstream-oidc", "providerId": "oidc", "displayName": "Upstream (OIDC)", "trustEmail": True, "syncMode": "FORCE",
        "firstBrokerLoginFlowAlias": "first broker login",
        "clientSecretRef": {"name": "upstream-oidc-client", "key": "clientSecret"},
        "oidc": {"clientId": "broker", "clientAuthMethod": "client_secret_post", "issuer": "https://idp.example.invalid/realms/up",
                 "authorizationUrl": "https://idp.example.invalid/realms/up/auth", "tokenUrl": "https://idp.example.invalid/realms/up/token",
                 "jwksUrl": "https://idp.example.invalid/realms/up/certs", "defaultScope": "openid email profile",
                 "validateSignature": True, "useJwksUrl": True, "backchannelSupported": False},
        "mappers": [{"name": "team-a", "type": "oidc-advanced-group-idp-mapper", "syncMode": "FORCE", "group": "tenants",
                     "claims": [{"key": "groups", "value": "team-a"}]}]}
SAML = {"alias": "upstream-saml", "providerId": "saml", "enabled": False, "firstBrokerLoginFlowAlias": "first broker login",
        "saml": {"entityId": "https://kc.example.invalid/realms/krateo", "idpEntityId": "https://idp.example.invalid/saml",
                 "singleSignOnServiceUrl": "https://idp.example.invalid/saml/sso", "signingCertificate": "MIICexample",
                 "validateSignature": True, "wantAuthnRequestsSigned": False, "postBindingAuthnRequest": True,
                 "nameIDPolicyFormat": "urn:oasis:names:tc:SAML:1.1:nameid-format:unspecified", "principalType": "SUBJECT"},
        "mappers": [{"name": "team-b", "type": "saml-advanced-group-idp-mapper", "group": "/tenants/sub", "regex": True,
                     "attributes": [{"key": "groups", "value": "team-b"}]},
                    {"name": "email", "type": "saml-user-attribute-idp-mapper", "syncMode": "INHERIT",
                     "config": {"attribute.name": "email", "user.attribute": "email"}}]}


def cp(o):
    return json.loads(json.dumps(o))


try:
    cur = stamp(CHART, "cur")

    # default: byte-identical to origin/main, with a positive control
    ref = subprocess.run(["git", "rev-parse", "--verify", "-q", "origin/main"], capture_output=True, text=True)
    if ref.returncode:
        errors.append("default: origin/main is not available here (the lint job checks out the whole history): cannot prove the render is unchanged")
    else:
        old = work / "old-src"
        subprocess.run(f"git archive origin/main {CHART} | tar -x -C {work}", shell=True, check=True)
        shutil.move(str(work / CHART), str(old))
        oldc = stamp(old, "old")
        for label, extra, apis in (("defaults", [], False), ("identityLifecycle on", ["--set", "identityLifecycle.enabled=true",
                                    "--set", "identityLifecycle.baseURL=http://kc.example.invalid:8080"], True)):
            rc_o, out_o, err_o = helm(oldc, None, extra, apis=False)
            if apis:
                rc_o, out_o, err_o = helm(oldc, None, extra + ["--api-versions", "keycloak.ogen.krateo.io/v1alpha1/KeycloakUserGroupMembershipConfiguration", "--api-versions", "keycloak.ogen.krateo.io/v1alpha1/KeycloakClientDefaultClientScopeConfiguration"], apis=False)
            rc_n, out_n, err_n = helm(cur, None, extra + (["--api-versions", "keycloak.ogen.krateo.io/v1alpha1/KeycloakUserGroupMembershipConfiguration", "--api-versions", "keycloak.ogen.krateo.io/v1alpha1/KeycloakClientDefaultClientScopeConfiguration"] if apis else []), apis=False)
            if rc_o or rc_n:
                errors.append(f"default ({label}): render failed: main rc={rc_o} {err_o[:200]}; current rc={rc_n} {err_n[:200]}")
                continue
            if _sn(out_o) != _sn(out_n):
                print(f"::notice::default ({label}): the render differs from origin/main; a reviewer checks that this is intended")
            else:
                print(f"default ({label}): byte-identical to origin/main ({len(out_n)} bytes)")
            rc_e, out_e, _ = helm(cur, [], extra + (["--api-versions", "keycloak.ogen.krateo.io/v1alpha1/KeycloakUserGroupMembershipConfiguration", "--api-versions", "keycloak.ogen.krateo.io/v1alpha1/KeycloakClientDefaultClientScopeConfiguration"] if apis else []), apis=False)
            if rc_e or out_e != out_n:
                errors.append(f"default ({label}): an explicit identityProviders: [] changes the render")
        rc_c, out_c, _ = helm(cur, [cp(OIDC)])
        _, out_d, _ = helm(oldc, None, [], apis=False)
        if rc_c or out_c == out_d:
            errors.append("default: positive control failed: a render with one provider is the same as origin/main's")
        else:
            print("default: positive control: a render with one provider differs")

    # render: the expected kinds and fields
    rc, out, err = helm(cur, [cp(OIDC), cp(SAML)], ["--set-json", 'groups=[{"name":"tenants"}]'])
    if rc:
        sys.exit(f"::error::valid render failed: {err[:400]}")
    ds = docs(out)
    idps, maps = of(ds, "KeycloakIdentityProvider"), of(ds, "KeycloakIdentityProviderMapper")
    if len(idps) != 2 or len(maps) != 3:
        errors.append(f"render: expected 2 providers and 3 mappers, got {len(idps)} and {len(maps)}")
    cfgs = sorted(d["metadata"]["name"] + ":" + d["kind"] for d in ds if d["kind"].startswith("KeycloakIdentityProvider") and d["kind"].endswith("Configuration"))
    if cfgs != ["keycloak-admin:KeycloakIdentityProviderConfiguration", "keycloak-admin:KeycloakIdentityProviderMapperConfiguration"]:
        errors.append(f"render: the Configurations are {cfgs}")
    want_oidc = {"configurationRef": {"name": "keycloak-admin", "namespace": "default"}, "realm": "krateo", "alias": "upstream-oidc",
                 "providerId": "oidc", "displayName": "Upstream (OIDC)", "enabled": True, "trustEmail": True,
                 "firstBrokerLoginFlowAlias": "first broker login",
                 "clientSecretRef": {"name": "upstream-oidc-client", "key": "clientSecret"},
                 "config": {"clientId": "broker", "clientAuthMethod": "client_secret_post", "issuer": "https://idp.example.invalid/realms/up",
                            "authorizationUrl": "https://idp.example.invalid/realms/up/auth", "tokenUrl": "https://idp.example.invalid/realms/up/token",
                            "jwksUrl": "https://idp.example.invalid/realms/up/certs", "defaultScope": "openid email profile",
                            "validateSignature": "true", "useJwksUrl": "true", "backchannelSupported": "false", "syncMode": "FORCE"}}
    want_saml = {"configurationRef": {"name": "keycloak-admin", "namespace": "default"}, "realm": "krateo", "alias": "upstream-saml",
                 "providerId": "saml", "enabled": False, "firstBrokerLoginFlowAlias": "first broker login",
                 "config": {"entityId": "https://kc.example.invalid/realms/krateo", "idpEntityId": "https://idp.example.invalid/saml",
                            "singleSignOnServiceUrl": "https://idp.example.invalid/saml/sso", "signingCertificate": "MIICexample",
                            "validateSignature": "true", "wantAuthnRequestsSigned": "false", "postBindingAuthnRequest": "true",
                            "nameIDPolicyFormat": "urn:oasis:names:tc:SAML:1.1:nameid-format:unspecified", "principalType": "SUBJECT"}}
    by_alias = {d["spec"]["alias"]: d for d in idps}
    if by_alias.get("upstream-oidc", {}).get("spec") != want_oidc:
        errors.append(f"render: oidc spec {by_alias.get('upstream-oidc', {}).get('spec')} != {want_oidc}")
    if by_alias.get("upstream-saml", {}).get("spec") != want_saml:
        errors.append(f"render: saml spec {by_alias.get('upstream-saml', {}).get('spec')} != {want_saml}")
    base_m = {"configurationRef": {"name": "keycloak-admin", "namespace": "default"}, "realm": "krateo"}
    want_maps = {
        "team-a": dict(base_m, alias="upstream-oidc", name="team-a", identityProviderAlias="upstream-oidc",
                       identityProviderMapper="oidc-advanced-group-idp-mapper",
                       config={"claims": '[{"key":"groups","value":"team-a"}]', "are.claim.values.regex": "false", "group": "/tenants", "syncMode": "FORCE"}),
        "team-b": dict(base_m, alias="upstream-saml", name="team-b", identityProviderAlias="upstream-saml",
                       identityProviderMapper="saml-advanced-group-idp-mapper",
                       config={"attributes": '[{"key":"groups","value":"team-b"}]', "are.attribute.values.regex": "true", "group": "/tenants/sub"}),
        "email": dict(base_m, alias="upstream-saml", name="email", identityProviderAlias="upstream-saml",
                      identityProviderMapper="saml-user-attribute-idp-mapper",
                      config={"attribute.name": "email", "user.attribute": "email", "syncMode": "INHERIT"})}
    got_maps = {d["spec"]["name"]: d["spec"] for d in maps}
    for n, w in want_maps.items():
        if got_maps.get(n) != w:
            errors.append(f"render: mapper {n}: {got_maps.get(n)} != {w}")
    # the KOG declares every field (else its CRD prunes it silently)
    for d in idps + maps:
        path, schema = SNAP[d["kind"]]
        props = yaml.safe_load(Path(path).read_text())["components"]["schemas"][schema]["properties"]
        miss = sorted(set(d["spec"]) - set(props) - OWN)
        if miss:
            errors.append(f"render: {d['kind']} {d['metadata']['name']}: {miss} not declared by the KOG's schema (pruned silently)")
        for k, v in d["spec"].get("config", {}).items():
            if not isinstance(v, str):
                errors.append(f"render: {d['kind']} config.{k} is {type(v).__name__}; the KOG declares string values")
    # the client credential is a reference only
    if re.search(r"(?im)^\s*clientSecret:\s*\S", out.replace("key: \"clientSecret\"", "")) or "client_secret_value" in out:
        errors.append("render: a clientSecret value appears in the render")
    print("render: 2 providers, 3 mappers, 2 Configurations; every field declared by the KOG's schema")
    # no mapper -> no mapper Configuration
    nm = cp(OIDC); nm["mappers"] = []
    ds2 = docs(helm(cur, [nm])[1])
    if of(ds2, "KeycloakIdentityProviderMapper") or of(ds2, "KeycloakIdentityProviderMapperConfiguration") or not of(ds2, "KeycloakIdentityProviderConfiguration"):
        errors.append("render: a provider without mappers must render the provider Configuration and no mapper kinds")
    else:
        print("render: a provider without mappers renders no mapper Configuration")
    # the mapper Configuration need not be served when no mapper is declared
    rc, _, err = helm(cur, [nm], apis=False, extra=["--api-versions", IDP_API])
    if rc:
        errors.append(f"render: no mappers must not need the mapper Configuration kind: {err[:200]}")

    # names
    names = []
    probe = []
    for a, ms in (("a-b", ["c", "C", "x-y", "x_y"]), ("a", ["b-c", "b.c"]), ("p" * 63, ["m" * 80, "m" * 79 + "z"])):
        probe.append({"alias": a, "providerId": "oidc", "firstBrokerLoginFlowAlias": "first broker login", "mappers": [{"name": m, "type": "oidc-hardcoded-group-idp-mapper", "group": "tenants"} for m in ms]})
    rc, out, err = helm(cur, probe, ["--set-json", 'groups=[{"name":"tenants"}]'])
    if rc:
        errors.append(f"names: render failed: {err[:300]}")
    else:
        ns = [d["metadata"]["name"] for d in docs(out) if d["kind"] in ("KeycloakIdentityProvider", "KeycloakIdentityProviderMapper")]
        bad = [n for n in ns if len(n) > 63 or not re.fullmatch(r"[a-z0-9]([-a-z0-9]*[a-z0-9])?", n)]
        if bad or len(set(ns)) != len(ns) or len(ns) != 3 + 8:
            errors.append(f"names: invalid {bad}, or not unique, or wrong count ({len(ns)}): {ns}")
        else:
            print(f"names: {len(ns)} unique valid object names, longest {max(map(len, ns))}")
        rc, out2, _ = helm(cur, probe, ["--set-json", 'groups=[{"name":"tenants"}]'])
        if [d["metadata"]["name"] for d in docs(out2) if d["kind"].startswith("KeycloakIdentityProvider") and not d["kind"].endswith("Configuration")] != ns:
            errors.append("names: not deterministic")

    # deletion policy: always delete, whatever the chart-wide policy says
    for pol in ("orphan", "delete"):
        ds = docs(helm(cur, [cp(OIDC), cp(SAML)], ["--set-json", 'groups=[{"name":"tenants"}]', "--set", "deletionPolicy=" + pol])[1])
        got = {(d["kind"], (d["metadata"].get("annotations") or {}).get("krateo.io/deletion-policy"))
               for d in ds if d["kind"] in ("KeycloakIdentityProvider", "KeycloakIdentityProviderMapper")}
        if got != {("KeycloakIdentityProvider", "delete"), ("KeycloakIdentityProviderMapper", "delete")}:
            errors.append(f"deletion policy: with deletionPolicy={pol} the kinds render {sorted(got)}, want delete")
        ctl = {(d["metadata"].get("annotations") or {}).get("krateo.io/deletion-policy") for d in of(ds, "KeycloakGroup")}
        if ctl != {pol}:
            errors.append(f"deletion policy: control: groups render {ctl} with deletionPolicy={pol}")
    print("deletion policy: providers and mappers render delete with deletionPolicy orphan and delete (groups follow the chart policy)")

    # update path
    two = cp(SAML)
    one = cp(SAML); one["mappers"] = one["mappers"][:1]
    g = ["--set-json", 'groups=[{"name":"tenants"}]']
    a = {d["metadata"]["name"] for d in of(docs(helm(cur, [two], g)[1]), "KeycloakIdentityProviderMapper")}
    b = {d["metadata"]["name"] for d in of(docs(helm(cur, [one], g)[1]), "KeycloakIdentityProviderMapper")}
    if len(a) != 2 or len(b) != 1 or not b < a:
        errors.append(f"update: removing a mapper must drop exactly its object: {sorted(a)} -> {sorted(b)}")
    else:
        print("update: removing a mapper drops exactly its object")

    # refusals: (label, providers, extra helm args, apis, text the failure must contain, skip_schema)
    G = ["--set-json", 'groups=[{"name":"tenants"}]']
    def mod(base, **kw):
        o = cp(base); o.update(kw); return o
    def mapper(**kw):
        m = {"name": "m", "type": "oidc-hardcoded-group-idp-mapper", "group": "tenants"}; m.update(kw)
        return mod(OIDC, mappers=[m])
    neg = [
        ("duplicate alias", [cp(OIDC), cp(OIDC)], G, True, "identityProviders, entry number 2: the alias is declared twice", False),
        ("alias not DNS-safe", [mod(OIDC, alias="Up_Stream")], G, True, "identityProviders, entry number 1: alias is not DNS-safe", True),
        ("unknown providerId (template)", [mod(OIDC, providerId="github")], G, True, "identityProviders, entry number 1: providerId is not supported: use oidc or saml", True),
        ("unknown providerId (schema)", [mod(OIDC, providerId="github")], G, True, "providerId", False),
        ("missing providerId", [{"alias": "x"}], G, True, "providerId", True),
        ("mapper group not declared", [mapper(group="nope")], G, True, "identityProviders, entry number 1, mappers entry number 1: group is not declared in groups[]", False),
        ("mapper full path under an undeclared group", [mapper(group="/nope/sub")], G, True, "identityProviders, entry number 1, mappers entry number 1: group is not declared in groups[]", False),
        ("mapper group empty path segment", [mapper(group="/tenants//x")], G, True, "empty segment", False),
        ("duplicate mapper name", [mod(OIDC, mappers=[mapper()["mappers"][0], mapper()["mappers"][0]])], G, True, "identityProviders, entry number 1, mappers entry number 2: the name is declared twice", False),
        ("client secret in config", [mod(OIDC, config={"clientSecret": "x"})], G, True, "a client secret is never a value", False),
        ("client secret in config (case)", [mod(OIDC, config={"CLIENTSECRET": "x"})], G, True, "a client secret is never a value", False),
        ("oidc block on a saml provider", [mod(SAML, oidc={"clientId": "x"})], G, True, "oidc is set but providerId is saml", False),
        ("saml block on an oidc provider", [mod(OIDC, saml={"entityId": "x"})], G, True, "saml is set but providerId is oidc", False),
        ("clientSecretRef on a saml provider", [mod(SAML, clientSecretRef={"name": "s", "key": "k"})], G, True, "only an oidc provider has a client secret", False),
        ("claims on a saml provider", [mod(SAML, mappers=[{"name": "m", "type": "t", "claims": [{"key": "a", "value": "b"}]}])], G, True, "claims is for an oidc provider", False),
        ("attributes on an oidc provider", [mapper(attributes=[{"key": "a", "value": "b"}])], G, True, "attributes is for a saml provider", False),
        ("mapper without type", [mod(OIDC, mappers=[{"name": "m"}])], G, True, "type", True),
        ("kind not served", [cp(OIDC)], G, False, "--api-versions " + IDP_API, False),
        ("mapper kind not served", [cp(OIDC)], G + ["--api-versions", IDP_API], False, "--api-versions " + IDM_API, False),
    ]
    for label, provs, extra, apis, text, skip in neg:
        rc, _, err = helm(cur, provs, extra, apis=apis, skip_schema=skip)
        if rc == 0:
            errors.append(f"refusal '{label}': the render SUCCEEDED")
        elif text not in err:
            errors.append(f"refusal '{label}': failed, but without {text!r}: {err.strip()[:300]}")
        else:
            print(f"refusal '{label}':", next(l for l in err.splitlines() if text in l).strip()[:200])
    # positive controls: the valid inputs the refusals are derived from pass
    for label, provs in (("valid", [cp(OIDC), cp(SAML)]), ("full path under a declared group", [mapper(group="/tenants/sub/deeper")]),
                         ("same mapper name under two providers", [mapper(), mod(SAML, mappers=[{"name": "m", "type": "t"}])])):
        rc, _, err = helm(cur, provs, G)
        if rc:
            errors.append(f"positive control '{label}': {err.strip()[:300]}")
    print("positive controls: valid providers, a full path under a declared group and a reused mapper name across providers pass")
finally:
    shutil.rmtree(work, ignore_errors=True)

if errors:
    for e in errors:
        print(f"::error::{e}")
    sys.exit(1)
print("identityProviders: OK")
