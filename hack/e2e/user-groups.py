#!/usr/bin/env python3
"""End-to-end assertions for users[].groups, run by stepup-ladder.sh against a realm released from THIS chart together with the
RELEASED identity-lifecycle controller. Reads Keycloak's admin API (user group membership only) and the GroupMembership objects.
Never prints a token or a Secret value.

  user-groups.py before   the user is in tenants and devs; the control user (no groups) is in none; each GroupMembership is
                          Ready with member=true (and its status is printed)
  user-groups.py after    devs was removed from values and the chart upgraded: that GroupMembership is gone, the user is no
                          longer in devs in Keycloak but still in tenants; the control user is still in none

Env: NS (release namespace), KC_URL (admin API base, e.g. a port-forward), UG_REALM, UG_USER, UG_CONTROL, KUBECONFIG.
Exit status: the number of failed checks.
"""
import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

NS, KC, REALM = os.environ["NS"], os.environ["KC_URL"], os.environ["UG_REALM"]
USER, CONTROL = os.environ["UG_USER"], os.environ["UG_CONTROL"]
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
    import base64
    return base64.b64decode(out).decode()


def admin_get(path):
    req = urllib.request.Request(KC + "/admin/realms/" + REALM + path, headers={"Authorization": "Bearer " + token()})
    try:
        with urllib.request.urlopen(req, timeout=20) as r:
            return json.loads(r.read() or b"null")
    except (urllib.error.URLError, OSError, ValueError):
        return None


def groups_of(username):
    """Sorted group names of the user in Keycloak, or None when the user or the call is not there yet."""
    us = admin_get("/users?exact=true&username=" + urllib.parse.quote(username))
    if not us:
        return None
    gs = admin_get("/users/%s/groups" % us[0]["id"])
    return None if gs is None else sorted(g["name"] for g in gs)


def memberships(username):
    rc, out, _ = kubectl("-n", NS, "get", "groupmemberships.identity.krateo.io", "-l", "identity.krateo.io/user=" + username, "-o", "json")
    return json.loads(out)["items"] if rc == 0 else None


def ready(gm):
    return any(c.get("type") == "Ready" and c.get("status") == "True" for c in (gm.get("status") or {}).get("conditions") or [])


def describe(gm):
    st = gm.get("status") or {}
    conds = ",".join("%s=%s" % (c.get("type"), c.get("status")) for c in st.get("conditions") or [])
    return "%s group=%s phase=%s member=%s groupId=%s userId=%s conditions[%s]" % (
        gm["metadata"]["name"], gm["spec"]["group"], st.get("phase"), st.get("member"),
        "set" if st.get("groupId") else "-", "set" if st.get("userId") else "-", conds)


def poll(fn, tries=72, pause=5):
    """fn() -> (done, last). Bounded: tries x pause seconds, no timeout binary."""
    last = None
    for _ in range(tries):
        done, last = fn()
        if done:
            return True, last
        time.sleep(pause)
    return False, last


def check_control():
    ok, last = poll(lambda: ((lambda g: (g == [], g))(groups_of(CONTROL))), tries=6, pause=5)
    ms = memberships(CONTROL)
    verdict("ug-control", ok and ms == [], "control user %s (no groups) is in Keycloak groups %s and has %s GroupMembership objects"
            % (CONTROL, last, "?" if ms is None else len(ms)))


def before():
    want = ["devs", "tenants"]
    ok, last = poll(lambda: ((lambda g: (g == want, g))(groups_of(USER))))
    verdict("ug-a", ok, "user %s is in Keycloak groups %s (want %s)" % (USER, last, want))
    check_control()
    ok, last = poll(lambda: ((lambda ms: (ms is not None and len(ms) == 2 and all(ready(m) and (m.get("status") or {}).get("member") is True for m in ms), ms))(memberships(USER))))
    for m in last or []:
        print("    " + describe(m), flush=True)
    verdict("ug-c", ok and sorted(m["spec"]["group"] for m in last) == want,
            "both GroupMemberships of %s are Ready with member=true (%s)" % (USER, "; ".join(describe(m) for m in last or [])))


def after():
    ok, last = poll(lambda: ((lambda ms: (ms is not None and [m["spec"]["group"] for m in ms] == ["tenants"], ms))(memberships(USER))))
    verdict("ug-d", ok, "the devs GroupMembership is gone and only tenants remains (%s)" % ("; ".join(describe(m) for m in last or []) or "none"))
    ok, last = poll(lambda: ((lambda g: (g == ["tenants"], g))(groups_of(USER))))
    verdict("ug-e", ok, "user %s left devs in Keycloak and is still in tenants (groups now %s)" % (USER, last))
    check_control()
    ok, last = poll(lambda: ((lambda ms: (ms is not None and len(ms) == 1 and ready(ms[0]), ms))(memberships(USER))), tries=12)
    verdict("ug-f", ok, "the remaining tenants GroupMembership is still Ready")


if __name__ == "__main__":
    {"before": before, "after": after}[sys.argv[1]]()
    sys.exit(FAILS)
