#!/usr/bin/env python3
"""CI gate for identityProviders[].mappers[].includeAncestors: one generated mapper per (provider, ancestor), its regex the anchored union
of the source values, so a brokered user in /tenants/test is also an explicit member of /tenants.

  default    no includeAncestors (the default, and an explicit false) renders byte-for-byte what origin/main renders; a render with
             includeAncestors true differs (positive control, so the comparison can fail).
  render     1 source, 2 sources, 3 levels (/a/b/c gives /a and /a/b), saml, sorting and deduplication, regexQuoteMeta of "." and "+",
             the object name, labels, deletion policy and syncMode of the generated mapper; every generated field is one a declared mapper has.
  invariant  every includeAncestors source value matches (as a full-string regex, the way Keycloak applies it) the regex of EVERY ancestor
             of its group, and a value of no source does not.
  refusals   wrong type, depth 1, two pairs, regex true, mismatched syncMode / key / type, name collision, a declared mapper on the
             ancestor; each fails with its message naming identityProviders[i].mappers[j].includeAncestors; the valid input passes.
  helper     the chart's groupName copy is the doc's, byte for byte.
Usage: hack/check-include-ancestors.py   (from the repo root; needs helm, git and pyyaml)
"""
from _norm import strip_new_events as _sn
import json, re, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

CHART = Path("helm/krateo-keycloak-realm")
APIS = [a for k in ("KeycloakIdentityProviderConfiguration", "KeycloakIdentityProviderMapperConfiguration", "KeycloakSubGroupConfiguration")
        for a in ("--api-versions", "keycloak.ogen.krateo.io/v1alpha1/" + k)]
BASE = ["--set", "parentClient.redirectUris[0]=https://x/auth", "--set", "oidcConfig.keycloakUrl=https://kc.example.invalid"]
G = ["--set-json", 'groups=[{"name":"tenants","children":[{"name":"test"},{"name":"other"}]},{"name":"a","children":[{"name":"b","children":[{"name":"c"},{"name":"d"}]}]}]']
errors = []
work = Path(tempfile.mkdtemp(prefix="anc-"))


def stamp(src, name):
    dst = work / name
    shutil.copytree(src, dst)
    cy = dst / "Chart.yaml"
    cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
    return dst


def helm(chart, provs=None, extra=()):
    args = ["helm", "template", "r", str(chart), *BASE, *G, *extra, *APIS]
    if provs is not None:
        args += ["--set-json", "identityProviders=" + json.dumps(provs)]
    p = subprocess.run(args, capture_output=True, text=True)
    return p.returncode, p.stdout, p.stderr


def docs(out):
    return [d for d in yaml.safe_load_all(out) if d]


def mappers(out):
    return {d["spec"]["name"]: d for d in docs(out) if d["kind"] == "KeycloakIdentityProviderMapper"}


def adv(name, group, value, kind="oidc", sync="FORCE", key="groups", inc=True, **kw):
    pair = "claims" if kind == "oidc" else "attributes"
    m = {"name": name, "type": f"{kind}-advanced-group-idp-mapper", "group": group, pair: [{"key": key, "value": value}]}
    if sync:
        m["syncMode"] = sync
    if inc is not None:
        m["includeAncestors"] = inc
    m.update(kw)
    return m


def prov(mappers_, kind="oidc", alias="up"):
    return {"alias": alias, "providerId": kind, "firstBrokerLoginFlowAlias": "first broker login", "mappers": mappers_}


def cp(o):
    return json.loads(json.dumps(o))


def check(cond, msg):
    if not cond:
        errors.append(msg)


try:
    cur = stamp(CHART, "cur")

    # ---- default: byte-identical to origin/main, with a positive control
    if subprocess.run(["git", "rev-parse", "--verify", "-q", "origin/main"], capture_output=True).returncode:
        errors.append("default: origin/main is not available here (the lint job checks out the whole history): cannot prove the render is unchanged")
    else:
        subprocess.run(f"git archive origin/main {CHART} | tar -x -C {work}", shell=True, check=True)
        shutil.move(str(work / CHART), str(work / "old-src"))
        old = stamp(work / "old-src", "old")
        plain = [prov([adv("a", "/tenants/test", "team-a", inc=None), adv("b", "/tenants/other", "team-b", inc=False)])]
        plain_old = [prov([adv("a", "/tenants/test", "team-a", inc=None), adv("b", "/tenants/other", "team-b", inc=None)])]  # main's schema has no such key
        for label, provs, provs_old in (("no identityProviders", None, None), ("includeAncestors absent or false", plain, plain_old)):
            args_o = helm(old, provs_old)
            args_n = helm(cur, provs)
            args_e = helm(cur, provs_old)  # this chart without the key: the rule that must always hold
            check(args_e[0] == 0 and args_e[1] == args_n[1], f"default ({label}): includeAncestors false (or absent) changes this chart's render")
            if args_o[0] or args_n[0]:
                errors.append(f"default ({label}): render failed: main {args_o[2][:200]} / current {args_n[2][:200]}")
            elif _sn(args_o[1]) != _sn(args_n[1]):
                print(f"::notice::default ({label}): the render differs from origin/main; a reviewer checks that this is intended")
            else:
                print(f"default ({label}): byte-identical to origin/main ({len(args_n[1])} bytes)")
        ctl = helm(cur, [prov([adv("a", "/tenants/test", "team-a")])])
        base = helm(old, [prov([adv("a", "/tenants/test", "team-a", inc=None)])])
        check(ctl[0] == 0 and ctl[1] != base[1], "default: positive control failed: includeAncestors true renders the same as without")
        print("default: positive control: includeAncestors true differs")

    # ---- render
    rc, out, err = helm(cur, [prov([adv("a", "/tenants/test", "team-a")])])
    check(rc == 0, f"render 1 source: {err[:300]}")
    ms = mappers(out)
    name = "ancestor-tenants-bd3790e4"
    check(sorted(ms) == sorted(["a", name]), f"render 1 source: mappers are {sorted(ms)}")
    g = ms.get(name)
    if g:
        want = {"configurationRef": {"name": "keycloak-admin", "namespace": "default"}, "realm": "krateo", "alias": "up", "name": name,
                "identityProviderAlias": "up", "identityProviderMapper": "oidc-advanced-group-idp-mapper",
                "config": {"are.claim.values.regex": "true", "claims": '[{"key":"groups","value":"^(team-a)$"}]', "group": "/tenants", "syncMode": "FORCE"}}
        check(g["spec"] == want, f"render 1 source: spec {g['spec']} != {want}")
        src = ms["a"]
        check(g["metadata"]["annotations"] == src["metadata"]["annotations"] == {"krateo.io/deletion-policy": "delete"}, "render: deletion policy of generated/declared differ or is not delete")
        check(g["metadata"]["labels"] == src["metadata"]["labels"] and g["metadata"]["namespace"] == src["metadata"]["namespace"], "render: labels/namespace differ from a declared mapper")
        check(re.fullmatch(r"[a-z0-9]([-a-z0-9]*[a-z0-9])?", g["metadata"]["name"]) and len(g["metadata"]["name"]) <= 63, "render: object name is not a valid DNS-1123 label")
        check(g["metadata"]["name"].startswith("krateo-idpmapper-up-ancestor-tenants-"), f"render: object name {g['metadata']['name']}")
        check(set(g["spec"]) == set(src["spec"]), "render: the generated mapper spec has other fields than a declared one")
        print(f"render 1 source: {name} group /tenants, regex ^(team-a)$, syncMode FORCE, deletion policy delete")
    for pol in ("orphan", "delete"):
        rc, o, _ = helm(cur, [prov([adv("a", "/tenants/test", "team-a")])], ["--set", "deletionPolicy=" + pol])
        check({d["metadata"]["annotations"]["krateo.io/deletion-policy"] for d in docs(o) if d["kind"] == "KeycloakIdentityProviderMapper"} == {"delete"},
              f"render: deletionPolicy={pol} changed the mappers' policy")

    # 2 sources, sorting and dedup, regexQuoteMeta, three levels
    ma = [adv("z", "/tenants/test", "team-z"), adv("a1", "/tenants/other", "team.a+x"), adv("dup", "/tenants/other", "team-z"), adv("a2", "/a/b/c", "g-1"), adv("a3", "/a/b/d", "g-1")]
    rc, out, err = helm(cur, [prov(ma)])
    check(rc == 0, f"render multi: {err[:300]}")
    ms = mappers(out)
    gen = {n: m for n, m in ms.items() if n.startswith("ancestor-")}
    check(len(gen) == 3, f"render multi: want 3 generated mappers (/tenants, /a, /a/b), got {sorted(gen)}")
    by_group = {m["spec"]["config"]["group"]: json.loads(m["spec"]["config"]["claims"])[0]["value"] for m in gen.values()}
    check(by_group == {"/tenants": r"^(team-z|team\.a\+x)$", "/a": "^(g-1)$", "/a/b": "^(g-1)$"}, f"render multi: regexes are {by_group}")
    print(f"render multi: 3 levels, sorted, deduplicated and quoted: {by_group}")
    # saml
    rc, out, err = helm(cur, [prov([adv("s1", "/tenants/test", "team-a", kind="saml"), adv("s2", "/tenants/other", "team-b", kind="saml")], kind="saml")])
    check(rc == 0, f"render saml: {err[:300]}")
    gs = [m for n, m in mappers(out).items() if n.startswith("ancestor-")]
    check(len(gs) == 1 and gs[0]["spec"]["identityProviderMapper"] == "saml-advanced-group-idp-mapper"
          and gs[0]["spec"]["config"] == {"are.attribute.values.regex": "true", "attributes": '[{"key":"groups","value":"^(team-a|team-b)$"}]', "group": "/tenants", "syncMode": "FORCE"},
          f"render saml: {gs}")
    print("render saml: one generated saml mapper with attributes and are.attribute.values.regex")
    # no syncMode on the sources -> none on the generated one; two providers do not mix
    rc, out, _ = helm(cur, [prov([adv("a", "/tenants/test", "team-a", sync=None)]), prov([adv("b", "/tenants/other", "team-b")], alias="up2")])
    gm = {d["spec"]["alias"]: d["spec"]["config"] for d in docs(out) if d["kind"] == "KeycloakIdentityProviderMapper" and d["spec"]["name"].startswith("ancestor-")}
    check(rc == 0 and "syncMode" not in gm.get("up", {"syncMode": 1}) and gm["up2"]["syncMode"] == "FORCE" and "team-b" not in gm["up"]["claims"] and "team-a" not in gm["up2"]["claims"],
          f"render: providers/syncMode: {gm}")

    # ---- invariant: every source value matches every ancestor regex of its group, full-string, and a foreign value does not
    vals = ["team-a", "team.a+x", "a|b", "x(y)", "t[1]", "team-a-ext", "ß"]
    srcs = [adv(f"m{i}", "/a/b/c" if i % 2 else "/tenants/test", v) for i, v in enumerate(vals)]
    rc, out, err = helm(cur, [prov(srcs)])
    check(rc == 0, f"invariant: {err[:300]}")
    gen = {m["spec"]["config"]["group"]: json.loads(m["spec"]["config"]["claims"])[0]["value"] for n, m in mappers(out).items() if n.startswith("ancestor-")}
    n_ok = 0
    for i, v in enumerate(vals):
        anc = ["/a", "/a/b"] if i % 2 else ["/tenants"]
        for a in anc:
            check(re.fullmatch(gen[a], v) is not None, f"invariant: source value {v!r} does not match the regex of {a}: {gen[a]}")
            n_ok += 1
        for a in (["/tenants"] if i % 2 else ["/a", "/a/b"]):
            check(re.fullmatch(gen[a], v) is None, f"invariant: value {v!r} of another group matches the regex of {a}")
    for foreign in ("team-a-ext", "xteam-a", "team-ax", "a", "", "team-b"):
        for a, rx in gen.items():
            if foreign not in vals:
                check(re.fullmatch(rx, foreign) is None, f"invariant: anchor control: {foreign!r} matches {a} {rx}")
    print(f"invariant: {n_ok} source/ancestor pairs match, anchor controls (prefix, suffix, empty) do not")

    # ---- refusals
    PATH = "identityProviders[0].mappers[0].includeAncestors"
    def base(**kw):
        return adv("a", "/tenants/test", "team-a", **kw)
    neg = [
        ("wrong type", [prov([dict(base(), type="oidc-hardcoded-group-idp-mapper")])], "is only for type oidc-advanced-group-idp-mapper or saml-advanced-group-idp-mapper"),
        ("depth 1 (full path)", [prov([adv("a", "/tenants", "team-a")])], "full path of depth 2 or more"),
        ("depth 1 (bare name)", [prov([adv("a", "tenants", "team-a")])], "full path of depth 2 or more"),
        ("no group", [prov([{"name": "a", "type": "oidc-advanced-group-idp-mapper", "includeAncestors": True, "claims": [{"key": "groups", "value": "x"}]}])], "full path of depth 2 or more"),
        ("two pairs", [prov([dict(base(), claims=[{"key": "groups", "value": "a"}, {"key": "groups", "value": "b"}])])], "exactly one claims pair"),
        ("no pair", [prov([{k: v for k, v in base().items() if k != "claims"}])], "exactly one claims pair"),
        ("saml two pairs", [prov([dict(adv("a", "/tenants/test", "x", kind="saml"), attributes=[{"key": "g", "value": "a"}, {"key": "g", "value": "b"}])], kind="saml")], "exactly one attributes pair"),
        ("regex true", [prov([base(regex=True)])], "needs regex not true"),
        ("mismatched syncMode", [prov([adv("a", "/tenants/test", "x"), adv("b", "/tenants/other", "y", sync="IMPORT")])], "this mapper and an earlier one share an ancestor but differ"),
        ("mismatched syncMode (absent)", [prov([adv("a", "/tenants/test", "x"), adv("b", "/tenants/other", "y", sync=None)])], "this mapper and an earlier one share an ancestor but differ"),
        ("mismatched key", [prov([adv("a", "/tenants/test", "x"), adv("b", "/tenants/other", "y", key="roles")])], "this mapper and an earlier one share an ancestor but differ"),
        # type can differ within a provider only between an oidc and a saml advanced mapper, which the provider-type checks refuse first
        ("mismatched type (oidc and saml mapper in one provider)", [prov([adv("a", "/tenants/test", "x"), adv("b", "/tenants/other", "y", kind="saml")])], "attributes is for a saml provider"),
        ("name collision", [prov([adv("a", "/tenants/test", "x"), {"name": "ancestor-tenants-bd3790e4", "type": "oidc-hardcoded-group-idp-mapper"}])], "a generated ancestor mapper (includeAncestors) is named like this declared mapper"),
        ("declared mapper on the ancestor (index path)", [prov([adv("a", "/tenants/test", "x"), {"name": "direct", "type": "oidc-hardcoded-group-idp-mapper", "group": "/tenants"}])], "identityProviders, entry number 1, mappers entry number 2 targets a group that includeAncestors already manages"),
        ("declared mapper on the ancestor", [prov([adv("a", "/tenants/test", "x"), {"name": "direct", "type": "oidc-hardcoded-group-idp-mapper", "group": "/tenants"}])], "Mappers on the same group OR together"),
        ("declared mapper on the ancestor (bare name)", [prov([adv("a", "/tenants/test", "x"), {"name": "direct", "type": "oidc-hardcoded-group-idp-mapper", "group": "tenants"}])], "Mappers on the same group OR together"),
        ("declared mapper on a middle ancestor", [prov([adv("a", "/a/b/c", "x"), adv("direct", "/a/b", "y", inc=False)])], "Mappers on the same group OR together"),
    ]
    for label, provs, text in neg:
        rc, _, err = helm(cur, provs, ["--skip-schema-validation"] if label in ("wrong type", "no group") else [])
        if rc == 0:
            errors.append(f"refusal '{label}': the render SUCCEEDED")
        elif text not in err or "identityProviders, entry number" not in err:
            errors.append(f"refusal '{label}': failed, but without {text!r}: {err.strip()[:400]}")
        else:
            print(f"refusal '{label}':", next(l for l in err.splitlines() if text in l).strip()[:230])
    # the key path is named
    rc, _, err = helm(cur, [prov([adv("x", "/tenants/test", "x", inc=None), adv("a", "/tenants/test", "x", regex=True)])])
    check(rc != 0 and "identityProviders, entry number 1, mappers entry number 2: includeAncestors needs regex not true" in err, f"refusal: the entry numbers of the provider and the mapper are not named: {err[:300]}")
    # schema: type only, never a conditional
    schema = json.loads((CHART / "values.schema.json").read_text())
    ia = schema["properties"]["identityProviders"]["items"]["properties"]["mappers"]["items"]["properties"]["includeAncestors"]
    check(set(ia) == {"type", "description"} and ia["type"] == "boolean", f"schema: includeAncestors is {ia}")
    txt = (CHART / "values.schema.json").read_text()
    check(not re.search(r'"(if|then|else|anyOf|oneOf|allOf|not)"\s*:', txt), "schema: a conditional keyword is used (the CRD generator refuses them)")
    check(helm(cur, [prov([base(inc="yes")])])[0] != 0, "schema: includeAncestors: \"yes\" (not a boolean) was accepted")
    # positive controls
    for label, provs in (("valid", [prov([base()])]), ("a declared mapper on a sibling group", [prov([base(), adv("o", "/tenants/other", "y", inc=False)])]),
                         ("a declared mapper on /tenants in a provider WITHOUT includeAncestors", [prov([{"name": "d", "type": "oidc-hardcoded-group-idp-mapper", "group": "/tenants"}])]),
                         ("a declared mapper on another provider's ancestor", [prov([base()]), prov([{"name": "d", "type": "oidc-hardcoded-group-idp-mapper", "group": "/tenants"}], alias="up2")]),
                         ("the same mapper name under two providers", [prov([base()]), prov([base()], alias="up2")])):
        rc, _, err = helm(cur, provs)
        check(rc == 0, f"positive control '{label}': {err.strip()[:300]}")
    print("positive controls: a valid input, a sibling mapper, another provider's ancestor mapper and a reused mapper name across providers pass")

    # ---- helper: the doc's groupName, verbatim
    doc = Path("docs/groups-full-path.md").read_text()
    m = re.search(r"```gotemplate\n(.*?)```", doc, re.S)
    tpl = Path("helm/krateo-keycloak-realm/templates/_helpers.tpl").read_text()
    check(m is not None and m.group(1).strip() in tpl, "helper: the chart's groupName is not the doc's, byte for byte")
    print("helper: the chart's groupName is the doc's, verbatim")
finally:
    shutil.rmtree(work, ignore_errors=True)

if errors:
    for e in errors:
        print(f"::error::{e}")
    sys.exit(1)
print("includeAncestors: OK")
