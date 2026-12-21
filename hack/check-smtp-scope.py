#!/usr/bin/env python3
"""CI gate for realm.smtp.token.scope: no provider-specific default (it was a Microsoft URL); required in token mode.

  default   realm.smtp off (the default) renders byte-for-byte what origin/main renders; a render with smtp on differs
            (positive control, so the comparison can fail).
  refusal   smtp.enabled + authType token without a scope is refused, naming realm.smtp.token.scope; with one it renders
            authTokenScope; authType basic needs no scope; a missing token.url / token.clientId is still refused.
  upgrade   the values.yaml of the last release (0.21.0, which carried the Microsoft scope as an explicit default) plus smtp
            on with token auth renders with this chart exactly what 0.21.0 rendered for it, so an upgrade carrying old
            values keeps working. Control: the same values with the scope emptied are refused.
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


try:
    new = stamp(CHART, "new")
    main = archived("origin/main", "main")
    old = archived(TAG, "old")

    rc0, a, e0 = helm(new)
    rc1, b, e1 = helm(main)
    if rc0 or rc1 or a != b:
        errors.append(f"default render differs from origin/main (rc {rc0}/{rc1}) {e0[:150]}{e1[:150]}")
    rc2, c, _ = helm(new, *TOKEN, "--set", S + "token.scope=" + SCOPE)
    if rc2 or c == a:
        errors.append("control failed: a render with smtp on does not differ from the default render")

    rc, _, err = helm(new, *TOKEN)
    if rc == 0 or "realm.smtp.token.scope is required" not in err:
        errors.append(f"token auth without a scope was not refused naming the key: rc={rc} {err[:200]}")
    rc, out, err = helm(new, *TOKEN, "--set", S + "token.scope=" + SCOPE)
    if rc or realm_smtp(out).get("authTokenScope") != SCOPE:
        errors.append(f"token auth with a scope did not render authTokenScope: {err[:200]}")
    rc, out, err = helm(new, *SMTP, "--set", S + "authType=basic")
    if rc or "authTokenScope" in out:
        errors.append(f"basic auth must render without a scope: {err[:200]}")
    for k in ("url", "clientId"):
        rc, _, err = helm(new, *SMTP, "--set", S + "authType=token", "--set", S + "token.scope=" + SCOPE,
                          *[x for kk, v in (("url", "https://idp.example.invalid/token"), ("clientId", "example-client")) if kk != k for x in ("--set", S + "token." + kk + "=" + v)])
        if rc == 0 or "realm.smtp.token.url and .clientId are required" not in err:
            errors.append(f"missing token.{k} was not refused: rc={rc} {err[:150]}")

    # upgrade: the previous release's values.yaml as the values file (it carries the Microsoft scope explicitly)
    vals = work / "old-values.yaml"
    vals.write_text(subprocess.run(["git", "show", f"{TAG}:{CHART}/values.yaml"], capture_output=True, text=True, check=True).stdout)
    scope = yaml.safe_load(vals.read_text())["realm"]["smtp"]["token"]["scope"]
    if not scope:
        errors.append(f"{TAG} no longer carries a scope default: the upgrade case proves nothing")
    rco, o, eo = helm(old, "-f", str(vals), *TOKEN)
    rcn, n, en = helm(new, "-f", str(vals), *TOKEN)
    if rco or rcn or o != n or realm_smtp(n).get("authTokenScope") != scope:
        errors.append(f"upgrade with {TAG} values differs or fails (old rc={rco}, new rc={rcn}): {eo[:150]}{en[:150]}")
    # control: the explicit scope is what keeps it rendering
    novals = work / "old-values-noscope.yaml"
    d = yaml.safe_load(vals.read_text()); d["realm"]["smtp"]["token"]["scope"] = ""
    novals.write_text(yaml.safe_dump(d))
    rcn, _, errn = helm(new, "-f", str(novals), *TOKEN)
    if rcn == 0 or "realm.smtp.token.scope is required" not in errn:
        errors.append("control failed: an emptied scope was not refused naming the key")
finally:
    shutil.rmtree(work, ignore_errors=True)

if errors:
    for e in errors:
        print("::error::" + e)
    sys.exit(1)
print("Checked: default render == origin/main (control differs); scope required in token mode, naming the key; 0.21.0 values still render identically.")
