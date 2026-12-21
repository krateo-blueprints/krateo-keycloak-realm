#!/usr/bin/env python3
"""CI gate for realm.smtp.token.scope: no provider-specific default (it was a Microsoft URL); required in token mode.

  refusal   smtp.enabled + authType token without a scope is refused, naming realm.smtp.token.scope; with one it renders
            authTokenScope with exactly that value; authType basic renders none; a missing token.url / token.clientId is refused.
  default   the chart's own default for realm.smtp.token.scope is empty (values.yaml and files/values.defaults.yaml).
  upgrade   the values.yaml of the last release that carried the Microsoft scope as an explicit default (0.21.0) plus smtp on
            with token auth still renders, and authTokenScope is the value those old values carry.
  selftest  the same checks run against a copy of the chart with the old default put back and must FAIL, so the gate can fail
            (no dependence on any branch).
Usage: hack/check-smtp-scope.py [BASE_TAG]   (from the repo root; needs helm, git and pyyaml; tags fetched)
"""
import shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

TAG = sys.argv[1] if len(sys.argv) > 1 else "0.21.0"
CHART = Path("helm/krateo-keycloak-realm")
BASE = ["--set", "parentClient.redirectUris[0]=https://x/auth", "--set", "oidcConfig.keycloakUrl=https://kc.example.invalid"]
S = "realm.smtp."
SMTP = ["--set", S + "enabled=true", "--set", S + "host=smtp.example.invalid", "--set", S + "from=noreply@example.invalid"]
TOKEN = SMTP + ["--set", S + "authType=token", "--set", S + "token.url=https://idp.example.invalid/token", "--set", S + "token.clientId=example-client"]
SCOPE = "https://mail.example.invalid/.default"
errors = []
work = Path(tempfile.mkdtemp(prefix="smtp-"))


def stamp(src, name):
    dst = work / name
    shutil.copytree(src, dst)
    cy = dst / "Chart.yaml"
    cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
    return dst


def archived(ref, name):
    tar = subprocess.run(["git", "archive", ref, str(CHART)], capture_output=True, check=True).stdout
    d = work / (name + "-src")
    d.mkdir()
    subprocess.run(["tar", "-x", "-C", str(d)], input=tar, check=True)
    return stamp(d / CHART, name)


def helm(chart, *args):
    p = subprocess.run(["helm", "template", "r", str(chart), *BASE, *args], capture_output=True, text=True)
    return p.returncode, p.stdout, p.stderr


def realm_smtp(out):
    for d in yaml.safe_load_all(out):
        if d and d.get("kind") == "KeycloakRealm":
            return d["spec"].get("smtpServer") or {}




def check(chart, label):
    errs = []
    for f in ("values.yaml", "files/values.defaults.yaml"):
        v = yaml.safe_load((chart / f).read_text())["realm"]["smtp"]["token"]["scope"]
        if v != "":
            errs.append(f"{label}: {f} default realm.smtp.token.scope is {v!r}, must be empty")
    rc, _, err = helm(chart, *TOKEN)
    if rc == 0 or "realm.smtp.token.scope is required" not in err:
        errs.append(f"{label}: token auth without a scope was not refused naming the key: rc={rc} {err[:150]}")
    rc, out, err = helm(chart, *TOKEN, "--set", S + "token.scope=" + SCOPE)
    if rc or (realm_smtp(out) or {}).get("authTokenScope") != SCOPE:
        errs.append(f"{label}: token auth with a scope did not render authTokenScope={SCOPE}: {err[:150]}")
    rc, out, err = helm(chart, *SMTP, "--set", S + "authType=basic")
    if rc or "authTokenScope" in out:
        errs.append(f"{label}: basic auth must render without a scope: {err[:150]}")
    given = {"url": "https://idp.example.invalid/token", "clientId": "example-client"}
    for k in given:
        rest = [x for kk, v in given.items() if kk != k for x in ("--set", S + "token." + kk + "=" + v)]
        rc, _, err = helm(chart, *SMTP, "--set", S + "authType=token", "--set", S + "token.scope=" + SCOPE, *rest)
        if rc == 0 or "realm.smtp.token.url and .clientId are required" not in err:
            errs.append(f"{label}: missing token.{k} was not refused: rc={rc} {err[:150]}")
    return errs


try:
    new = stamp(CHART, "new")
    errors += check(new, "chart")

    # upgrade: the previous release's values.yaml as the values file (it carries the Microsoft scope explicitly)
    vals = work / "old-values.yaml"
    vals.write_text(subprocess.run(["git", "show", f"{TAG}:{CHART}/values.yaml"], capture_output=True, text=True, check=True).stdout)
    scope = yaml.safe_load(vals.read_text())["realm"]["smtp"]["token"]["scope"]
    if not scope:
        errors.append(f"{TAG} no longer carries a scope default: the upgrade case proves nothing")
    rc, out, err = helm(new, "-f", str(vals), *TOKEN)
    if rc or (realm_smtp(out) or {}).get("authTokenScope") != scope:
        errors.append(f"values of {TAG} plus token auth do not render with their own scope {scope!r}: rc={rc} {err[:150]}")

    # self-test: put the old default back; the gate must fail on it
    mut = stamp(CHART, "mutant")
    for f in ("values.yaml", "files/values.defaults.yaml"):
        t = (mut / f).read_text()
        if '      scope: ""\n' not in t:
            errors.append(f"self-test: {f} has no `scope: \"\"` line to mutate")
        (mut / f).write_text(t.replace('      scope: ""\n', f"      scope: {scope}\n", 1))
    if not check(mut, "mutant"):
        errors.append("self-test failed: the gate did not fail on a chart with the old Microsoft default")
finally:
    shutil.rmtree(work, ignore_errors=True)

if errors:
    for e in errors:
        print("::error::" + e)
    sys.exit(1)
print("Checked: scope default empty; required in token mode naming the key; renders the given scope; old values still render; the gate fails on the old default.")
