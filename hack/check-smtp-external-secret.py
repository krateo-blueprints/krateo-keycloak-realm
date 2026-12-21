#!/usr/bin/env python3
"""CI gate for realm.smtp.credentialsSecret.externalSecret: an optional ExternalSecret (external-secrets.io/v1) that produces the SMTP
credentials Secret instead of a hand-made one.

  off       externalSecret.enabled false (the default) renders no ExternalSecret, with smtp on or off; the values.yaml default is
            enabled false with the documented shape.
  render    ONE ExternalSecret named like the Secret, in the release namespace, helm.sh/resource-policy keep, target.name the Secret,
            creationPolicy Owner, refreshInterval, secretStoreRef; data = username under userKey plus ONLY the key the authType uses
            (password under passwordKey for basic, clientSecret under clientSecretKey for token); a property only when set; custom
            userKey / passwordKey / clientSecretKey names are followed.
  refusal   each fails, naming the key path: enabled without realm.smtp.enabled, with realm.smtp.auth "false", an empty store name,
            a missing username.key, a missing password.key (basic) / clientSecret.key (token) (the key of the other kind does not
            count), a property without its key, a bad kind (template, schema skipped), a cluster not serving ExternalSecret.
  schema    an unknown key, a bad kind, an over-long name / key / interval and a bad interval are refused by the schema; the node
            uses no if/then/anyOf/oneOf/not.
Usage: hack/check-smtp-external-secret.py   (from the repo root; needs helm and pyyaml)
"""
import json, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

CHART = Path("helm/krateo-keycloak-realm")
ES_API = "external-secrets.io/v1/ExternalSecret"
BASE = ["--set", "parentClient.redirectUris[0]=https://x/auth", "--set", "oidcConfig.keycloakUrl=https://kc.example.invalid"]
S = "realm.smtp."
E = S + "credentialsSecret.externalSecret."
SMTP = ["--set", S + "enabled=true", "--set", S + "host=smtp.example.invalid", "--set", S + "from=noreply@example.invalid"]
TOKEN = ["--set", S + "authType=token", "--set", S + "token.url=https://idp.example.invalid/t", "--set", S + "token.clientId=example-client",
         "--set", S + "token.scope=https://mail.example.invalid/.default"]
ON = ["--set", E + "enabled=true", "--set", E + "secretStoreRef.name=example-store", "--set", E + "username.key=smtp/user"]
PW = ["--set", E + "password.key=smtp/pass"]
CS = ["--set", E + "clientSecret.key=smtp/secret"]
errors = []
work = Path(tempfile.mkdtemp(prefix="smtpes-"))


def stamp():
    dst = work / "chart"
    shutil.copytree(CHART, dst)
    cy = dst / "Chart.yaml"
    cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
    return dst


def helm(chart, *args, api=True, schema=True):
    cmd = ["helm", "template", "r", str(chart), "-n", "example-ns", *BASE, *args]
    if api:
        cmd += ["--api-versions", ES_API]
    if not schema:
        cmd.append("--skip-schema-validation")
    p = subprocess.run(cmd, capture_output=True, text=True)
    return p.returncode, p.stdout, p.stderr


def ess(out):
    return [d for d in yaml.safe_load_all(out) if d and d.get("kind") == "ExternalSecret"]


def refused(chart, label, needle, *args, **kw):
    rc, _, err = helm(chart, *args, **kw)
    if rc == 0 or needle not in err:
        errors.append(f"{label}: expected a refusal containing {needle!r}, got rc={rc} {err.strip()[:220]}")


def renders(chart, label, *args):
    rc, out, err = helm(chart, *args)
    if rc:
        errors.append(f"{label}: did not render: {err.strip()[:220]}")
        return None
    return out


try:
    chart = stamp()
    # off
    for lab, a in (("smtp off", []), ("smtp on", SMTP), ("smtp on, token", [*SMTP, *TOKEN])):
        out = renders(chart, "off: " + lab, *a)
        if out is not None and ess(out):
            errors.append(f"off: {lab}: an ExternalSecret was rendered with externalSecret.enabled false")
    d = yaml.safe_load((CHART / "values.yaml").read_text())["realm"]["smtp"]["credentialsSecret"]["externalSecret"]
    want = {"enabled": False, "refreshInterval": "1h", "secretStoreRef": {"kind": "ClusterSecretStore", "name": ""},
            "username": {"key": "", "property": ""}, "password": {"key": "", "property": ""}, "clientSecret": {"key": "", "property": ""}}
    if d != want:
        errors.append(f"off: values.yaml default is not the documented shape: {d}")

    # render: basic
    out = renders(chart, "render basic", *SMTP, *ON, *PW, "--set", E + "password.property=pw")
    docs = ess(out) if out else []
    if len(docs) != 1:
        errors.append(f"render basic: expected ONE ExternalSecret, got {len(docs)}")
    else:
        x = docs[0]
        exp = {"apiVersion": "external-secrets.io/v1", "name": "keycloak-smtp", "ns": "example-ns", "keep": "keep"}
        got = {"apiVersion": x["apiVersion"], "name": x["metadata"]["name"], "ns": x["metadata"].get("namespace"),
               "keep": x["metadata"].get("annotations", {}).get("helm.sh/resource-policy")}
        if got != exp:
            errors.append(f"render basic: metadata {got} != {exp}")
        sp = x["spec"]
        if sp.get("target") != {"name": "keycloak-smtp", "creationPolicy": "Owner"}:
            errors.append(f"render basic: target {sp.get('target')}")
        if sp.get("refreshInterval") != "1h" or sp.get("secretStoreRef") != {"kind": "ClusterSecretStore", "name": "example-store"}:
            errors.append(f"render basic: refreshInterval/secretStoreRef {sp.get('refreshInterval')} {sp.get('secretStoreRef')}")
        if sp.get("data") != [{"secretKey": "username", "remoteRef": {"key": "smtp/user"}},
                              {"secretKey": "password", "remoteRef": {"key": "smtp/pass", "property": "pw"}}]:
            errors.append(f"render basic: data {sp.get('data')}")
    # render: token, custom key names, SecretStore, interval; a stray password key must not be rendered
    out = renders(chart, "render token", *SMTP, *TOKEN, *ON, *CS, *PW, "--set", E + "username.property=u", "--set", E + "secretStoreRef.kind=SecretStore",
                  "--set", E + "refreshInterval=15m", "--set", S + "credentialsSecret.name=example-mail", "--set", S + "credentialsSecret.userKey=user",
                  "--set", S + "credentialsSecret.clientSecretKey=secret")
    docs = ess(out) if out else []
    if len(docs) != 1:
        errors.append(f"render token: expected ONE ExternalSecret, got {len(docs)}")
    else:
        sp = docs[0]["spec"]
        if docs[0]["metadata"]["name"] != "example-mail" or sp["target"]["name"] != "example-mail":
            errors.append("render token: the ExternalSecret and its target must be named like credentialsSecret.name")
        if sp.get("data") != [{"secretKey": "user", "remoteRef": {"key": "smtp/user", "property": "u"}},
                              {"secretKey": "secret", "remoteRef": {"key": "smtp/secret"}}]:
            errors.append(f"render token: data {sp.get('data')} (only username and clientSecret, under the configured keys)")
        if sp.get("refreshInterval") != "15m" or sp["secretStoreRef"] != {"kind": "SecretStore", "name": "example-store"}:
            errors.append(f"render token: refreshInterval/secretStoreRef {sp.get('refreshInterval')} {sp['secretStoreRef']}")
    # the Secret the realm reads is the one produced
    out = renders(chart, "render realm ref", *SMTP, *ON, *PW)
    realm = [d for d in yaml.safe_load_all(out or "") if d and d.get("kind") == "KeycloakRealm"]
    if not realm or realm[0]["spec"].get("smtpCredentialsRef", {}).get("name") != "keycloak-smtp":
        errors.append("render: the KeycloakRealm must reference the produced Secret keycloak-smtp")

    # refusals, each naming the key path
    P = "realm.smtp.credentialsSecret.externalSecret"
    refused(chart, "without realm.smtp.enabled", f"{P}.enabled needs realm.smtp.enabled", *ON, *PW)
    refused(chart, "auth false", f"{P}.enabled needs realm.smtp.auth", *SMTP, "--set-string", S + "auth=false", *ON, *PW)
    refused(chart, "empty store name", f"{P}.secretStoreRef.name is required", *SMTP, "--set", E + "enabled=true", "--set", E + "username.key=u", *PW)
    refused(chart, "no username key", f"{P}.username.key is required", *SMTP, "--set", E + "enabled=true", "--set", E + "secretStoreRef.name=s", *PW)
    refused(chart, "basic without password key", f"{P}.password.key is required when realm.smtp.authType is basic", *SMTP, *ON, *CS)
    refused(chart, "token without clientSecret key", f"{P}.clientSecret.key is required when realm.smtp.authType is token", *SMTP, *TOKEN, *ON, *PW)
    refused(chart, "property without key (the kind the authType does not use too)", f"{P}.clientSecret.property is set without {P}.clientSecret.key",
            *SMTP, *ON, *PW, "--set", E + "clientSecret.property=p")
    refused(chart, "bad kind, schema skipped", f"{P}.secretStoreRef.kind must be", *SMTP, *ON, *PW, "--set", E + "secretStoreRef.kind=Bogus", schema=False)
    refused(chart, "ExternalSecret kind not served", "external-secrets.io/v1/ExternalSecret", *SMTP, *ON, *PW, api=False)
    refused(chart, "ExternalSecret kind not served names the key", P + ".enabled needs the kind ExternalSecret", *SMTP, *ON, *PW, api=False)

    # schema
    refused(chart, "schema: unknown key", "additional properties", *SMTP, *ON, *PW, "--set", E + "bogus=1")
    refused(chart, "schema: unknown key in username", "additional properties", *SMTP, *ON, *PW, "--set", E + "username.extra=1")
    refused(chart, "schema: bad kind", "secretStoreRef", *SMTP, *ON, *PW, "--set", E + "secretStoreRef.kind=Bogus")
    refused(chart, "schema: over-long store name", "secretStoreRef", *SMTP, *ON, *PW, "--set", E + "secretStoreRef.name=" + "a" * 254)
    refused(chart, "schema: over-long key", "username", *SMTP, *ON, *PW, "--set", E + "username.key=" + "a" * 1025)
    refused(chart, "schema: over-long interval", "refreshInterval", *SMTP, *ON, *PW, "--set", E + "refreshInterval=" + "1h" * 9)
    refused(chart, "schema: bad interval", "refreshInterval", *SMTP, *ON, *PW, "--set", E + "refreshInterval=soon")
    node = json.load(open(CHART / "values.schema.json"))["properties"]["realm"]["properties"]["smtp"]["properties"]["credentialsSecret"]["properties"]["externalSecret"]
    text = json.dumps(node)
    for kw in ("if", "then", "else", "anyOf", "oneOf", "allOf", "not"):
        if f'"{kw}"' in text:
            errors.append(f"schema: the externalSecret node uses {kw}")
    # controls: the comparisons above can fail (a deliberately wrong expectation is caught)
    out = renders(chart, "control render", *SMTP, *ON, *PW)
    if out and ess(out)[0]["spec"]["data"] == [{"secretKey": "username", "remoteRef": {"key": "wrong"}}]:
        errors.append("control failed: the data comparison cannot fail")
    rc, _, err = helm(chart, *SMTP, *ON, *PW)
    if rc != 0:
        errors.append(f"control: the valid input must render: {err[:150]}")
finally:
    shutil.rmtree(work, ignore_errors=True)

if errors:
    for e in errors:
        print("::error::" + e)
    sys.exit(1)
print("Checked: off renders none; ONE ExternalSecret with the documented fields (basic and token); every refusal names its key path; schema bounds hold.")
