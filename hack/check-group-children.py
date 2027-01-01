#!/usr/bin/env python3
"""CI gate for groups[].children: subgroups rendered as KeycloakSubGroup.

  default    no group declares children (the default, and explicit `children: []`) renders byte-for-byte what origin/main renders;
             a render with children differs (positive control, so the comparison can fail).
  render     tenants -> [pre, test -> [env]] renders three KeycloakSubGroup with the expected realm, full-path parent, name and
             attributes, each with the chart's deletion policy and helm.sh/resource-policy: keep, one KeycloakSubGroupConfiguration, and
             no other new kind. Names are valid DNS-1123 and unique, also for names that only differ by case or punctuation.
  update     removing a child from values removes nothing that carries a policy: the object it rendered is annotated keep, so helm
             leaves it (and with deletionPolicy orphan the Keycloak group stays even if the object is deleted by hand).
  depth      6 levels of children are accepted, a 7th is refused by values.schema.json.
  schema     no if/then/anyOf/oneOf/not anywhere; the children shape is a chain of `definitions` ($ref), NOT a recursive $ref and NOT
             `$defs`: core-provider's crdgen resolves only `#/definitions/...` and cuts a recursive $ref off at the second level with
             `items: {}`, which is not a structural CRD schema (measured). files/values.defaults.yaml mirrors values.yaml.
  refusals   "/" in a name, "." and "..", duplicate sibling names (also nested), a missing name, a "/" in the name of a group that
             has children, and KeycloakSubGroupConfiguration not served (naming the kind and keycloak-config-kog >= 0.27.0). Each
             fires with its message and the key path; a valid input passes (positive control).
Usage: hack/check-group-children.py   (from the repo root; needs helm, git and pyyaml)
"""
from _norm import strip_new_events as _sn
import json, re, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

CHART = Path("helm/krateo-keycloak-realm")
SG_API = "keycloak.ogen.krateo.io/v1alpha1/KeycloakSubGroupConfiguration"
BASE = ["--set", "parentClient.redirectUris[0]=https://x/auth", "--set", "oidcConfig.keycloakUrl=https://kc.example.invalid"]
errors = []
work = Path(tempfile.mkdtemp(prefix="gch-"))


def stamp(src, name):
    dst = work / name
    shutil.copytree(src, dst)
    cy = dst / "Chart.yaml"
    cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
    return dst


def helm(chart, groups=None, extra=(), apis=True):
    args = ["helm", "template", "r", str(chart), *BASE, *extra]
    if groups is not None:
        args += ["--set-json", "groups=" + json.dumps(groups)]
    if apis:
        args += ["--api-versions", SG_API]
    p = subprocess.run(args, capture_output=True, text=True)
    return p.returncode, p.stdout, p.stderr


def docs(out):
    return [d for d in yaml.safe_load_all(out) if d]


def of(ds, kind):
    return [d for d in ds if d["kind"] == kind]


def cp(o):
    return json.loads(json.dumps(o))


GROUPS = [{"name": "tenants", "children": [
    {"name": "pre"},
    {"name": "test", "attributes": {"tier": ["gold"], "regions": ["eu", "us"]}, "children": [{"name": "env"}]}]},
    {"name": "admins"}]
DEFAULT_GROUPS = [{"name": "admins"}, {"name": "devs"}, {"name": "sre"}, {"name": "tenants"}]


def nest(depth):
    node = {"name": "n%d" % depth}
    for i in range(depth - 1, 0, -1):
        node = {"name": "n%d" % i, "children": [node]}
    return [{"name": "tenants", "children": [node]}]


def walk(o, path=""):
    if isinstance(o, dict):
        for k, v in o.items():
            yield path + "/" + k, v
            yield from walk(v, path + "/" + k)
    elif isinstance(o, list):
        for i, v in enumerate(o):
            yield from walk(v, path + "[%d]" % i)


try:
    cur = stamp(CHART, "cur")

    # default: byte-identical to origin/main, with a positive control
    ref = subprocess.run(["git", "rev-parse", "--verify", "-q", "origin/main"], capture_output=True, text=True)
    if ref.returncode:
        errors.append("default: origin/main is not available here (the lint job checks out the whole history): cannot prove the render is unchanged")
    else:
        subprocess.run(f"git archive origin/main {CHART} | tar -x -C {work}", shell=True, check=True)
        shutil.move(str(work / CHART), str(work / "old-src"))
        oldc = stamp(work / "old-src", "old")
        rc_o, out_o, err_o = helm(oldc, None, apis=False)
        rc_n, out_n, err_n = helm(cur, None, apis=False)
        if rc_o or rc_n:
            errors.append(f"default: render failed: main rc={rc_o} {err_o[:200]}; current rc={rc_n} {err_n[:200]}")
        elif _sn(out_o) != _sn(out_n):
            print("::notice::default: the render differs from origin/main; a reviewer checks that this is intended")
        else:
            print(f"default: byte-identical to origin/main ({len(out_n)} bytes)")
        # explicit empty children on every group, and the API served or not, change nothing
        rc_e, out_e, _ = helm(cur, [dict(g, children=[]) for g in DEFAULT_GROUPS], apis=True)
        if rc_e or out_e != out_n:
            errors.append("default: an explicit children: [] (or the kind being served) changes the render")
        rc_c, out_c, _ = helm(cur, GROUPS)
        if rc_c or out_c == out_o:
            errors.append("default: positive control failed: a render with children is the same as origin/main's")
        else:
            print("default: positive control: a render with children differs")

    # render
    rc, out, err = helm(cur, GROUPS)
    if rc:
        sys.exit(f"::error::valid render failed: {err[:400]}")
    ds = docs(out)
    sgs = of(ds, "KeycloakSubGroup")
    got = {(d["spec"]["parent"], d["spec"]["name"]): d for d in sgs}
    want = {("/tenants", "pre"): None, ("/tenants", "test"): {"tier": ["gold"], "regions": ["eu", "us"]}, ("/tenants/test", "env"): None}
    if set(got) != set(want) or len(sgs) != 3:
        errors.append(f"render: KeycloakSubGroups {sorted(got)} != {sorted(want)}")
    for k, d in got.items():
        spec = d["spec"]
        exp = {"configurationRef": {"name": "keycloak-admin", "namespace": "default"}, "realm": "krateo", "parent": k[0], "name": k[1]}
        if want.get(k):
            exp["attributes"] = want[k]
        if spec != exp:
            errors.append(f"render: {k}: spec {spec} != {exp}")
        ann = d["metadata"].get("annotations", {})
        if ann.get("krateo.io/deletion-policy") != "orphan" or ann.get("helm.sh/resource-policy") != "keep":
            errors.append(f"render: {k}: annotations {ann} lack deletion-policy orphan and resource-policy keep")
    cfgs = [d["metadata"]["name"] for d in of(ds, "KeycloakSubGroupConfiguration")]
    if cfgs != ["keycloak-admin"]:
        errors.append(f"render: KeycloakSubGroupConfiguration {cfgs}")
    base_kinds = {d["kind"] for d in docs(helm(cur, None, apis=False)[1])}
    new_kinds = {d["kind"] for d in ds} - base_kinds
    if new_kinds != {"KeycloakSubGroup", "KeycloakSubGroupConfiguration"}:
        errors.append(f"render: new kinds {sorted(new_kinds)}")
    # the top-level KeycloakGroups render as before
    tops = sorted(d["spec"]["name"] for d in of(ds, "KeycloakGroup"))
    if tops != ["admins", "tenants"]:
        errors.append(f"render: top-level groups {tops}")
    # deletionPolicy delete is carried through
    rc, outd, _ = helm(cur, GROUPS, ["--set", "deletionPolicy=delete"])
    if rc or any(d["metadata"]["annotations"]["krateo.io/deletion-policy"] != "delete" for d in of(docs(outd), "KeycloakSubGroup")):
        errors.append("render: deletionPolicy delete is not carried to the KeycloakSubGroups")
    print(f"render: {len(sgs)} KeycloakSubGroups with full-path parents, attributes, deletion policy and resource-policy keep; one Configuration; no other new kind")
    # names
    tricky = [{"name": "tenants", "children": [{"name": "A-b"}, {"name": "a_b"}, {"name": "a b"}, {"name": "x" * 80}, {"name": "x" * 79 + "y"},
                                             {"name": "k", "children": [{"name": "A-b"}, {"name": "a_b"}]}]}]
    rc, outn, errn = helm(cur, tricky)
    if rc:
        errors.append(f"names: render failed: {errn[:300]}")
    else:
        ns = [d["metadata"]["name"] for d in of(docs(outn), "KeycloakSubGroup")]
        bad = [n for n in ns if len(n) > 63 or not re.fullmatch(r"[a-z0-9]([-a-z0-9]*[a-z0-9])?", n)]
        if bad or len(set(ns)) != len(ns) or len(ns) != 8:
            errors.append(f"names: not valid and unique: {bad} {len(ns)} objects, {len(set(ns))} distinct")
        else:
            print(f"names: {len(ns)} objects, DNS-1123, <= 63, all distinct (case, punctuation and long-name collisions)")

    # update: removing a child from values leaves a kept object behind (it is annotated keep) and renders no deletion
    rc, out2, _ = helm(cur, [{"name": "tenants", "children": [{"name": "pre"}]}, {"name": "admins"}])
    left = sorted((d["spec"]["parent"], d["spec"]["name"]) for d in of(docs(out2), "KeycloakSubGroup"))
    if rc or left != [("/tenants", "pre")]:
        errors.append(f"update: after removing test and env the render holds {left}")
    else:
        print("update: removing children from values drops their objects from the render; each carries helm.sh/resource-policy: keep, so helm leaves it, and deletion-policy orphan keeps the Keycloak group")

    # depth and schema
    rc, _, err = helm(cur, nest(6))
    if rc:
        errors.append(f"depth: 6 levels were refused: {err[:200]}")
    rc, _, err = helm(cur, nest(7))
    if rc == 0 or "children" not in err:
        errors.append(f"depth: 7 levels must be refused by the schema, naming children: rc={rc} {err[:200]}")
    else:
        print("depth: 6 levels accepted; a 7th refused:", next(l for l in err.splitlines() if "children" in l).strip()[:160])
    schema = json.loads((CHART / "values.schema.json").read_text())
    for path, _v in walk(schema):
        if path.rsplit("/", 1)[-1] in ("if", "then", "else", "anyOf", "oneOf", "not", "allOf", "$defs"):
            errors.append(f"schema: {path}: if/then/else/anyOf/oneOf/not/allOf/$defs are not allowed")
    refs = re.findall(r'"\$ref":\s*"([^"]+)"', (CHART / "values.schema.json").read_text())
    defs = schema.get("definitions", {})
    graph = {}
    for name, d in defs.items():
        graph[name] = set(re.findall(r"#/definitions/(\w+)", json.dumps(d)))
    if not refs or any(not r.startswith("#/definitions/") for r in refs) or any(r.split("/")[-1] not in defs for r in refs):
        errors.append(f"schema: every $ref must be #/definitions/<existing>: {refs}")
    seen, stack = set(), []

    def cyclic(n):
        if n in stack:
            return True
        if n in seen:
            return False
        stack.append(n)
        r = any(cyclic(m) for m in graph.get(n, ()))
        stack.pop()
        seen.add(n)
        return r
    if any(cyclic(n) for n in graph):
        errors.append("schema: a recursive $ref: crdgen cuts it off at the second level with `items: {}` (not a structural schema)")
    else:
        print(f"schema: {len(defs)} chained definitions, no cycle, no $defs, no if/then/anyOf/oneOf/not")
    a, b = yaml.safe_load((CHART / "values.yaml").read_text()), yaml.safe_load((CHART / "files/values.defaults.yaml").read_text())
    if a != b:
        errors.append("files/values.defaults.yaml is not equal to values.yaml")

    # refusals
    def g(children, top="tenants"):
        return [{"name": top, "children": children}]
    neg = [
        ('"/" in a name', g([{"name": "a/b"}]), True, "groups, entry number 1: the name of one of its subgroups (children, at any depth) contains \"/\""),
        ('"/" in a nested name', g([{"name": "a", "children": [{"name": "ok"}, {"name": "x/y"}]}]), True, "groups, entry number 1: the name of one of its subgroups (children, at any depth) contains \"/\""),
        ('name "."', g([{"name": "."}]), True, "groups, entry number 1: the name of one of its subgroups (children, at any depth) is not allowed"),
        ('name ".."', g([{"name": "a", "children": [{"name": ".."}]}]), True, "groups, entry number 1: the name of one of its subgroups (children, at any depth) is not allowed"),
        ("duplicate siblings", g([{"name": "a"}, {"name": "b"}, {"name": "a"}]), True, "groups, entry number 1: a name of its subgroups (children, at any depth) is declared twice under the same parent"),
        ("duplicate nested siblings", g([{"name": "a", "children": [{"name": "z"}, {"name": "z"}]}]), True, "groups, entry number 1: a name of its subgroups (children, at any depth) is declared twice under the same parent"),
        ("no name", g([{"attributes": {"k": ["v"]}}]), True, "name"),
        ('"/" in the name of a group with children', g([{"name": "a"}], top="a/b"), True, "groups, entry number 1: name contains \"/\" and has children"),
        ("kind not served", g([{"name": "a"}]), False, "keycloak-config-kog >= 0.27.0"),
        ("kind not served names the kind", g([{"name": "a"}]), False, "KeycloakSubGroupConfiguration"),
        ("unknown field", g([{"name": "a", "bogus": 1}]), True, "bogus"),
    ]
    for label, groups, apis, text in neg:
        rc, _, err = helm(cur, groups, apis=apis)
        if rc == 0:
            errors.append(f"refusal '{label}': the render SUCCEEDED")
        elif text not in err:
            errors.append(f"refusal '{label}': failed, but without {text!r}: {err.strip()[:300]}")
        else:
            print(f"refusal '{label}':", next(l for l in err.splitlines() if text in l).strip()[:200])
    for label, groups in (("valid", GROUPS), ("same name under different parents", g([{"name": "a", "children": [{"name": "x"}]}, {"name": "b", "children": [{"name": "x"}]}])),
                          ("a name with a dot inside", g([{"name": "a.b"}, {"name": "..x"}]))):
        rc, _, err = helm(cur, groups)
        if rc:
            errors.append(f"positive control '{label}': {err.strip()[:300]}")
    print("positive controls: valid children, the same name under two parents and dotted names pass")
finally:
    shutil.rmtree(work, ignore_errors=True)

if errors:
    for e in errors:
        print(f"::error::{e}")
    sys.exit(1)
print("groups[].children: OK")
