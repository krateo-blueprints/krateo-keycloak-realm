#!/usr/bin/env python3
"""CI gate for the chart's krateo.io/render-values annotation (core-provider >= 2.13.172, core-provider#906, contents.go
RenderValuesAnnotation): the root Chart.yaml names a file, relative to the chart root, that core-provider passes as user values
(as `helm template -f`) when it renders the chart to record its images, because the chart's defaults alone are refused.

Packages the chart as the release does and requires:
  - the annotation exists and is a relative path with no `..`, and the file is IN the package (.helmignore must not drop it);
  - rendering the unpacked package with that file succeeds and yields zero container images (no `image`/`images` key, no
    container or initContainer anywhere in the rendered objects: the chart renders only CRs, so the recorded set is empty);
  - control: the same package WITHOUT the file is refused with the parentClient.redirectUris message (so the file is what makes the
    render pass, not an accident of the defaults), and the file's values differ from the defaults.
Two arms, so the result does not depend on the APIs the cluster serves: none served, and every kind the chart gates on served (OIDCConfig,
which changes the default render; GroupMembership, KeycloakClientEnablementConfiguration, KeycloakClientFlowBindingConfiguration, whose
gates apply only with users[].groups, agentClientRequests or stepUpLadder, all off by default). The OIDCConfig arm must really render
the OIDCConfig, or the arm proves nothing.
Usage: hack/check-render-values.py   (from the repo root; needs helm and pyyaml)
"""
import shutil, subprocess, sys, tarfile, tempfile
from pathlib import Path
import yaml

CHART = Path("helm/krateo-keycloak-realm")
NAME = "krateo-keycloak-realm"
GATED = ["oidc.authn.krateo.io/v1alpha1/OIDCConfig", "identity.krateo.io/v1alpha1/GroupMembership",
         "keycloak.ogen.krateo.io/v1alpha1/KeycloakClientEnablementConfiguration",
         "keycloak.ogen.krateo.io/v1alpha1/KeycloakClientFlowBindingConfiguration",
         "keycloak.ogen.krateo.io/v1alpha1/KeycloakUserGroupMembershipConfiguration",
         "keycloak.ogen.krateo.io/v1alpha1/KeycloakClientDefaultClientScopeConfiguration"]
errors = []
work = Path(tempfile.mkdtemp(prefix="render-values-"))


def helm(*args):
    p = subprocess.run(["helm", *args], capture_output=True, text=True)
    return p.returncode, p.stdout, p.stderr


def images(node, path=""):
    """Every place a rendered object could carry a container image."""
    found = []
    if isinstance(node, dict):
        for k, v in node.items():
            if k in ("image", "images", "containers", "initContainers", "ephemeralContainers"):
                found.append(f"{path}/{k}")
            found += images(v, f"{path}/{k}")
    elif isinstance(node, list):
        for i, v in enumerate(node):
            found += images(v, f"{path}[{i}]")
    return found


try:
    src = work / "src"
    shutil.copytree(CHART, src)
    cy = src / "Chart.yaml"
    cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
    meta = yaml.safe_load(cy.read_text())
    rel = (meta.get("annotations") or {}).get("krateo.io/render-values")
    if not rel:
        sys.exit("::error::Chart.yaml has no krateo.io/render-values annotation")
    if rel.startswith("/") or ".." in Path(rel).parts:
        sys.exit(f"::error::krateo.io/render-values {rel!r} must be a relative path inside the package")
    rc, _, err = helm("package", str(src), "--destination", str(work / "out"))
    if rc:
        sys.exit(f"::error::helm package failed: {err[:300]}")
    tgz = next((work / "out").glob("*.tgz"))
    with tarfile.open(tgz) as t:
        names = t.getnames()
        t.extractall(work / "unpacked", filter="data")
    if f"{NAME}/{rel}" not in names:
        errors.append(f"krateo.io/render-values {rel!r} is not in the package (.helmignore?)")
    else:
        pkg = work / "unpacked" / NAME
        values = yaml.safe_load((pkg / rel).read_text())
        defaults = yaml.safe_load((pkg / "values.yaml").read_text())
        if not isinstance(values, dict) or values == defaults or values.get("parentClient") == defaults.get("parentClient"):
            errors.append("the render-values file must be a map that differs from the defaults (it supplies parentClient.redirectUris)")
        arms = {"no extra API served": [], "every gated API served": [x for api in GATED for x in ("--api-versions", api)]}
        kinds = {}
        for arm, extra in arms.items():
            rc, out, err = helm("template", "r", str(pkg), "-f", str(pkg / rel), *extra)
            docs = [d for d in yaml.safe_load_all(out) if d] if rc == 0 else []
            if rc != 0 or not docs:
                errors.append(f"[{arm}] the packaged chart does not render with {rel}: rc={rc} {err.strip()[:300]}")
                continue
            kinds[arm] = sorted(d["kind"] for d in docs)
            found = [f"{d['kind']}{p}" for d in docs for p in images(d)]
            if found:
                errors.append(f"[{arm}] the render yields container images/containers: {found[:5]}")
            else:
                print(f"render-values: {rel} is packaged; [{arm}] {len(docs)} objects, zero images")
        if len(kinds) == 2:
            a, b = kinds.values()
            if "OIDCConfig" in a or "OIDCConfig" not in b or sorted(b) != sorted(a + ["OIDCConfig"]):
                errors.append(f"the arms must differ by exactly the OIDCConfig (served only in the second): {sorted(set(a) ^ set(b))}")
        # control: without the file the defaults alone are refused, with the specific message
        rc, _, err = helm("template", "r", str(pkg))
        if rc == 0:
            errors.append("the chart renders WITHOUT the render-values file: the control did not run (defaults must stay refused)")
        elif "parentClient.redirectUris is required when parentClient.enabled" not in err:
            errors.append(f"the defaults were refused, but not by the redirectUris guard: {err.strip()[:300]}")
        else:
            print("control: the defaults alone are refused:", next(l for l in err.splitlines() if "redirectUris" in l)[:120])
finally:
    shutil.rmtree(work, ignore_errors=True)

if errors:
    for e in errors:
        print(f"::error::{e}")
    sys.exit(1)
print("krateo.io/render-values: OK")
