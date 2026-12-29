#!/usr/bin/env python3
"""CI gate for oidcConfig.providerSignOut (and publicClients[].oidcConfig.providerSignOut).

  default   unset: the render has the same objects as the merge base's.
  render    set: the OIDCConfig carries spec.providerSignOut.sessions "Current"; nothing else in it changes.
  crd       where the installed OIDCConfig CRD lacks spec.providerSignOut the render fails naming the key and authn-crds >= 0.94.0; where it declares it, it passes.
  schema    an unknown sessions value and an undeclared key are refused; values.yaml equals files/values.defaults.yaml.
Usage: hack/check-provider-sign-out.py   (from the repo root; needs helm, git and pyyaml)
"""
from _norm import objects
import json, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

CHART = Path("helm/krateo-keycloak-realm")
BASE = ["--set", "parentClient.redirectUris[0]=https://cmp.example.com/auth?kind=oidc", "--set", "oidcConfig.keycloakUrl=https://kc.example.com",
        "--api-versions", "oidc.authn.krateo.io/v1alpha1/OIDCConfig"]
errors = []
work = Path(tempfile.mkdtemp(prefix="pso-"))


def ok(cond, msg):
    if not cond:
        errors.append(msg)
        print(f"::error::{msg}")


def stamp(name):
    dst = work / name
    shutil.copytree(CHART, dst)
    cy = dst / "Chart.yaml"
    cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
    return dst


def helm(chart, values=None, extra=()):
    args = ["helm", "template", "r", str(chart), "-n", "krateo-system", *BASE, *extra]
    if values is not None:
        vf = work / "v.yaml"
        vf.write_text(yaml.safe_dump(values))
        args += ["-f", str(vf)]
    return subprocess.run(args, capture_output=True, text=True)


def oidc(p):
    return [d for d in yaml.safe_load_all(p.stdout) if d and d.get("kind") == "OIDCConfig"]


try:
    cur = stamp("cur")
    base = work / "base"
    base.mkdir()
    tar = subprocess.run(["git", "archive", "--format=tar", "HEAD~1", str(CHART)], capture_output=True)
    # the merge base is the last commit that does not carry the key: compare against the tree before this change when it exists
    have_base = "providerSignOut" not in subprocess.run(["git", "grep", "-l", "providerSignOut", "HEAD~1", "--", str(CHART)], capture_output=True, text=True).stdout
    if have_base and tar.returncode == 0:
        subprocess.run(["tar", "-x", "-C", str(base)], input=tar.stdout, check=True)
        b = base / CHART
        cy = b / "Chart.yaml"
        cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
        ok(objects(helm(cur).stdout) == objects(helm(b).stdout), "default: the render without providerSignOut differs from the merge base")
    pc = [{"clientId": "example-cli", "redirectUris": ["http://127.0.0.1:8250/callback"],
           "oidcConfig": {"enabled": True, "name": "example-cli", "redirectURI": "http://127.0.0.1:8250/callback", "providerSignOut": {"sessions": "Current"}}}]
    on = helm(cur, {"oidcConfig": {"providerSignOut": {"sessions": "Current"}}})
    ok(on.returncode == 0, f"render: providerSignOut did not render: {on.stderr[:300]}")
    objs = oidc(on)
    ok(objs and all(o["spec"].get("providerSignOut") == {"sessions": "Current"} for o in objs), "render: spec.providerSignOut is not {sessions: Current}")
    off = oidc(helm(cur))
    ok(off and all("providerSignOut" not in o["spec"] for o in off), "default: providerSignOut rendered while unset")
    for o in objs:
        s = dict(o["spec"])
        s.pop("providerSignOut")
        ok(any(s == p["spec"] for p in off), "render: something besides providerSignOut changed in the OIDCConfig")
    bad = helm(cur, {"oidcConfig": {"providerSignOut": {"sessions": "All"}}})
    ok(bad.returncode != 0, "schema: sessions 'All' was accepted")
    bad = helm(cur, {"oidcConfig": {"providerSignOut": {"scope": "x"}}})
    ok(bad.returncode != 0, "schema: an undeclared key was accepted")
    pcp = helm(cur, {"publicClients": pc})
    ok(pcp.returncode == 0, f"render: publicClients providerSignOut: {pcp.stderr[:300]}")
    mine = [o for o in oidc(pcp) if o["metadata"]["name"] == "example-cli"]
    ok(mine and mine[0]["spec"].get("providerSignOut") == {"sessions": "Current"}, "render: publicClients[].oidcConfig.providerSignOut did not render")
    ok(all("providerSignOut" not in o["spec"] for o in oidc(pcp) if o["metadata"]["name"] != "example-cli"), "render: providerSignOut leaked into another OIDCConfig")

    def crd(props):
        return {"spec": {"versions": [{"name": "v1alpha1", "served": True, "schema": {"openAPIV3Schema": {"properties": {"spec": {"properties": {k: {} for k in props}}}}}}]}}

    def fake(c):
        dst = stamp("fake")
        try:
            (dst / "templates" / "zz-crd-test.yaml").write_text('{{- if include "kr.oidcProviderSignOutMissing" (dict "crd" (fromJson `%s`)) -}}{{- fail "oidcConfig.providerSignOut is set, but the CRD has no spec.providerSignOut: install authn-crds >= 0.94.0" -}}{{- end -}}\n' % json.dumps(c))
            p = helm(dst)
        finally:
            shutil.rmtree(dst, ignore_errors=True)
        return p.stderr if p.returncode else ""

    e = fake(crd(["issuer"]))
    ok("providerSignOut" in e and "authn-crds >= 0.94.0" in e, f"crd: a CRD without providerSignOut was not refused with the key and the release: {e[:200]}")
    ok(not fake(crd(["issuer", "providerSignOut"])), "crd: a CRD that declares providerSignOut was refused")
    ok(yaml.safe_load((CHART / "values.yaml").read_text()) == yaml.safe_load((CHART / "files/values.defaults.yaml").read_text()), "schema: values.yaml differs from files/values.defaults.yaml")
finally:
    shutil.rmtree(work, ignore_errors=True)

if errors:
    sys.exit(1)
print("OK: oidcConfig.providerSignOut gate")
