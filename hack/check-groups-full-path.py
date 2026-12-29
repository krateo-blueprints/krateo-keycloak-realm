#!/usr/bin/env python3
"""CI gate: groupsFullPath is ONE realm-wide value that sets full.path on EVERY oidc-group-membership-mapper the chart renders.

WHY. With nested groups two groups called `dev` under different parents both emit `dev` while full.path is "false", so an RBAC
binding on `dev` would grant both. The chart used to hard-code "false" in five templates; a client left behind on "false" while the
others emit paths is the ambiguity the single value removes.

WHAT. A render with every group-mapper site on (portal, clients[], ideClient, hermesClient, the `mcp` scope) is read two ways: by
grepping the rendered text for the mapper type, and by walking the objects. The two counts must agree and equal the sites this gate
lists (CONTROL: a mapper added to a template without a site here fails it). Default values: every mapper has full.path "false" (and the
render equals a render with groupsFullPath: false); true: every one has "true", and the OIDCConfig allowedGroups are full paths.
SELF-TEST: a render with one mapper flipped back to the other value must fail the per-mapper check."""
from _norm import objects
import shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

CHART = Path("helm/krateo-keycloak-realm")
MAPPER = "oidc-group-membership-mapper"
# The sites, by the object that carries the mapper. One KeycloakClient each, plus the scope's KeycloakClientScopeProtocolMapper.
SITES = ["KeycloakClient/krateo-portal", "KeycloakClient/svc", "KeycloakClient/krateo-ide", "KeycloakClient/hermes",
         "KeycloakClientScopeProtocolMapper/groups"]
BASE = ["--set", "parentClient.redirectUris[0]=https://x/auth", "--set", "ideClient.enabled=true", "--set", "hermesClient.enabled=true",
        "--set", "mcp.audience=https://cmp.example.com/mcp", "--set", "oidcConfig.keycloakUrl=https://kc.example.com",
        "--set-json", 'clients=[{"clientId":"svc","name":"Svc","redirectUris":["https://svc.example.com/cb"]}]',
        "--api-versions", "oidc.authn.krateo.io/v1alpha1/OIDCConfig"]


def render(*extra):
    work = Path(tempfile.mkdtemp(prefix="groupsfullpath-"))
    try:
        dst = work / "c"
        shutil.copytree(CHART, dst)
        cy = dst / "Chart.yaml"
        cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
        p = subprocess.run(["helm", "template", "r", str(dst), *BASE, *extra], capture_output=True, text=True)
    finally:
        shutil.rmtree(work, ignore_errors=True)
    if p.returncode != 0:
        sys.exit(f"::error::render failed: {p.stderr.strip()[:500]}")
    return p.stdout


def mappers(text):
    """{site: full.path} for every group mapper, read from the objects."""
    out = {}
    for d in (x for x in yaml.safe_load_all(text) if x):
        s = d.get("spec", {})
        if d["kind"] == "KeycloakClient":
            for m in s.get("protocolMappers", []):
                if m.get("protocolMapper") == MAPPER:
                    out[f"KeycloakClient/{s['clientId']}"] = m["config"]["full.path"]
        elif s.get("protocolMapper") == MAPPER:
            out[f"{d['kind']}/{s['name']}"] = s["config"]["full.path"]
    return out


def problems(text, want):
    errs = []
    grep = text.count(MAPPER)  # the type name appears once per mapper in the rendered text
    found = mappers(text)
    if not (grep == len(found) == len(SITES)):
        errs.append(f"mapper count: {grep} in the rendered text, {len(found)} walked as objects, {len(SITES)} sites listed in this gate "
                    f"(a mapper added to a template needs a site here): {sorted(found)}")
    if sorted(found) != sorted(SITES):
        errs.append(f"sites differ: rendered {sorted(found)}, listed {sorted(SITES)}")
    for k, v in sorted(found.items()):
        if v != want:
            errs.append(f"{k}: full.path {v!r}, want {want!r}")
    return errs


def allowed_of(text):
    for d in (x for x in yaml.safe_load_all(text) if x):
        if d["kind"] == "OIDCConfig":
            return d["spec"].get("allowedGroups")
    sys.exit("::error::no OIDCConfig rendered")


fails = []
default, off, on = render(), render("--set", "groupsFullPath=false"), render("--set", "groupsFullPath=true")
if default != off:
    fails.append("the default render differs from groupsFullPath=false")
fails += [f"default: {e}" for e in problems(default, "false")]
fails += [f"true: {e}" for e in problems(on, "true")]
if allowed_of(default) != ["admins", "devs", "sre"] or allowed_of(on) != ["/admins", "/devs", "/sre"]:
    fails.append(f"OIDCConfig allowedGroups: default {allowed_of(default)}, true {allowed_of(on)}")
mixed = allowed_of(render("--set", "groupsFullPath=true", "--set-json", 'oidcConfig.allowedGroups=["admins","/org-a/dev"]'))
if mixed != ["/admins", "/org-a/dev"]:
    fails.append(f"allowedGroups with a name and a full path under true: {mixed}")
bad = subprocess.run(["helm", "template", "r", str(CHART), "--set", "groupsFullPath=maybe", *BASE], capture_output=True, text=True)
if bad.returncode == 0:
    fails.append("groupsFullPath=maybe renders (the schema must refuse a non-boolean)")

# The users[].groups admission check compares in the same form: under true, a user in an admitted group renders, a user in none fails,
# with explicit allowedGroups as names and as full paths alike; false is the unchanged control.
UG = ["--api-versions", "identity.krateo.io/v1alpha1/GroupMembership", "--api-versions", "keycloak.ogen.krateo.io/v1alpha1/KeycloakUserGroupMembershipConfiguration", "--api-versions", "keycloak.ogen.krateo.io/v1alpha1/KeycloakClientDefaultClientScopeConfiguration", "--set", "identityLifecycle.enabled=true",
      "--set", "identityLifecycle.baseURL=http://kc:8080"]


def user_renders(full, groups, allowed=None, transition=False):
    extra = ["--set", f"groupsFullPath={full}", "--set", f"groupsFullPathTransition={str(transition).lower()}", "--set-json", 'users=[{"username":"ada","groups":%s}]' % str(groups).replace("'", '"')] + UG
    if allowed is not None:
        extra += ["--set-json", "oidcConfig.allowedGroups=" + str(allowed).replace("'", '"')]
    work = Path(tempfile.mkdtemp(prefix="groupsfullpath-"))
    try:
        dst = work / "c"
        shutil.copytree(CHART, dst)
        cy = dst / "Chart.yaml"
        cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
        return subprocess.run(["helm", "template", "r", str(dst), *BASE, *extra], capture_output=True, text=True).returncode == 0
    finally:
        shutil.rmtree(work, ignore_errors=True)


for full in ("false", "true"):
    for allowed in (None, ["admins"], ["/admins"] if full == "true" else ["admins"]):
        if not user_renders(full, ["admins"], allowed):
            fails.append(f"groupsFullPath={full}, allowedGroups={allowed}: a user in an admitted group is refused")
        if user_renders(full, ["tenants"], allowed):
            fails.append(f"groupsFullPath={full}, allowedGroups={allowed}: a user in no admitted group renders")

# groupsFullPathTransition: both forms of each top-level group while true AND groupsFullPath is true; nested paths path only; no effect with
# groupsFullPath false (byte-identical render); false is 0.14.0's behaviour.
T = lambda *a: allowed_of(render(*a))
TR = ["--set", "groupsFullPath=true", "--set", "groupsFullPathTransition=true"]
if T(*TR) != ["admins", "/admins", "devs", "/devs", "sre", "/sre"]:
    fails.append("transition: derived allowedGroups are not both forms: %s" % T(*TR))
mix = T(*TR, "--set-json", 'oidcConfig.allowedGroups=["admins","/ops","/org-a/dev"]')
if mix != ["admins", "/admins", "ops", "/ops", "/org-a/dev"]:
    fails.append("transition: name, top-level path and nested path: %s" % mix)
if T("--set", "groupsFullPath=true", "--set", "groupsFullPathTransition=false") != ["/admins", "/devs", "/sre"]:
    fails.append("transition false changed the 0.14.0 allowedGroups")
if render("--set", "groupsFullPathTransition=true") != default:
    fails.append("transition without groupsFullPath changes the render")
if render("--set", "groupsFullPath=true", "--set", "groupsFullPathTransition=false") != on:
    fails.append("transition=false differs from the render with groupsFullPath=true alone")
tr = render(*TR)
if problems(tr, "true"):
    fails.append("transition: the mappers must still all be full.path true: %s" % problems(tr, "true"))
for allowed_ in (None, ["admins"], ["/admins"]):
    if not user_renders("true", ["admins"], allowed_, True) or user_renders("true", ["tenants"], allowed_, True):
        fails.append(f"transition, allowedGroups={allowed_}: users[].groups admission is not consistent")
# CONTROL for byte identity: the OIDCConfig template of 0.14.0 (commit 47b7395) must render the same objects as this one with the flag off.
base = subprocess.run(["git", "show", "47b7395:helm/krateo-keycloak-realm/templates/oidcconfig.yaml"], capture_output=True, text=True)
if base.returncode != 0:
    fails.append("the 0.14.0 template (commit 47b7395) is not reachable: checkout with fetch-depth 0 is required for the byte-identity control")
else:
    work = Path(tempfile.mkdtemp(prefix="groupsfullpath-old-"))
    try:
        dst = work / "c"
        shutil.copytree(CHART, dst)
        (dst / "templates" / "oidcconfig.yaml").write_text(base.stdout)
        cy = dst / "Chart.yaml"
        cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
        for a in ((), ("--set", "groupsFullPath=true")):
            o = subprocess.run(["helm", "template", "r", str(dst), *BASE, *a], capture_output=True, text=True).stdout
            if not o.strip() or objects(o) != objects(render(*a)):
                fails.append(f"the render with {a or 'defaults'} differs from the 0.14.0 OIDCConfig template's render")
    finally:
        shutil.rmtree(work, ignore_errors=True)

# SELF-TEST: flip one mapper per value and require the check to catch it.
flipped = on.replace('full.path: "true"', 'full.path: "false"', 1)
if not problems(flipped, "true"):
    fails.append("SELF-TEST: a mapper left on full.path false went unnoticed under true")
flipped = default.replace('full.path: "false"', 'full.path: "true"', 1)
if not problems(flipped, "false"):
    fails.append("SELF-TEST: a mapper on full.path true went unnoticed under the default")

if fails:
    print("\n".join("::error::" + f for f in fails))
    sys.exit(1)
print(f"groupsFullPath ok: {len(SITES)} group mappers ({', '.join(SITES)}); default false at all, true at all; text count = object count = sites")
