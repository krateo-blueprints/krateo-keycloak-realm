#!/usr/bin/env python3
"""CI gate: realm.loginTheme / realm.emailTheme render into the KeycloakRealm's spec.loginTheme / spec.emailTheme only when
non-empty, and both fields are declared by the RELEASED keycloak-config-kog 0.20.0 KeycloakRealm schema.

WHY. The KOG's CRD prunes a field it does not declare, silently: emailTheme arrived in keycloak-config-kog 0.20.0, so on
an older KOG the chart would render it and Keycloak would never see it. The snapshot in hack/testdata is the
RealmRepresentation schema of assets/realm.yaml in the published 0.20.0 chart (oci://ghcr.io/krateo-blueprints/charts/
keycloak-config-kog 0.20.0), unmodified apart from the YAML to JSON conversion.

WHAT. Default values render neither key; set values render both verbatim; every spec key the realm renders is declared in
the snapshot as a string for the two themes. SELF-TEST: the snapshot minus emailTheme must make the declared-check fail."""
import copy, json, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

CHART = Path("helm/krateo-keycloak-realm")
SNAP = sorted(Path("hack/testdata").glob("keycloak-config-kog-*-keycloakrealm-schema.json"))[-1]
KOG = json.loads(SNAP.read_text())
OWN = {"configurationRef"}  # added by the chart's own wiring, not a field of the CRD's body


def spec(*extra):
    work = Path(tempfile.mkdtemp(prefix="realmthemes-"))
    try:
        dst = work / "c"
        shutil.copytree(CHART, dst)
        cy = dst / "Chart.yaml"
        cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
        p = subprocess.run(["helm", "template", "r", str(dst), "--set", "parentClient.redirectUris[0]=https://x/auth", *extra],
                           capture_output=True, text=True)
    finally:
        shutil.rmtree(work, ignore_errors=True)
    if p.returncode != 0:
        sys.exit(f"::error::render failed: {p.stderr.strip()[:400]}")
    realms = [d for d in yaml.safe_load_all(p.stdout) if d and d.get("kind") == "KeycloakRealm"]
    if len(realms) != 1:
        sys.exit(f"::error::expected exactly one KeycloakRealm, got {len(realms)}")
    return realms[0]["spec"]


def undeclared(snapshot, s):
    props = snapshot["properties"]
    out = [f"spec.{k}: rendered, but the KOG's KeycloakRealm schema does not declare it (it would be pruned)"
           for k in sorted(set(s) - set(props) - OWN)]
    for k in ("loginTheme", "emailTheme"):
        if k not in props or props[k].get("type") != "string":
            out.append(f"{k}: not declared as a string by {SNAP.name}")
    return out


errors = []
off = spec()
for k in ("loginTheme", "emailTheme"):
    if k in off:
        errors.append(f"default values rendered spec.{k}={off[k]!r}; \"\" must render nothing")
on = spec("--set", "realm.loginTheme=krateo", "--set", "realm.emailTheme=krateo")
for k in ("loginTheme", "emailTheme"):
    if on.get(k) != "krateo":
        errors.append(f"realm.{k}=krateo rendered spec.{k}={on.get(k)!r}")
only = spec("--set", "realm.loginTheme=krateo")
if "emailTheme" in only or only.get("loginTheme") != "krateo":
    errors.append("loginTheme alone must render loginTheme only")

errors += undeclared(KOG, on)

# SELF-TEST: a schema without emailTheme (the pre-0.20.0 KOG) must be refused, so a gate that reads nothing cannot pass.
old = copy.deepcopy(KOG)
del old["properties"]["emailTheme"]
if not any("emailTheme" in e for e in undeclared(old, on)):
    errors.append("self-test: a schema without emailTheme was not refused")

if errors:
    print("\n".join("::error::" + e for e in errors)); sys.exit(1)
print(f"OK: loginTheme/emailTheme render only when set, and {SNAP.name} declares both as strings ({len(on)} spec keys all declared)")
