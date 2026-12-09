#!/usr/bin/env python3
"""CI gate: oidcConfig.stepUp renders authn's OIDCConfig spec.stepUp, and only as authn's CRD allows.

WHAT.
  - unset (the default): the OIDCConfig has no stepUp key at all;
  - only acrValues: stepUp carries acrValues and neither maxAge nor ttl (authn's defaults apply);
  - all three set: all three rendered, and the whole object is valid against authn-crds 0.41.0;
  - ttl under 10m (authn's MinStepUpTTL) and maxAge of zero fail the render; 10m, 1h, 600s pass; non-simple durations
    (1.5h, 100ms, ...) are refused by the schema;
  - an acrValue with whitespace, empty acrValues, an unknown member, and stepUp without acrValues are refused;
  - with realm.attributes["acr.loa.map"] set, an acrValue that is not a key of it is refused, naming the value;
    in the map it passes; without the map nothing is checked.

SELF-TEST. The "all three" control must be valid against the closed CRD schema and a mutant with an undeclared
stepUp member must not be, so a gate that reads nothing cannot pass.
"""
import copy, json, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml, jsonschema

CHART = Path("helm/krateo-keycloak-realm")
SCHEMA = json.loads(Path("hack/testdata/authn-crds-0.41.0-oidcconfig.schema.json").read_text())
API = "oidc.authn.krateo.io/v1alpha1/OIDCConfig"
LOA = '{"silver":1,"gold":2}'
BASE = ["--set", "parentClient.redirectUris[0]=https://cmp.example.com/auth?kind=oidc",
        "--set", "oidcConfig.keycloakUrl=https://keycloak.example.com"]


def closed(s):
    s = copy.deepcopy(s)
    def walk(n):
        if isinstance(n, dict):
            if n.get("type") == "object" and "properties" in n and not n.get("x-kubernetes-preserve-unknown-fields"):
                n.setdefault("additionalProperties", False)
            for v in n.values():
                walk(v)
        elif isinstance(n, list):
            for v in n:
                walk(v)
    walk(s)
    return s


def render(values):
    work = Path(tempfile.mkdtemp(prefix="stepup-"))
    try:
        dst = work / "c"
        shutil.copytree(CHART, dst)
        cy = dst / "Chart.yaml"
        cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
        vf = work / "values.yaml"
        vf.write_text(yaml.safe_dump(values))
        return subprocess.run(["helm", "template", "r", str(dst), "-n", "krateo-system", *BASE, "-f", str(vf),
                               "--api-versions", API], capture_output=True, text=True)
    finally:
        shutil.rmtree(work, ignore_errors=True)


def oidc(values):
    p = render(values)
    if p.returncode != 0:
        sys.exit(f"::error::render failed: {p.stderr.strip()[:400]}")
    found = [d for d in yaml.safe_load_all(p.stdout) if d and d.get("kind") == "OIDCConfig"]
    if len(found) != 1:
        sys.exit(f"::error::expected one OIDCConfig, got {len(found)}")
    return found[0]


errors = []


def refused(label, values, *needles):
    p = render(values)
    if p.returncode == 0:
        errors.append(f"{label}: rendered, expected a refusal")
    elif not all(n in p.stderr for n in needles):
        errors.append(f"{label}: refused without {needles}: {p.stderr.strip()[:300]}")


def step(**kw):
    return {"oidcConfig": {"stepUp": kw}}


strict = closed(SCHEMA)

o = oidc({})
if "stepUp" in o["spec"]:
    errors.append("stepUp rendered although oidcConfig.stepUp is unset")
o = oidc({"oidcConfig": {"stepUp": {}}})
if "stepUp" in o["spec"]:
    errors.append("stepUp rendered for an empty oidcConfig.stepUp")

o = oidc(step(acrValues=["gold"]))
if o["spec"].get("stepUp") != {"acrValues": ["gold"]}:
    errors.append(f"acrValues only: unexpected stepUp {o['spec'].get('stepUp')}")
jsonschema.validate(o, strict)

o = oidc(step(acrValues=["silver", "gold"], maxAge="2m", ttl="10m"))
if o["spec"].get("stepUp") != {"acrValues": ["silver", "gold"], "maxAge": "2m", "ttl": "10m"}:
    errors.append(f"all three: unexpected stepUp {o['spec'].get('stepUp')}")
try:
    jsonschema.validate(o, strict)
except jsonschema.ValidationError as e:
    errors.append(f"all three: invalid against authn-crds 0.41.0: {e.message}")
mutant = copy.deepcopy(o)
mutant["spec"]["stepUp"]["notAField"] = "x"
try:
    jsonschema.validate(mutant, strict)
    errors.append("self-test: an undeclared stepUp member was NOT refused")
except jsonschema.ValidationError:
    pass

# sendMaxAge (authn 0.64.0): absent unless set, rendered for true and for false. The pinned 0.41.0 snapshot predates it, so
# the closed schema gets the one boolean member for these renders; any other undeclared member is still refused.
smx = copy.deepcopy(strict)
smx["properties"]["spec"]["properties"]["stepUp"]["properties"]["sendMaxAge"] = {"type": "boolean"}
for val in (True, False):
    o = oidc(step(acrValues=["gold"], sendMaxAge=val))
    if o["spec"]["stepUp"].get("sendMaxAge") is not val:
        errors.append(f"sendMaxAge {val} was not rendered: {o['spec']['stepUp']}")
    jsonschema.validate(o, smx)
if "sendMaxAge" in oidc(step(acrValues=["gold"]))["spec"]["stepUp"]:
    errors.append("sendMaxAge rendered although unset")
refused("non-boolean sendMaxAge", step(acrValues=["gold"], sendMaxAge="no"), "sendMaxAge")

for good in ("10m", "1h", "600s", "1h30m"):
    if oidc(step(acrValues=["gold"], ttl=good))["spec"]["stepUp"]["ttl"] != good:
        errors.append(f"ttl {good} was not rendered")
for short in ("9m59s", "599s", "5m", "0s"):
    refused(f"ttl {short}", step(acrValues=["gold"], ttl=short), "oidcConfig.stepUp.ttl", "MinStepUpTTL")
for bad in ("1.5h", "10", "PT10M", "100ms", "-10m", "1m1h", ""):
    refused(f"non-simple ttl {bad!r}", step(acrValues=["gold"], ttl=bad), "stepUp/ttl")
    refused(f"non-simple maxAge {bad!r}", step(acrValues=["gold"], maxAge=bad), "stepUp/maxAge")
refused("maxAge 0s", step(acrValues=["gold"], maxAge="0s"), "maxAge")
if oidc(step(acrValues=["gold"], maxAge="30s"))["spec"]["stepUp"]["maxAge"] != "30s":
    errors.append("maxAge 30s was not rendered")
refused("whitespace acrValue", step(acrValues=["gold level"]))
refused("empty acrValue", step(acrValues=[""]))
refused("empty acrValues", step(acrValues=[]))
refused("no acrValues", step(ttl="15m"), "acrValues")
refused("unknown member", step(acrValues=["gold"], level=2))
refused("acrValue not in acr.loa.map",
        {"realm": {"attributes": {"acr.loa.map": LOA}}, **step(acrValues=["gold", "platinum"])},
        "platinum", "acr.loa.map", "gold, silver")
refused("acr.loa.map not JSON", {"realm": {"attributes": {"acr.loa.map": "gold=2"}}, **step(acrValues=["gold"])}, "acr.loa.map")
ok = oidc({"realm": {"attributes": {"acr.loa.map": LOA}}, **step(acrValues=["silver", "gold"])})
if ok["spec"]["stepUp"]["acrValues"] != ["silver", "gold"]:
    errors.append("acrValues in acr.loa.map were not rendered")
oidc(step(acrValues=["anything"]))  # no map: not guarded

print("Checked oidcConfig.stepUp: unset, acrValues only, all three, the refusals and the acr.loa.map guard.")
for e in errors:
    print(f"::error::{e}")
sys.exit(1 if errors else 0)
