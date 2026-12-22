#!/usr/bin/env python3
"""CI gate for users[].generatedPassword: a password generated in the cluster for an account a program signs in with.

  default    no generatedPassword (the key absent, or enabled: false) renders what origin/main renders (a difference is a notice, so a wanted default change is not blocked; hard: no generatedPassword, generator or credential appears), with and without a password
             policy; a render with the option on differs (positive control, so the comparison can fail).
  render     the KeycloakUser carries ONE credential {type password, temporary false, applyOn always, userLabel, valueSecretRef{name, key password}}
             and never a value; the Secret is made by ONE ExternalSecret (refreshPolicy OnChange, target Owner, keys username and password) fed by five
             Password generators named by generation; the password the template joins from them holds, BY CONSTRUCTION, at least the policy's count of
             lower-case letters, upper-case letters, digits and symbols and is as long as the plan says, for a matrix of policies.
  stable     everything the ExternalSecret's spec, labels and annotations hold is a function of the user, the Secret name and `generation` ONLY: a
             policy change, another expireDays, another chart version, another field of the user never changes it (with OnChange a changed
             ExternalSecret regenerates the password, and a password Keycloak was not given locks the account); raising generation does.
  refusals   deactivated, enabled: false, length below minLength / the classes' need / above the realm's maximum, a policy that cannot be satisfied,
             a duplicate secretName, ExternalSecret or the Password generator not served, unknown keys, a bad generation or secretName. Each fires
             with its message; the valid input passes (positive control).
Usage: hack/check-generated-password.py   (from the repo root; needs helm, git, pyyaml)
"""
import copy, re, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

CHART = Path("helm/krateo-keycloak-realm")
ES = "external-secrets.io/v1/ExternalSecret"
GEN = "generators.external-secrets.io/v1alpha1/Password"
BASE = ["--set", "parentClient.redirectUris[0]=https://cmp.example.com/auth?kind=oidc"]
APIS = [ES, GEN]
errors = []
work = Path(tempfile.mkdtemp(prefix="genpw-"))


def merge(a, b):
    a = copy.deepcopy(a)
    for k, v in b.items():
        a[k] = merge(a[k], v) if isinstance(v, dict) and isinstance(a.get(k), dict) else v
    return a


def stamp(src, name, version="0.0.0-ci"):
    dst = work / name
    shutil.copytree(src, dst)
    cy = dst / "Chart.yaml"
    cy.write_text(cy.read_text().replace("CHART_VERSION", version))
    return dst


def helm(chart, values, apis=APIS):
    vf = work / "values.yaml"
    vf.write_text(yaml.safe_dump(values))
    args = ["helm", "template", "r", str(chart), "-n", "krateo-system", *BASE, "-f", str(vf)]
    for a in apis:
        args += ["--api-versions", a]
    return subprocess.run(args, capture_output=True, text=True)


def docs(p):
    return [d for d in yaml.safe_load_all(p.stdout) if d]


def of(ds, kind):
    return [d for d in ds if d["kind"] == kind]


def refused(label, values, *needles, apis=APIS):
    p = helm(cur, values, apis)
    if p.returncode == 0:
        errors.append(f"{label}: rendered, expected a refusal")
    elif not all(n in p.stderr for n in needles):
        errors.append(f"{label}: refused without {needles}: {p.stderr.strip()[:300]}")


def user(**gp):
    return {"username": "svc-monitor", "groups": [], "firstName": "Svc", "lastName": "Monitor", "email": "svc-monitor@example.com", "emailVerified": True,
            "generatedPassword": {"enabled": True, **gp}}


def vals(*users, policy=None, **top):
    v = {"users": [copy.deepcopy(u) for u in users]}
    if policy is not None:
        v["realm"] = {"passwordPolicy": policy}
    return merge(v, top)


POLICY = {"minLength": 12, "upperCase": 1, "lowerCase": 1, "digits": 1, "specialChars": 1, "notUsername": True, "notEmail": True, "history": 5, "expireDays": 90}


def render(label, values, **kw):
    p = helm(cur, values, **kw)
    if p.returncode:
        errors.append(f"{label}: render failed: {p.stderr.strip()[:400]}")
        return None
    return docs(p)


def password_shape(ds, label):
    """What the rendered ExternalSecret and generators guarantee, read from the objects: (length, lower, upper, digits, symbols)."""
    es = of(ds, "ExternalSecret")
    gens = {g["metadata"]["name"]: g for g in of(ds, "Password")}
    if len(es) != 1:
        errors.append(f"{label}: expected one ExternalSecret, got {len(es)}")
        return None
    e = es[0]
    pieces = {}
    for df in e["spec"]["dataFrom"]:
        g = gens.get(df["sourceRef"]["generatorRef"]["name"])
        if g is None:
            errors.append(f"{label}: dataFrom names a generator that is not rendered: {df['sourceRef']['generatorRef']['name']}")
            return None
        pieces[df["rewrite"][0]["regexp"]["target"]] = g["spec"]
    if sorted(pieces) != ["body", "digit", "lower", "symbol", "upper"]:
        errors.append(f"{label}: the pieces are {sorted(pieces)}")
        return None
    expr = e["spec"]["target"]["template"]["data"]["password"]
    refs = re.findall(r"\{\{ \.(\w+)( \| upper)? \}\}", expr)
    if sorted(r[0] for r in refs) != sorted(pieces) or [r[0] for r in refs if r[1]] != ["upper"] or re.sub(r"\{\{[^}]*\}\}", "", expr) != "":
        errors.append(f"{label}: the template is not the plain join of the five pieces with upper() on the upper piece only: {expr!r}")
        return None
    sp = lambda k: pieces[k]
    # lower: lower-case letters only; upper: lower-case letters made upper by the template; digit: all digits; symbol: all symbols
    for k, want in (("lower", (0, 0, True)), ("upper", (0, 0, True))):
        g = sp(k)
        if (g["digits"], g["symbols"], g["noUpper"]) != want:
            errors.append(f"{label}: piece {k} is not letters in one case: {g}")
    if not (sp("digit")["digits"] == sp("digit")["length"] and sp("digit")["symbols"] == 0):
        errors.append(f"{label}: piece digit is not all digits: {sp('digit')}")
    if not (sp("symbol")["symbols"] == sp("symbol")["length"] and sp("symbol")["digits"] == 0 and sp("symbol")["symbolCharacters"]):
        errors.append(f"{label}: piece symbol is not all symbols from a stated set: {sp('symbol')}")
    if sp("body")["symbols"] != 0 or sp("body")["length"] < 1:
        errors.append(f"{label}: piece body: {sp('body')}")
    total = sum(g["length"] for g in pieces.values())
    return total, sp("lower")["length"], sp("upper")["length"], sp("digit")["length"], sp("symbol")["length"]


try:
    cur = stamp(CHART, "cur")

    # ---------------- default ----------------
    ref = subprocess.run(["git", "rev-parse", "--verify", "-q", "origin/main"], capture_output=True, text=True)
    if ref.returncode:
        errors.append("default: origin/main is not available (checkout with fetch-depth 0)")
    else:
        subprocess.run(f"git archive origin/main {CHART} | tar -x -C {work}", shell=True, check=True)
        shutil.move(str(work / CHART), str(work / "old-src"))
        old = stamp(work / "old-src", "old")
        plain = {"username": "svc-monitor", "groups": [], "firstName": "Svc", "lastName": "Monitor", "email": "svc-monitor@example.com", "emailVerified": True}
        for label, vo, vn in (
            ("no users", {}, {}),
            ("a user without the key", vals(plain), vals(plain)),
            ("enabled: false", vals(plain), vals(merge(plain, {"generatedPassword": {"enabled": False}}))),
            ("enabled: false with every key", vals(plain), vals(merge(plain, {"generatedPassword": {"enabled": False, "generation": 5, "length": 30, "secretName": "x"}}))),
            ("a policy, option off", vals(plain, policy=POLICY), vals(merge(plain, {"generatedPassword": {"enabled": False}}), policy=POLICY)),
        ):
            po, pn = helm(old, vo), helm(cur, vn)
            if po.returncode or pn.returncode:
                errors.append(f"default ({label}): render failed: {po.stderr[:150]} {pn.stderr[:150]}")
            elif po.stdout != pn.stdout:
                print(f"::notice::default ({label}): the render differs from origin/main (a wanted default change is allowed; the hard checks follow)")
                for bad in ("generatedPassword", "generated-password", "-pw-g", "credentials:", "kind: Password"):
                    if pn.stdout.count(bad) > po.stdout.count(bad):
                        errors.append(f"default ({label}): the default render holds more {bad!r} than origin/main's")
            else:
                print(f"default ({label}): byte-identical to origin/main ({len(pn.stdout)} bytes)")
        pc, po = helm(cur, vals(user(), policy=POLICY)), helm(old, vals(plain, policy=POLICY))
        if pc.returncode or pc.stdout == po.stdout:
            errors.append("default: positive control failed: the option on renders the same as origin/main's")
        else:
            print("default: positive control: the option on differs")

    # ---------------- render ----------------
    ds = render("render", vals(user(), policy=POLICY))
    if ds is not None:
        ku = of(ds, "KeycloakUser")[0]
        want = [{"type": "password", "temporary": False, "applyOn": "always", "userLabel": "generated, generation 1", "valueSecretRef": {"name": "krateo-svc-monitor-password", "key": "password"}}]
        if ku["spec"].get("credentials") != want:
            errors.append(f"render: credentials {ku['spec'].get('credentials')} != {want}")
        if any(k in str(ku["spec"]["credentials"]) for k in ("'value'", "secretData")):
            errors.append("render: a credential value is on the KeycloakUser")
        es = of(ds, "ExternalSecret")[0]
        if es["spec"].get("refreshPolicy") != "OnChange" or es["spec"]["target"]["creationPolicy"] != "Owner" or es["spec"]["target"]["name"] != "krateo-svc-monitor-password":
            errors.append(f"render: ExternalSecret target/refresh: {es['spec']['target']} {es['spec'].get('refreshPolicy')}")
        if "refreshInterval" in es["spec"]:
            errors.append("render: refreshInterval is set (OnChange needs none)")
        if sorted(es["spec"]["target"]["template"]["data"]) != ["password", "username"] or es["spec"]["target"]["template"]["data"]["username"] != "svc-monitor":
            errors.append(f"render: the Secret's keys are {sorted(es['spec']['target']['template']['data'])}")
        if es["spec"]["target"]["template"]["metadata"]["labels"].get("krateo.io/generated-password") != "true":
            errors.append("render: the Secret has no label krateo.io/generated-password=true")
        for d in of(ds, "ExternalSecret") + of(ds, "Password"):
            ann = d["metadata"].get("annotations", {})
            if ann.get("helm.sh/resource-policy"):
                errors.append(f"render: {d['kind']} {d['metadata']['name']} is kept on uninstall (helm.sh/resource-policy): the Secret must go with the option")
        a = ku["metadata"]["annotations"]
        if a.get("krateo.io/generated-password-expires-after-days") != "90" or a.get("krateo.io/generated-password-generation") != "1":
            errors.append(f"render: the KeycloakUser's annotations: {a}")
        print("render: one credential by reference, one ExternalSecret OnChange, five generators, nothing kept, expiry on the KeycloakUser")

    # ---------------- rotateEvery ----------------
    ds = render("rotateEvery", vals(user(rotateEvery="720h"), policy=POLICY))
    if ds is not None:
        es = of(ds, "ExternalSecret")[0]["spec"]
        if es.get("refreshPolicy") != "Periodic" or es.get("refreshInterval") != "720h":
            errors.append(f"rotateEvery: refreshPolicy/refreshInterval are {es.get('refreshPolicy')}/{es.get('refreshInterval')}")
        print("rotateEvery: a periodic ExternalSecret at the stated interval")
    if helm(cur, vals(user(rotateEvery="1440h"), policy=POLICY)).returncode:
        errors.append("rotateEvery: exactly two thirds of expireDays (1440h of 90 days) is refused; it is the allowed maximum")
    refused("rotateEvery above two thirds of expireDays", vals(user(rotateEvery="1441h"), policy=POLICY), "rotateEvery (1441h) is more than two thirds of realm.passwordPolicy.expireDays (90 days)", "Use at most 1440h")
    refused("rotateEvery below a minute", vals(user(rotateEvery="30s")), "rotateEvery (30s) is below one minute")
    refused("rotateEvery not a duration", vals(user(rotateEvery="monthly")), "rotateEvery")

    # ---------------- every class, by construction ----------------
    MATRIX = (
        ("no policy", None, {}, 32),
        ("12/1/1/1/1", POLICY, {}, 32),
        ("minLength 30", {"minLength": 30}, {}, 32),
        ("classes 3/5/4/2", {"upperCase": 3, "lowerCase": 5, "digits": 4, "specialChars": 2, "minLength": 8}, {}, 32),
        ("classes needing more than 32", {"upperCase": 10, "lowerCase": 10, "digits": 8, "specialChars": 6}, {}, 35),
        ("minLength 64", {"minLength": 64}, {}, 64),
        ("maxLength(20) in extra", {"minLength": 12, "extra": ["maxLength(20)"]}, {}, 20),
        ("explicit length 40", POLICY, {"length": 40}, 40),
    )
    for label, pol, gp, want_len in MATRIX:
        ds = render(f"classes ({label})", vals(user(**gp), policy=pol))
        if ds is None:
            continue
        shape = password_shape(ds, f"classes ({label})")
        if shape is None:
            continue
        total, lo, up, di, sy = shape
        pp = pol or {}
        need = {"lower": max(1, pp.get("lowerCase", 0)), "upper": max(1, pp.get("upperCase", 0)), "digit": max(1, pp.get("digits", 0)), "symbol": max(1, pp.get("specialChars", 0))}
        if lo < need["lower"] or up < need["upper"] or di < need["digit"] or sy < need["symbol"]:
            errors.append(f"classes ({label}): the guaranteed counts lower {lo} upper {up} digit {di} symbol {sy} are below the policy's {need}")
        if total != want_len or total < pp.get("minLength", 0):
            errors.append(f"classes ({label}): length {total}, want {want_len} (and at least minLength)")
    print(f"classes: {len(MATRIX)} policies, every class's count guaranteed by its own generator, length as derived")

    # ---------------- stable ----------------
    def es_of(label, values, chart=None):
        p = helm(chart or cur, values)
        if p.returncode:
            errors.append(f"stable ({label}): {p.stderr.strip()[:300]}")
            return None
        return of(docs(p), "ExternalSecret")[0]

    base = es_of("base", vals(user(), policy=POLICY))
    cur2 = stamp(CHART, "cur2", "9.9.9-other")
    variants = (
        ("another policy", vals(user(), policy=merge(POLICY, {"specialChars": 3, "minLength": 20, "upperCase": 4}))),
        ("no policy", vals(user())),
        ("another expireDays", vals(user(), policy=merge(POLICY, {"expireDays": 30}))),
        ("expireDays unset", vals(user(), policy=merge(POLICY, {"expireDays": 0}))),
        ("another length", vals(user(length=40), policy=POLICY)),
        ("another field of the user", vals(merge(user(), {"firstName": "Other", "email": "other@example.com"}), policy=POLICY)),
    )
    if base is not None:
        for label, v in variants:
            e = es_of(label, v)
            if e is not None and e["spec"] != base["spec"] or (e is not None and e["metadata"] != base["metadata"]):
                errors.append(f"stable ({label}): the ExternalSecret changed: with OnChange ESO would regenerate the password")
        e = es_of("another chart version", vals(user(), policy=POLICY), cur2)
        if e is not None and (e["spec"] != base["spec"] or e["metadata"] != base["metadata"]):
            errors.append("stable (another chart version): the ExternalSecret changed (a label with the chart version?): ESO would regenerate the password")
        g2 = es_of("generation 2", vals(user(generation=2), policy=POLICY))
        if g2 is not None:
            if g2["spec"] == base["spec"]:
                errors.append("stable: raising generation did not change the ExternalSecret (positive control): no new password would be made")
            if g2["spec"]["target"]["name"] != base["spec"]["target"]["name"]:
                errors.append("stable: raising generation changed the Secret's name")
            if g2["spec"]["dataFrom"] == base["spec"]["dataFrom"]:
                errors.append("stable: the generators are not named by generation")
        ku1 = of(render("g1", vals(user(), policy=POLICY)) or [], "KeycloakUser")
        ku2 = of(render("g2", vals(user(generation=2), policy=POLICY)) or [], "KeycloakUser")
        if ku1 and ku2 and ku1[0]["spec"] == ku2[0]["spec"]:
            errors.append("stable: raising generation did not change the KeycloakUser's spec (the KOG would send nothing)")
        print("stable: the ExternalSecret depends on generation only; the KeycloakUser's spec changes with it")

    # ---------------- refusals ----------------
    if helm(cur, vals(user(), policy=POLICY)).returncode:
        errors.append("positive control: the valid input is refused")
    refused("deactivated", vals(merge(user(), {"deactivated": True}), identityLifecycle={"enabled": True, "baseURL": "http://kc:8080"}),
            "users[svc-monitor].generatedPassword.enabled with users[svc-monitor].deactivated")
    refused("created disabled", vals(merge(user(), {"enabled": False})), "generatedPassword.enabled with users[svc-monitor].enabled: false")
    refused("length below minLength", vals(user(length=8), policy=POLICY), "generatedPassword.length (8) is below realm.passwordPolicy.minLength (12)")
    refused("length not above the classes' need", vals(user(length=6), policy={"upperCase": 2, "lowerCase": 2, "digits": 1}), "generatedPassword.length (6) must exceed")
    refused("length above the realm maximum", vals(user(length=70)), "generatedPassword.length (70) is above the longest password this realm accepts (64")
    refused("minLength above the maximum", vals(user(), policy={"minLength": 70}), "no password can satisfy it", "allows at most 64")
    refused("minLength above maxLength(N)", vals(user(), policy={"minLength": 30, "extra": ["maxLength(20)"]}), "no password can satisfy it", "allows at most 20")
    refused("classes above maxLength(N)", vals(user(), policy={"upperCase": 8, "lowerCase": 8, "digits": 8, "specialChars": 8, "extra": ["maxLength(30)"]}), "no password can satisfy it")
    refused("duplicate secretName", vals(user(secretName="shared"), merge(user(secretName="shared"), {"username": "svc-other"})), "secretName \"shared\" is also the Secret of users[svc-monitor]")
    refused("ExternalSecret not served", vals(user()), ES, "users[].generatedPassword", apis=[GEN])
    refused("Password generator not served", vals(user()), GEN, "users[].generatedPassword", apis=[ES])
    refused("generation 0", vals(user(generation=0)), "generation")
    refused("negative length", vals(user(length=-1)), "length")
    refused("secretName not a name", vals(user(secretName="Not A Name")), "secretName")
    refused("unknown key", vals(user(password="x")), "password")
    refused("not a boolean", vals(user(enabled="yes")), "enabled")
    if not helm(cur, vals(user(), merge(user(), {"username": "svc-other"}))).returncode:
        pass  # two accounts, two default Secrets: allowed
    else:
        errors.append("two users with the option and no secretName are refused (their default Secrets differ)")
finally:
    shutil.rmtree(work, ignore_errors=True)

for e in errors:
    print(f"::error::{e}")
if not errors:
    print("Checked users[].generatedPassword: default render, render, character classes, stability, refusals.")
sys.exit(1 if errors else 0)
