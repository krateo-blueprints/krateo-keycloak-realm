#!/usr/bin/env python3
"""CI gate for oidcConfig.tlsCA, the certificate authority authn trusts for Keycloak (authn's OIDCConfig spec.tlsCA).

  default   unset, or with a key but no name: every object is that of the merge base with origin/main, also with an in-cluster or an http discoveryUrl.
  render    set: the portal's OIDCConfig and a public client's carry spec.tlsCA {name, namespace (the release's), key}, valid against authn-crds 0.93.0 (the first
            release that declares it, hack/testdata), and nothing else in any object changes.
  refusals  an http discoveryUrl together with tlsCA; an OIDCConfig CRD without spec.tlsCA, naming authn-crds >= 0.93.0. A CRD that declares it passes.
  schema    an undeclared key, a name or a key that no Secret can have and a text without an upper limit are refused; values.yaml equals files/values.defaults.yaml.
Then every planted fault (FAULTS: one line of a copy of the chart changed) must be found by the part named beside it.
Usage: hack/check-tls-ca.py   (from the repo root; needs helm, git, pyyaml and jsonschema)
"""
import copy, json, shutil, subprocess, sys, tempfile
from pathlib import Path
import jsonschema
import yaml

CHART = Path("helm/krateo-keycloak-realm")
SCHEMA = json.loads(Path("hack/testdata/authn-crds-0.93.0-oidcconfig.schema.json").read_text())
BASE = ["--set", "parentClient.redirectUris[0]=https://cmp.example.com/auth?kind=oidc", "--set", "oidcConfig.keycloakUrl=https://keycloak.example.com",
        "--api-versions", "oidc.authn.krateo.io/v1alpha1/OIDCConfig"]
INSIDE = "https://keycloak-service.keycloak-system.svc:8443/realms/krateo/.well-known/openid-configuration"
HTTP = "http://keycloak-service.keycloak-system.svc:8080/realms/krateo/.well-known/openid-configuration"
CLI = {"clientId": "example-cli", "redirectUris": ["http://127.0.0.1:8250/callback"],
       "oidcConfig": {"enabled": True, "name": "example-cli", "redirectURI": "http://127.0.0.1:8250/callback"}}
work = Path(tempfile.mkdtemp(prefix="tls-ca-"))


def stamp(src, name):
    dst = work / name
    shutil.rmtree(dst, ignore_errors=True)
    shutil.copytree(src, dst)
    cy = dst / "Chart.yaml"
    cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
    return dst


def values(discovery="", **tls_ca):
    o = {"discoveryUrl": discovery}
    if tls_ca:
        o["tlsCA"] = tls_ca
    return {"oidcConfig": o, "publicClients": [CLI]}


def render(chart, vals):
    """(objects, "") or (None, what helm said)."""
    f = work / "values.yaml"
    f.write_text(yaml.safe_dump(vals))
    p = subprocess.run(["helm", "template", "r", str(chart), "-n", "krateo-system", *BASE, "-f", str(f)], capture_output=True, text=True)
    return ([d for d in yaml.safe_load_all(p.stdout) if d], "") if p.returncode == 0 else (None, p.stderr.strip())


def closed(s):
    """The schema with every undeclared field refused: the API server would drop it without a word."""
    s = copy.deepcopy(s)

    def walk(n):
        if isinstance(n, dict):
            if n.get("type") == "object" and "properties" in n:
                n.setdefault("additionalProperties", False)
            n = list(n.values())
        for v in n if isinstance(n, list) else []:
            walk(v)
    walk(s)
    return s


STRICT = closed(SCHEMA)


def crd_says(chart, fields):
    """What a render says whose cluster has an OIDCConfig CRD with these spec fields (helm template has no cluster: the lookup's result is given)."""
    crd = {"spec": {"versions": [{"name": "v1alpha1", "served": True, "schema": {"openAPIV3Schema": {"properties": {"spec": {"properties": {k: {} for k in fields}}}}}}]}}
    helpers = chart / "templates" / "_helpers.tpl"
    text = helpers.read_text()
    call = '(lookup "apiextensions.k8s.io/v1" "CustomResourceDefinition" "" "oidcconfigs.oidc.authn.krateo.io")'
    at = text.find('{{- define "kr.oidcTlsCA" -}}')
    if at < 0 or call not in text[at:]:
        return "the lookup of the CRD is not where this gate expects it"
    helpers.write_text(text[:at] + text[at:].replace(call, "(fromJson `%s`)" % json.dumps(crd), 1))
    try:
        return render(chart, values(INSIDE, name="keycloak-ca"))[1]
    finally:
        helpers.write_text(text)


def check(chart, old):
    """The faults of CHART, each beginning with the part that found it. OLD: the merge base's objects by discoveryUrl."""
    bad = []

    def ok(cond, msg):
        if not cond:
            bad.append(msg)

    off = {}
    for d in ("", INSIDE, HTTP):
        off[d], err = render(chart, values(d))
        ok(off[d] is not None and off[d] == old[d], f"default: unset with discoveryUrl {d or '(empty)'}: the objects are not those of the merge base {err[:200]}")
    keyed, err = render(chart, values(INSIDE, name="", key="other.pem"))
    ok(keyed == old[INSIDE], f"default: a key without a name renders something {err[:200]}")

    for d, want in ((INSIDE, {"name": "keycloak-ca", "key": "ca.crt"}), (INSIDE, {"name": "other.ca", "key": "authority.pem"}), ("", {"name": "keycloak-ca", "key": "ca.crt"})):
        docs, err = render(chart, values(d, **(want if want["key"] != "ca.crt" else {"name": want["name"]})))
        if docs is None:
            ok(False, f"render: {want} was refused: {err[:200]}")
            continue
        found = 0
        for o in docs:
            if o["kind"] == "OIDCConfig":
                try:
                    jsonschema.validate(o, STRICT)
                except jsonschema.ValidationError as e:
                    ok(False, f"render: {o['metadata']['name']} is not valid against authn-crds 0.93.0: {e.message[:200]}")
                found += o["spec"].pop("tlsCA", None) == {**want, "namespace": "krateo-system"}
        ok(found == 2, f"render: {found} of 2 OIDCConfigs carry exactly {want} in the release namespace")
        ok(docs == old[d], f"render: with {want} something besides spec.tlsCA changed")

    docs, err = render(chart, values(HTTP, name="keycloak-ca"))
    ok(docs is None and "oidcConfig.tlsCA is set, but oidcConfig.discoveryUrl starts with http://" in err, f"refusals: http with tlsCA: {err[:200] or 'it rendered'}")
    err = crd_says(chart, ["issuer"])
    ok("oidcConfig.tlsCA is set" in err and "authn-crds >= 0.93.0" in err, f"refusals: a CRD without spec.tlsCA: {err[:200] or 'it rendered'}")
    err = crd_says(chart, ["issuer", "tlsCA"])
    ok(not err, f"refusals: a CRD that declares spec.tlsCA was refused: {err[:200]}")

    for what, t in (("an undeclared key", {"name": "a", "namespace": "b"}), ("an upper-case name", {"name": "Ca"}), ("a name with a slash", {"name": "a/b"}), ("a name of 254 characters", {"name": "a" * 254}),
                    ("an empty key", {"name": "a", "key": ""}), ("a key with a space", {"name": "a", "key": "ca crt"}), ("a key of 254 characters", {"name": "a", "key": "a" * 254})):
        docs, err = render(chart, values(INSIDE, **t))
        ok(docs is None and "tlsCA" in err and "schema" in err, f"schema: {what} was accepted {err[:200]}")
    ok(yaml.safe_load((chart / "values.yaml").read_text()) == yaml.safe_load((chart / "files/values.defaults.yaml").read_text()), "schema: values.yaml differs from files/values.defaults.yaml")
    return bad


# (the part that must find it, file, the text, what it becomes)
FAULTS = [
    ("default", "templates/_helpers.tpl", "{{- if $ca.name -}}", "{{- if $ca.key -}}"),
    ("default", "templates/_helpers.tpl", '{{- if and ($v.oidcConfig.tlsCA | default dict).name (hasPrefix "http://"', '{{- if and true (hasPrefix "http://"'),
    ("render", "templates/publicclientsoidc.yaml", '{{- with include "kr.oidcTlsCA" (dict "v" $v "root" $) }}', "{{- with false }}"),
    ("render", "templates/oidcconfig.yaml", '{{- with include "kr.oidcTlsCA" (dict "v" $v "root" .) }}', "{{- with false }}"),
    ("render", "templates/_helpers.tpl", "  namespace: {{ .root.Release.Namespace }}\n  key: {{ $ca.key | quote }}", "  namespace: cert-manager\n  key: {{ $ca.key | quote }}"),
    ("render", "templates/_helpers.tpl", "  key: {{ $ca.key | quote }}", '  key: "ca.crt"'),
    ("render", "templates/_helpers.tpl", "tlsCA:\n  name: {{ $ca.name | quote }}", "tlsCA:\n  secretName: {{ $ca.name | quote }}"),
    ("refusals", "templates/_helpers.tpl", '(hasPrefix "http://" ($v.oidcConfig.discoveryUrl', '(hasPrefix "http:///" ($v.oidcConfig.discoveryUrl'),
    ("refusals", "templates/_helpers.tpl", '(hasKey $sp "tlsCA")', '(hasKey $sp "issuer")'),
    ("refusals", "templates/_helpers.tpl", '(hasKey $sp "tlsCA")', '(hasKey $sp "tlsCa")'),
    ("schema", "values.schema.json", '''instead of the system roots. Empty name: nothing is rendered.",
          "additionalProperties": false,''', '''instead of the system roots. Empty name: nothing is rendered.",'''),
    ("schema", "values.schema.json", '''"maxLength": 253,
              "pattern": "^[-._a-zA-Z0-9]+$",
              "description": "The key in it''', '''"pattern": "^[-._a-zA-Z0-9]+$",
              "description": "The key in it'''),
    ("schema", "files/values.defaults.yaml", "    key: ca.crt\n", "    key: tls.crt\n"),
]

try:
    mb = subprocess.run(["git", "merge-base", "origin/main", "HEAD"], capture_output=True, text=True)
    if mb.returncode:
        sys.exit("::error::no merge base with origin/main here (the lint job checks out the whole history): cannot prove that the default render is unchanged")
    (work / "git").mkdir()
    tar = subprocess.run(["git", "archive", "--format=tar", mb.stdout.strip(), str(CHART)], capture_output=True, check=True)
    subprocess.run(["tar", "-x", "-C", str(work / "git")], input=tar.stdout, check=True)
    base = stamp(work / "git" / CHART, "base")
    old = {}
    for d in ("", INSIDE, HTTP):
        old[d], err = render(base, values(d))
        if old[d] is None or sum(o["kind"] == "OIDCConfig" for o in old[d]) != 2:
            sys.exit(f"::error::control: the merge base does not render two OIDCConfigs with discoveryUrl {d or '(empty)'}: {err[:300]}")
    errors = check(stamp(CHART, "new"), old)
    if not errors:
        for part, name, a, b in FAULTS:
            c = stamp(CHART, "fault")
            f = c / name
            text = f.read_text()
            if text.count(a) != 1:
                errors.append(f"planted faults: {name} has {text.count(a)} places with {a[:70]!r}, expected one")
                continue
            f.write_text(text.replace(a, b))
            found = check(c, old)
            if not any(e.startswith(part + ":") for e in found):
                errors.append(f"planted faults: {name}: {b[:90]!r} was not found by {part!r} ({len(found)} other findings)")
finally:
    shutil.rmtree(work, ignore_errors=True)

for e in errors:
    print("::error::" + e)
if errors:
    sys.exit(1)
print(f"OK: oidcConfig.tlsCA, and all {len(FAULTS)} planted faults were found")
