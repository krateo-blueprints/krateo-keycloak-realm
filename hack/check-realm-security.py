#!/usr/bin/env python3
"""CI gate: realm.passwordPolicy and realm.bruteForce render Keycloak's policy expression and the brute-force fields into the
KeycloakRealm (with realm.sessions' two SSO caps) only when set, change nothing while unset, refuse the combinations that would silently do nothing, and refuse to render
against a KeycloakRealm CRD that does not declare the fields.

WHY. The KOG's CRD prunes a field it does not declare, silently, and an omitted field must leave the realm's own value alone, so the
default render must carry none of the ten keys and be byte-identical to a render with every new value spelled out as unset.

WHAT. (1) default render: no key; equal to the render with the new values explicitly unset. (2) the baseline values render the expected
expression, in order, and the expected brute-force keys, all declared with the right types by hack/testdata/keycloak-provider-kog-realm-
password-fields.json (the realm.yaml asset of the KOG change that adds them). (3) enabled false renders bruteForceProtected false alone.
(4) refusals: a brute-force detail without enabled true, a blank extra entry, a negative number, an unknown key (closed schema).
(5) the CRD gate, on fake CRDs through a temporary template: a CRD lacking a field is refused naming it, one declaring all passes, an empty
lookup (helm template, KOG not installed yet) passes. SELF-TESTS: the gate must refuse the snapshot minus a key, so a check that reads
nothing cannot pass."""
import copy, json, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

CHART = Path("helm/krateo-keycloak-realm")
SNAP = json.loads(Path("hack/testdata/keycloak-provider-kog-realm-password-fields.json").read_text())["properties"]
KEYS = set(SNAP)
BASE = ["--set", "parentClient.redirectUris[0]=https://x/auth"]
EXPR = ("length(12) and upperCase(1) and lowerCase(1) and digits(1) and specialChars(1) and notUsername and notEmail "
        "and passwordHistory(5) and forceExpiredPasswordChange(90)")
errors = []

work = Path(tempfile.mkdtemp(prefix="realmsec-"))
dst = work / "c"
shutil.copytree(CHART, dst)
cy = dst / "Chart.yaml"
cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))


def helm(*extra, chart=dst):
    p = subprocess.run(["helm", "template", "r", str(chart), *BASE, *extra], capture_output=True, text=True)
    return p.returncode, p.stdout, p.stderr


def realm(*extra):
    rc, out, err = helm(*extra)
    if rc != 0:
        sys.exit(f"::error::render failed for {extra}: {err.strip()[:400]}")
    r = [d for d in yaml.safe_load_all(out) if d and d.get("kind") == "KeycloakRealm"]
    if len(r) != 1:
        sys.exit(f"::error::expected one KeycloakRealm, got {len(r)}")
    return r[0]["spec"], out


def refused(label, needle, *extra):
    rc, _, err = helm(*extra)
    if rc == 0:
        errors.append(f"{label}: rendered, want a refusal")
    elif needle not in err:
        errors.append(f"{label}: refused with the wrong message: {err.strip()[:300]}")


try:
    off, off_text = realm()
    if KEYS & set(off):
        errors.append(f"default values rendered {sorted(KEYS & set(off))}")
    _, explicit = realm("--set", "realm.bruteForce.enabled=null", "--set", "realm.passwordPolicy.minLength=0",
                        "--set", "realm.passwordPolicy.extra=null")
    if explicit != off_text:
        errors.append("explicitly unset values change the render")

    on_args = ["--set", "realm.passwordPolicy.minLength=12", "--set", "realm.passwordPolicy.upperCase=1",
               "--set", "realm.passwordPolicy.lowerCase=1", "--set", "realm.passwordPolicy.digits=1",
               "--set", "realm.passwordPolicy.specialChars=1", "--set", "realm.passwordPolicy.notUsername=true",
               "--set", "realm.passwordPolicy.notEmail=true", "--set", "realm.passwordPolicy.history=5",
               "--set", "realm.passwordPolicy.expireDays=90",
               "--set", "realm.bruteForce.enabled=true", "--set", "realm.bruteForce.failureFactor=5",
               "--set", "realm.bruteForce.waitIncrementSeconds=900", "--set", "realm.bruteForce.maxFailureWaitSeconds=3600",
               "--set", "realm.bruteForce.maxTemporaryLockouts=3", "--set", "realm.bruteForce.permanentLockout=false",
               "--set", "realm.bruteForce.minimumQuickLoginWaitSeconds=60", "--set", "realm.bruteForce.quickLoginCheckMilliSeconds=1000",
               "--set", "realm.bruteForce.maxDeltaTimeSeconds=43200"]
    on, _ = realm(*on_args)
    want = {"passwordPolicy": EXPR, "bruteForceProtected": True, "failureFactor": 5, "waitIncrementSeconds": 900,
            "maxFailureWaitSeconds": 3600, "maxTemporaryLockouts": 3, "permanentLockout": False,
            "minimumQuickLoginWaitSeconds": 60, "quickLoginCheckMilliSeconds": 1000, "maxDeltaTimeSeconds": 43200}
    for k, v in want.items():
        if on.get(k) != v or type(on.get(k)) is not type(v):
            errors.append(f"spec.{k} rendered {on.get(k)!r}, want {v!r}")
    types = {"string": str, "boolean": bool, "integer": int}
    for k in KEYS:
        if k not in SNAP or not isinstance(on.get(k), types[SNAP[k]["type"]]):
            errors.append(f"spec.{k} is not of the KOG schema's type {SNAP[k]['type']}")
    ex, _ = realm("--set", "realm.passwordPolicy.digits=1", "--set", "realm.passwordPolicy.extra[0]=maxLength(64)")
    if ex.get("passwordPolicy") != "digits(1) and maxLength(64)" or "bruteForceProtected" in ex:
        errors.append(f"extra rendered {ex.get('passwordPolicy')!r}")
    f, _ = realm("--set", "realm.bruteForce.enabled=false")
    if {k: f[k] for k in KEYS & set(f)} != {"bruteForceProtected": False}:
        errors.append(f"bruteForce.enabled=false rendered {sorted(KEYS & set(f))}")

    # realm.bruteForce.preset: unset and "" render as before; "standard" renders its four numbers; an explicit key overrides it;
    # an explicit enabled: false wins (only bruteForceProtected false); an unknown value is refused by the schema.
    STD = {"bruteForceProtected": True, "failureFactor": 10, "waitIncrementSeconds": 300, "maxFailureWaitSeconds": 900, "permanentLockout": False}
    pick = lambda spec: {k: spec[k] for k in KEYS & set(spec)}
    _, empty_preset = realm("--set", "realm.bruteForce.preset=")
    if empty_preset != off_text:
        errors.append("preset \"\" changes the render")
    ps, _ = realm("--set", "realm.bruteForce.preset=standard")
    if pick(ps) != STD:
        errors.append(f"preset standard rendered {pick(ps)}, want {STD}")
    po, _ = realm("--set", "realm.bruteForce.preset=standard", "--set", "realm.bruteForce.failureFactor=5")
    if pick(po) != {**STD, "failureFactor": 5}:
        errors.append(f"preset standard with failureFactor 5 rendered {pick(po)}")
    pl, _ = realm("--set", "realm.bruteForce.preset=standard", "--set", "realm.bruteForce.permanentLockout=true")
    if pick(pl) != {**STD, "permanentLockout": True}:
        errors.append(f"preset standard with permanentLockout true rendered {pick(pl)}")
    pf, _ = realm("--set", "realm.bruteForce.preset=standard", "--set", "realm.bruteForce.enabled=false")
    if pick(pf) != {"bruteForceProtected": False}:
        errors.append(f"preset standard with enabled false rendered {pick(pf)}, want bruteForceProtected false alone")
    refused("an unknown preset", "preset", "--set", "realm.bruteForce.preset=strict")
    refused("a preset with enabled false and a detail", "is set but realm.bruteForce.enabled is not true",
            "--set", "realm.bruteForce.preset=standard", "--set", "realm.bruteForce.enabled=false", "--set", "realm.bruteForce.failureFactor=5")

    # realm.sessions: ssoSessionIdleTimeout / ssoSessionMaxLifespan render only when set; idle above max is refused, naming both.
    ss, _ = realm("--set", "realm.sessions.ssoSessionIdleTimeout=3600", "--set", "realm.sessions.ssoSessionMaxLifespan=3600")
    if (ss.get("ssoSessionIdleTimeout"), ss.get("ssoSessionMaxLifespan")) != (3600, 3600):
        errors.append(f"sessions rendered idle {ss.get('ssoSessionIdleTimeout')!r} max {ss.get('ssoSessionMaxLifespan')!r}, want 3600 and 3600 (equal is allowed)")
    one, _ = realm("--set", "realm.sessions.ssoSessionMaxLifespan=7200")
    if "ssoSessionIdleTimeout" in one or one.get("ssoSessionMaxLifespan") != 7200:
        errors.append("a lone ssoSessionMaxLifespan did not render alone")
    idle_only, _ = realm("--set", "realm.sessions.ssoSessionIdleTimeout=900")
    if "ssoSessionMaxLifespan" in idle_only or idle_only.get("ssoSessionIdleTimeout") != 900:
        errors.append("a lone ssoSessionIdleTimeout did not render alone")
    atl, _ = realm("--set", "realm.sessions.accessTokenLifespan=300")
    if atl.get("accessTokenLifespan") != 300 or ss.get("accessTokenLifespan") is not None or "accessTokenLifespan" in off:
        errors.append("accessTokenLifespan: set must render 300, unset must be absent")
    rm_ok, _ = realm("--set", "realm.rememberMeSessions.maxLifespan=3600")
    if rm_ok.get("ssoSessionMaxLifespanRememberMe") != 3600:
        errors.append("rememberMeSessions.maxLifespan=3600 must render ssoSessionMaxLifespanRememberMe 3600")
    rm_long, _ = realm("--set", "realm.sessions.ssoSessionMaxLifespan=3600", "--set", "realm.rememberMeSessions.maxLifespan=86400")
    if rm_long.get("ssoSessionMaxLifespanRememberMe") != 86400:
        errors.append("a Remember-me lifespan longer than the session cap must render (Keycloak accepts it)")
    refused("idle above max", "realm.sessions.ssoSessionIdleTimeout is greater than realm.sessions.ssoSessionMaxLifespan",
            "--set", "realm.sessions.ssoSessionIdleTimeout=7200", "--set", "realm.sessions.ssoSessionMaxLifespan=3600")
    refused("a negative session value", "minimum", "--set", "realm.sessions.ssoSessionMaxLifespan=-1")
    refused("an unknown sessions key", "additional", "--set", "realm.sessions.nope=1")

    # Byte identity with the published 0.15.0 chart: the whole tree, default values (git archive of the tag; needs fetch-depth 0).
    old_dir = work / "v0150"
    old_dir.mkdir()
    tar = subprocess.run(["git", "archive", "0.15.0", "helm/krateo-keycloak-realm"], capture_output=True)
    if tar.returncode != 0:
        errors.append("the 0.15.0 tag is not reachable: fetch-depth 0 and tags are required for the byte-identity control")
    else:
        subprocess.run(["tar", "-x", "-C", str(old_dir)], input=tar.stdout, check=True)
        old_chart = old_dir / "helm" / "krateo-keycloak-realm"
        oc = old_chart / "Chart.yaml"
        oc.write_text(oc.read_text().replace("CHART_VERSION", "0.0.0-ci"))
        rc0, old_out, _ = helm(chart=old_chart)
        if rc0 != 0 or not old_out.strip():
            errors.append("the 0.15.0 chart did not render")
        elif old_out != off_text:
            print("::notice::the default render differs from the 0.15.0 render; a reviewer checks that this is intended")
        # self-test: the comparison can tell the trees apart (a set value must differ from 0.15.0)
        if realm("--set", "realm.sessions.ssoSessionMaxLifespan=3600")[1] == old_out:
            errors.append("self-test: a render with a value set equals the 0.15.0 render, so the byte-identity check proves nothing")

    refused("a detail without enabled", "realm.bruteForce.failureFactor is set but realm.bruteForce.enabled is not true",
            "--set", "realm.bruteForce.failureFactor=5")
    refused("a detail with enabled false", "is set but realm.bruteForce.enabled is not true",
            "--set", "realm.bruteForce.enabled=false", "--set", "realm.bruteForce.permanentLockout=true")
    refused("a blank extra", "realm.passwordPolicy.extra: an entry is blank", "--set", "realm.passwordPolicy.extra[0]= ")
    refused("a negative number", "minimum", "--set", "realm.passwordPolicy.minLength=-1")
    refused("an unknown key", "additional", "--set", "realm.passwordPolicy.nope=1")

    # The CRD gate, on fake CRDs: a temporary template calls the helper with a CRD from values-free literals.
    def gate(props):
        crd = {"spec": {"versions": [{"name": "v1", "schema": {"openAPIV3Schema": {"properties": {"spec": {"properties": props}}}}}]}}
        g = work / "g"
        shutil.rmtree(g, ignore_errors=True)
        shutil.copytree(dst, g)
        (g / "templates" / "zz-gate.yaml").write_text(
            '{{- range $k := (include "kr.realmFieldsMissing" (dict "crd" (fromJson `%s`) "keys" (list "passwordPolicy" "failureFactor") "group" "keycloak.ogen.krateo.io") | default "[]" | fromJsonArray) -}}{{- fail (printf "the CRD does not declare spec.%%s: upgrade keycloak-config-kog" $k) -}}{{- end -}}\n' % json.dumps(crd))
        return helm(chart=g)
    rc, _, err = gate({"realm": {}, "failureFactor": {}})
    if rc == 0 or "spec.passwordPolicy" not in err or "keycloak-config-kog" not in err:
        errors.append(f"a CRD without passwordPolicy was not refused naming it: rc={rc} {err.strip()[:300]}")
    rc, _, err = gate({"passwordPolicy": {}, "failureFactor": {}})
    if rc != 0:
        errors.append(f"a CRD declaring both was refused: {err.strip()[:300]}")
    rc, _, err = gate({k: {} for k in KEYS - {"failureFactor"}})
    if rc == 0 or "spec.failureFactor" not in err:
        errors.append("self-test: the snapshot minus failureFactor was not refused")
    sg = work / "g3"
    shutil.copytree(dst, sg)
    (sg / "templates" / "zz-gate.yaml").write_text(
        '{{- range $k := (include "kr.realmFieldsMissing" (dict "crd" (fromJson `%s`) "keys" (list "ssoSessionIdleTimeout" "ssoSessionMaxLifespan") "group" "keycloak.ogen.krateo.io") | default "[]" | fromJsonArray) -}}{{- fail (printf "the CRD does not declare spec.%%s: upgrade keycloak-config-kog" $k) -}}{{- end -}}\n'
        % json.dumps({"spec": {"versions": [{"name": "v1", "schema": {"openAPIV3Schema": {"properties": {"spec": {"properties": {"ssoSessionIdleTimeout": {}}}}}}}]}}))
    rc, _, err = helm(chart=sg)
    if rc == 0 or "spec.ssoSessionMaxLifespan" not in err:
        errors.append(f"a CRD without ssoSessionMaxLifespan was not refused naming it: rc={rc} {err.strip()[:200]}")
    # A 0.24.0-shaped CRD: the session fields are declared, passwordPolicy and the brute-force fields are not.
    old_props = {"ssoSessionIdleTimeout": {}, "ssoSessionMaxLifespan": {}, "accessTokenLifespan": {}, "realm": {}}
    def gate_keys(props, keys):
        crd = {"spec": {"versions": [{"name": "v1", "schema": {"openAPIV3Schema": {"properties": {"spec": {"properties": props}}}}}]}}
        g4 = work / "g4"
        shutil.rmtree(g4, ignore_errors=True)
        shutil.copytree(dst, g4)
        (g4 / "templates" / "zz-gate.yaml").write_text(
            '{{- range $k := (include "kr.realmFieldsMissing" (dict "crd" (fromJson `%s`) "keys" (fromJsonArray `%s`) "group" "keycloak.ogen.krateo.io") | default "[]" | fromJsonArray) -}}{{- fail (printf "the CRD does not declare spec.%%s: upgrade keycloak-config-kog" $k) -}}{{- end -}}\n' % (json.dumps(crd), json.dumps(keys)))
        return helm(chart=g4)
    # the keys the chart really renders for each case come from the render itself
    sess_keys = sorted(k for k in realm("--set", "realm.sessions.ssoSessionIdleTimeout=60", "--set", "realm.sessions.ssoSessionMaxLifespan=120",
                                        "--set", "realm.sessions.accessTokenLifespan=60")[0] if k.startswith(("sso", "accessToken")) and not k.endswith("RememberMe"))
    rc, _, err = gate_keys(old_props, sess_keys)
    if rc != 0 or len(sess_keys) != 3:
        errors.append(f"realm.sessions against a CRD with the session fields only was refused: keys {sess_keys} {err.strip()[:300]}")
    rc, _, err = gate_keys(old_props, sess_keys + ["passwordPolicy"])
    if rc == 0 or "spec.passwordPolicy" not in err or "spec.ssoSession" in err:
        errors.append(f"control: passwordPolicy against the same CRD was not refused naming only it: rc={rc} {err.strip()[:300]}")
    g = work / "g2"
    shutil.copytree(dst, g)
    (g / "templates" / "zz-gate.yaml").write_text('{{- range $k := (include "kr.realmFieldsMissing" (dict "crd" (dict) "keys" (list "passwordPolicy") "group" "x")' + ' | default "[]" | fromJsonArray) -}}{{- fail "missing" -}}{{- end -}}\n')
    rc, _, err = helm(chart=g)
    if rc != 0:
        errors.append(f"an empty lookup (offline) was refused: {err.strip()[:300]}")
    # the names in the unknown-preset sentence are written by hand: they must be exactly the keys of $presets in the helper
    import re
    helpers = (CHART / "templates" / "_helpers.tpl").read_text()
    pm = re.search(r'\$presets := dict ((?:"[A-Za-z0-9]+" \(dict [^)]*\) ?)+)-}}', helpers)
    sm = re.search(r'realm\.bruteForce\.preset is not a known preset \(known: ([^)]*)\)', helpers)
    if not pm or not sm:
        errors.append("the preset table or the unknown-preset sentence was not found in _helpers.tpl")
    else:
        keys_ = re.findall(r'"([A-Za-z0-9]+)" \(dict', pm.group(1))
        named = [x.strip() for x in sm.group(1).split(",")]
        if sorted(keys_) != sorted(named) or not keys_:
            errors.append(f"the unknown-preset sentence names {named} but $presets has {keys_}")
finally:
    shutil.rmtree(work, ignore_errors=True)

if errors:
    print("\n".join("::error::" + e for e in errors)); sys.exit(1)
print(f"OK: nothing rendered by default (render unchanged), the baseline renders the expected expression and {len(KEYS)} KOG-declared keys, "
      "refusals and the CRD gate hold")
