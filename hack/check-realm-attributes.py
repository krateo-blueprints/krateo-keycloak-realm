#!/usr/bin/env python3
"""CI gate: realm.attributes renders into the one KeycloakRealm's spec.attributes.

WHAT.
  - realm.attributes is rendered (acr.loa.map, a JSON string, kept verbatim);
  - it is merged with the adminEventsExpiration attribute that events.expiration derives;
  - adminEventsExpiration inside realm.attributes fails the render, naming realm.events.expiration;
  - an empty map (and the default) renders no `attributes:` key when nothing else sets one.

SELF-TEST. The control render must carry the attribute, so a gate that reads nothing cannot pass.
"""
import json, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

CHART = Path("helm/krateo-keycloak-realm")
LOA = '{"silver":1,"gold":2}'


def render(*extra):
    work = Path(tempfile.mkdtemp(prefix="realmattrs-"))
    try:
        dst = work / "c"
        shutil.copytree(CHART, dst)
        cy = dst / "Chart.yaml"
        cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
        return subprocess.run(["helm", "template", "r", str(dst), "--set", "parentClient.redirectUris[0]=https://x/auth", *extra],
                              capture_output=True, text=True)
    finally:
        shutil.rmtree(work, ignore_errors=True)


def spec(*extra):
    p = render(*extra)
    if p.returncode != 0:
        sys.exit(f"::error::render failed: {p.stderr.strip()[:400]}")
    realms = [d for d in yaml.safe_load_all(p.stdout) if d and d.get("kind") == "KeycloakRealm"]
    if len(realms) != 1:
        sys.exit(f"::error::expected exactly one KeycloakRealm, got {len(realms)}")
    return realms[0]["spec"]


def values_file(content):
    f = tempfile.NamedTemporaryFile("w", suffix=".yaml", delete=False)
    f.write(yaml.safe_dump(content))
    f.close()
    return f.name


errors = []
loa = ("-f", values_file({"realm": {"attributes": {"acr.loa.map": LOA}}}))

# attributes rendered (events.expiration defaults on, so this is also the merge with adminEventsExpiration)
got = spec(*loa).get("attributes")
if got is None or got.get("acr.loa.map") != LOA:
    errors.append(f"realm.attributes acr.loa.map not rendered verbatim: {got}")
if json.loads(got.get("acr.loa.map", "null")) != {"silver": 1, "gold": 2}:
    errors.append("acr.loa.map is not the JSON given")

# merged with adminEventsExpiration
merged = spec(*loa, "--set", "realm.adminEvents.enabled=true", "--set", "realm.events.expiration=1209600").get("attributes", {})
if merged != {"acr.loa.map": LOA, "adminEventsExpiration": "1209600"}:
    errors.append(f"attributes not merged with adminEventsExpiration: {merged}")

# adminEventsExpiration alone, as before
alone = spec("--set", "realm.adminEvents.enabled=true", "--set", "realm.events.expiration=1209600").get("attributes")
if alone != {"adminEventsExpiration": "1209600"}:
    errors.append(f"adminEventsExpiration alone changed: {alone}")

# conflict fails, naming events.expiration
p = render("-f", values_file({"realm": {"attributes": {"adminEventsExpiration": "5"}}}))
if p.returncode == 0 or "realm.events.expiration" not in p.stderr:
    errors.append(f"adminEventsExpiration in realm.attributes must fail naming realm.events.expiration, rc={p.returncode}: {p.stderr.strip()[:200]}")

# empty map and nothing else: no attributes key
none = spec("--set", "realm.adminEvents.enabled=false")
if "attributes" in none:
    errors.append(f"no attributes expected with an empty map and admin events off: {none['attributes']}")
none = spec("--set", "realm.adminEvents.enabled=false", "-f", values_file({"realm": {"attributes": {}}}))
if "attributes" in none:
    errors.append("an empty realm.attributes rendered an attributes key")

for e in errors:
    print(f"::error::{e}")
if errors:
    sys.exit(1)
print("realm.attributes: rendered, merged with adminEventsExpiration, conflict refused, empty map renders nothing.")
