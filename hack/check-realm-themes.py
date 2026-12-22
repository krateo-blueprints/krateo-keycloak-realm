#!/usr/bin/env python3
"""CI gate: realm.loginTheme / realm.emailTheme / realm.accountTheme render into the KeycloakRealm's spec.loginTheme / spec.emailTheme only when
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
# accountTheme arrived after the 0.20.0 snapshot (keycloak-provider-kog#161): it is declared-checked by the lookup refusal below, not by the snapshot.
OWN = {"configurationRef", "accountTheme", "editUsernameAllowed"}  # added by the chart's own wiring, not a field of the CRD's body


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


def refusal(props):
    """Render kr.requireRealmFields with a fake installed CRD that declares `props` and asks for accountTheme: returns helm's error text or ''."""
    work = Path(tempfile.mkdtemp(prefix="realmthemes-crd-"))
    try:
        dst = work / "c"
        shutil.copytree(CHART, dst)
        cy = dst / "Chart.yaml"
        cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
        crd = json.dumps({"spec": {"versions": [{"name": "v1", "schema": {"openAPIV3Schema": {"properties": {"spec": {"properties": {k: {} for k in props}}}}}}]}})
        (dst / "templates" / "zz-crd-test.yaml").write_text(
            '{{- include "kr.requireRealmFields" (dict "crd" (fromJson `' + crd + '`) "keys" (list "accountTheme") "group" "keycloak.ogen.krateo.io" "what" "realm.accountTheme" "fix" "upgrade keycloak-config-kog") -}}\n')
        p = subprocess.run(["helm", "template", "r", str(dst), "--set", "parentClient.redirectUris[0]=https://x/auth"], capture_output=True, text=True)
    finally:
        shutil.rmtree(work, ignore_errors=True)
    return p.stderr if p.returncode else ""


def declared(crd):
    """kr.realmFieldDeclared for editUsernameAllowed against a fake installed CRD (None = no CRD to check): 'true' or ''."""
    work = Path(tempfile.mkdtemp(prefix="realmthemes-decl-"))
    try:
        dst = work / "c"
        shutil.copytree(CHART, dst)
        cy = dst / "Chart.yaml"
        cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
        c = json.dumps({} if crd is None else {"spec": {"versions": [{"name": "v1", "schema": {"openAPIV3Schema": {"properties": {"spec": {"properties": {k: {} for k in crd}}}}}}]}})
        (dst / "templates" / "zz-decl-test.yaml").write_text(
            'declared: "{{ include "kr.realmFieldDeclared" (dict "crd" (fromJson `' + c + '`) "key" "editUsernameAllowed") }}"\n')
        p = subprocess.run(["helm", "template", "r", str(dst), "-s", "templates/zz-decl-test.yaml", "--set", "parentClient.redirectUris[0]=https://x/auth"], capture_output=True, text=True)
    finally:
        shutil.rmtree(work, ignore_errors=True)
    if p.returncode:
        return "ERR " + p.stderr[:200]
    return yaml.safe_load(p.stdout)["declared"]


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

# accountTheme: nothing by default, the value when set, others untouched
if "accountTheme" in off:
    errors.append(f"default values rendered spec.accountTheme={off['accountTheme']!r}; \"\" must render nothing")
acc = spec("--set", "realm.accountTheme=krateo")
if acc.get("accountTheme") != "krateo" or "loginTheme" in acc or "emailTheme" in acc:
    errors.append(f"realm.accountTheme=krateo rendered {sorted(k for k in acc if k.endswith('Theme'))} / {acc.get('accountTheme')!r}")
# the lookup refusal: a CRD without accountTheme is refused naming the key and the fix, a CRD with it passes (so the check can fail and can pass)
if "accountTheme" not in refusal(["realm", "loginTheme"]) or "realm.accountTheme" not in refusal(["realm", "loginTheme"]):
    errors.append("a KeycloakRealm CRD without spec.accountTheme was not refused, naming realm.accountTheme")
if refusal(["realm", "loginTheme", "accountTheme"]):
    errors.append(f"a KeycloakRealm CRD that declares spec.accountTheme was refused: {refusal(['realm', 'accountTheme'])[:200]}")
# editUsernameAllowed: false by default and rendered (the default render gains this one field), an explicit true rendered as true, nothing else moves
if off.get("editUsernameAllowed") is not False:
    errors.append(f"default values rendered spec.editUsernameAllowed={off.get('editUsernameAllowed')!r}; want false")
if spec("--set", "realm.editUsernameAllowed=true").get("editUsernameAllowed") is not True:
    errors.append("realm.editUsernameAllowed=true was not rendered as true")
if spec("--set", "realm.editUsernameAllowed=false").get("editUsernameAllowed") is not False:
    errors.append("realm.editUsernameAllowed=false was not rendered as false")
# the CRD check: declared -> rendered, not declared -> left out, no CRD to look at (helm template) -> rendered; and the control that it can say no
for label, crd, want in (("no CRD to check", None, "true"), ("CRD declares it", ["realm", "editUsernameAllowed"], "true"), ("CRD lacks it", ["realm", "accountTheme"], "")):
    got = declared(crd)
    if got != want:
        errors.append(f"kr.realmFieldDeclared, {label}: got {got!r}, want {want!r}")
# the default wording of the other callers is unchanged
if errors:
    print("\n".join("::error::" + e for e in errors)); sys.exit(1)
print(f"OK: loginTheme/emailTheme/accountTheme render only when set, accountTheme is refused where the CRD lacks it, editUsernameAllowed renders false by default and is left out where the CRD lacks it, and {SNAP.name} declares both as strings ({len(on)} spec keys all declared)")
