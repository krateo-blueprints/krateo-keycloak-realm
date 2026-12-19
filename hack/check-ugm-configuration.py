#!/usr/bin/env python3
"""CI gate: identityLifecycle.enabled renders the KeycloakUserGroupMembershipConfiguration that identity-lifecycle's
GroupMembership controller (>= 0.12.0) names by kog.configurationRef (default keycloak-admin) on every
KeycloakUserGroupMembership it creates. users[].groups cannot render GroupMemberships without identityLifecycle.enabled
(the render refuses it), so identityLifecycle.enabled is the whole condition.

Cases, each rendered with `helm template`:
  (a) on, kind served: exactly one, named configuration.name, in the release namespace, with the keep policy and the
      same token reference as the KeycloakUserConfiguration rendered in the same set (positive control).
  (b) on, kind not served: the render FAILS naming keycloak-config-kog >= 0.23.0 and the --api-versions string.
  (c) off: no KeycloakUserGroupMembershipConfiguration (KeycloakRealmConfiguration still renders, the control).
  (d) a non-default configuration.name is honoured.
  (e) users[].groups with identityLifecycle off is refused, so no GroupMembership can exist without the Configuration.
Usage: hack/check-ugm-configuration.py   (from the repo root; needs helm and pyyaml)
"""
import shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

CHART = Path("helm/krateo-keycloak-realm")
KIND = "KeycloakUserGroupMembershipConfiguration"
API = "keycloak.ogen.krateo.io/v1alpha1/" + KIND
BASE = ["--set", "parentClient.redirectUris[0]=https://x/auth", "--set", "oidcConfig.enabled=false"]
ON = ["--set", "identityLifecycle.enabled=true"]

work = Path(tempfile.mkdtemp(prefix="ugmcfg-"))
dst = work / "c"
shutil.copytree(CHART, dst)
cy = dst / "Chart.yaml"
cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))


def render(extra, apis):
    extra = ["--set-json", "identityLifecycle.extraDefaultClientScopes=[]", *extra]  # this gate is about the UGM Configuration only
    args = []
    for a in apis:
        args += ["--api-versions", a]
    p = subprocess.run(["helm", "template", "release", str(dst), "-n", "krateo-system", *BASE, *args, *extra],
                       capture_output=True, text=True)
    return p.returncode, [d for d in yaml.safe_load_all(p.stdout) if d], p.stderr


def of(docs, kind):
    return [d for d in docs if d["kind"] == kind]


errors = []
try:
    rc, docs, err = render(ON, [API])
    if rc != 0:
        errors.append(f"(a) render failed: {err.strip()[:300]}")
    else:
        got, ref = of(docs, KIND), of(docs, "KeycloakUserConfiguration")
        if len(got) != 1 or len(ref) != 1:
            errors.append(f"(a) expected one {KIND} and one KeycloakUserConfiguration, got {len(got)} and {len(ref)}")
        else:
            c, r = got[0], ref[0]
            if c["apiVersion"] != "keycloak.ogen.krateo.io/v1alpha1":
                errors.append(f"(a) apiVersion {c['apiVersion']!r}")
            if c["metadata"]["name"] != "keycloak-admin":
                errors.append(f"(a) name is {c['metadata']['name']!r}, want keycloak-admin")
            if c["metadata"]["namespace"] != "krateo-system":
                errors.append(f"(a) namespace is {c['metadata']['namespace']!r}, want the release namespace")
            if c["metadata"].get("annotations", {}).get("helm.sh/resource-policy") != "keep":
                errors.append("(a) lacks helm.sh/resource-policy: keep")
            if c["spec"]["authentication"] != r["spec"]["authentication"]:
                errors.append("(a) tokenRef differs from the KeycloakUserConfiguration")
            if not errors:
                print(f"(a) on + served: exactly one {KIND}, name keycloak-admin, release namespace, keep policy, same tokenRef")

    rc, docs, err = render(ON, [])
    if rc == 0:
        errors.append("(b) render succeeded although the kind is not served (silent skip)")
    elif "keycloak-config-kog >= 0.23.0" not in err or f"--api-versions {API}" not in err:
        errors.append(f"(b) failure does not name keycloak-config-kog >= 0.23.0 and the --api-versions string: {err.strip()[:300]}")
    else:
        print("(b) on, not served: render fails naming keycloak-config-kog >= 0.23.0 and the --api-versions string")

    rc, docs, err = render([], [])
    if rc != 0:
        errors.append(f"(c) default render failed: {err.strip()[:300]}")
    elif of(docs, KIND) or not of(docs, "KeycloakRealmConfiguration"):
        errors.append(f"(c) off: {KIND} rendered or the KeycloakRealmConfiguration control is missing")
    else:
        print(f"(c) off: no {KIND}, KeycloakRealmConfiguration still renders")

    rc, docs, err = render(ON + ["--set", "configuration.name=custom-admin"], [API])
    names = [d["metadata"]["name"] for d in of(docs, KIND)]
    if rc != 0 or names != ["custom-admin"]:
        errors.append(f"(d) configuration.name not honoured: rc={rc} names={names} {err.strip()[:200]}")
    else:
        print("(d) configuration.name=custom-admin is honoured")

    rc, docs, err = render(["--set", "groups[0].name=g", "--set", "users[0].username=ada", "--set-json", 'users[0].groups=["g"]',
                            "--set", "identityLifecycle.baseURL=http://kc:8080"], [API, "identity.krateo.io/v1alpha1/GroupMembership"])
    if rc == 0 or "needs identityLifecycle.enabled" not in err:
        errors.append(f"(e) users[].groups without identityLifecycle.enabled must fail: rc={rc} {err.strip()[:200]}")
    else:
        print("(e) users[].groups without identityLifecycle.enabled is refused")
finally:
    shutil.rmtree(work, ignore_errors=True)

for e in errors:
    print(f"::error::{e}")
sys.exit(1 if errors else 0)
