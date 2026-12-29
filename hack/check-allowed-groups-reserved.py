#!/usr/bin/env python3
"""CI gate: oidcConfig.allowedGroups refuses reserved names, in both groupsFullPath modes.

WHY. authn issues the krateo:* families (loa, pam, delegation) itself; they stay bare and must never be matchable from an IdP group.
Under groupsFullPath every allowedGroups entry without a leading "/" is prefixed, so "krateo:pam:x" would render as "/krateo:pam:x". The
chart already refuses these prefixes for groups[] names; allowedGroups gets the same refusal, after trimming one leading "/".

WHAT. Refused, with the key and value in the message: krateo:pam:x, /krateo:pam:x, system:masters, /system:masters, in both modes and with the
transition on. Accepted (control): admins, /org/team, and a name merely containing the prefix mid-string (my-krateo:x). The default render
equals the 0.15.0 render (the pre-change helpers file, rendered side by side)."""
from _norm import objects
import shutil, subprocess, sys, tempfile
from pathlib import Path

CHART = Path("helm/krateo-keycloak-realm")
BASE = ["--set", "parentClient.redirectUris[0]=https://x/auth", "--set", "oidcConfig.keycloakUrl=https://kc.example.com",
        "--api-versions", "oidc.authn.krateo.io/v1alpha1/OIDCConfig"]


def render(*extra, chart=None, helpers=None):
    work = Path(tempfile.mkdtemp(prefix="allowedreserved-"))
    try:
        dst = work / "c"
        shutil.copytree(chart or CHART, dst)
        if helpers is not None:
            (dst / "templates" / "_helpers.tpl").write_text(helpers)
        cy = dst / "Chart.yaml"
        cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
        return subprocess.run(["helm", "template", "r", str(dst), *BASE, *extra], capture_output=True, text=True)
    finally:
        shutil.rmtree(work, ignore_errors=True)


def allowed(entries, *modes):
    return render("--set-json", "oidcConfig.allowedGroups=" + str(entries).replace("'", '"'), *modes)


fails = []
MODES = [(), ("--set", "groupsFullPath=true"), ("--set", "groupsFullPath=true", "--set", "groupsFullPathTransition=true")]
for bad in ("krateo:pam:x", "/krateo:pam:x", "system:masters", "/system:masters", "krateo:loa:2"):
    for m in MODES:
        p = allowed(["admins", bad], *m)
        if p.returncode == 0 or "oidcConfig.allowedGroups, entry number 2: after one leading" not in p.stderr or "reserved" not in p.stderr:
            fails.append(f"{bad!r} with {m or 'defaults'}: not refused with a precise message (rc {p.returncode}): {p.stderr.strip()[:160]}")
for good in ("admins", "/org/team", "my-krateo:x", "systemx"):
    for m in MODES:
        p = allowed([good], *m)
        if p.returncode != 0:
            fails.append(f"{good!r} with {m or 'defaults'} is refused: {p.stderr.strip()[:160]}")
# The default render equals the one before this guard (the helpers file at HEAD of the base commit).
base = subprocess.run(["git", "show", "47c801e:helm/krateo-keycloak-realm/templates/_helpers.tpl"], capture_output=True, text=True)
# The templates now call kr.realmSecurity (unset by default, so it renders nothing): append its definitions, which 0.15.0 lacks, so the
# swap isolates the allowedGroups guard.
if base.returncode == 0:
    cur = (CHART / "templates" / "_helpers.tpl").read_text()
    base.stdout += "\n" + cur[cur.index('{{- define "kr.realmSecurity"'):]
if base.returncode != 0:
    fails.append("the 0.15.0 helpers (commit 47c801e) are not reachable: fetch-depth 0 is required for the byte-identity control")
else:
    for m in MODES:
        a, b = render(*m), render(*m, helpers=base.stdout)
        if a.returncode != 0 or objects(a.stdout) != objects(b.stdout) or not a.stdout.strip():
            fails.append(f"the render with {m or 'defaults'} differs from the 0.15.0 render")
# SELF-TEST: the 0.15.0 helpers must NOT refuse what the guard refuses (so the comparison above can tell them apart).
if base.returncode == 0 and render("--set-json", 'oidcConfig.allowedGroups=["krateo:pam:x"]', helpers=base.stdout).returncode != 0:
    fails.append("SELF-TEST: the 0.15.0 helpers already refuse krateo:pam:x, so the gate proves nothing")
if fails:
    print("\n".join("::error::" + f for f in fails))
    sys.exit(1)
print("allowedGroups reserved names refused in all modes; admins and /org/team accepted; the default render equals 0.15.0")
