#!/usr/bin/env python3
"""CI gate for realm.privacyNotice: the link to the privacy notice on the sign-in pages.

  default    unset renders the same objects as the merge base with origin/main, apart from the other new defaults named in _norm.py; a render with the
             block set differs (positive control).
  render     the block becomes the one realm attribute krateoPrivacyNotice (JSON: default, urls), next to the realm's other attributes and nothing
             else changes; enabled false becomes an empty notice; the text arrives whole, also with & and % in an address.
  refusals   enabled without addresses, a default language without an address, addresses with enabled unset, a key that is no locale code, the
             attribute set by hand, an address that is not plain https: each fails with its sentence. The good addresses pass (positive control).
  schema     every string of the block has maxLength and a pattern; no if/then/anyOf/oneOf/not.
Usage: hack/check-privacy-notice.py   (from the repo root; needs helm, git and pyyaml)
"""
import json, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

sys.path.insert(0, str(Path(__file__).resolve().parent))
from _norm import objects as parsed, strip_new_events as _sn

CHART = Path("helm/krateo-keycloak-realm")
EN, IT = "https://www.example.com/privacy", "https://www.example.com/it/privacy?a=1&b=%20x#top"
BOTH = {"enabled": True, "defaultLanguage": "en", "urls": {"en": EN, "it": IT}}
errors = []
checks = 0
work = Path(tempfile.mkdtemp(prefix="privacy-"))


def ok(cond, msg):
    global checks
    checks += 1
    if not cond:
        errors.append(msg)


def stamp(src, name):
    dst = work / name
    shutil.copytree(src, dst)
    cy = dst / "Chart.yaml"
    cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
    return dst


def render(chart, realm, *extra):
    vf = work / "values.yaml"
    vf.write_text(yaml.safe_dump({"parentClient": {"redirectUris": ["https://cmp.example.com/auth"]}, "realm": realm}))
    return subprocess.run(["helm", "template", "r", str(chart), "-n", "krateo-system", "-f", str(vf), *extra], capture_output=True, text=True)


def objects(realm):
    p = render(cur, realm)
    if p.returncode:
        sys.exit(f"::error::render failed: {p.stderr.strip()[:600]}")
    return [d for d in yaml.safe_load_all(p.stdout) if d]


def attributes(objs):
    realms = [d for d in objs if d["kind"] == "KeycloakRealm"]
    ok(len(realms) == 1, f"expected exactly one KeycloakRealm, got {len(realms)}")
    return realms[0]["spec"].get("attributes", {})


def refused(label, realm, needle, *extra):
    p = render(cur, realm, *extra)
    ok(p.returncode != 0 and needle in p.stderr, f"refusals ({label}): rc={p.returncode}, wanted {needle!r}: {p.stderr.strip()[:300]}")


try:
    cur = stamp(CHART, "cur")

    # default
    mb = subprocess.run(["git", "merge-base", "origin/main", "HEAD"], capture_output=True, text=True)
    if mb.returncode:
        errors.append("default: no merge base with origin/main here (the lint job checks out the whole history): cannot prove the render is unchanged")
    else:
        (work / "base").mkdir()
        subprocess.run(f"git archive {mb.stdout.strip()} {CHART} | tar -x -C {work / 'base'}", shell=True, check=True)
        old = stamp(work / "base" / CHART, "old")
        for label, realm in {"defaults": {}, "attributes of its own": {"attributes": {"acr.loa.map": '{"1":1,"2":2}'}},
                             "no attributes": {"adminEvents": {"enabled": False}}}.items():
            a, b = render(old, realm), render(cur, realm)
            ok(a.returncode == 0 and b.returncode == 0 and parsed(_sn(a.stdout)) == parsed(_sn(b.stdout)), f"default ({label}): the render differs from the merge base: {a.stderr[:200]} {b.stderr[:200]}")
    empty = {"privacyNotice": {"enabled": None, "defaultLanguage": "", "urls": {}}}
    ok(render(cur, empty).stdout == render(cur, {}).stdout, "default: the explicit empty block renders something")
    ok(render(cur, {"privacyNotice": BOTH}).stdout != render(cur, {}).stdout, "default: positive control failed: the block changes nothing")

    # render
    before = objects({"attributes": {"other": "kept"}})
    after = objects({"attributes": {"other": "kept"}, "privacyNotice": BOTH})
    got = attributes(after)
    ok(json.loads(got.get("krateoPrivacyNotice", "null")) == {"default": "en", "urls": {"en": EN, "it": IT}}, f"render: {got}")
    ok({k: v for k, v in got.items() if k != "krateoPrivacyNotice"} == attributes(before) and "other" in got, f"render: the other attributes changed: {got}")
    attributes(after).pop("krateoPrivacyNotice", None)
    ok(after == before, "render: something besides the attribute changed")
    off = attributes(objects({"privacyNotice": {**BOTH, "enabled": False}}))
    ok(off.get("krateoPrivacyNotice") == "{}", f"render: enabled false must be an empty notice: {off}")
    ok(attributes(objects({"privacyNotice": {"enabled": False}})).get("krateoPrivacyNotice") == "{}", "render: enabled false alone must be an empty notice")

    # refusals
    refused("no address", {"privacyNotice": {"enabled": True}}, "realm.privacyNotice.urls is empty")
    refused("no default language", {"privacyNotice": {"enabled": True, "urls": {"en": EN}}}, "realm.privacyNotice.defaultLanguage is not one of")
    refused("a default language without an address", {"privacyNotice": {**BOTH, "defaultLanguage": "de"}}, "realm.privacyNotice.defaultLanguage is not one of")
    refused("enabled unset", {"privacyNotice": {"defaultLanguage": "en", "urls": {"en": EN}}}, "realm.privacyNotice.enabled is not")
    refused("a key that is no locale code", {"privacyNotice": {**BOTH, "urls": {"en": EN, "e n": EN}}}, "not a locale code")
    refused("the attribute by hand", {"attributes": {"krateoPrivacyNotice": "{}"}}, "is owned by realm.privacyNotice")
    refused("an unknown key", {"privacyNotice": {"url": EN}}, "additional")

    def address(url):
        return render(cur, {"privacyNotice": {"enabled": True, "defaultLanguage": "en", "urls": {"en": url}}})

    for url in ("http://www.example.com/", "HTTPS://www.example.com/", "javascript:alert(1)", " https://www.example.com/", "data:text/html,x", "//www.example.com/",
                "/privacy", "", "https://", "https:///x", "https://a@www.example.com/", "https://www.example.com:a@x.example.com/", 'https://www.example.com/"x',
                "https://www.example.com/<x>", "https://www.example.com/'x", "https://www.example.com/a b", "https://www.example.com/\nx", "https://www.example.com/\\x",
                "https://www.example.com\u2028", "https://www.example.com/" + "a" * 2048):
        p = address(url)
        ok(p.returncode != 0 and "privacyNotice" in p.stderr, f"refusals (address {url[:60]!r}): rc={p.returncode}: {p.stderr.strip()[:200]}")
    for url in (EN, IT, "https://example.com", "https://www.example.com:8443/privacy.html", "https://xn--bcher-kva.example/?q=1", "https://www.example.com/" + "a" * 2000):
        p = address(url)
        ok(p.returncode == 0, f"refusals: control: the address {url[:60]!r} must render: {p.stderr.strip()[:200]}")

    # schema
    text = (CHART / "values.schema.json").read_text()
    block = json.loads(text)["properties"]["realm"]["properties"]["privacyNotice"]["properties"]
    for name, s in {"defaultLanguage": block["defaultLanguage"], "urls": block["urls"]["additionalProperties"]}.items():
        ok("maxLength" in s and "pattern" in s, f"schema: {name} needs maxLength and a pattern")
    for bad in ('"if"', '"then"', '"anyOf"', '"oneOf"', '"not"'):
        ok(bad not in text, f"schema: {bad} is not allowed in the values schema")
    a, b = (yaml.safe_load((CHART / f).read_text())["realm"]["privacyNotice"] for f in ("values.yaml", "files/values.defaults.yaml"))
    ok(a == b == {"enabled": None, "defaultLanguage": "", "urls": {}}, f"values: realm.privacyNotice must default to unset in both files: {a} {b}")
finally:
    shutil.rmtree(work, ignore_errors=True)

if errors:
    for e in errors:
        print(f"::error::{e}")
    sys.exit(1)
print(f"realm.privacyNotice: {checks} checks")
