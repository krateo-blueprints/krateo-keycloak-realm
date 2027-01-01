#!/usr/bin/env python3
"""CI gate: the KeycloakClientProfiles this chart renders is valid against keycloak-config-kog's own schema for the kind
(hack/testdata snapshot), enums included. The API server refuses a value outside an enum and drops a field the schema does
not declare, and `helm template` sees neither.

  render    agentRegistration on: every profile and executor is valid, with no undeclared field.
  controls  the same object with an unknown client-uri-fields name, and with an unknown configuration key, is refused.

Usage: hack/check-client-profiles.py   (from the repo root; needs helm, pyyaml and jsonschema)
"""
import copy, shutil, subprocess, sys, tempfile
from pathlib import Path
import jsonschema
import yaml

CHART = Path("helm/krateo-keycloak-realm")
OAS = yaml.safe_load(Path("hack/testdata/keycloak-config-kog-clientprofiles-oas.yaml").read_text())


def closed(node):
    """The schema with refs resolved and every object closed, as the CRD behaves (an undeclared field is lost)."""
    if isinstance(node, list):
        return [closed(v) for v in node]
    if not isinstance(node, dict):
        return node
    if "$ref" in node:
        return closed(OAS["components"]["schemas"][node["$ref"].rsplit("/", 1)[1]])
    out = {k: closed(v) for k, v in node.items()}
    if out.get("type") == "object" and "properties" in out:
        out["additionalProperties"] = False
    return out


SCHEMA = closed(OAS["components"]["schemas"]["ClientProfiles"])


def problems(spec):
    body = {"profiles": spec.get("profiles", [])}
    return [f"{'/'.join(map(str, e.absolute_path))}: {e.message}" for e in jsonschema.Draft7Validator(SCHEMA).iter_errors(body)]


work = Path(tempfile.mkdtemp(prefix="profiles-"))
errors = []
try:
    chart = work / "chart"
    shutil.copytree(CHART, chart)
    cy = chart / "Chart.yaml"
    cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
    p = subprocess.run(["helm", "template", "r", str(chart), "-n", "krateo-system",
                        "--set", "parentClient.redirectUris[0]=https://cmp.example.com/auth?kind=oidc",
                        "--set", "agentRegistration.enabled=true", "--set", "mcp.audience=https://mcp.example.com/mcp"],
                       capture_output=True, text=True)
    if p.returncode:
        sys.exit("::error::render failed: " + p.stderr)
    objs = [d for d in yaml.safe_load_all(p.stdout) if d and d["kind"] == "KeycloakClientProfiles"]
    if len(objs) != 1:
        sys.exit(f"::error::expected one KeycloakClientProfiles, rendered {len(objs)}")
    spec = objs[0]["spec"]
    errors += problems(spec)
    executors = spec["profiles"][0]["executors"]
    target = next(i for i, e in enumerate(executors) if "client-uri-fields" in (e.get("configuration") or {}))
    for label, change in (("an unknown client-uri-fields name", lambda c: c["client-uri-fields"].append("notAClientUriField")),
                          ("an unknown configuration key", lambda c: c.update({"not-a-key": True}))):
        bad = copy.deepcopy(spec)
        change(bad["profiles"][0]["executors"][target]["configuration"])
        if not problems(bad):
            errors.append(f"control: {label} is accepted, so the check cannot fail")
finally:
    shutil.rmtree(work)
if errors:
    for e in errors:
        print(f"::error::{e}")
    sys.exit(1)
print("Checked KeycloakClientProfiles against keycloak-config-kog's schema: render and controls.")
