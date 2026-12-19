#!/usr/bin/env python3
"""End-to-end assertions for identityProviders[], run by stepup-ladder.sh against a realm released from THIS chart with the
published keycloak-config-kog. No sign-in: the custom resources reach Ready, and Keycloak's admin API lists what they declared.
Never prints a token or a Secret value.

  - the KeycloakIdentityProvider and KeycloakIdentityProviderMapper objects of the release are all Ready
  - Keycloak lists both aliases with their provider ids, and the oidc provider's client id
  - the oidc provider's client secret reached Keycloak (Keycloak returns it masked, so a masked value proves one is stored), and
    the secret's value is in no custom resource of the release
  - the mapper reached Keycloak with the group path and sync mode values declared

Modes: no argument = the checks above; `mapper-removed` = the release was upgraded with the mapper removed from values: the mapper
is gone from Keycloak and the OIDC provider is still listed (control); `saml-removed` = the SAML provider was removed too: its
alias is gone from Keycloak and the OIDC alias remains. (Values removal must end the trust and the grant: the kinds render
krateo.io/deletion-policy: delete.)

Env: NS (release namespace), KC_URL (admin API base, e.g. a port-forward), UG_REALM, IDP_REL (the release name), KUBECONFIG.
Exit status: the number of failed checks.
"""
import base64
import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.request

NS, KC, REALM, REL = os.environ["NS"], os.environ["KC_URL"], os.environ["UG_REALM"], os.environ["IDP_REL"]
SECRET = "ug-idp-client"
FAILS = 0


def verdict(name, ok, text):
    global FAILS
    FAILS += 0 if ok else 1
    print("CHECK %s %s  %s" % (name, "PASS" if ok else "FAIL", text), flush=True)


def kubectl(*args):
    p = subprocess.run(["kubectl", *args], capture_output=True, text=True)
    return p.returncode, p.stdout, p.stderr


def token():
    rc, out, _ = kubectl("-n", NS, "get", "secret", "keycloak-admin-token", "-o", "jsonpath={.data.token}")
    return base64.b64decode(out).decode()


def admin_get(path):
    req = urllib.request.Request(KC + "/admin/realms/" + REALM + path, headers={"Authorization": "Bearer " + token()})
    try:
        with urllib.request.urlopen(req, timeout=20) as r:
            return json.loads(r.read() or b"null")
    except (urllib.error.URLError, OSError, ValueError):
        return None


def poll(fn, tries=72, pause=5):
    last = None
    for _ in range(tries):
        done, last = fn()
        if done:
            return True, last
        time.sleep(pause)
    return False, last


def crs(kind):
    rc, out, _ = kubectl("-n", NS, "get", kind, "-l", "app.kubernetes.io/instance=" + REL, "-o", "json")
    return json.loads(out)["items"] if rc == 0 else None


def ready(o):
    return any(c.get("type") == "Ready" and c.get("status") == "True" for c in (o.get("status") or {}).get("conditions") or [])


def all_ready(kind, n):
    def f():
        items = crs(kind)
        return (items is not None and len(items) == n and all(ready(i) for i in items)), items
    return f


def main():
    ok, last = poll(all_ready("keycloakidentityprovider.keycloak.ogen.krateo.io", 2))
    verdict("idp-a", ok, "both KeycloakIdentityProvider objects are Ready (%s)" % ", ".join(
        "%s=%s" % (i["spec"]["alias"], ready(i)) for i in last or []))
    ok, last = poll(all_ready("keycloakidentityprovidermapper.keycloak.ogen.krateo.io", 1))
    verdict("idp-b", ok, "the KeycloakIdentityProviderMapper is Ready (%s)" % ", ".join(
        "%s=%s" % (i["spec"]["name"], ready(i)) for i in last or []))

    ok, idps = poll(lambda: ((lambda l: (l is not None and {"upstream-oidc", "upstream-saml"} <= {i["alias"] for i in l}, l))(admin_get("/identity-provider/instances"))))
    by = {i["alias"]: i for i in idps or []}
    verdict("idp-c", ok and by["upstream-oidc"]["providerId"] == "oidc" and by["upstream-saml"]["providerId"] == "saml",
            "Keycloak lists %s" % sorted("%s(%s)" % (a, i["providerId"]) for a, i in by.items()))
    oidc = by.get("upstream-oidc", {})
    verdict("idp-d", (oidc.get("config") or {}).get("clientId") == "broker" and (oidc.get("config") or {}).get("syncMode") == "FORCE",
            "the oidc provider carries its declared clientId and syncMode (clientId=%s syncMode=%s)" % (
                (oidc.get("config") or {}).get("clientId"), (oidc.get("config") or {}).get("syncMode")))
    stored = (oidc.get("config") or {}).get("clientSecret")
    verdict("idp-e", stored not in (None, ""), "the oidc provider has a client secret stored in Keycloak (masked: %s)" % (set(stored) == {"*"} if stored else None))

    rc, out, _ = kubectl("-n", NS, "get", "secret", SECRET, "-o", "jsonpath={.data.clientSecret}")
    value = base64.b64decode(out).decode() if rc == 0 and out else ""
    allcrs = ""
    for kind in ("keycloakidentityprovider.keycloak.ogen.krateo.io", "keycloakidentityprovidermapper.keycloak.ogen.krateo.io"):
        allcrs += json.dumps(crs(kind))
    verdict("idp-f", len(value) >= 16 and value not in allcrs, "the client secret value is in no custom resource of the release")

    ok, maps = poll(lambda: ((lambda l: (bool(l), l))(admin_get("/identity-provider/instances/upstream-oidc/mappers"))))
    m = next((x for x in maps or [] if x.get("name") == "team-a-to-group"), {})
    cfg = m.get("config") or {}
    verdict("idp-g", cfg.get("group") == "/tenants" and cfg.get("syncMode") == "FORCE" and m.get("identityProviderMapper") == "oidc-advanced-group-idp-mapper",
            "Keycloak lists the mapper with group=%s syncMode=%s type=%s" % (cfg.get("group"), cfg.get("syncMode"), m.get("identityProviderMapper")))


def mapper_removed():
    ok, idps = poll(lambda: ((lambda l: (l is not None and "upstream-oidc" in {i["alias"] for i in l}, l))(admin_get("/identity-provider/instances"))))
    verdict("idp-h", ok, "control: the OIDC provider is still listed after the mapper was removed from values (%s)" % sorted(i["alias"] for i in idps or []))
    ok, maps = poll(lambda: ((lambda l: (l is not None and "team-a-to-group" not in {m.get("name") for m in l}, l))(admin_get("/identity-provider/instances/upstream-oidc/mappers"))))
    verdict("idp-i", ok, "the removed mapper is gone from Keycloak (mappers now %s)" % sorted(m.get("name") for m in maps or []))


def saml_removed():
    ok, idps = poll(lambda: ((lambda l: (l is not None and "upstream-saml" not in {i["alias"] for i in l}, l))(admin_get("/identity-provider/instances"))))
    aliases = sorted(i["alias"] for i in idps or [])
    verdict("idp-j", ok and aliases == ["upstream-oidc"], "the removed SAML provider is gone from Keycloak and the OIDC provider remains (%s)" % aliases)


if __name__ == "__main__":
    {"": main, "mapper-removed": mapper_removed, "saml-removed": saml_removed}[sys.argv[1] if len(sys.argv) > 1 else ""]()
    sys.exit(FAILS)
