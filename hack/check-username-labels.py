#!/usr/bin/env python3
"""CI gate: a users[] username is never rendered as an invalid label value or object name.

WHY. users[].groups renders a GroupMembership labelled identity.krateo.io/user=<username>, and a KeycloakUser named
<realm>-<username>. A username that is not a Kubernetes label value (an e-mail address has an "@"; 64 characters are too long) made
the apply fail, and then every later upgrade of the release failed until the values were reverted. identity-lifecycle's leaver
selects a user's memberships by the label values LabelForms(username): the raw username when it is a valid label value, and
usernames.Bounded(username, 56) (krateo-platformops/plumbing usernames/bounded.go); a bounded value needs the annotation
identity.krateo.io/username carrying the raw username. The chart renders exactly that.

WHAT.
  vectors      the Python Bounded below (byte for byte the Go one) reproduces plumbing's bounded_test.go vectors, and vectors measured
               with the Go function for multi-byte input.
  render       users ada (control), john.doe, a 60-character name and anna--lee (valid label values: the raw label, no annotation),
               jane.doe@example.invalid, a 70-character name and a non-ASCII e-mail (hashed label == Python Bounded, annotation == raw
               username). Every rendered label value is a valid label value, every metadata.name a valid DNS-1123 subdomain (a label
               for a GroupMembership), the KeycloakUser default names are unchanged when already valid and valid and hashed when not.
  refusal      a username whose bounded form is not a label value ("_svc") fails the render naming it.
  regression   the default render, the example values and every render whose usernames are label-safe have the same objects as the
               last release tag (0.18.0).
  negative     the same checks run against the 0.18.0 chart MUST FAIL on the e-mail user's label: proof the gate catches the bug.
Usage: hack/check-username-labels.py   (from the repo root; needs helm, git and pyyaml; the 0.18.0 tag in the clone)
"""
from _norm import objects, strip_new_defaults
import hashlib, json, re, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

CHART = Path("helm/krateo-keycloak-realm")
TAG = "0.18.0"
GM_API = "identity.krateo.io/v1alpha1/GroupMembership"
UGM_API = "keycloak.ogen.krateo.io/v1alpha1/KeycloakUserGroupMembershipConfiguration"
KDC_API = "keycloak.ogen.krateo.io/v1alpha1/KeycloakClientDefaultClientScopeConfiguration"  # identityLifecycle.extraDefaultClientScopes (default kc-admin-api) renders this Configuration
BASE = ["--set", "parentClient.redirectUris[0]=https://x/auth", "--set", "oidcConfig.keycloakUrl=https://kc.example.com",
        "--set", "identityLifecycle.enabled=true", "--set", "identityLifecycle.baseURL=http://keycloak.example.svc:8080",
        "--set-json", 'oidcConfig.allowedGroups=["admins","devs","sre","tenants"]',
        "--api-versions", GM_API, "--api-versions", UGM_API, "--api-versions", KDC_API]
work = Path(tempfile.mkdtemp(prefix="usernamelabels-"))
errors = []


# --- usernames.Bounded(u, 56), byte for byte (plumbing usernames/bounded.go) -----------------------------------------------------
def bounded(u: str, max_len: int = 56) -> str:
    raw = u.encode()
    if len(raw) <= max_len and b"--" not in raw and re.fullmatch(r"[a-z0-9]([-a-z0-9]*[a-z0-9])?", u) and len(raw) <= 63:
        return u
    p = bytes(c if (97 <= c <= 122 or 48 <= c <= 57 or c == 45) else 45 for c in raw)  # per BYTE
    p = p[: max_len - 2 - 12]
    return p.decode() + "--" + hashlib.sha256(raw).hexdigest()[:12]


LABEL_VALUE = re.compile(r"(([A-Za-z0-9][-A-Za-z0-9_.]*)?[A-Za-z0-9])?")
DNS_LABEL = re.compile(r"[a-z0-9]([-a-z0-9]*[a-z0-9])?")
DNS_SUBDOMAIN = re.compile(r"[a-z0-9]([-a-z0-9]*[a-z0-9])?(\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*")


def is_label_value(v):
    return isinstance(v, str) and len(v) <= 63 and LABEL_VALUE.fullmatch(v) is not None


def is_subdomain(v):
    return isinstance(v, str) and len(v) <= 253 and DNS_SUBDOMAIN.fullmatch(v) is not None


def is_label(v):
    return isinstance(v, str) and len(v) <= 63 and DNS_LABEL.fullmatch(v) is not None


# the detector judges before it judges the chart
for v, want in [("ada", True), ("john.doe", True), ("", True), ("a@b", False), ("-a", False), ("a" * 64, False), ("a" * 63, True), ("_a", False), ("a_", False)]:
    if is_label_value(v) != want:
        sys.exit(f"::error::self-test: is_label_value({v!r}) != {want}")
for v, want in [("krateo-ada", True), ("a.b", True), ("a@b", False), ("a..b", False), ("a.-b", False), ("-a", False), ("a" * 253, True), ("a" * 254, False)]:
    if is_subdomain(v) != want:
        sys.exit(f"::error::self-test: is_subdomain({v!r}) != {want}")

# --- vectors: plumbing bounded_test.go TestBoundedVectors, and the Go function measured on multi-byte input -----------------------
VECTORS = [
    ("johndoe", "johndoe"),
    ("john.doe", "john-doe--30f69670bba2"),
    ("a--b", "a--b--90827a2e5636"),
    ("a" * 57, "a" * 42 + "--f13b2d724659"),
    ("a" * 70, "a" * 42 + "--6bd5e5034855"),
    ("edmonddantes21", "edmonddantes21"),
    ("cdc-krateo-system-selfservicekrateoes-v0-2-61", "cdc-krateo-system-selfservicekrateoes-v0-2-61"),
    ("a" * 56, "a" * 56),
    # measured with the Go function (bounded.go with its DNS-1123 check as a regexp): a multi-byte character is one '-' per byte
    ("jane.doe@example.invalid", "jane-doe-example-invalid--aebe7656c287"),
    ("adoptee2@example.invalid", "adoptee2-example-invalid--5d7f73d86ee8"),
    ("zoë.müller@example.invalid", "zo---m--ller-example-invalid--858e9571e09a"),
    ("anna--lee", "anna--lee--4e01130056f6"),
    ("_svc", "-svc--73fe61d993dc"),
    ("ü" * 30, "-" * 42 + "--2853a123adb3"),
]
for u, want in VECTORS:
    if bounded(u) != want:
        errors.append(f"vector: Bounded({u!r}) = {bounded(u)!r}, plumbing says {want!r}")


# --- rendering -----------------------------------------------------------------------------------------------------------------
def stamp(src, name):
    dst = work / name
    shutil.copytree(src, dst)
    cy = dst / "Chart.yaml"
    cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))
    return dst


def render(chart, users=None, extra=()):
    args = ["helm", "template", "r", str(chart), *BASE, *extra]
    if users is not None:
        args += ["--set-json", "users=" + json.dumps(users)]
    p = subprocess.run(args, capture_output=True, text=True)
    return p.returncode, p.stdout, p.stderr


def docs_of(text):
    return [d for d in yaml.safe_load_all(text) if d]


U = lambda name, groups=("admins",): {"username": name, "groups": list(groups)}
LONG60 = "u" * 60  # a valid label value of 60 characters: raw (the label may be up to 63), though Bounded would hash it past 56
LONG70 = "w" * 70
EMAIL = "jane.doe@example.invalid"
UNICODE = "zoë.müller@example.invalid"  # values.schema.json refuses it (username pattern ^[A-Za-z0-9._@-]+$): asserted below, vectors above
RAW_OK = ["ada", "john.doe", LONG60, "anna--lee"]
HASHED = [EMAIL, LONG70]
ALL = RAW_OK + HASHED
REALM = "krateo"


def expected_user_obj(username):
    """The default KeycloakUser object name, as the helper documents it (independent of the template)."""
    def obj_name(x):  # kr.objName: lower, "_" and " " to "-", cut to 63, one trailing "-" trimmed
        x = x.lower().replace("_", "-").replace(" ", "-")[:63]
        return x[:-1] if x.endswith("-") else x
    cur = f"{obj_name(REALM)}-{obj_name(username)}"[:63]
    cur = cur[:-1] if cur.endswith("-") else cur
    if is_subdomain(cur):
        return cur
    slug = re.sub(r"[^a-z0-9.-]", "-", cur)
    slug = re.sub(r"[-.]*\.[-.]*", ".", slug)
    slug = re.sub(r"^[-.]+", "", slug)
    prefix = re.sub(r"[-.]+$", "", slug[:54])
    h = hashlib.sha256(f"{REALM}\x00{username}".encode()).hexdigest()[:8]
    return f"{prefix}-{h}" if prefix else h


def judge(label, chart_dir, users):
    """The checks on one render of `users`; returns the list of failures (strings)."""
    errs = []
    rc, out, err = render(chart_dir, users)
    if rc:
        return [f"{label}: render failed: {err.strip()[:300]}"]
    docs = docs_of(out)
    for d in docs:
        n = d["metadata"]["name"]
        k = d["kind"]
        if k == "GroupMembership":
            if not is_label(n):
                errs.append(f"{label}: GroupMembership name {n!r} is not a DNS-1123 label")
        elif not is_subdomain(n):
            errs.append(f"{label}: {k} name {n!r} is not a DNS-1123 subdomain")
        for lk, lv in (d["metadata"].get("labels") or {}).items():
            if not is_label_value(lv):
                errs.append(f"{label}: {k}/{n}: label {lk}={lv!r} is not a valid label value")
    by_user = {}
    for d in docs:
        if d["kind"] == "GroupMembership":
            by_user[d["spec"]["username"]] = d
    kusers = {d["spec"]["username"]: d for d in docs if d["kind"] == "KeycloakUser"}
    for u in (x["username"] for x in users):
        d = by_user.get(u)
        if d is None:
            errs.append(f"{label}: no GroupMembership for {u!r}")
            continue
        m = d["metadata"]
        lv = m["labels"].get("identity.krateo.io/user")
        ann = (m.get("annotations") or {})
        if is_label_value(u):
            if lv != u:
                errs.append(f"{label}: {u!r} is a valid label value, label is {lv!r} (want the raw username)")
            if "identity.krateo.io/username" in ann:
                errs.append(f"{label}: {u!r} carries an identity.krateo.io/username annotation but its label is raw")
        else:
            if lv != bounded(u):
                errs.append(f"{label}: {u!r}: label {lv!r} != Bounded {bounded(u)!r}")
            if ann.get("identity.krateo.io/username") != u:
                errs.append(f"{label}: {u!r}: annotation identity.krateo.io/username is {ann.get('identity.krateo.io/username')!r}, want the raw username")
        ku = kusers[u]["metadata"]["name"]
        if ku != expected_user_obj(u):
            errs.append(f"{label}: KeycloakUser for {u!r} is named {ku!r}, want {expected_user_obj(u)!r}")
    return errs


if len(sys.argv) == 3 and sys.argv[1] == "--against-tag":
    # negative-control mode: the checks on the chart of a tag; exits non-zero when they find the bug (CI asserts that for the old tag)
    src = work / "tag-src"
    p = subprocess.run(f"mkdir -p {src} && git archive {sys.argv[2]} helm | tar -x -C {src}", shell=True, capture_output=True, text=True)
    if p.returncode:
        sys.exit(f"::error::cannot read tag {sys.argv[2]}: {p.stderr.strip()}")
    errs = judge("tag " + sys.argv[2], stamp(src / "helm/krateo-keycloak-realm", "tag"), [U("ada"), U(EMAIL)])
    for e in errs:
        print(f"::error::{e[:300]}")
    shutil.rmtree(work, ignore_errors=True)
    sys.exit(1 if errs else 0)

try:
    cur = stamp(CHART, "cur")
    users = [U(n) for n in ALL]

    # the inputs this gate relies on actually differ: what each username's expectations are
    for n in RAW_OK:
        if not is_label_value(n):
            errors.append(f"test input {n!r} is not a valid label value")
    for n in HASHED:
        if is_label_value(n):
            errors.append(f"test input {n!r} is a valid label value")
    # the 70-character name is cut to 63 by the unchanged computation and stays a valid subdomain: object name unchanged
    for n in ("ada", "john.doe", LONG60, LONG70, "anna--lee"):
        if expected_user_obj(n) != f"krateo-{n}"[:63]:
            errors.append(f"test input {n!r}: the object name should stay the unchanged computation")
    for n in (EMAIL,):
        if is_subdomain(f"krateo-{n}"):
            errors.append(f"test input {n!r}: krateo-{n} should be an invalid object name")

    errors += judge("tree", cur, users)

    # exact values for the headline cases, written out so a reader sees them
    rc, out, err = render(cur, [U("ada"), U(EMAIL)])
    docs = docs_of(out)
    gm = {d["spec"]["username"]: d for d in docs if d["kind"] == "GroupMembership"}
    if gm["ada"]["metadata"]["labels"]["identity.krateo.io/user"] != "ada" or "annotations" in gm["ada"]["metadata"]:
        errors.append("ada: want label 'ada' and no annotations block")
    if gm[EMAIL]["metadata"]["labels"]["identity.krateo.io/user"] != "jane-doe-example-invalid--aebe7656c287":
        errors.append("e-mail user: label is not the Go-measured Bounded value")
    ko = {d["spec"]["username"]: d["metadata"]["name"] for d in docs if d["kind"] == "KeycloakUser"}
    if ko["ada"] != "krateo-ada":
        errors.append(f"ada KeycloakUser is {ko['ada']!r}, want krateo-ada (unchanged)")
    want = "krateo-jane.doe-example.invalid-" + hashlib.sha256(f"krateo\x00{EMAIL}".encode()).hexdigest()[:8]
    if ko[EMAIL] != want:
        errors.append(f"e-mail KeycloakUser is {ko[EMAIL]!r}, want {want!r}")
    print(f"e-mail user: label {gm[EMAIL]['metadata']['labels']['identity.krateo.io/user']}, "
          f"annotation {gm[EMAIL]['metadata']['annotations']['identity.krateo.io/username']}, KeycloakUser {ko[EMAIL]}")

    # two usernames that fold alike stay two objects
    rc, out, err = render(cur, [U("a@b.invalid"), U("a-b.invalid")])
    if rc == 0:
        names = [d["metadata"]["name"] for d in docs_of(out) if d["kind"] == "KeycloakUser"]
        if len(set(names)) != 2:
            errors.append(f"usernames a@b.invalid and a-b.invalid fold to one KeycloakUser name: {names}")
    else:
        errors.append(f"folding render failed: {err.strip()[:300]}")

    # object names for awkward (schema-valid) usernames: valid subdomain, the documented value, distinct
    weird = ["a@b", "@ab", "ab@", ".ab", "ab.", "a..b", "a.-b", "a-.b", "A@B.C", "x@-y", "_x_", "a_b@c", "@" * 5, "." * 3 + "z", "q" * 80 + "@x"]
    rc, out, err = render(cur, [{"username": w, "groups": []} for w in weird])
    if rc:
        errors.append(f"object-name sweep: render failed: {err.strip()[:300]}")
    else:
        names = {d["spec"]["username"]: d["metadata"]["name"] for d in docs_of(out) if d["kind"] == "KeycloakUser"}
        for w in weird:
            if not is_subdomain(names[w]) or names[w] != expected_user_obj(w):
                errors.append(f"object-name sweep: {w!r} -> {names[w]!r}, want valid {expected_user_obj(w)!r}")
        if len(set(names.values())) != len(weird):
            errors.append("object-name sweep: two usernames render one KeycloakUser name")

    # a non-ASCII username never reaches the label helper: the values schema refuses it, so no invalid object can be rendered either
    rc, out, err = render(cur, [U(UNICODE)])
    if rc == 0 or "username" not in err:
        errors.append(f"a non-ASCII username must be refused by the values schema, got rc={rc} {err.strip()[:200]!r}")

    # refusal: no valid label exists under the frozen contract
    rc, out, err = render(cur, [U("_svc")])
    if rc == 0 or "users, entry number 1" not in err or "identity.krateo.io/user" not in err:
        errors.append(f"username '_svc' (bounded form starts with '-') must fail the render naming its entry number, got rc={rc} {err.strip()[:200]!r}")
    rc, out, err = render(cur, [U("ada"), U("_svc-x")])
    if rc == 0 or "users, entry number 2" not in err:
        errors.append(f"the second user '_svc-x' with a group must be refused as entry number 2, got rc={rc} {err.strip()[:200]!r}")
    # the label is rendered only for a user that has groups and is not deactivated: any other user with such a name renders, as it always did
    for label, user in (("groups: []", {"username": "_svc-x", "groups": []}), ("no groups key (oidcConfig off, so no group is required)", {"username": "_svc-x"}),
                        ("deactivated", {"username": "_svc-x", "groups": ["admins"], "deactivated": True})):
        rc, out, err = render(cur, [user], extra=["--api-versions", "identity.krateo.io/v1alpha1/UserLifecycle", "--set", "oidcConfig.enabled=false"])
        if rc != 0:
            errors.append(f"username '_svc-x' with {label} renders no label and must render, got rc={rc} {err.strip()[:200]!r}")

    # regression: every object but the realm is identical to the last tag's, wherever the old chart could render at all (the realm itself
    # gets new defaults over the releases, e.g. recorded event types, and carries no username label)
    def not_realm(text):
        return objects(strip_new_defaults(text), without=("KeycloakRealm",))

    if not [d for d in not_realm(render(cur, [U("ada")])[1]) if d["kind"] == "KeycloakUser"]:
        errors.append("self-test: the comparison without the realm holds no KeycloakUser, so it proves nothing")
    old_src = work / "old-src"
    p = subprocess.run(f"mkdir -p {old_src} && git archive {TAG} helm | tar -x -C {old_src}", shell=True, capture_output=True, text=True)
    if p.returncode:
        sys.exit(f"::error::cannot read tag {TAG} (git fetch --tags; the checkout needs fetch-depth: 0): {p.stderr.strip()}")
    old = stamp(old_src / "helm/krateo-keycloak-realm", "old")
    cases = {
        "default render": None,
        "ada only": [U("ada")],
        "label-safe users": [U(n) for n in RAW_OK],
        "label-safe users, no groups": [{"username": "ada", "groups": []}, {"username": "john.doe", "groups": []}],
        "uppercase and underscore object names": [U("Ada_Lovelace"), U("under_score")],
    }
    for name, us in cases.items():
        a, b = render(old, us), render(cur, us, extra=["--set-json", "identityLifecycle.extraDefaultClientScopes=[]"])  # the new default client-scope CR is not part of this regression
        if a[0] or b[0]:
            errors.append(f"regression {name}: render failed old rc={a[0]} {a[2].strip()[:200]} / new rc={b[0]} {b[2].strip()[:200]}")
        elif not_realm(a[1]) != not_realm(b[1]):
            errors.append(f"regression {name}: an object other than the realm differs from {TAG}")
    for ex in sorted(Path("examples").glob("*/values.yaml")):
        a = subprocess.run(["helm", "template", "r", str(old), "-f", str(ex)], capture_output=True, text=True)
        b = subprocess.run(["helm", "template", "r", str(cur), "-f", str(ex)], capture_output=True, text=True)
        if a.returncode == b.returncode == 0 and not_realm(a.stdout) != not_realm(b.stdout):
            errors.append(f"regression {ex}: an object other than the realm differs from {TAG}")

    # negative control: the SAME checks on the old chart must fail on the e-mail user's label
    neg = judge("tag " + TAG, old, [U("ada"), U(EMAIL)])
    print(f"negative control ({TAG} chart), {len(neg)} failure(s):")
    for e in neg:
        print("  " + e[:300])
    if not any(EMAIL in e and ("label" in e) for e in neg):
        errors.append(f"negative control: the checks passed (or failed elsewhere) on the {TAG} chart; they must fail on the e-mail user's label")
    # and the old chart's control user passes
    if judge("tag " + TAG + " control", old, [U("ada")]):
        errors.append(f"negative control: the checks fail on the {TAG} chart for a plain username: the gate is wrong")
finally:
    shutil.rmtree(work, ignore_errors=True)

if errors:
    for e in errors:
        print(f"::error::{e}")
    sys.exit(1)
print("username label gate: ok")
