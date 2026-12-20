#!/usr/bin/env python3
"""CI gate: identityLifecycle.agentClientRequests.enabled renders the KeycloakClientEnablementConfiguration
that identity-lifecycle's agentClientRequests feature (>= 0.7.2) names by kog.configurationRef (default keycloak-admin).

Four cases, each rendered with `helm template`:
  (a) off (default): no KeycloakClientEnablementConfiguration.
  (b) on, with the kind served (--api-versions): exactly one, named configuration.name, carrying the keep policy,
      the same token Secret as the other Configurations.
  (c) on, kind not served: the render FAILS naming keycloak-config-kog >= 0.17.0 and the --api-versions string
      (never a silent skip: identity-lifecycle would wait forever for the Configuration).
  (d) on, identityLifecycle.enabled=false: the render FAILS naming identityLifecycle.enabled.
Usage: hack/check-client-enablement.py   (from the repo root; needs helm and pyyaml)
"""
import shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

CHART = Path("helm/krateo-keycloak-realm")
KIND = "KeycloakClientEnablementConfiguration"
KCE_API = "keycloak.ogen.krateo.io/v1alpha1/" + KIND
UGM_API = "keycloak.ogen.krateo.io/v1alpha1/KeycloakUserGroupMembershipConfiguration"  # rendered with identityLifecycle.enabled
KDC_API = "keycloak.ogen.krateo.io/v1alpha1/KeycloakClientDefaultClientScopeConfiguration"  # identityLifecycle.extraDefaultClientScopes (default kc-admin-api) renders this Configuration
OIDC_API = "oidc.authn.krateo.io/v1alpha1/OIDCConfig"
BASE = ["--set", "parentClient.redirectUris[0]=https://x/auth", "--set", "oidcConfig.keycloakUrl=https://kc.example.com"]
ON = ["--set", "identityLifecycle.enabled=true", "--set", "identityLifecycle.agentClientRequests.enabled=true"]

work = Path(tempfile.mkdtemp(prefix="kce-"))
dst = work / "c"
shutil.copytree(CHART, dst)
cy = dst / "Chart.yaml"
cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))


def render(extra, apis):
    args = []
    for a in apis:
        args += ["--api-versions", a]
    p = subprocess.run(["helm", "template", "release", str(dst), "-n", "krateo-system", *BASE, *args, *extra],
                       capture_output=True, text=True)
    return p.returncode, p.stdout, p.stderr


errors = []
try:
    rc, out, err = render([], [OIDC_API])
    if rc != 0:
        errors.append(f"(a) default render failed: {err.strip()[:300]}")
    elif any(d and d["kind"] == KIND for d in yaml.safe_load_all(out)):
        errors.append(f"(a) {KIND} rendered with agentClientRequests off")
    else:
        print(f"(a) off: no {KIND} rendered")

    rc, out, err = render(ON, [OIDC_API, UGM_API, KDC_API, KCE_API])
    if rc != 0:
        errors.append(f"(b) render failed: {err.strip()[:300]}")
    else:
        docs = [d for d in yaml.safe_load_all(out) if d]
        kce = [d for d in docs if d["kind"] == KIND]
        ref = [d for d in docs if d["kind"] == "KeycloakRealmConfiguration"]
        if len(kce) != 1:
            errors.append(f"(b) expected exactly one {KIND}, rendered {len(kce)}")
        else:
            c = kce[0]
            if c["metadata"]["name"] != "keycloak-admin":
                errors.append(f"(b) name is {c['metadata']['name']!r}, want keycloak-admin")
            if c["metadata"].get("annotations", {}).get("helm.sh/resource-policy") != "keep":
                errors.append("(b) lacks helm.sh/resource-policy: keep")
            if c["apiVersion"] != "keycloak.ogen.krateo.io/v1alpha1":
                errors.append(f"(b) apiVersion {c['apiVersion']!r}")
            if not ref or c["spec"]["authentication"] != ref[0]["spec"]["authentication"]:
                errors.append("(b) authentication differs from the other Configurations")
            if not errors:
                print(f"(b) on + served: exactly one {KIND} named keycloak-admin, keep policy, same token Secret")

    rc, out, err = render(ON, [OIDC_API, UGM_API, KDC_API])
    if rc == 0:
        errors.append("(c) render succeeded although the kind is not served (silent skip)")
    elif "keycloak-config-kog >= 0.17.0" not in err or f"--api-versions {KCE_API}" not in err:
        errors.append(f"(c) failure does not name keycloak-config-kog >= 0.17.0 and the --api-versions string: {err.strip()[:300]}")
    else:
        print(f"(c) on, not served: render fails: {next((l for l in err.splitlines() if "rror" in l), err)[:400]}")

    rc, out, err = render(["--set", "identityLifecycle.agentClientRequests.enabled=true"], [OIDC_API, UGM_API, KDC_API, KCE_API])
    if rc == 0:
        errors.append("(d) render succeeded with identityLifecycle.enabled=false")
    elif "requires identityLifecycle.enabled" not in err:
        errors.append(f"(d) failure does not name identityLifecycle.enabled: {err.strip()[:300]}")
    else:
        print(f"(d) on, identityLifecycle off: render fails: {next((l for l in err.splitlines() if "rror" in l), err)[:400]}")
finally:
    shutil.rmtree(work, ignore_errors=True)

for e in errors:
    print(f"::error::{e}")
sys.exit(1 if errors else 0)
