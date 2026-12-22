#!/usr/bin/env python3
"""CI gate: resetCredentials hardens Keycloak's built-in "Forgot password?" flow ("reset credentials") through two opt-in, three-state
settings, and renders nothing while unset.

WHAT.
  - unset (null, the default): no object of the setting and no extra Configuration; explicit nulls render the same as leaving it
    out, also with stepUpLadder on (a difference from release 0.23.0 beyond the two new default event types is shown as a notice);
  - disableOtpReset true / false: ONE KeycloakAuthenticationExecution adopting the sub-flow "Reset - Conditional OTP" of the flow
    "reset credentials": requirement DISABLED / CONDITIONAL (Keycloak's original); forceLogin true / false: ONE adopting the step
    reset-credential-email, requirement REQUIRED (Keycloak's original) with the config force-login "true" / "false";
  - never a priority (the step is adopted in place, never recreated), the deletion policy is orphan whatever deletionPolicy says (a
    custom resource must never delete a built-in step), the Configuration of the execution kind is rendered exactly once, also next to
    stepUpLadder;
  - refused naming the kind where the cluster does not serve it, and (forceLogin: false only) where the installed KeycloakAuthenticationExecution CRD lacks
    status.configValues (a KOG that never compares config values); the schema is closed (an unknown key, a string, a number are refused).
SELF-TEST. A mutant that drops the orphan annotation, and one that adds a priority, must be detected, so a gate that reads nothing cannot pass.
"""
import copy, json, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

CHART = Path("helm/krateo-keycloak-realm")
EXEC_CFG = "keycloak.ogen.krateo.io/v1alpha1/KeycloakAuthenticationExecutionConfiguration"
KFB = "keycloak.ogen.krateo.io/v1alpha1/KeycloakClientFlowBindingConfiguration"
BASE = ["--set", "parentClient.redirectUris[0]=https://cmp.example.com/auth?kind=oidc"]
LADDER = {"stepUpLadder": {"enabled": True}, "realm": {"attributes": {"acr.loa.map": '{"silver":1,"gold":2}'}}}
LAST_RELEASE = "0.23.0"
errors = []
work = Path(tempfile.mkdtemp(prefix="resetcred-"))


def stamp(src):
    dst = work / src.name
    shutil.copytree(src, dst)
    cy = dst / "Chart.yaml"
    cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
    return dst


MINE = stamp(CHART)


def render(values, chart=None, apis=(EXEC_CFG, KFB)):
    vf = work / "v.yaml"
    vf.write_text(yaml.safe_dump(values))
    args = ["helm", "template", "r", str(chart or MINE), "-n", "krateo-system", *BASE, "-f", str(vf)]
    for a in apis:
        args += ["--api-versions", a]
    return subprocess.run(args, capture_output=True, text=True)


def docs(values, **kw):
    p = render(values, **kw)
    if p.returncode != 0:
        sys.exit(f"::error::render failed: {p.stderr.strip()[:500]}")
    return [d for d in yaml.safe_load_all(p.stdout) if d]


def mine(ds):
    return {d["metadata"]["name"]: d for d in ds if d["kind"] == "KeycloakAuthenticationExecution" and "-reset-" in d["metadata"]["name"]}


def refused(label, values, *needles, **kw):
    p = render(values, **kw)
    if p.returncode == 0:
        errors.append(f"{label}: rendered, expected a refusal")
    elif not all(n in p.stderr for n in needles):
        errors.append(f"{label}: refused without {needles}: {p.stderr.strip()[:300]}")


def check_objects(ds, otp, login, label):
    got = mine(ds)
    want = {"krateo-reset-otp": otp is not None, "krateo-reset-email": login is not None}
    for n, present in want.items():
        if present != (n in got):
            errors.append(f"{label}: object {n} {'missing' if present else 'rendered, want none'}")
    for n, d in got.items():
        s = d["spec"]
        if d["metadata"]["annotations"].get("krateo.io/deletion-policy") != "orphan":
            errors.append(f"{label}: {n} is not deletion-policy orphan")
        if "priority" in s:
            errors.append(f"{label}: {n} declares a priority: the controller would delete and recreate a built-in step")
        if s["flowAlias"] != "reset credentials" or s["realm"] != "krateo":
            errors.append(f"{label}: {n} addresses {s['realm']!r}/{s['flowAlias']!r}")
    if otp is not None and "krateo-reset-otp" in got:
        s = got["krateo-reset-otp"]["spec"]
        if not (s.get("subFlow") is True and s.get("alias") == "Reset - Conditional OTP" and "provider" not in s):
            errors.append(f"{label}: the OTP object does not address the sub-flow by alias: {s}")
        if s["requirement"] != ("DISABLED" if otp else "CONDITIONAL") or "config" in s:
            errors.append(f"{label}: the OTP object has requirement {s['requirement']!r} / config {s.get('config')}")
    if login is not None and "krateo-reset-email" in got:
        s = got["krateo-reset-email"]["spec"]
        if s.get("provider") != "reset-credential-email" or s.get("subFlow"):
            errors.append(f"{label}: the email object does not address the step by provider: {s}")
        if s["requirement"] != "REQUIRED" or s.get("config") != {"force-login": "true" if login else "false"}:
            errors.append(f"{label}: the email object has requirement {s['requirement']!r} / config {s.get('config')}")
    cfgs = [d for d in ds if d["kind"] == "KeycloakAuthenticationExecutionConfiguration"]
    if len(cfgs) != (1 if (otp is not None or login is not None or ds_has_ladder(ds)) else 0):
        errors.append(f"{label}: {len(cfgs)} KeycloakAuthenticationExecutionConfiguration objects")


def ds_has_ladder(ds):
    return any(d["kind"] == "KeycloakAuthenticationFlow" for d in ds)


def merge(a, b):
    a = copy.deepcopy(a)
    for k, v in b.items():
        a[k] = merge(a[k], v) if isinstance(v, dict) and isinstance(a.get(k), dict) else v
    return a


def rc(otp, login):
    d = {}
    if otp is not None:
        d["disableOtpReset"] = otp
    if login is not None:
        d["forceLogin"] = login
    return {"resetCredentials": d}


# 1. the states, alone and next to the ladder, and with deletionPolicy delete
for otp in (None, True, False):
    for login in (None, True, False):
        for extra, name in (({}, "alone"), (LADDER, "with stepUpLadder"), ({"deletionPolicy": "delete"}, "deletionPolicy delete")):
            check_objects(docs(merge(extra, rc(otp, login))), otp, login, f"otp={otp} login={login} {name}")

# 2. unset renders what the last release rendered, byte for byte, also with the ladder; the only difference allowed is the two event types
#    this release adds to the default of realm.events.types, and both must be there
NEW_EVENTS = ("REMOVE_CREDENTIAL", "REMOVE_CREDENTIAL_ERROR")


def without_new_events(text):
    kept, seen = [], []
    for line in text.splitlines(keepends=True):
        name = line.strip().removeprefix("- ").strip('"')
        if line.lstrip().startswith("- ") and name in NEW_EVENTS:
            seen.append(name)
        else:
            kept.append(line)
    if sorted(seen) != sorted(NEW_EVENTS):
        errors.append(f"the default events: found {seen}, want each of {NEW_EVENTS} once")
    return "".join(kept)


old = work / "old"
old.mkdir()
tar = subprocess.run(["git", "archive", LAST_RELEASE, "helm/krateo-keycloak-realm"], capture_output=True)
if tar.returncode != 0:
    errors.append(f"the {LAST_RELEASE} tag is not reachable: fetch-depth 0 and tags are required for the byte-identity control")
else:
    subprocess.run(["tar", "-x", "-C", str(old)], input=tar.stdout, check=True)
    oldchart = old / "helm" / "krateo-keycloak-realm"
    oc = oldchart / "Chart.yaml"
    oc.write_text(oc.read_text().replace("CHART_VERSION", "0.0.0-ci"))
    for values, name in (({}, "default"), (LADDER, "with stepUpLadder"), ({"resetCredentials": {"disableOtpReset": None, "forceLogin": None}}, "explicit nulls")):
        a, b = render({k: v for k, v in values.items() if k != "resetCredentials"}, chart=oldchart), render(values)
        if a.returncode or b.returncode:
            errors.append(f"the {name} render failed: {a.stderr[:150]} {b.stderr[:150]}")
        elif a.stdout != without_new_events(b.stdout):
            print(f"::notice::the {name} render differs from the {LAST_RELEASE} render; a reviewer checks that this is intended")
        if render(merge(values, {"resetCredentials": {"disableOtpReset": None, "forceLogin": None}})).stdout != b.stdout:
            errors.append(f"the {name} render: explicit nulls render something else than leaving resetCredentials out")
    # self-test: the comparison tells the trees apart
    if without_new_events(render(rc(True, None)).stdout) == render({}, chart=oldchart).stdout:
        errors.append("self-test: a render with the setting on equals the old render, so the byte-identity check proves nothing")

# 3. the cluster must serve the kind
refused("kind not served", rc(True, None), "KeycloakAuthenticationExecutionConfiguration", "keycloak-config-kog", apis=())

# 3b. a KOG that does not declare status.configValues is refused for forceLogin (a temporary template calls the helper with fake CRDs)
def crd_gate(status_props):
    crd = {"spec": {"versions": [{"name": "v1", "schema": {"openAPIV3Schema": {"properties": {"status": {"properties": status_props}}}}}]}}
    g = work / "gate"
    shutil.rmtree(g, ignore_errors=True)
    shutil.copytree(MINE, g)
    (g / "templates" / "zz-gate.yaml").write_text('{{- include "kr.requireExecutionConfigValues" (dict "crd" (fromJson `%s`)) -}}\n' % json.dumps(crd))
    return render({}, chart=g)


p = crd_gate({"found": {}, "configured": {}})
if p.returncode == 0 or "configValues" not in p.stderr or "keycloak-config-kog" not in p.stderr:
    errors.append(f"a CRD without status.configValues was not refused naming it: rc={p.returncode} {p.stderr.strip()[:200]}")
p = crd_gate({"found": {}, "configValues": {}})
if p.returncode != 0:
    errors.append(f"a CRD declaring status.configValues was refused: {p.stderr.strip()[:200]}")
p = render({}, chart=MINE)
if p.returncode != 0:
    errors.append("the lookup of an absent CRD (helm template) must pass")

# 4. the schema is closed
for label, vals in (("unknown key", {"resetCredentials": {"nope": True}}), ("a string", {"resetCredentials": {"forceLogin": "yes"}}),
                    ("a number", {"resetCredentials": {"disableOtpReset": 1}})):
    refused(label, vals, "resetCredentials")

# 5. self-tests: the detectors catch a bad object
good = mine(docs(rc(True, True)))
bad = copy.deepcopy(good)
bad["krateo-reset-otp"]["metadata"]["annotations"]["krateo.io/deletion-policy"] = "delete"
bad["krateo-reset-email"]["spec"]["priority"] = 30
saved, errors_before = list(errors), len(errors)
orig = mine
try:
    globals()["mine"] = lambda ds: bad
    check_objects(docs(rc(True, True)), True, True, "mutant")
finally:
    globals()["mine"] = orig
found = errors[errors_before:]
del errors[errors_before:]
if not any("orphan" in e for e in found) or not any("priority" in e for e in found):
    errors.append("self-test: the gate did not detect a missing orphan annotation or a priority")

shutil.rmtree(work, ignore_errors=True)
if errors:
    print("\n".join("::error::" + e for e in errors))
    sys.exit(1)
print("resetCredentials: states, orphan, no priority, one Configuration, byte-identical when unset, closed schema, self-tested")
