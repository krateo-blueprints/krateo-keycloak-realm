#!/usr/bin/env python3
"""CI gate for realm.internationalization and graphics.displayNameKey: the sign-in languages of the realm, and the key the portal translates a
sign-in button with.

  default    nothing set renders byte for byte what the merge base with origin/main renders (plain, and with the portal OIDCConfig and a listed
             public client); a render with the keys set differs (positive control).
  render     enabled / supportedLocales / defaultLocale reach the KeycloakRealm spec only when set; enabled false is a declaration; the three
             alone do not drag the other keys in.
  refusals   enabled true without a locale, a defaultLocale that is not in the list, a locale listed twice, a malformed code, a value too long: each
             fails with its plain sentence; a valid input passes (positive control).
  crd        supportedLocales is refused where the installed KeycloakRealm CRD lacks it (the message names the release, written in ONE place:
             kr.kogSupportedLocalesFloor) and accepted where it declares it; displayNameKey likewise against the OIDCConfig CRD.
  graphics   displayNameKey reaches the portal OIDCConfig and a listed public client's OIDCConfig only when set.
  schema     no if/then/anyOf/oneOf/not in the values schema; every string of the new keys has maxLength; values.yaml equals files/values.defaults.yaml.
Usage: hack/check-internationalization.py   (from the repo root; needs helm, git and pyyaml)
"""
from _norm import strip_new_events as _sn
import copy, json, re, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

CHART = Path("helm/krateo-keycloak-realm")
OIDC_API = "oidc.authn.krateo.io/v1alpha1/OIDCConfig"
BASE = ["--set", "parentClient.redirectUris[0]=https://cmp.example.com/auth?kind=oidc", "--set", "oidcConfig.keycloakUrl=https://keycloak.example.com",
        "-n", "krateo-system"]
LISTED = {"clientId": "example-listed", "redirectUris": ["http://127.0.0.1:8251/cb"],
          "oidcConfig": {"enabled": True, "name": "example-listed", "redirectURI": "http://127.0.0.1:8251/cb", "listed": True,
                         "graphics": {"displayName": "Example", "icon": "terminal"}}}
errors = []
work = Path(tempfile.mkdtemp(prefix="i18n-"))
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


def render(chart, values=None):
    args = ["helm", "template", "r", str(chart), *BASE, "--api-versions", OIDC_API]
    if values is not None:
        vf = work / "values.yaml"
        vf.write_text(yaml.safe_dump(values))
        args += ["-f", str(vf)]
    return subprocess.run(args, capture_output=True, text=True)


def docs(p):
    if p.returncode:
        sys.exit(f"::error::render failed: {p.stderr.strip()[:600]}")
    return [d for d in yaml.safe_load_all(p.stdout) if d]


def realm_spec(chart, values):
    r = [d for d in docs(render(chart, values)) if d["kind"] == "KeycloakRealm"]
    ok(len(r) == 1, f"expected exactly one KeycloakRealm, got {len(r)}")
    return r[0]["spec"]


def oidc_specs(chart, values):
    return {d["metadata"]["name"]: d["spec"] for d in docs(render(chart, values)) if d["kind"] == "OIDCConfig"}


def refused(label, chart, values, *needles):
    p = render(chart, values)
    if p.returncode == 0:
        errors.append(f"{label}: rendered, must be refused")
    elif not all(n in p.stderr for n in needles):
        errors.append(f"{label}: refused without {needles}: {p.stderr.strip()[:300]}")
    else:
        print(f"refused: {label}")


def with_fake_crd(template, crd):
    """Render the chart plus one extra template that calls a helper with a fake installed CRD (lookup cannot be faked): helm's error text or ''."""
    dst = stamp(CHART, "fake")
    try:
        (dst / "templates" / "zz-crd-test.yaml").write_text(template.replace("@CRD@", json.dumps(crd)))
        p = subprocess.run(["helm", "template", "r", str(dst), *BASE], capture_output=True, text=True)
    finally:
        shutil.rmtree(dst, ignore_errors=True)
    return p.stderr if p.returncode else ""


try:
    cur = stamp(CHART, "cur")
    I = lambda **kw: {"realm": {"internationalization": kw}}

    # default: byte for byte against the merge base
    mb = subprocess.run(["git", "merge-base", "origin/main", "HEAD"], capture_output=True, text=True)
    if mb.returncode:
        errors.append("default: no merge base with origin/main here (the lint job checks out the whole history): cannot prove the render is unchanged")
    else:
        subprocess.run(f"git archive {mb.stdout.strip()} {CHART} | tar -x -C {work}", shell=True, check=True)
        old_src = work / "old-src"
        shutil.move(str(work / CHART), str(old_src))
        old = stamp(old_src, "old")
        for label, vals in {"defaults": {}, "a listed public client": {"publicClients": [copy.deepcopy(LISTED)]},
                            "an explicit empty block": I(enabled=None, supportedLocales=[], defaultLocale="")}.items():
            a, b = render(old, vals), render(cur, vals)
            if a.returncode or b.returncode:
                errors.append(f"default ({label}): render failed: main {a.stderr[:200]}; current {b.stderr[:200]}")
                continue
            ok(_sn(a.stdout) == _sn(b.stdout), f"default ({label}): the render differs from the merge base")
            print(f"default ({label}): {'byte-identical' if _sn(a.stdout) == _sn(b.stdout) else 'DIFFERENT'} to the merge base ({len(b.stdout)} bytes)")
        ok(render(cur, I(enabled=True, supportedLocales=["en", "it"])).stdout != render(cur, {}).stdout, "default: positive control failed: the keys change nothing")

    # render
    off = realm_spec(cur, {})
    for k in ("internationalizationEnabled", "supportedLocales", "defaultLocale"):
        ok(k not in off, f"render: the default render has spec.{k}={off.get(k)!r}")
    on = realm_spec(cur, I(enabled=True, supportedLocales=["en", "it"], defaultLocale="it"))
    ok(on.get("internationalizationEnabled") is True and on.get("supportedLocales") == ["en", "it"] and on.get("defaultLocale") == "it", f"render: all three set: {on.get('internationalizationEnabled')!r} {on.get('supportedLocales')!r} {on.get('defaultLocale')!r}")
    s = realm_spec(cur, I(supportedLocales=["en", "it", "pt-BR"]))
    ok(s.get("supportedLocales") == ["en", "it", "pt-BR"] and "internationalizationEnabled" not in s and "defaultLocale" not in s, "render: supportedLocales alone must render only itself")
    f = realm_spec(cur, I(enabled=False))
    ok(f.get("internationalizationEnabled") is False and "supportedLocales" not in f, "render: enabled false must render the declaration false and nothing else")
    d = realm_spec(cur, I(enabled=True, supportedLocales=["en"]))
    ok("defaultLocale" not in d, "render: no defaultLocale when none is set")

    # refusals, each with its plain sentence
    refused("enabled without a locale", cur, I(enabled=True), "realm.internationalization.enabled is true", "supportedLocales is empty")
    refused("defaultLocale not in the list", cur, I(enabled=True, supportedLocales=["en", "it"], defaultLocale="fr"), 'defaultLocale "fr" is not one of', "en, it")
    refused("defaultLocale not in the list, enabled unset", cur, I(supportedLocales=["en"], defaultLocale="it"), 'defaultLocale "it" is not one of')
    refused("a locale twice", cur, I(supportedLocales=["en", "it", "en"]), 'lists "en" twice')
    refused("a malformed code", cur, I(supportedLocales=["en", "i"]), "does not match pattern")
    refused("a code with an underscore", cur, I(supportedLocales=["pt_BR"]), "does not match pattern")
    refused("a code too long", cur, I(supportedLocales=["en-" + "a" * 40]), "does not match pattern")
    refused("a defaultLocale too long", cur, I(defaultLocale="en-" + "a" * 40), "defaultLocale")
    refused("an unknown key", cur, I(enable=True), "additional")
    ok(render(cur, I(enabled=True, supportedLocales=["en", "it"], defaultLocale="en")).returncode == 0, "refusals: a valid input must render")
    ok(render(cur, I(supportedLocales=["en", "it"])).returncode == 0, "refusals: a list without enabled must render")

    # crd: supportedLocales against the installed KeycloakRealm CRD, and displayNameKey against the OIDCConfig CRD
    def realm_crd(props):
        return {"spec": {"versions": [{"name": "v1", "schema": {"openAPIV3Schema": {"properties": {"spec": {"properties": {k: {} for k in props}}}}}}]}}

    def oidc_crd(gprops):
        return {"spec": {"versions": [{"name": "v1alpha1", "served": True, "schema": {"openAPIV3Schema": {"properties": {"spec": {"properties": {
            "graphics": {"properties": {k: {} for k in gprops}}}}}}}}]}}

    helpers = (CHART / "templates/_helpers.tpl").read_text()
    m = re.search(r'define "kr\.kogSupportedLocalesFloor" -}}([^{]+)\{\{-', helpers)
    ok(m is not None, "crd: kr.kogSupportedLocalesFloor is not defined in _helpers.tpl")
    floor = m.group(1).strip() if m else ""
    ok(floor != "", "crd: kr.kogSupportedLocalesFloor is empty")
    rr = ('{{- include "kr.requireRealmFields" (dict "crd" (fromJson `@CRD@`) "keys" (list "supportedLocales") "group" "keycloak.ogen.krateo.io" '
          '"what" "realm.internationalization.supportedLocales" "fix" (printf "upgrade keycloak-config-kog to the first release that declares KeycloakRealm.spec.supportedLocales (>= %s)" (include "kr.kogSupportedLocalesFloor" .))) -}}\n')
    e = with_fake_crd(rr, realm_crd(["realm", "defaultLocale"]))
    ok("supportedLocales" in e and "realm.internationalization.supportedLocales" in e and floor in e, f"crd: a KeycloakRealm CRD without supportedLocales was not refused with the key and the release {floor!r}: {e[:200]}")
    ok(not with_fake_crd(rr, realm_crd(["realm", "supportedLocales"])), "crd: a KeycloakRealm CRD that declares supportedLocales was refused")
    # the number is written once: realm.yaml names the helper, never the value, and no other chart file carries the value next to supportedLocales
    ok("kr.kogSupportedLocalesFloor" in (CHART / "templates/realm.yaml").read_text() and floor not in (CHART / "templates/realm.yaml").read_text(), "crd: realm.yaml must call the helper and not carry the release itself")
    others = [str(f) for f in CHART.rglob("*") if f.is_file() and f.name != "_helpers.tpl" and re.search(re.escape(floor) + r"[^\n]*supportedLocales|supportedLocales[^\n]*" + re.escape(floor), f.read_text(errors="ignore"))]
    ok(not others, f"crd: the release {floor!r} stands next to supportedLocales outside the helper: {others}")
    ok(len(helpers.split(floor)) - 1 >= 1, "crd: the helper does not carry its own value")
    gk = '{{- include "kr.requireOidcGraphicsKey" (dict "crd" (fromJson `@CRD@`) "what" "oidcConfig.graphics.displayNameKey") -}}\n'
    e = with_fake_crd(gk, oidc_crd(["displayName", "icon"]))
    ok("graphics.displayNameKey" in e and "oidcConfig.graphics.displayNameKey" in e, f"crd: an OIDCConfig CRD without graphics.displayNameKey was not refused naming it: {e[:200]}")
    ok(not with_fake_crd(gk, oidc_crd(["displayName", "displayNameKey"])), "crd: an OIDCConfig CRD that declares displayNameKey was refused")

    # graphics: the key reaches both OIDCConfigs only when set
    base = oidc_specs(cur, {"oidcConfig": {"enabled": True}, "publicClients": [copy.deepcopy(LISTED)]})
    ok(len(base) == 2, f"graphics: expected two OIDCConfigs (portal and listed client), got {sorted(base)}")
    for n, sp in base.items():
        ok("displayNameKey" not in sp["graphics"], f"graphics: {n} renders displayNameKey with none set")
    keyed = copy.deepcopy(LISTED)
    keyed["oidcConfig"]["graphics"]["displayNameKey"] = "login.sso"
    on = oidc_specs(cur, {"oidcConfig": {"enabled": True, "graphics": {"displayNameKey": "login.keycloak"}}, "publicClients": [keyed]})
    portal = [sp for n, sp in on.items() if n != "example-listed"]
    ok(len(on) == 2 and len(portal) == 1 and portal[0]["graphics"].get("displayNameKey") == "login.keycloak", f"graphics: the portal OIDCConfig must carry the key: {sorted(on)}")
    ok(on.get("example-listed", {}).get("graphics", {}).get("displayNameKey") == "login.sso", "graphics: the listed client's OIDCConfig must carry its key")
    ok(on.get("example-listed", {}).get("graphics", {}).get("displayName") == "Example", "graphics: displayName stays next to the key (the fallback)")
    refused("a displayNameKey too long", cur, {"oidcConfig": {"enabled": True, "graphics": {"displayNameKey": "k" * 200}}}, "displayNameKey")

    # schema and defaults
    schema = (CHART / "values.schema.json").read_text()
    for bad in ('"if"', '"then"', '"anyOf"', '"oneOf"', '"not"'):
        ok(bad not in schema, f"schema: {bad} is not allowed in the values schema")
    sj = json.loads(schema)
    ints = sj["properties"]["realm"]["properties"]["internationalization"]["properties"]
    ok("maxLength" in ints["defaultLocale"] and "maxLength" in ints["supportedLocales"]["items"] and "pattern" in ints["supportedLocales"]["items"], "schema: the locale strings need maxLength and a pattern")
    for g in (sj["properties"]["oidcConfig"]["properties"]["graphics"]["properties"],
              sj["properties"]["publicClients"]["items"]["properties"]["oidcConfig"]["properties"]["graphics"]["properties"]):
        ok("maxLength" in g["displayNameKey"], "schema: displayNameKey needs maxLength")
    a, b = yaml.safe_load((CHART / "values.yaml").read_text()), yaml.safe_load((CHART / "files/values.defaults.yaml").read_text())
    ok(a == b, "files/values.defaults.yaml is not equal to values.yaml")
    ok(a["realm"]["internationalization"] == {"enabled": None, "supportedLocales": [], "defaultLocale": ""}, "values: realm.internationalization must default to unset")
    ok(a["oidcConfig"]["graphics"].get("displayNameKey") == "", "values: oidcConfig.graphics.displayNameKey must default to empty")
finally:
    shutil.rmtree(work, ignore_errors=True)

if errors:
    for e in errors:
        print(f"::error::{e}")
    sys.exit(1)
print(f"realm.internationalization and graphics.displayNameKey: {n_checks} checks")
